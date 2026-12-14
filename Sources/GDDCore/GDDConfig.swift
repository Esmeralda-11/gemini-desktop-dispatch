import Darwin
import Foundation
import os

@_silgen_name("flock")
private func configPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Source classification reported by `GDDConfigStore` and echoed in `gdd doctor`.
public enum GDDConfigSource: String, Codable, Sendable, Equatable {
    case configFile = "config.json"
    case defaults = "defaults"
    case parseErrorFallback = "parse_error_fallback"
}

/// Persistent auto-update check preferences nested under `update_check` in `<stateDir>/config.json`.
public struct UpdateCheckConfig: Codable, Sendable, Equatable {
    public static let defaultRepo = "Esmeralda-11/gemini-desktop-dispatch"
    public static let checkIntervalRange = 1...168
    public static let remindIntervalRange = 1...720

    public var enabled: Bool
    public var repo: String
    public var checkIntervalHours: Int
    public var remindIntervalHours: Int
    public var skippedVersion: String?
    public var sourceRepoPath: String?

    public init(
        enabled: Bool = true,
        repo: String = UpdateCheckConfig.defaultRepo,
        checkIntervalHours: Int = 12,
        remindIntervalHours: Int = 24,
        skippedVersion: String? = nil,
        sourceRepoPath: String? = nil
    ) {
        self.enabled = enabled
        let trimmedRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        self.repo = trimmedRepo.isEmpty ? Self.defaultRepo : trimmedRepo
        self.checkIntervalHours = min(
            Self.checkIntervalRange.upperBound, max(Self.checkIntervalRange.lowerBound, checkIntervalHours))
        self.remindIntervalHours = min(
            Self.remindIntervalRange.upperBound, max(Self.remindIntervalRange.lowerBound, remindIntervalHours))
        let trimmedSkip = skippedVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.skippedVersion = (trimmedSkip?.isEmpty == false) ? trimmedSkip : nil
        let trimmedSource = sourceRepoPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceRepoPath = (trimmedSource?.isEmpty == false) ? trimmedSource : nil
    }

    enum CodingKeys: String, CodingKey {
        case enabled
        case repo
        case checkIntervalHours = "check_interval_hours"
        case remindIntervalHours = "remind_interval_hours"
        case skippedVersion = "skipped_version"
        case sourceRepoPath = "source_repo_path"
    }

    private enum CamelCodingKeys: String, CodingKey {
        case checkIntervalHours
        case remindIntervalHours
        case skippedVersion
        case sourceRepoPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try? decoder.container(keyedBy: CamelCodingKeys.self)
        let enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        let repo = (try? c.decodeIfPresent(String.self, forKey: .repo)) ?? Self.defaultRepo
        let checkHours =
            (try? c.decodeIfPresent(Int.self, forKey: .checkIntervalHours))
            ?? (try? camel?.decodeIfPresent(Int.self, forKey: .checkIntervalHours))
            ?? 12
        let remindHours =
            (try? c.decodeIfPresent(Int.self, forKey: .remindIntervalHours))
            ?? (try? camel?.decodeIfPresent(Int.self, forKey: .remindIntervalHours))
            ?? 24
        let skipped =
            (try? c.decodeIfPresent(String.self, forKey: .skippedVersion))
            ?? (try? camel?.decodeIfPresent(String.self, forKey: .skippedVersion))
        let srcPath =
            (try? c.decodeIfPresent(String.self, forKey: .sourceRepoPath))
            ?? (try? camel?.decodeIfPresent(String.self, forKey: .sourceRepoPath))
        self.init(
            enabled: enabled,
            repo: repo,
            checkIntervalHours: checkHours,
            remindIntervalHours: remindHours,
            skippedVersion: skipped,
            sourceRepoPath: srcPath
        )
    }
}

/// Unified, strongly typed persistent runtime configuration stored in `0600` `<stateDir>/config.json`.
///
/// Consolidates routing profile, virtual stage preferences, sidebar GC settings, disk snapshot GC
/// settings, unread-dot policy, proactive hook toggle, preview URL, and update check settings into
/// one hot-reloaded file so resident `gdd daemon` changes take effect immediately without restarts.
/// High-frequency window geometry (`stage_window_prefs.json`) remains separate to avoid write amplification.
public struct GDDConfig: Codable, Sendable, Equatable {
    public var profile: RoutingProfile
    public var stage: StageUserPrefs
    public var sidebarGC: SidebarGCConfig
    public var snapshotGC: RunSnapshotGCConfig
    public var keepUnreadDot: Bool
    public var proactiveHook: Bool?
    public var previewURL: String?
    public var updateCheck: UpdateCheckConfig?
    public var updatedAtMs: Int64

    public init(
        profile: RoutingProfile = .balanced,
        stage: StageUserPrefs = StageUserPrefs(updatedAtMs: 0),
        sidebarGC: SidebarGCConfig = SidebarGCConfig(),
        snapshotGC: RunSnapshotGCConfig = RunSnapshotGCConfig(),
        keepUnreadDot: Bool = false,
        proactiveHook: Bool? = nil,
        previewURL: String? = nil,
        updateCheck: UpdateCheckConfig? = nil,
        updatedAtMs: Int64 = 0
    ) {
        self.profile = profile
        self.stage = stage
        self.sidebarGC = sidebarGC
        self.snapshotGC = snapshotGC
        self.keepUnreadDot = keepUnreadDot
        self.proactiveHook = proactiveHook
        self.previewURL = previewURL
        self.updateCheck = updateCheck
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
        case updateCheck = "update_check"
        case updatedAtMs = "updated_at_ms"
    }

    private enum CamelCodingKeys: String, CodingKey {
        case updateCheck
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try? decoder.container(keyedBy: CamelCodingKeys.self)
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
        self.updateCheck =
            (try? c.decodeIfPresent(UpdateCheckConfig.self, forKey: .updateCheck))
            ?? (try? camel?.decodeIfPresent(UpdateCheckConfig.self, forKey: .updateCheck))
        self.updatedAtMs = (try? c.decodeIfPresent(Int64.self, forKey: .updatedAtMs)) ?? 0
    }

    public var effectiveProactiveHook: Bool {
        proactiveHook ?? (profile == .power)
    }

    public var effectiveUpdateCheck: UpdateCheckConfig {
        updateCheck ?? UpdateCheckConfig()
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
        let uc = config.effectiveUpdateCheck
        return .object([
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
            "update_check": .object([
                "enabled": .bool(uc.enabled),
                "repo": .string(uc.repo),
                "check_interval_hours": .int(uc.checkIntervalHours),
                "remind_interval_hours": .int(uc.remindIntervalHours),
                "skipped_version": uc.skippedVersion.map(JSONValue.string) ?? .null,
                "source_repo_path": uc.sourceRepoPath.map(JSONValue.string) ?? .null,
            ]),
        ])
    }
}

/// Hot-reloading `mtime`-cached reader/writer for unified `0600` `<stateDir>/config.json`.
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

    /// Loads the effective configuration snapshot using an `lstat`-verified `mtime` cache for zero-restart hot reload.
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
        return GDDConfigSnapshot(config: GDDConfig(), fileURL: url, source: .defaults)
    }

    public static func load(stateDir: URL? = nil) -> GDDConfig {
        loadSnapshot(stateDir: stateDir).config
    }

    public static func hasSavedStagePrefs(stateDir: URL? = nil) -> Bool {
        let cfgURL = configFileURL(stateDir: stateDir)
        return !Security.isSymlink(cfgURL.path) && FileManager.default.fileExists(atPath: cfgURL.path)
    }

    public static func save(_ config: GDDConfig, stateDir: URL? = nil) throws {
        let url = configFileURL(stateDir: stateDir)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(config)
        try GDDPaths.atomicWritePrivate(data, to: url)
        cacheLock.withLock { _ = $0.removeValue(forKey: url.path) }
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
}
