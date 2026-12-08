import Foundation

/// Persisted primary-display window geometry preference (`<state_dir>/stage_window_prefs.json`, `0600`).
public struct StageWindowPrefs: Codable, Sendable, Equatable {
    public var lastMainScreenFrame: StageRect
    public var updatedAtMs: Int64

    public init(lastMainScreenFrame: StageRect, updatedAtMs: Int64) {
        self.lastMainScreenFrame = lastMainScreenFrame
        self.updatedAtMs = updatedAtMs
    }
}

/// Atomic `0600` persistence store for the user's preferred `Gemini.app` primary-screen window frame.
public struct StageWindowPrefsStore: Sendable {
    public static let minimumValidWidth: Double = 480.0
    public static let minimumValidHeight: Double = 360.0

    public let fileURL: URL

    public init(stateDir: URL? = nil, filePath: String? = nil) {
        let resolvedPath = filePath ?? GDDPaths.stageWindowPrefsPath(stateDir: stateDir)
        self.fileURL = URL(fileURLWithPath: resolvedPath)
    }

    /// Validates finite coordinates and minimum usable window dimensions (`width >= 480 && height >= 360`).
    public static func isValidMainScreenFrame(_ frame: StageRect) -> Bool {
        frame.x.isFinite
            && frame.y.isFinite
            && frame.width.isFinite
            && frame.height.isFinite
            && frame.width >= minimumValidWidth
            && frame.height >= minimumValidHeight
    }

    /// Atomically writes `frame` to `stage_window_prefs.json` (`0600`) when dimensions pass validation.
    @discardableResult
    public func saveLastMainScreenFrame(
        _ frame: StageRect,
        updatedAtMs: Int64 = StageAutomationGate.currentEpochMs()
    ) -> Bool {
        guard Self.isValidMainScreenFrame(frame) else {
            return false
        }
        let record = StageWindowPrefs(lastMainScreenFrame: frame, updatedAtMs: updatedAtMs)
        guard let encoded = try? JSONEncoder().encode(record) else {
            return false
        }
        do {
            try GDDPaths.atomicWritePrivate(encoded, to: fileURL)
            return true
        } catch {
            return false
        }
    }

    /// Loads and validates `lastMainScreenFrame` from disk, returning `nil` if missing, malformed, or undersized.
    public func loadLastMainScreenFrame() -> StageRect? {
        loadPrefs()?.lastMainScreenFrame
    }

    /// Loads the full validated `StageWindowPrefs` record from disk.
    public func loadPrefs() -> StageWindowPrefs? {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(StageWindowPrefs.self, from: data),
              Self.isValidMainScreenFrame(decoded.lastMainScreenFrame) else {
            return nil
        }
        return decoded
    }
}
