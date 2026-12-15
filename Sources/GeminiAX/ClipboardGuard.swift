import AppKit
import Darwin
import Foundation
import GDDCore
import os

public struct PasteboardItemSnapshot: Sendable, Equatable {
    public var typesAndData: [(type: String, data: Data)]
    public init(typesAndData: [(type: String, data: Data)]) { self.typesAndData = typesAndData }

    public static func == (lhs: PasteboardItemSnapshot, rhs: PasteboardItemSnapshot) -> Bool {
        guard lhs.typesAndData.count == rhs.typesAndData.count else { return false }
        for (a, b) in zip(lhs.typesAndData, rhs.typesAndData) where a.type != b.type || a.data != b.data {
            return false
        }
        return true
    }
}

public struct PasteboardSnapshot: Sendable, Equatable {
    public var items: [PasteboardItemSnapshot]
    public var totalBytes: Int
    public var truncated, hadSkippedLargeOrPromised: Bool

    public init(
        items: [PasteboardItemSnapshot] = [], totalBytes: Int = 0,
        truncated: Bool = false, hadSkippedLargeOrPromised: Bool = false
    ) {
        (self.items, self.totalBytes, self.truncated, self.hadSkippedLargeOrPromised) =
            (items, totalBytes, truncated, hadSkippedLargeOrPromised)
    }
}

public protocol PasteboardAccessing: Sendable {
    var changeCount: Int { get }
    func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot
    @discardableResult func clearContents() -> Int
    @discardableResult func writePNGData(_ data: Data) -> Int
    @discardableResult func writeFileURL(_ url: URL) -> Int
    func readImageData() -> Data?
    @discardableResult func restore(_ snapshot: PasteboardSnapshot) -> Bool
}

public final class SystemPasteboardAccess: PasteboardAccessing, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.gdd.ax", category: "SystemPasteboardAccess")
    public static let maxClipboardFileURLBytes = 50 * 1024 * 1024
    public static let supportedDirectImageTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff, NSPasteboard.PasteboardType("public.jpeg"),
        NSPasteboard.PasteboardType("org.webmproject.webp"), NSPasteboard.PasteboardType("public.webp"),
        NSPasteboard.PasteboardType("public.heic"), NSPasteboard.PasteboardType("public.heif"),
    ]
    private static let supportedFileURLExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "webp", "heic", "heif", "bmp", "gif",
    ]
    private static let allowedSystemRootSymlinks: Set<String> = ["/var", "/tmp", "/etc"]
    private static let nonVarForbiddenSystemTrees: [String] =
        Security.forbiddenMountTrees.filter { $0 != "/var" && $0 != "/private/var" } + ["/dev"]
    private static let heicAllowedBrands: Set<String> = [
        "heic", "heix", "hevc", "hevx", "mif1", "msf1", "avif", "avis",
    ]
    private static let userDarwinTempRoot: String? = {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard Darwin.confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count) > 0 else { return nil }
        let raw = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let canon = Security.canonicalizePath(raw)
        return canon.isEmpty ? nil : canon
    }()

    public init() {}

    public static func isBenignDynamicType(_ rawType: String) -> Bool {
        rawType.lowercased().hasPrefix("dyn.")
    }

    public static func isPromisedType(_ rawType: String) -> Bool {
        let lower = rawType.lowercased()
        return lower.contains("promised") || (lower.contains("promise") && lower.contains("file"))
    }

    public var changeCount: Int { NSPasteboard.general.changeCount }

    public func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot {
        autoreleasepool {
            let pb = NSPasteboard.general
            guard let pbItems = pb.pasteboardItems, !pbItems.isEmpty else { return PasteboardSnapshot() }
            var snapshots: [PasteboardItemSnapshot] = []
            var totalBytes = 0
            var truncated = false
            var hadSkipped = false
            for item in pbItems {
                let hasPNG = item.types.contains(.png)
                var pairs: [(String, Data)] = []
                for pbType in item.types {
                    let raw = pbType.rawValue
                    if Self.isBenignDynamicType(raw) || (hasPNG && pbType == .tiff) { continue }
                    if Self.isPromisedType(raw) {
                        hadSkipped = true
                        continue
                    }
                    guard let data = item.data(forType: pbType) else { continue }
                    if totalBytes + data.count > maxTotalBytes {
                        truncated = true
                        hadSkipped = true
                        continue
                    }
                    totalBytes += data.count
                    pairs.append((raw, data))
                }
                if !pairs.isEmpty { snapshots.append(PasteboardItemSnapshot(typesAndData: pairs)) }
            }
            return PasteboardSnapshot(
                items: snapshots, totalBytes: totalBytes,
                truncated: truncated, hadSkippedLargeOrPromised: hadSkipped)
        }
    }

    @discardableResult
    public func clearContents() -> Int {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.changeCount
    }

    @discardableResult
    public func writePNGData(_ data: Data) -> Int {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(data, forType: .png)
        return pb.changeCount
    }

    @discardableResult
    public func writeFileURL(_ url: URL) -> Int {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
        return pb.changeCount
    }

    private static func hasUnsafeSymlinkComponent(in path: String) -> Bool {
        if Security.isSymlink(path) { return true }
        var cur = URL(fileURLWithPath: path).deletingLastPathComponent()
        while cur.path.count > 1 {
            let p = cur.path
            if !allowedSystemRootSymlinks.contains(p) && Security.isSymlink(p) { return true }
            let next = cur.deletingLastPathComponent()
            if next.path == p { break }
            cur = next
        }
        return false
    }

    private static func isUnsafeClipboardFilePath(_ rawPath: String) -> Bool {
        if rawPath.isEmpty || Security.isSensitivePath(rawPath) || Security.isForbiddenOutputPath(rawPath) {
            return true
        }
        let canon = Security.canonicalizePath(rawPath)
        if Security.isSensitivePath(canon) || Security.isForbiddenOutputPath(canon) { return true }
        if nonVarForbiddenSystemTrees.contains(where: { Security.isSubpath(canon, of: $0) }) { return true }
        if Security.isSubpath(canon, of: "/var") || Security.isSubpath(canon, of: "/private/var") {
            if let userTmp = userDarwinTempRoot, Security.isSubpath(canon, of: userTmp) { return false }
            let fmTmp = Security.canonicalizePath(FileManager.default.temporaryDirectory.path)
            return !(Security.isSubpath(fmTmp, of: "/private/var/folders") && Security.isSubpath(canon, of: fmTmp))
        }
        let home = Security.canonicalizePath(FileManager.default.homeDirectoryForCurrentUser.path)
        return Security.forbiddenHomeSubdirs.contains {
            Security.isSubpath(canon, of: (home as NSString).appendingPathComponent($0))
        }
    }

    public static func hasValidImageMagicBytes(_ header: Data) -> Bool {
        let b = [UInt8](header.prefix(16))
        if b.count >= 4 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return true }
        if b.count >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return true }
        if b.count >= 6 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38
            && (b[4] == 0x37 || b[4] == 0x39) && b[5] == 0x61
        {
            return true
        }
        if b.count >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46
            && b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50
        {
            return true
        }
        let isLE = b.count >= 4 && b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0x00
        let isBE = b.count >= 4 && b[0] == 0x4D && b[1] == 0x4D && b[2] == 0x00 && b[3] == 0x2A
        if isLE || isBE { return true }
        if b.count >= 12 && b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70,
            let br = String(bytes: b[8..<12], encoding: .ascii)
        {
            return heicAllowedBrands.contains(br)
        }
        return b.count >= 2 && b[0] == 0x42 && b[1] == 0x4D
    }

    private static func readBytesFromFD(_ fd: Int32, into base: UnsafeMutableRawPointer, count: Int) -> Int? {
        var readTotal = 0
        while readTotal < count {
            let n = Darwin.read(fd, base.advanced(by: readTotal), count - readTotal)
            if n > 0 {
                readTotal += n
            } else if n == 0 {
                break
            } else if errno != EINTR {
                return nil
            }
        }
        return readTotal
    }

    public static func readSafeLocalImageFileURL(
        _ rawFileURLData: Data, maxBytes: Int = maxClipboardFileURLBytes
    ) -> Data? {
        guard !rawFileURLData.isEmpty, maxBytes > 0 else { return nil }
        let parsedURL: URL? =
            URL(dataRepresentation: rawFileURLData, relativeTo: nil)
            ?? String(data: rawFileURLData, encoding: .utf8)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : ($0.hasPrefix("/") ? URL(fileURLWithPath: $0) : URL(string: $0)) }
        guard let url = parsedURL, url.isFileURL else { return nil }
        let nsURL = url as NSURL
        let stdURL =
            (nsURL.isFileReferenceURL() ? nsURL.filePathURL : nil)?.standardizedFileURL
            ?? url.standardizedFileURL
        let path = stdURL.path
        guard !path.isEmpty, supportedFileURLExtensions.contains(stdURL.pathExtension.lowercased()),
            !hasUnsafeSymlinkComponent(in: path), !isUnsafeClipboardFilePath(path)
        else { return nil }
        var lstatBuf = Darwin.stat()
        guard Darwin.lstat(path, &lstatBuf) == 0, (lstatBuf.st_mode & S_IFMT) == S_IFREG,
            lstatBuf.st_size > 0, lstatBuf.st_size <= Int64(maxBytes)
        else { return nil }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var fstatBuf = Darwin.stat()
        guard Darwin.fstat(fd, &fstatBuf) == 0, (fstatBuf.st_mode & S_IFMT) == S_IFREG,
            fstatBuf.st_ino == lstatBuf.st_ino, fstatBuf.st_dev == lstatBuf.st_dev,
            fstatBuf.st_size > 0, fstatBuf.st_size <= Int64(maxBytes)
        else { return nil }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard Darwin.fcntl(fd, F_GETPATH, &pathBuf) == 0 else { return nil }
        let kernelPath = String(decoding: pathBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard !kernelPath.isEmpty,
            supportedFileURLExtensions.contains(URL(fileURLWithPath: kernelPath).pathExtension.lowercased()),
            !isUnsafeClipboardFilePath(kernelPath)
        else { return nil }
        let expectedSize = Int(fstatBuf.st_size)
        let probeTarget = min(16, expectedSize)
        var header = Data(count: probeTarget)
        let probeRead = header.withUnsafeMutableBytes { raw -> Int? in
            raw.baseAddress.flatMap { readBytesFromFD(fd, into: $0, count: probeTarget) }
        }
        guard let probeRead, probeRead > 0 else { return nil }
        if probeRead < probeTarget { header.removeSubrange(probeRead..<probeTarget) }
        guard hasValidImageMagicBytes(header) else { return nil }
        if expectedSize <= probeRead { return header }
        var buffer = Data(count: expectedSize)
        buffer.replaceSubrange(0..<probeRead, with: header)
        let remaining = expectedSize - probeRead
        let restRead = buffer.withUnsafeMutableBytes { raw -> Int? in
            raw.baseAddress.flatMap { readBytesFromFD(fd, into: $0.advanced(by: probeRead), count: remaining) }
        }
        guard let restRead else { return nil }
        let totalRead = probeRead + restRead
        if totalRead < expectedSize { buffer.removeSubrange(totalRead..<expectedSize) }
        return buffer.isEmpty ? nil : buffer
    }

    public static func extractImageData(
        readType: (NSPasteboard.PasteboardType) -> Data?,
        hasFileURL: (() -> Bool)? = nil,
        maxFileURLBytes: Int = maxClipboardFileURLBytes,
        fallbackImageData: () -> Data? = { nil }
    ) -> Data? {
        for pbType in supportedDirectImageTypes {
            if let data = readType(pbType), !data.isEmpty { return data }
        }
        if let fileURLData = readType(.fileURL), !fileURLData.isEmpty {
            return readSafeLocalImageFileURL(fileURLData, maxBytes: maxFileURLBytes)
        }
        if hasFileURL?() == true { return nil }
        if let fallback = fallbackImageData(), !fallback.isEmpty { return fallback }
        return nil
    }

    public func readImageData() -> Data? {
        let pb = NSPasteboard.general
        let legacyFilenames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        return Self.extractImageData(
            readType: { pbType in
                if let direct = pb.data(forType: pbType), !direct.isEmpty { return direct }
                return pb.pasteboardItems?.lazy.compactMap { $0.data(forType: pbType) }.first { !$0.isEmpty }
            },
            hasFileURL: {
                pb.types?.contains(.fileURL) == true || pb.types?.contains(legacyFilenames) == true
                    || (pb.pasteboardItems?.contains {
                        $0.types.contains(.fileURL) || $0.types.contains(legacyFilenames)
                    } == true)
            },
            fallbackImageData: {
                autoreleasepool {
                    guard let tiff = NSImage(pasteboard: pb)?.tiffRepresentation, !tiff.isEmpty else { return nil }
                    return tiff
                }
            }
        )
    }

    @discardableResult
    public func restore(_ snapshot: PasteboardSnapshot) -> Bool {
        if snapshot.truncated || snapshot.hadSkippedLargeOrPromised {
            Self.logger.warning(
                "Clipboard snapshot skipped oversized or promised items; skipping destructive clear during restore.")
            return false
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        guard !snapshot.items.isEmpty else { return true }
        var rebuilt: [NSPasteboardItem] = []
        for snapItem in snapshot.items {
            let pbItem = NSPasteboardItem()
            var wroteAny = false
            for (rawType, data) in snapItem.typesAndData
            where pbItem.setData(data, forType: NSPasteboard.PasteboardType(rawType)) {
                wroteAny = true
            }
            if wroteAny { rebuilt.append(pbItem) }
        }
        return rebuilt.isEmpty ? true : pb.writeObjects(rebuilt)
    }
}

/// Serializes short clipboard critical sections with a strict FIFO non-reentrant mutex
/// while executing image decode/scale/encode/disk-write completely outside the lock.
public actor ClipboardGuard {
    public static let defaultMaxSnapshotBytes = 25 * 1024 * 1024
    public static let defaultIdleThresholdSeconds: TimeInterval = 1.5
    public static let defaultMaxIdleBackoffSeconds: TimeInterval = 6.0
    public static let defaultHarvestBreathingGapSeconds: TimeInterval = 0.4
    public static let defaultCopyPollTimeoutSeconds: TimeInterval = 3.0

    public typealias IdleTimeProvider = @Sendable () -> TimeInterval
    public typealias SleepFunction = @Sendable (TimeInterval) async throws -> Void

    private let pasteboard: any PasteboardAccessing
    public let maxSnapshotBytes: Int
    private let idleThresholdSeconds, maxIdleBackoffSeconds, harvestBreathingGapSeconds: TimeInterval
    private let copyPollTimeoutSeconds, copyPollIntervalSeconds: TimeInterval
    private let stagingDirectory: URL
    private let stagedReferenceTTLSeconds: TimeInterval
    private let idleTimeProvider: IdleTimeProvider
    private let sleepFn: SleepFunction
    private var lastHarvestCompletedAt: Date?
    private var isLocked = false
    private var waiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []

    public init(
        pasteboard: any PasteboardAccessing = SystemPasteboardAccess(),
        maxSnapshotBytes: Int = ClipboardGuard.defaultMaxSnapshotBytes,
        idleThresholdSeconds: TimeInterval = ClipboardGuard.defaultIdleThresholdSeconds,
        maxIdleBackoffSeconds: TimeInterval = ClipboardGuard.defaultMaxIdleBackoffSeconds,
        harvestBreathingGapSeconds: TimeInterval = ClipboardGuard.defaultHarvestBreathingGapSeconds,
        copyPollTimeoutSeconds: TimeInterval = ClipboardGuard.defaultCopyPollTimeoutSeconds,
        copyPollIntervalSeconds: TimeInterval = 0.08,
        stagingDirectory: URL = ImageTranscoder.defaultStagingDirectory,
        stagedReferenceTTLSeconds: TimeInterval = ImageTranscoder.defaultStagedReferenceTTLSeconds,
        idleTimeProvider: @escaping IdleTimeProvider = ClipboardGuard.systemHIDIdleSeconds,
        sleepFn: @escaping SleepFunction = ClipboardGuard.defaultSleep
    ) {
        (self.pasteboard, self.maxSnapshotBytes) = (pasteboard, maxSnapshotBytes)
        (self.idleThresholdSeconds, self.maxIdleBackoffSeconds) = (idleThresholdSeconds, maxIdleBackoffSeconds)
        (self.harvestBreathingGapSeconds, self.copyPollTimeoutSeconds) =
            (harvestBreathingGapSeconds, copyPollTimeoutSeconds)
        (self.copyPollIntervalSeconds, self.stagingDirectory) = (copyPollIntervalSeconds, stagingDirectory)
        (self.stagedReferenceTTLSeconds, self.idleTimeProvider, self.sleepFn) =
            (stagedReferenceTTLSeconds, idleTimeProvider, sleepFn)
    }

    internal static func formatSnapshotLimitLabel(bytes: Int = defaultMaxSnapshotBytes) -> String {
        let oneMB = 1024 * 1024
        return bytes >= oneMB ? "\(bytes / oneMB)MB" : "\(max(1, bytes / 1024))KB"
    }

    public static func systemHIDIdleSeconds() -> TimeInterval { GeminiDriver.liveHIDIdleSeconds() }

    public static func defaultSleep(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func acquireLock() async throws {
        try Task.checkCancellation()
        if !isLocked {
            isLocked = true
            return
        }
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else if !isLocked {
                    isLocked = true
                    cont.resume(returning: ())
                } else {
                    waiters.append((id: waiterId, cont: cont))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterId) }
        }
        if Task.isCancelled {
            releaseLock()
            throw CancellationError()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: idx).cont.resume(throwing: CancellationError())
        }
    }

    private func releaseLock() {
        if !waiters.isEmpty {
            waiters.removeFirst().cont.resume(returning: ())
        } else {
            isLocked = false
        }
    }

    private func withClipboardLock<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await acquireLock()
        defer { releaseLock() }
        return try await body()
    }

    /// Waits for user keyboard/mouse inactivity outside `UIActor`'s serial UI critical section
    /// so pasting multi-image references or harvesting images never stalls global UI operations.
    public nonisolated func waitForUserIdleBeforeUI() async throws {
        guard idleThresholdSeconds > 0, maxIdleBackoffSeconds > 0 else { return }
        var waited: TimeInterval = 0
        while waited < maxIdleBackoffSeconds {
            try Task.checkCancellation()
            if idleTimeProvider() >= idleThresholdSeconds { return }
            let step = min(0.25, maxIdleBackoffSeconds - waited)
            try await sleepFn(step)
            waited += step
        }
    }

    private func snapshotProtectedClipboard() throws -> PasteboardSnapshot {
        let snapshot = pasteboard.snapshotItems(maxTotalBytes: maxSnapshotBytes)
        if snapshot.truncated || snapshot.hadSkippedLargeOrPromised {
            throw ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem
        }
        return snapshot
    }

    private func withTemporaryPasteboardWrite(
        skipIdleWait: Bool, write: () -> Int, performPaste: @Sendable () async throws -> Void
    ) async throws -> Bool {
        if !skipIdleWait { try await waitForUserIdleBeforeUI() }
        return try await withClipboardLock {
            let snapshot = try snapshotProtectedClipboard()
            let expectedCount = write()
            var restored = false
            do {
                try await performPaste()
            } catch {
                if pasteboard.changeCount == expectedCount { _ = pasteboard.restore(snapshot) }
                throw error
            }
            if pasteboard.changeCount == expectedCount { restored = pasteboard.restore(snapshot) }
            return restored
        }
    }

    @discardableResult
    public func withUploadFileURL(
        _ fileURL: URL, skipIdleWait: Bool = false, performPaste: @Sendable () async throws -> Void
    ) async throws -> Bool {
        try await withTemporaryPasteboardWrite(
            skipIdleWait: skipIdleWait, write: { pasteboard.writeFileURL(fileURL) }, performPaste: performPaste)
    }

    @discardableResult
    public func withUploadPNGData(
        _ pngData: Data, skipIdleWait: Bool = false, performPaste: @Sendable () async throws -> Void
    ) async throws -> Bool {
        try await withTemporaryPasteboardWrite(
            skipIdleWait: skipIdleWait, write: { pasteboard.writePNGData(pngData) }, performPaste: performPaste)
    }

    @discardableResult
    public nonisolated func withUploadClipboard(
        imagePath: String, maxLongEdge: Int = ImageTranscoder.defaultMaxReferenceLongEdge,
        skipIdleWait: Bool = false, performPaste: @Sendable () async throws -> Void
    ) async throws -> (clipboardRestored: Bool, stagedFileURL: URL) {
        try Task.checkCancellation()
        let prepared = try ImageTranscoder.prepareReferenceImage(atPath: imagePath, maxLongEdge: maxLongEdge)
        let stagedURL = try ImageTranscoder.stagePreparedReferenceImage(
            prepared, in: stagingDirectory, pruneOlderThan: stagedReferenceTTLSeconds)
        do {
            let restored = try await withUploadFileURL(
                stagedURL, skipIdleWait: skipIdleWait, performPaste: performPaste)
            return (restored, stagedURL)
        } catch {
            ImageTranscoder.cleanupStagedReferenceFiles([stagedURL])
            throw error
        }
    }

    public nonisolated func extractImageToFile(
        outputPath: String, minShortEdge: Int = 1024, skipIdleWait: Bool = false,
        performCopy: @Sendable () async throws -> Void
    ) async throws -> (result: ExtractedImageResult, clipboardRestored: Bool) {
        try Task.checkCancellation()
        let (rawImageData, restored) = try await captureClipboardImage(
            skipIdleWait: skipIdleWait, performCopy: performCopy)
        let saved = try ImageTranscoder.transcodeAndSaveImage(
            rawData: rawImageData, outputPath: outputPath, minShortEdge: minShortEdge)
        return (saved, restored)
    }

    internal func captureClipboardImage(
        skipIdleWait: Bool, performCopy: @Sendable () async throws -> Void
    ) async throws -> (data: Data, restored: Bool) {
        if !skipIdleWait { try await waitForUserIdleBeforeUI() }
        return try await withClipboardLock {
            try await waitForHarvestBreathingGapIfNeeded()
            let snapshot = try snapshotProtectedClipboard()
            let preCopyCount = pasteboard.clearContents()
            func restoreAfterFailedCopy() {
                if pasteboard.changeCount == preCopyCount { _ = pasteboard.restore(snapshot) }
                lastHarvestCompletedAt = Date()
            }
            var copiedData: Data?
            var expectedCount = preCopyCount
            do {
                try await performCopy()
                let deadline = Date().addingTimeInterval(copyPollTimeoutSeconds)
                while true {
                    try Task.checkCancellation()
                    let currentCount = pasteboard.changeCount
                    if currentCount != preCopyCount, let data = pasteboard.readImageData(), !data.isEmpty {
                        copiedData = data
                        expectedCount = currentCount
                        break
                    }
                    if Date() >= deadline { break }
                    try await sleepFn(copyPollIntervalSeconds)
                }
            } catch {
                restoreAfterFailedCopy()
                throw error
            }
            if let data = copiedData {
                let restored = (pasteboard.changeCount == expectedCount) ? pasteboard.restore(snapshot) : false
                lastHarvestCompletedAt = Date()
                return (data, restored)
            }
            restoreAfterFailedCopy()
            throw ClipboardGuardError.emptyClipboardAfterCopy
        }
    }

    private func waitForHarvestBreathingGapIfNeeded() async throws {
        guard harvestBreathingGapSeconds > 0, let last = lastHarvestCompletedAt else { return }
        let elapsed = Date().timeIntervalSince(last)
        if elapsed < harvestBreathingGapSeconds {
            try Task.checkCancellation()
            try await sleepFn(harvestBreathingGapSeconds - elapsed)
        }
    }
}
