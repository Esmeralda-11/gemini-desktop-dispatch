import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import GDDCore
import ImageIO
import UniformTypeIdentifiers
import os

public enum ClipboardGuardError: Error, LocalizedError, Sendable, Equatable {
    case unreadableSourceImage(String)
    case encodingFailed(String)
    case emptyClipboardAfterCopy
    case thumbnailTooSmall(width: Int, height: Int, minShortEdge: Int)
    case outputWriteFailed(String)
    case clipboardProtectedByLargeOrPromisedItem

    public var errorDescription: String? {
        switch self {
        case .unreadableSourceImage(let path):
            return "Unable to decode source image at '\(path)'."
        case .encodingFailed(let reason):
            return "Image encoding failed: \(reason)"
        case .emptyClipboardAfterCopy:
            return "Clipboard did not receive image data after copy action."
        case .thumbnailTooSmall(let w, let h, let minEdge):
            return "Copied image (\(w)x\(h)) is smaller than minimum short edge \(minEdge)px."
        case .outputWriteFailed(let reason):
            return "Failed to atomically write image output: \(reason)"
        case .clipboardProtectedByLargeOrPromisedItem:
            return "Clipboard currently holds an oversized or promised item that cannot be safely backed up; deferring to avoid overwriting user data."
        }
    }
}

public struct PasteboardItemSnapshot: Sendable, Equatable {
    public var typesAndData: [(type: String, data: Data)]

    public init(typesAndData: [(type: String, data: Data)]) {
        self.typesAndData = typesAndData
    }

    public static func == (lhs: PasteboardItemSnapshot, rhs: PasteboardItemSnapshot) -> Bool {
        guard lhs.typesAndData.count == rhs.typesAndData.count else { return false }
        for (a, b) in zip(lhs.typesAndData, rhs.typesAndData) {
            if a.type != b.type || a.data != b.data { return false }
        }
        return true
    }
}

public struct PasteboardSnapshot: Sendable, Equatable {
    public var items: [PasteboardItemSnapshot]
    public var totalBytes: Int
    public var truncated: Bool
    public var hadSkippedLargeOrPromised: Bool

    public init(
        items: [PasteboardItemSnapshot] = [],
        totalBytes: Int = 0,
        truncated: Bool = false,
        hadSkippedLargeOrPromised: Bool = false
    ) {
        self.items = items
        self.totalBytes = totalBytes
        self.truncated = truncated
        self.hadSkippedLargeOrPromised = hadSkippedLargeOrPromised
    }
}

public protocol PasteboardAccessing: Sendable {
    var changeCount: Int { get }
    func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot
    @discardableResult
    func clearContents() -> Int
    @discardableResult
    func writePNGData(_ data: Data) -> Int
    func readImageData() -> Data?
    @discardableResult
    func restore(_ snapshot: PasteboardSnapshot) -> Bool
}

public final class SystemPasteboardAccess: PasteboardAccessing, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.gdd.ax", category: "SystemPasteboardAccess")

    public init() {}

    public static func isBenignDynamicType(_ rawType: String) -> Bool {
        rawType.lowercased().hasPrefix("dyn.")
    }

    public static func isPromisedType(_ rawType: String) -> Bool {
        let lower = rawType.lowercased()
        if lower.contains("promised") { return true }
        if lower.contains("promise") && lower.contains("file") { return true }
        return false
    }

    public static func shouldSkipType(_ rawType: String) -> Bool {
        isBenignDynamicType(rawType) || isPromisedType(rawType)
    }

    public var changeCount: Int {
        NSPasteboard.general.changeCount
    }

    public func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot {
        autoreleasepool {
            let pb = NSPasteboard.general
            guard let pbItems = pb.pasteboardItems, !pbItems.isEmpty else {
                return PasteboardSnapshot()
            }
            var snapshots: [PasteboardItemSnapshot] = []
            var totalBytes = 0
            var truncated = false
            var hadSkipped = false
            for item in pbItems {
                let hasPNG = item.types.contains(.png)
                var pairs: [(String, Data)] = []
                for pbType in item.types {
                    let raw = pbType.rawValue
                    if Self.isBenignDynamicType(raw) {
                        continue
                    }
                    if Self.isPromisedType(raw) {
                        hadSkipped = true
                        continue
                    }
                    if hasPNG && pbType == .tiff {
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
                if !pairs.isEmpty {
                    snapshots.append(PasteboardItemSnapshot(typesAndData: pairs))
                }
            }
            return PasteboardSnapshot(
                items: snapshots,
                totalBytes: totalBytes,
                truncated: truncated,
                hadSkippedLargeOrPromised: hadSkipped
            )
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

    public func readImageData() -> Data? {
        let pb = NSPasteboard.general
        if let png = pb.data(forType: .png), !png.isEmpty { return png }
        if let tiff = pb.data(forType: .tiff), !tiff.isEmpty { return tiff }
        return nil
    }

    @discardableResult
    public func restore(_ snapshot: PasteboardSnapshot) -> Bool {
        if snapshot.truncated || snapshot.hadSkippedLargeOrPromised {
            Self.logger.warning(
                "Clipboard snapshot skipped oversized or promised items; skipping destructive clear during restore."
            )
            return false
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        guard !snapshot.items.isEmpty else { return true }
        var rebuilt: [NSPasteboardItem] = []
        for snapItem in snapshot.items {
            let pbItem = NSPasteboardItem()
            var wroteAny = false
            for (rawType, data) in snapItem.typesAndData {
                if pbItem.setData(data, forType: NSPasteboard.PasteboardType(rawType)) {
                    wroteAny = true
                }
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
    public static let defaultMaxReferenceLongEdge = 1536
    public static let defaultIdleThresholdSeconds: TimeInterval = 1.5
    public static let defaultMaxIdleBackoffSeconds: TimeInterval = 6.0
    public static let defaultHarvestBreathingGapSeconds: TimeInterval = 0.4

    public typealias IdleTimeProvider = @Sendable () -> TimeInterval
    public typealias SleepFunction = @Sendable (TimeInterval) async throws -> Void

    private let pasteboard: any PasteboardAccessing
    private let maxSnapshotBytes: Int
    private let idleThresholdSeconds: TimeInterval
    private let maxIdleBackoffSeconds: TimeInterval
    private let harvestBreathingGapSeconds: TimeInterval
    private let copyPollTimeoutSeconds: TimeInterval
    private let copyPollIntervalSeconds: TimeInterval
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
        copyPollTimeoutSeconds: TimeInterval = 2.5,
        copyPollIntervalSeconds: TimeInterval = 0.08,
        idleTimeProvider: @escaping IdleTimeProvider = ClipboardGuard.systemHIDIdleSeconds,
        sleepFn: @escaping SleepFunction = ClipboardGuard.defaultSleep
    ) {
        self.pasteboard = pasteboard
        self.maxSnapshotBytes = maxSnapshotBytes
        self.idleThresholdSeconds = idleThresholdSeconds
        self.maxIdleBackoffSeconds = maxIdleBackoffSeconds
        self.harvestBreathingGapSeconds = harvestBreathingGapSeconds
        self.copyPollTimeoutSeconds = copyPollTimeoutSeconds
        self.copyPollIntervalSeconds = copyPollIntervalSeconds
        self.idleTimeProvider = idleTimeProvider
        self.sleepFn = sleepFn
    }

    public static func systemHIDIdleSeconds() -> TimeInterval {
        GeminiDriver.liveHIDIdleSeconds()
    }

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
                    return
                }
                if !isLocked {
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
            let removed = waiters.remove(at: idx)
            removed.cont.resume(throwing: CancellationError())
        }
    }

    private func releaseLock() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.cont.resume(returning: ())
        } else {
            isLocked = false
        }
    }

    private func withClipboardLock<T: Sendable>(
        _ body: () async throws -> T
    ) async throws -> T {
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

    /// Stage 1: Compress reference image outside the lock, then briefly take the
    /// clipboard mutex to paste and restore only if the user did not copy something new.
    @discardableResult
    public nonisolated func withUploadClipboard(
        imagePath: String,
        maxLongEdge: Int = ClipboardGuard.defaultMaxReferenceLongEdge,
        skipIdleWait: Bool = false,
        performPaste: @Sendable () async throws -> Void
    ) async throws -> Bool {
        try Task.checkCancellation()
        let pngData = try Self.prepareReferencePNG(atPath: imagePath, maxLongEdge: maxLongEdge)
        return try await withUploadPNGData(pngData, skipIdleWait: skipIdleWait, performPaste: performPaste)
    }

    @discardableResult
    public func withUploadPNGData(
        _ pngData: Data,
        skipIdleWait: Bool = false,
        performPaste: @Sendable () async throws -> Void
    ) async throws -> Bool {
        if !skipIdleWait { try await waitForUserIdleIfNeeded() }
        return try await withClipboardLock {
            let snapshot = pasteboard.snapshotItems(maxTotalBytes: maxSnapshotBytes)
            if snapshot.truncated || snapshot.hadSkippedLargeOrPromised {
                throw ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem
            }
            let expectedCount = pasteboard.writePNGData(pngData)
            var restored = false
            do {
                try await performPaste()
            } catch {
                if pasteboard.changeCount == expectedCount {
                    _ = pasteboard.restore(snapshot)
                }
                throw error
            }
            if pasteboard.changeCount == expectedCount {
                restored = pasteboard.restore(snapshot)
            }
            return restored
        }
    }

    /// Stage 2: Briefly take the clipboard mutex to copy a generated image, immediately
    /// restore the user's clipboard if untouched, then decode/validate/save outside lock.
    public nonisolated func extractImageToFile(
        outputPath: String,
        minShortEdge: Int = 1024,
        skipIdleWait: Bool = false,
        performCopy: @Sendable () async throws -> Void
    ) async throws -> (result: ExtractedImageResult, clipboardRestored: Bool) {
        try Task.checkCancellation()
        let (rawImageData, restored) = try await captureClipboardImage(
            skipIdleWait: skipIdleWait, performCopy: performCopy)
        let saved = try Self.transcodeAndSaveImage(
            rawData: rawImageData,
            outputPath: outputPath,
            minShortEdge: minShortEdge
        )
        return (saved, restored)
    }

    private func captureClipboardImage(
        skipIdleWait: Bool,
        performCopy: @Sendable () async throws -> Void
    ) async throws -> (data: Data, restored: Bool) {
        if !skipIdleWait { try await waitForUserIdleIfNeeded() }
        return try await withClipboardLock {
            try await waitForHarvestBreathingGapIfNeeded()
            let snapshot = pasteboard.snapshotItems(maxTotalBytes: maxSnapshotBytes)
            if snapshot.truncated || snapshot.hadSkippedLargeOrPromised {
                throw ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem
            }
            let preCopyCount = pasteboard.clearContents()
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
                if pasteboard.changeCount == preCopyCount
                    || (!snapshot.items.isEmpty && idleTimeProvider() >= 0.5)
                {
                    _ = pasteboard.restore(snapshot)
                }
                lastHarvestCompletedAt = Date()
                throw error
            }
            var restored = false
            if let data = copiedData {
                if pasteboard.changeCount == expectedCount {
                    restored = pasteboard.restore(snapshot)
                }
                lastHarvestCompletedAt = Date()
                return (data, restored)
            }
            if pasteboard.changeCount == preCopyCount
                || (!snapshot.items.isEmpty && idleTimeProvider() >= 0.5)
            {
                _ = pasteboard.restore(snapshot)
            }
            lastHarvestCompletedAt = Date()
            throw ClipboardGuardError.emptyClipboardAfterCopy
        }
    }

    private func waitForUserIdleIfNeeded() async throws {
        try await waitForUserIdleBeforeUI()
    }

    private func waitForHarvestBreathingGapIfNeeded() async throws {
        guard harvestBreathingGapSeconds > 0, let last = lastHarvestCompletedAt else { return }
        let elapsed = Date().timeIntervalSince(last)
        if elapsed < harvestBreathingGapSeconds {
            try Task.checkCancellation()
            try await sleepFn(harvestBreathingGapSeconds - elapsed)
        }
    }

    /// Downscales reference images to `<= maxLongEdge` and emits a clean lightweight PNG.
    public static func prepareReferencePNG(
        atPath imagePath: String,
        maxLongEdge: Int = defaultMaxReferenceLongEdge
    ) throws -> Data {
        try autoreleasepool {
            let url = URL(fileURLWithPath: imagePath)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                throw ClipboardGuardError.unreadableSourceImage(imagePath)
            }
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let rawW = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
            let rawH = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
            let sourceLongEdge = max(rawW, rawH)
            let targetMax = sourceLongEdge > 0 ? min(maxLongEdge, sourceLongEdge) : maxLongEdge
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, targetMax),
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw ClipboardGuardError.unreadableSourceImage(imagePath)
            }
            return try encodeImage(cgImage, utType: UTType.png, quality: nil)
        }
    }

    /// Validates target output path security & dimensions, transcodes to `.png`/`.jpg`,
    /// and atomically writes the file to disk with zero temp residue.
    public static func transcodeAndSaveImage(
        rawData: Data,
        outputPath: String,
        minShortEdge: Int = 1024
    ) throws -> ExtractedImageResult {
        try autoreleasepool {
            let validatedPath = try Security.validateOutputPath(outputPath)
            let targetURL = URL(fileURLWithPath: validatedPath).standardizedFileURL
            if Security.isSymlink(targetURL.path) {
                throw SecurityError.symlinkRejected(targetURL.path)
            }
            let parentURL = targetURL.deletingLastPathComponent()
            if Security.isSymlink(parentURL.path) {
                throw SecurityError.symlinkRejected(parentURL.path)
            }
            guard let source = CGImageSourceCreateWithData(rawData as CFData, nil),
                let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else {
                throw ClipboardGuardError.encodingFailed("Unable to decode clipboard image bytes.")
            }
            let width = cgImage.width
            let height = cgImage.height
            if min(width, height) < minShortEdge {
                throw ClipboardGuardError.thumbnailTooSmall(
                    width: width, height: height, minShortEdge: minShortEdge)
            }
            let ext = targetURL.pathExtension.lowercased()
            if !ext.isEmpty && !Security.isSupportedDesktopImageOutputExtension(targetURL.path) {
                throw ClipboardGuardError.encodingFailed(
                    "Unsupported image output format '.\(ext)'; use '.png', '.jpg', '.jpeg', or '.tiff'."
                )
            }
            let (utType, quality): (UTType, Double?) =
                switch ext {
                case "jpg", "jpeg": (UTType.jpeg, 0.92)
                case "tiff", "tif": (UTType.tiff, nil)
                default: (UTType.png, nil)
                }
            let encoded = try encodeImage(cgImage, utType: utType, quality: quality)
            do {
                try GDDPaths.atomicWritePrivate(encoded, to: targetURL, preserveExistingParentPermissions: true)
            } catch let secErr as SecurityError {
                throw secErr
            } catch {
                throw ClipboardGuardError.outputWriteFailed(error.localizedDescription)
            }
            let digest = SHA256.hash(data: encoded)
            let prefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
            return ExtractedImageResult(
                savedTo: targetURL.path,
                width: width,
                height: height,
                byteCount: encoded.count,
                sha256Prefix: prefix
            )
        }
    }

    private static func encodeImage(_ image: CGImage, utType: UTType, quality: Double?) throws -> Data {
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer, utType.identifier as CFString, 1, nil) else {
            throw ClipboardGuardError.encodingFailed("Unsupported output format '\(utType.identifier)'.")
        }
        var props: [CFString: Any] = [:]
        if let quality {
            props[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(dest, image, props.isEmpty ? nil : props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ClipboardGuardError.encodingFailed("CGImageDestinationFinalize failed for '\(utType.identifier)'.")
        }
        return buffer as Data
    }
}
