import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import GDDCore
import ImageIO
import UniformTypeIdentifiers

public enum ClipboardGuardError: Error, LocalizedError, Sendable, Equatable {
    case unreadableSourceImage(String)
    case encodingFailed(String)
    case emptyClipboardAfterCopy
    case thumbnailTooSmall(width: Int, height: Int, minShortEdge: Int)
    case outputWriteFailed(String)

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

    public init(items: [PasteboardItemSnapshot] = [], totalBytes: Int = 0, truncated: Bool = false) {
        self.items = items
        self.totalBytes = totalBytes
        self.truncated = truncated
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
    public init() {}

    public static func shouldSkipType(_ rawType: String) -> Bool {
        let lower = rawType.lowercased()
        if lower.hasPrefix("dyn.") { return true }
        if lower.contains("promised") { return true }
        if lower.contains("promise") && lower.contains("file") { return true }
        return false
    }

    public var changeCount: Int {
        NSPasteboard.general.changeCount
    }

    public func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot {
        let pb = NSPasteboard.general
        guard let pbItems = pb.pasteboardItems, !pbItems.isEmpty else {
            return PasteboardSnapshot()
        }
        var snapshots: [PasteboardItemSnapshot] = []
        var totalBytes = 0
        var truncated = false
        for item in pbItems {
            var pairs: [(String, Data)] = []
            for pbType in item.types {
                let raw = pbType.rawValue
                if Self.shouldSkipType(raw) { continue }
                guard let data = item.data(forType: pbType) else { continue }
                if totalBytes + data.count > maxTotalBytes {
                    truncated = true
                    continue
                }
                totalBytes += data.count
                pairs.append((raw, data))
            }
            if !pairs.isEmpty {
                snapshots.append(PasteboardItemSnapshot(typesAndData: pairs))
            }
        }
        return PasteboardSnapshot(items: snapshots, totalBytes: totalBytes, truncated: truncated)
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

/// Serializes short clipboard critical sections for reference image upload and
/// result image extraction without blocking user clipboard usage during generation.
public actor ClipboardGuard {
    public static let defaultMaxSnapshotBytes = 25 * 1024 * 1024
    public static let defaultMaxReferenceLongEdge = 1536
    public static let defaultIdleThresholdSeconds: TimeInterval = 1.5
    public static let defaultMaxIdleBackoffSeconds: TimeInterval = 6.0
    public static let defaultHarvestBreathingGapSeconds: TimeInterval = 0.4

    public typealias IdleTimeProvider = @Sendable () -> TimeInterval
    public typealias SleepFunction = @Sendable (TimeInterval) async -> Void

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

    public static func defaultSleep(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Stage 1: Compress reference image outside the lock, then briefly take the
    /// clipboard to paste and restore only if the user did not copy something new.
    @discardableResult
    public func withUploadClipboard(
        imagePath: String,
        maxLongEdge: Int = ClipboardGuard.defaultMaxReferenceLongEdge,
        performPaste: @Sendable () async throws -> Void
    ) async throws -> Bool {
        let pngData = try Self.prepareReferencePNG(atPath: imagePath, maxLongEdge: maxLongEdge)
        return try await withUploadPNGData(pngData, performPaste: performPaste)
    }

    @discardableResult
    public func withUploadPNGData(
        _ pngData: Data,
        performPaste: @Sendable () async throws -> Void
    ) async throws -> Bool {
        await waitForUserIdleIfNeeded()
        let snapshot = pasteboard.snapshotItems(maxTotalBytes: maxSnapshotBytes)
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

    /// Stage 2: Briefly take the clipboard to copy a generated image, immediately
    /// restore the user's clipboard if untouched, then decode/validate/save outside lock.
    public func extractImageToFile(
        outputPath: String,
        minShortEdge: Int = 1024,
        performCopy: @Sendable () async throws -> Void
    ) async throws -> (result: ExtractedImageResult, clipboardRestored: Bool) {
        let (rawImageData, restored) = try await captureClipboardImage(performCopy: performCopy)
        let saved = try Self.transcodeAndSaveImage(
            rawData: rawImageData,
            outputPath: outputPath,
            minShortEdge: minShortEdge
        )
        return (saved, restored)
    }

    private func captureClipboardImage(
        performCopy: @Sendable () async throws -> Void
    ) async throws -> (data: Data, restored: Bool) {
        await waitForHarvestBreathingGapIfNeeded()
        await waitForUserIdleIfNeeded()
        let snapshot = pasteboard.snapshotItems(maxTotalBytes: maxSnapshotBytes)
        let preCopyCount = pasteboard.clearContents()
        var copiedData: Data?
        var expectedCount = preCopyCount
        do {
            try await performCopy()
            let deadline = Date().addingTimeInterval(copyPollTimeoutSeconds)
            while true {
                let currentCount = pasteboard.changeCount
                if currentCount != preCopyCount, let data = pasteboard.readImageData(), !data.isEmpty {
                    copiedData = data
                    expectedCount = currentCount
                    break
                }
                if Date() >= deadline { break }
                await sleepFn(copyPollIntervalSeconds)
            }
        } catch {
            if pasteboard.changeCount == preCopyCount {
                _ = pasteboard.restore(snapshot)
            }
            lastHarvestCompletedAt = Date()
            throw error
        }
        var restored = false
        if pasteboard.changeCount == expectedCount {
            restored = pasteboard.restore(snapshot)
        }
        lastHarvestCompletedAt = Date()
        guard let data = copiedData else {
            throw ClipboardGuardError.emptyClipboardAfterCopy
        }
        return (data, restored)
    }

    private func waitForUserIdleIfNeeded() async {
        guard idleThresholdSeconds > 0, maxIdleBackoffSeconds > 0 else { return }
        var waited: TimeInterval = 0
        while waited < maxIdleBackoffSeconds {
            let idle = idleTimeProvider()
            if idle >= idleThresholdSeconds { return }
            let step = min(0.25, maxIdleBackoffSeconds - waited)
            await sleepFn(step)
            waited += step
        }
    }

    private func waitForHarvestBreathingGapIfNeeded() async {
        guard harvestBreathingGapSeconds > 0, let last = lastHarvestCompletedAt else { return }
        let elapsed = Date().timeIntervalSince(last)
        if elapsed < harvestBreathingGapSeconds {
            await sleepFn(harvestBreathingGapSeconds - elapsed)
        }
    }

    /// Downscales reference images to `<= maxLongEdge` and emits a clean lightweight PNG.
    public static func prepareReferencePNG(
        atPath imagePath: String,
        maxLongEdge: Int = defaultMaxReferenceLongEdge
    ) throws -> Data {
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

    /// Validates dimensions, transcodes to the format implied by `outputPath`,
    /// and atomically writes the file to disk.
    public static func transcodeAndSaveImage(
        rawData: Data,
        outputPath: String,
        minShortEdge: Int = 1024
    ) throws -> ExtractedImageResult {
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
        let targetURL = URL(fileURLWithPath: outputPath).standardizedFileURL
        let ext = targetURL.pathExtension.lowercased()
        let (utType, quality): (UTType, Double?) =
            switch ext {
            case "jpg", "jpeg": (UTType.jpeg, 0.92)
            case "webp": (UTType.webP, 0.92)
            default: (UTType.png, nil)
            }
        let encoded = try encodeImage(cgImage, utType: utType, quality: quality)
        try atomicWriteImage(encoded, to: targetURL)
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

    private static func atomicWriteImage(_ data: Data, to targetURL: URL) throws {
        let fm = FileManager.default
        let dir = targetURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmpURL = dir.appendingPathComponent(".\(targetURL.lastPathComponent).tmp-\(UUID().uuidString)")
            try data.write(to: tmpURL, options: .atomic)
            if fm.fileExists(atPath: targetURL.path) {
                _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: targetURL)
            }
        } catch {
            throw ClipboardGuardError.outputWriteFailed(error.localizedDescription)
        }
    }
}
