import CoreGraphics
import CryptoKit
import Foundation
import GDDCore
import ImageIO
import UniformTypeIdentifiers

public enum ClipboardGuardError: Error, LocalizedError, RetryableImageExtractError, Sendable, Equatable {
    case unreadableSourceImage(String)
    case encodingFailed(String)
    case emptyClipboardAfterCopy
    case thumbnailTooSmall(width: Int, height: Int, minShortEdge: Int)
    case outputWriteFailed(String)
    case clipboardProtectedByLargeOrPromisedItem

    public var isRetryableImageExtract: Bool {
        switch self {
        case .emptyClipboardAfterCopy, .thumbnailTooSmall: true
        default: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unreadableSourceImage(let path): "Unable to decode source image at '\(path)'."
        case .encodingFailed(let reason): "Image encoding failed: \(reason)"
        case .emptyClipboardAfterCopy: "Clipboard did not receive image data after copy action."
        case .thumbnailTooSmall(let w, let h, let minEdge):
            "Copied image (\(w)x\(h)) is smaller than minimum short edge \(minEdge)px."
        case .outputWriteFailed(let reason): "Failed to atomically write image output: \(reason)"
        case .clipboardProtectedByLargeOrPromisedItem:
            "Clipboard currently holds an oversized or promised item that cannot be safely backed up; "
                + "deferring to avoid overwriting user data."
        }
    }
}

public struct PreparedReferenceImage: Sendable, Equatable {
    public let data: Data
    public let utType: UTType
    public let fileExtension: String
    public let width, height: Int

    public init(data: Data, utType: UTType, fileExtension: String, width: Int, height: Int) {
        (self.data, self.utType, self.fileExtension, self.width, self.height) =
            (data, utType, fileExtension, width, height)
    }
}

/// Stateless reference-image downscaler, 1-byte/pixel `.alphaOnly` transparency scanner,
/// `gdd-ref-uploads` staging lifecycle manager, and native ImageIO white-background JPEG transcoder.
public enum ImageTranscoder {
    public static let defaultMaxReferenceLongEdge = 1536
    public static let defaultReferenceJPEGQuality: Double = 0.85
    public static let defaultReferenceFallbackJPEGQuality: Double = 0.78
    public static let defaultReferenceJPEGReencodeThresholdBytes = 1_200_000
    public static let defaultTransparentPNGCapLongEdge = 1280
    public static let defaultTransparentPNGReencodeThresholdBytes = 1_500_000
    public static let defaultStagedReferenceTTLSeconds: TimeInterval = 600.0

    public static var defaultStagingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("gdd-ref-uploads", isDirectory: true)
    }

    private static let jpegWhiteBackgroundColor = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)

    private static func intProperty(_ dict: [CFString: Any]?, _ key: CFString) -> Int? {
        (dict?[key] as? NSNumber)?.intValue ?? (dict?[key] as? Int) ?? (dict?[key] as? UInt32).map(Int.init)
    }

    private static func createTransformedThumbnail(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func createThumbnailImage(
        from source: CGImageSource, maxPixelSize: Int, path: String
    ) throws -> CGImage {
        guard let cgImage = createTransformedThumbnail(from: source, maxPixelSize: maxPixelSize) else {
            throw ClipboardGuardError.unreadableSourceImage(path)
        }
        return cgImage
    }

    /// Downscales reference images to `<= maxLongEdge` and encodes opaque images as compact
    /// high-quality JPEG (`.jpg`) while preserving lossless PNG (`.png`) only when non-opaque
    /// transparency is genuinely present.
    public static func prepareReferenceImage(
        atPath imagePath: String,
        maxLongEdge: Int = defaultMaxReferenceLongEdge,
        jpegQuality: Double = defaultReferenceJPEGQuality
    ) throws -> PreparedReferenceImage {
        try autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: imagePath) as CFURL, nil) else {
                throw ClipboardGuardError.unreadableSourceImage(imagePath)
            }
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let sourceLongEdge = max(
                intProperty(props, kCGImagePropertyPixelWidth) ?? 0,
                intProperty(props, kCGImagePropertyPixelHeight) ?? 0)
            let targetMax = sourceLongEdge > 0 ? min(maxLongEdge, sourceLongEdge) : maxLongEdge
            let cgImage = try createThumbnailImage(from: source, maxPixelSize: targetMax, path: imagePath)
            if !hasNonOpaqueAlpha(cgImage) {
                var encoded = try encodeImage(cgImage, utType: .jpeg, quality: jpegQuality)
                if encoded.count > defaultReferenceJPEGReencodeThresholdBytes,
                    jpegQuality > defaultReferenceFallbackJPEGQuality
                {
                    encoded = try encodeImage(cgImage, utType: .jpeg, quality: defaultReferenceFallbackJPEGQuality)
                }
                return PreparedReferenceImage(
                    data: encoded, utType: .jpeg, fileExtension: "jpg", width: cgImage.width, height: cgImage.height)
            }
            var finalImage = cgImage
            var encoded = try encodeImage(finalImage, utType: .png, quality: nil)
            let cappedEdge = min(maxLongEdge, defaultTransparentPNGCapLongEdge)
            if encoded.count > defaultTransparentPNGReencodeThresholdBytes,
                max(finalImage.width, finalImage.height) > cappedEdge
            {
                finalImage = try createThumbnailImage(from: source, maxPixelSize: cappedEdge, path: imagePath)
                encoded = try encodeImage(finalImage, utType: .png, quality: nil)
            }
            return PreparedReferenceImage(
                data: encoded, utType: .png, fileExtension: "png", width: finalImage.width, height: finalImage.height)
        }
    }

    internal static func carriesAlphaChannel(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }

    /// Detects whether `image` contains any non-opaque pixel (`alpha < 255`).
    /// Short-circuits images with no alpha channel, and otherwise scans a 1-byte/pixel `.alphaOnly`
    /// bitmap buffer (1/4 memory footprint of full RGBA while staying 100% pixel-exact).
    public static func hasNonOpaqueAlpha(_ image: CGImage) -> Bool {
        guard carriesAlphaChannel(image) else { return false }
        let (width, height) = (image.width, image.height)
        guard width > 0, height > 0 else { return false }
        var alphaPlane = [UInt8](repeating: 255, count: width * height)
        let rendered = alphaPlane.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                let ctx = CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
            else { return false }
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered ? alphaPlane.contains { $0 < 255 } : true
    }

    internal static func stagePreparedReferenceImage(
        _ prepared: PreparedReferenceImage,
        in directory: URL,
        pruneOlderThan ttlSeconds: TimeInterval = defaultStagedReferenceTTLSeconds,
        now: Date = Date()
    ) throws -> URL {
        pruneStagedReferenceFiles(in: directory, olderThan: ttlSeconds, now: now)
        let stagedURL = directory.appendingPathComponent(
            "gdd-ref-\(UUID().uuidString.lowercased()).\(prepared.fileExtension)")
        do {
            try GDDPaths.atomicWritePrivate(prepared.data, to: stagedURL, preserveExistingParentPermissions: false)
        } catch let secErr as SecurityError {
            throw secErr
        } catch {
            throw ClipboardGuardError.outputWriteFailed(error.localizedDescription)
        }
        return stagedURL
    }

    public static func cleanupStagedReferenceFiles(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }

    internal static func pruneStagedReferenceFiles(
        in directory: URL, olderThan ttlSeconds: TimeInterval, now: Date = Date()
    ) {
        guard ttlSeconds > 0,
            let entries = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles])
        else { return }
        for url in entries where url.lastPathComponent.hasPrefix("gdd-ref-") {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                values.isRegularFile == true, let modified = values.contentModificationDate,
                now.timeIntervalSince(modified) >= ttlSeconds
            else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Validates target output path security & dimensions, transcodes to `.png`/`.jpg`/`.tiff`,
    /// and atomically writes the file to disk with zero temp residue.
    public static func transcodeAndSaveImage(
        rawData: Data, outputPath: String, minShortEdge: Int = 1024
    ) throws -> ExtractedImageResult {
        try autoreleasepool {
            let targetURL = URL(fileURLWithPath: try Security.validateOutputPath(outputPath)).standardizedFileURL
            if Security.isSymlink(targetURL.path) { throw SecurityError.symlinkRejected(targetURL.path) }
            let parentURL = targetURL.deletingLastPathComponent()
            if Security.isSymlink(parentURL.path) { throw SecurityError.symlinkRejected(parentURL.path) }
            guard let source = CGImageSourceCreateWithData(rawData as CFData, nil),
                let cgImage = decodeOrientedImage(from: source)
            else {
                throw ClipboardGuardError.encodingFailed("Unable to decode clipboard image bytes.")
            }
            let (width, height) = (cgImage.width, cgImage.height)
            if min(width, height) < minShortEdge {
                throw ClipboardGuardError.thumbnailTooSmall(width: width, height: height, minShortEdge: minShortEdge)
            }
            let ext = targetURL.pathExtension.lowercased()
            if !ext.isEmpty && !Security.isSupportedDesktopImageOutputExtension(targetURL.path) {
                throw ClipboardGuardError.encodingFailed(
                    "Unsupported image output format '.\(ext)'; use '.png', '.jpg', '.jpeg', or '.tiff'.")
            }
            let (utType, quality): (UTType, Double?) =
                switch ext {
                case "jpg", "jpeg": (.jpeg, 0.92)
                case "tiff", "tif": (.tiff, nil)
                default: (.png, nil)
                }
            let encoded = try encodeImage(cgImage, utType: utType, quality: quality)
            do {
                try GDDPaths.atomicWritePrivate(encoded, to: targetURL, preserveExistingParentPermissions: true)
            } catch let secErr as SecurityError {
                throw secErr
            } catch {
                throw ClipboardGuardError.outputWriteFailed(error.localizedDescription)
            }
            let prefix = SHA256.hash(data: encoded).prefix(8).map { String(format: "%02x", $0) }.joined()
            return ExtractedImageResult(
                savedTo: targetURL.path, width: width, height: height, byteCount: encoded.count, sha256Prefix: prefix)
        }
    }

    private static func decodeOrientedImage(from source: CGImageSource) -> CGImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let tiff = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let orientation =
            intProperty(props, kCGImagePropertyOrientation) ?? intProperty(tiff, kCGImagePropertyTIFFOrientation)
        guard let orientation, orientation != 1 else {
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        let propEdge = max(
            intProperty(props, kCGImagePropertyPixelWidth) ?? 0,
            intProperty(props, kCGImagePropertyPixelHeight) ?? 0)
        if propEdge > 0, let oriented = createTransformedThumbnail(from: source, maxPixelSize: propEdge) {
            return oriented
        }
        guard let raw = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let rawEdge = max(raw.width, raw.height)
        return (rawEdge > 0 ? createTransformedThumbnail(from: source, maxPixelSize: rawEdge) : nil) ?? raw
    }

    private static func preferredOpaque8BitRGBColorSpace(for sourceSpace: CGColorSpace?) -> CGColorSpace {
        if let name = sourceSpace?.name,
            name == CGColorSpace.displayP3 || name == CGColorSpace.extendedDisplayP3
                || name == CGColorSpace.extendedLinearDisplayP3,
            let p3 = CGColorSpace(name: CGColorSpace.displayP3)
        {
            return p3
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func compositeFloatAlphaImageOverWhite(_ image: CGImage) throws -> CGImage {
        let (width, height) = (image.width, image.height)
        guard width > 0, height > 0 else {
            throw ClipboardGuardError.encodingFailed(
                "Cannot composite empty float-component image (\(width)x\(height)).")
        }
        let targetSpace = preferredOpaque8BitRGBColorSpace(for: image.colorSpace)
        guard
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: targetSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else {
            throw ClipboardGuardError.encodingFailed("Failed to allocate 8-bit white background CGContext.")
        }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        let whiteComponents: [CGFloat] = [1.0, 1.0, 1.0, 1.0]
        ctx.setBlendMode(.copy)
        ctx.setFillColor(CGColor(colorSpace: targetSpace, components: whiteComponents) ?? jpegWhiteBackgroundColor)
        ctx.fill(canvas)
        ctx.setBlendMode(.normal)
        ctx.draw(image, in: canvas)
        guard let composited = ctx.makeImage() else {
            throw ClipboardGuardError.encodingFailed("Failed to snapshot white-composited float image.")
        }
        return composited
    }

    internal static func encodeImage(_ image: CGImage, utType: UTType, quality: Double?) throws -> Data {
        let isAlphaJPEG = utType == .jpeg && carriesAlphaChannel(image)
        let isFloatAlphaJPEG = isAlphaJPEG && image.bitmapInfo.contains(.floatComponents)
        let imageToEncode = isFloatAlphaJPEG ? try compositeFloatAlphaImageOverWhite(image) : image
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer, utType.identifier as CFString, 1, nil) else {
            throw ClipboardGuardError.encodingFailed("Unsupported output format '\(utType.identifier)'.")
        }
        var props: [CFString: Any] = [:]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        if isAlphaJPEG && !isFloatAlphaJPEG { props[kCGImageDestinationBackgroundColor] = jpegWhiteBackgroundColor }
        CGImageDestinationAddImage(dest, imageToEncode, props.isEmpty ? nil : props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ClipboardGuardError.encodingFailed("CGImageDestinationFinalize failed for '\(utType.identifier)'.")
        }
        return buffer as Data
    }

    /// Generates an in-memory `64x64` transparent-corner PNG payload for `gdd doctor --live-smoke`.
    public static func makeSmokeTestPNGData(width: Int = 64, height: Int = 64) throws -> Data {
        let w = max(8, width)
        let h = max(8, height)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else {
            throw ClipboardGuardError.encodingFailed("Failed to allocate smoke-test PNG context.")
        }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 0.24, green: 0.38, blue: 0.09, alpha: 1.0))
        ctx.fill(CGRect(x: 4, y: 4, width: max(1, w - 8), height: max(1, h - 8)))
        guard let cgImg = ctx.makeImage() else {
            throw ClipboardGuardError.encodingFailed("Failed to render smoke-test CGImage.")
        }
        return try encodeImage(cgImg, utType: .png, quality: nil)
    }
}
