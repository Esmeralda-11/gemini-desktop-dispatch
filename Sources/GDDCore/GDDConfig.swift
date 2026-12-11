import Darwin
import Foundation
import os

@_silgen_name("flock")
private func configPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Source classification reported by `GDDConfigStore` and echoed in `gdd doctor`.
public enum GDDConfigSource: String, Codable, Sendable, Equatable {
    case configFile = "config.json"
    case migratedLegacy = "migrated_legacy"
    case defaults = "defaults"
    case parseErrorFallback = "parse_error_fallback"
}

/// Unified, strongly typed persistent runtime configuration stored in `0600` `<stateDir>/config.json`.
///
/// Consolidates routing profile (`profile.json`), virtual stage preferences (`stage_prefs.json`),
/// sidebar GC settings, disk snapshot GC settings, unread-dot policy, proactive hook toggle, and
/// preview URL into one hot-reloaded file so resident `gdd daemon` changes take effect immediately
/// without process restarts or LaunchServices-stripped environment variables.
/// High-frequency window geometry (`stage_window_prefs.json`) remains separate to avoid write amplification.
public struct GDDConfig: Codable, Sendable, Equatable {
    public var profile: RoutingProfile
    public var stage: StageUserPrefs
    public var sidebarGC: SidebarGCConfig
    public var snapshotGC: RunSnapshotGCConfig
    public var keepUnreadDot: Bool
    public var proactiveHook: Bool?
    public var previewURL: String?
    public var updatedAtMs: Int64

    public init(
        profile: RoutingProfile = .balanced,
        stage: StageUserPrefs = StageUserPrefs(updatedAtMs: 0),
        sidebarGC: SidebarGCConfig = SidebarGCConfig(),
        snapshotGC: RunSnapshotGCConfig = RunSnapshotGCConfig(),
        keepUnreadDot: Bool = false,
        proactiveHook: Bool? = nil,
        previewURL: String? = nil,
        updatedAtMs: Int64 = 0
    ) {
        self.profile = profile
        self.stage = stage
        self.sidebarGC = sidebarGC
        self.snapshotGC = snapshotGC
        self.keepUnreadDot = keepUnreadDot
        self.proactiveHook = proactiveHook
        self.previewURL = previewURL
        self.updatedAtMs = updatedAtMs
    }

    enum CodingKeys: String, CodingKey {
        case profile
        case stage
        case sidebarGC = "sidebar_gc"
        case snapshotGC = "snapshot_gc"
        case keepUnreadDot = "keep_unread_dot"
        case proactiveHook = "proactive_hook"
        case previewURL = "preview_url"
        case updatedAtMs = "updated_at_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.profile = (try? c.decodeIfPresent(RoutingProfile.self, forKey: .profile)) ?? .balanced
        self.stage = (try? c.decodeIfPresent(StageUserPrefs.self, forKey: .stage)) ?? StageUserPrefs(updatedAtMs: 0)
        self.sidebarGC = (try? c.decodeIfPresent(SidebarGCConfig.self, forKey: .sidebarGC)) ?? SidebarGCConfig()
        self.snapshotGC =
            (try? c.decodeIfPresent(RunSnapshotGCConfig.self, forKey: .snapshotGC)) ?? RunSnapshotGCConfig()
        self.keepUnreadDot = (try? c.decodeIfPresent(Bool.self, forKey: .keepUnreadDot)) ?? false
        self.proactiveHook = try? c.decodeIfPresent(Bool.self, forKey: .proactiveHook)
        let rawPreview = (try? c.decodeIfPresent(String.self, forKey: .previewURL))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.previewURL = (rawPreview?.isEmpty == false) ? rawPreview : nil
        self.updatedAtMs = (try? c.decodeIfPresent(Int64.self, forKey: .updatedAtMs)) ?? 0
    }

    public var effectiveProactiveHook: Bool {
        proactiveHook ?? (profile == .power)
    }
}

public struct GDDConfigSnapshot: Sendable, Equatable {
    public var config: GDDConfig
    public var fileURL: URL
    public var source: GDDConfigSource

    public init(config: GDDConfig, fileURL: URL, source: GDDConfigSource) {
        self.config = config
        self.fileURL = fileURL
        self.source = source
    }

    public func toJSON() -> JSONValue {
        .object([
            "file": .string(fileURL.path),
            "source": .string(source.rawValue),
            "profile": .string(config.profile.rawValue),
            "proactive_hook": .bool(config.effectiveProactiveHook),
            "keep_unread_dot": .bool(config.keepUnreadDot),
            "preview_url": config.previewURL.map(JSONValue.string) ?? .null,
            "stage": .object([
                "backend": .string(config.stage.backend.rawValue),
                "edge": .string(config.stage.edge.rawValue),
                "cursor_wall": .bool(config.stage.cursorWall),
                "passthrough_hotkey": .string(config.stage.passthroughHotkey.rawValue),
            ]),
            "sidebar_gc": .object([
                "enabled": .bool(config.sidebarGC.enabled),
                "task_ttl_seconds": .double(config.sidebarGC.taskTTLSeconds),
                "ask_ttl_seconds": .double(config.sidebarGC.askTTLSeconds),
                "image_ttl_seconds": .double(config.sidebarGC.imageTTLSeconds),
                "image_min_keep": .int(config.sidebarGC.imageMinKeepCount),
                "idle_seconds": .double(config.sidebarGC.backgroundIdleSeconds),
                "cooldown_seconds": .double(config.sidebarGC.backgroundCooldownSeconds),
                "max_per_tick": .int(config.sidebarGC.backgroundMaxDeletesPerTick),
                "unread_clear_idle_seconds": .double(config.sidebarGC.unreadClearIdleSeconds),
            ]),
            "snapshot_gc": .object([
                "enabled": .bool(config.snapshotGC.enabled),
                "completed_ttl_seconds": .double(config.snapshotGC.completedTTLSeconds),
                "partial_ttl_seconds": .double(config.snapshotGC.partialTTLSeconds),
                "max_total_bytes": .int(Int(min(config.snapshotGC.maxTotalBytes, UInt64(Int.max)))),
                "min_protect_age_seconds": .double(config.snapshotGC.minProtectAgeSeconds),
                "interval_seconds": .double(config.snapshotGC.backgroundIntervalSeconds),
            ]),
        ])
    }
}

/// Hot-reloading `mtime`-cached reader/writer for `<stateDir>/config.json` with one-time legacy migration
/// from `profile.json` and `stage_prefs.json`.
public enum GDDConfigStore {
    private struct FileFingerprint: Equatable, Sendable {
        var dev: dev_t
        var ino: ino_t
        var size: off_t
        var mtimeSec: Int
        var mtimeNsec: Int
    }

    private struct CacheEntry: Sendable {
        var fingerprint: FileFingerprint
        var config: GDDConfig
        var accessedAt: Double
    }

    private static let cacheLock = OSAllocatedUnfairLock<[String: CacheEntry]>(initialState: [:])
    private static let writeLock = NSLock()
    private static let maxCachedPaths = 32

    private static func configLockFileURL(stateDir: URL?) -> URL {
        (stateDir ?? GDDPaths.stateDirectoryURL).standardizedFileURL.appendingPathComponent(".config.lock")
    }

    private static func withConfigWriteLock<T>(stateDir: URL?, _ body: () throws -> T) throws -> T {
        writeLock.lock()
        defer { writeLock.unlock() }
        let dir = (stateDir ?? GDDPaths.stateDirectoryURL).standardizedFileURL
        try GDDPaths.ensurePrivateDirectory(dir)
        let lockURL = configLockFileURL(stateDir: stateDir)
        if Security.isSymlink(lockURL.path) { throw SecurityError.symlinkRejected(lockURL.path) }
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            _ = Darwin.fchmod(fd, 0o600)
            _ = configPosixFlock(fd, LOCK_EX)
            defer {
                _ = configPosixFlock(fd, LOCK_UN)
                _ = Darwin.close(fd)
            }
            return try body()
        }
        return try body()
    }

    public static func configFileURL(stateDir: URL? = nil) -> URL {
        GDDPaths.configFileURL(stateDir: stateDir)
    }

    private static func legacyProfileURL(stateDir: URL?) -> URL {
        (stateDir ?? GDDPaths.stateDirectoryURL).standardizedFileURL.appendingPathComponent("profile.json")
    }

    private static func legacyStagePrefsURL(stateDir: URL?) -> URL {
        (stateDir ?? GDDPaths.stateDirectoryURL).standardizedFileURL.appendingPathComponent("stage_prefs.json")
    }

    private static func readFingerprint(path: String) -> FileFingerprint? {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileFingerprint(
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    private static func decodeLegacyProfile(at url: URL) -> RoutingProfile? {
        guard let data = GDDPaths.readPrivateRegularFile(atPath: url.path), !data.isEmpty else {
            return nil
        }
        struct LegacyProfileObj: Decodable { var profile: RoutingProfile }
        if let obj = try? JSONDecoder().decode(LegacyProfileObj.self, from: data) { return obj.profile }
        if let raw = try? JSONDecoder().decode(String.self, from: data), let p = RoutingProfile.parse(raw) {
            return p
        }
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let raw = dict["profile"] as? String, let p = RoutingProfile.parse(raw)
        {
            return p
        }
        return nil
    }

    private static func decodeLegacyStagePrefs(at url: URL) -> StageUserPrefs? {
        guard let data = GDDPaths.readPrivateRegularFile(atPath: url.path), !data.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode(StageUserPrefs.self, from: data)
    }

    /// Loads the effective configuration snapshot using an `lstat`-verified `mtime` cache for zero-restart hot reload.
    /// When `config.json` is absent, transparently merges legacy `profile.json` and `stage_prefs.json` read-only.
    public static func loadSnapshot(stateDir: URL? = nil) -> GDDConfigSnapshot {
        let url = configFileURL(stateDir: stateDir)
        let path = url.path
        if Security.isSymlink(url.deletingLastPathComponent().path) || Security.isSymlink(path) {
            return GDDConfigSnapshot(config: GDDConfig(), fileURL: url, source: .defaults)
        }
        if let fp = readFingerprint(path: path) {
            let cached: GDDConfig? = cacheLock.withLock { map in
                guard var entry = map[path], entry.fingerprint == fp else { return nil }
                entry.accessedAt = Date().timeIntervalSince1970
                map[path] = entry
                return entry.config
            }
            if let cached {
                return GDDConfigSnapshot(config: cached, fileURL: url, source: .configFile)
            }
            if let data = GDDPaths.readPrivateRegularFile(atPath: path), !data.isEmpty {
                do {
                    let decoded = try JSONDecoder().decode(GDDConfig.self, from: data)
                    let now = Date().timeIntervalSince1970
                    cacheLock.withLock { map in
                        if map[path] == nil && map.count >= maxCachedPaths,
                            let oldest = map.min(by: { $0.value.accessedAt < $1.value.accessedAt })?.key
                        {
                            map.removeValue(forKey: oldest)
                        }
                        map[path] = CacheEntry(fingerprint: fp, config: decoded, accessedAt: now)
                    }
                    return GDDConfigSnapshot(config: decoded, fileURL: url, source: .configFile)
                } catch {
                    cacheLock.withLock { _ = $0.removeValue(forKey: path) }
                    StderrLog.write(
                        "Warning: failed to parse config.json at '\(path)' (\(error.localizedDescription)); using defaults without overwriting file."
                    )
                    return GDDConfigSnapshot(config: GDDConfig(), fileURL: url, source: .parseErrorFallback)
                }
            }
        }
        cacheLock.withLock { _ = $0.removeValue(forKey: path) }
        let legProfile = decodeLegacyProfile(at: legacyProfileURL(stateDir: stateDir))
        let legStage = decodeLegacyStagePrefs(at: legacyStagePrefsURL(stateDir: stateDir))
        if legProfile != nil || legStage != nil {
            var merged = GDDConfig()
            if let legProfile { merged.profile = legProfile }
            if let legStage { merged.stage = legStage }
            return GDDConfigSnapshot(config: merged, fileURL: url, source: .migratedLegacy)
        }
        return GDDConfigSnapshot(config: GDDConfig(), fileURL: url, source: .defaults)
    }

    public static func load(stateDir: URL? = nil) -> GDDConfig {
        loadSnapshot(stateDir: stateDir).config
    }

    /// Returns `true` if `config.json` or a legacy `stage_prefs.json` exists for `stateDir`.
    public static func hasSavedStagePrefs(stateDir: URL? = nil) -> Bool {
        let cfgURL = configFileURL(stateDir: stateDir)
        if !Security.isSymlink(cfgURL.path), FileManager.default.fileExists(atPath: cfgURL.path) {
            return true
        }
        let legStage = legacyStagePrefsURL(stateDir: stateDir)
        return !Security.isSymlink(legStage.path) && FileManager.default.fileExists(atPath: legStage.path)
    }

    public static func save(_ config: GDDConfig, stateDir: URL? = nil) throws {
        let url = configFileURL(stateDir: stateDir)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(config)
        try GDDPaths.atomicWritePrivate(data, to: url)
        cacheLock.withLock { _ = $0.removeValue(forKey: url.path) }
        cleanupLegacyFiles(stateDir: stateDir)
    }

    @discardableResult
    public static func update(
        stateDir: URL? = nil,
        nowMs: Int64 = StageAutomationState.currentEpochMs(),
        _ transform: (inout GDDConfig) -> Void
    ) throws -> GDDConfig {
        try withConfigWriteLock(stateDir: stateDir) {
            let snap = loadSnapshot(stateDir: stateDir)
            if snap.source == .parseErrorFallback {
                throw CommandParseError.invalidInput(
                    "Refusing to overwrite malformed config file '\(snap.fileURL.path)'; fix or remove it first."
                )
            }
            var cur = snap.config
            transform(&cur)
            cur.updatedAtMs = nowMs
            try save(cur, stateDir: stateDir)
            return cur
        }
    }

    /// One-time daemon startup migration: promotes legacy `profile.json` / `stage_prefs.json`
    /// into unified `0600` `config.json` and removes the superseded legacy files.
    @discardableResult
    public static func migrateLegacyFilesIfNeeded(stateDir: URL? = nil) -> Bool {
        (try? withConfigWriteLock(stateDir: stateDir) {
            let snap = loadSnapshot(stateDir: stateDir)
            guard snap.source == .migratedLegacy else { return false }
            var toWrite = snap.config
            if toWrite.updatedAtMs == 0 {
                toWrite.updatedAtMs = StageAutomationState.currentEpochMs()
            }
            try save(toWrite, stateDir: stateDir)
            return true
        }) ?? false
    }

    private static func cleanupLegacyFiles(stateDir: URL?) {
        let fm = FileManager.default
        for url in [legacyProfileURL(stateDir: stateDir), legacyStagePrefsURL(stateDir: stateDir)] {
            if fm.fileExists(atPath: url.path), !Security.isSymlink(url.path) {
                try? fm.removeItem(at: url)
            }
        }
    }

    internal static func clearCacheForTesting() {
        cacheLock.withLock { $0.removeAll() }
    }
}
