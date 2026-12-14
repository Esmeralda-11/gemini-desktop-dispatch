import Darwin
import Foundation
import os

public struct SemVer: Codable, Sendable, Equatable, Comparable, CustomStringConvertible {
    public var major: Int, minor: Int, patch: Int, prerelease: [String]
    public init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        (self.major, self.minor, self.patch, self.prerelease) = (major, minor, patch, prerelease)
    }
    public var normalizedString: String {
        let core = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? core : "\(core)-\(prerelease.joined(separator: "."))"
    }
    public var description: String { normalizedString }

    public static func parse(_ raw: String) -> SemVer? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace || $0 == "\0" }) else { return nil }
        let withoutBuild: String
        if let plusIdx = text.firstIndex(of: "+") {
            let buildPart = String(text[text.index(after: plusIdx)...])
            guard isValidDotSeparatedIdentifiers(buildPart) else { return nil }
            withoutBuild = String(text[..<plusIdx])
        } else {
            withoutBuild = text
        }
        let corePart: String
        let prereleaseTokens: [String]
        if let dashIdx = withoutBuild.firstIndex(of: "-") {
            corePart = String(withoutBuild[..<dashIdx])
            let prePart = String(withoutBuild[withoutBuild.index(after: dashIdx)...])
            guard isValidDotSeparatedIdentifiers(prePart) else { return nil }
            prereleaseTokens = prePart.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        } else {
            corePart = withoutBuild
            prereleaseTokens = []
        }
        let nums = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard nums.count == 3,
            let maj = parseNonNegativeASCIIInt(nums[0]),
            let min = parseNonNegativeASCIIInt(nums[1]),
            let pat = parseNonNegativeASCIIInt(nums[2])
        else { return nil }
        return SemVer(major: maj, minor: min, patch: pat, prerelease: prereleaseTokens)
    }

    public static func == (lhs: SemVer, rhs: SemVer) -> Bool {
        lhs.major == rhs.major && lhs.minor == rhs.minor && lhs.patch == rhs.patch
            && comparePrerelease(lhs.prerelease, rhs.prerelease) == .orderedSame
    }

    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        return comparePrerelease(lhs.prerelease, rhs.prerelease) == .orderedAscending
    }

    private static func comparePrerelease(_ lhs: [String], _ rhs: [String]) -> ComparisonResult {
        if lhs.isEmpty && rhs.isEmpty { return .orderedSame }
        if lhs.isEmpty { return .orderedDescending }
        if rhs.isEmpty { return .orderedAscending }
        for idx in 0..<min(lhs.count, rhs.count) where lhs[idx] != rhs[idx] {
            let (a, b) = (lhs[idx], rhs[idx])
            let (aNum, bNum) = (isAllASCIIDigits(a), isAllASCIIDigits(b))
            if aNum && bNum {
                let cmp = compareASCIIDigitStrings(a, b)
                if cmp != .orderedSame { return cmp }
                continue
            }
            if aNum != bNum { return aNum ? .orderedAscending : .orderedDescending }
            return a < b ? .orderedAscending : .orderedDescending
        }
        return lhs.count == rhs.count
            ? .orderedSame : (lhs.count < rhs.count ? .orderedAscending : .orderedDescending)
    }

    private static func isAllASCIIDigits<S: StringProtocol>(_ s: S) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    private static func compareASCIIDigitStrings(_ a: String, _ b: String) -> ComparisonResult {
        let (cleanA, cleanB) = (String(a.drop { $0 == "0" }), String(b.drop { $0 == "0" }))
        if cleanA.count != cleanB.count {
            return cleanA.count < cleanB.count ? .orderedAscending : .orderedDescending
        }
        return cleanA == cleanB ? .orderedSame : (cleanA < cleanB ? .orderedAscending : .orderedDescending)
    }

    private static func parseNonNegativeASCIIInt(_ sub: Substring) -> Int? {
        guard isAllASCIIDigits(sub), !(sub.count > 1 && sub.first == "0") else { return nil }
        return Int(sub)
    }

    private static func isValidDotSeparatedIdentifiers(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
                    || (b >= 0x61 && b <= 0x7A) || b == 0x2D
            }
        }
    }
}

public struct UpdateHTTPResponse: Sendable, Equatable {
    public var statusCode: Int, body: Data
    public init(statusCode: Int, body: Data) { (self.statusCode, self.body) = (statusCode, body) }
}

public typealias UpdateHTTPFetcher =
    @Sendable (_ url: URL, _ headers: [String: String]) async throws -> UpdateHTTPResponse
public typealias UpdateSubprocessRunner =
    @Sendable (_ executable: String, _ arguments: [String], _ currentDirectory: URL) async throws -> SubprocessResult

public struct UpdateCheckState: Codable, Sendable, Equatable {
    public var currentVersion: String
    public var repo, latestVersion, releaseURL, releaseNotes, lastError, lastNotifiedVersion: String?
    public var checkedAt: Double
    public var lastNotifiedAt: Double?

    public init(
        currentVersion: String, latestVersion: String? = nil, releaseURL: String? = nil,
        releaseNotes: String? = nil, checkedAt: Double = 0, lastError: String? = nil,
        lastNotifiedAt: Double? = nil, lastNotifiedVersion: String? = nil, repo: String? = nil
    ) {
        (self.currentVersion, self.latestVersion, self.releaseURL) = (currentVersion, latestVersion, releaseURL)
        (self.releaseNotes, self.checkedAt, self.lastError) = (releaseNotes, checkedAt, lastError)
        (self.lastNotifiedAt, self.lastNotifiedVersion, self.repo) = (lastNotifiedAt, lastNotifiedVersion, repo)
    }
}

public struct UpdateStatusSnapshot: Codable, Sendable, Equatable {
    public var enabled, updateAvailable, isSkipped: Bool
    public var repo, currentVersion, releaseURL, updateCommand: String
    public var latestVersion, skippedVersion, releaseNotes, lastError, lastNotifiedVersion: String?
    public var checkedAt, lastNotifiedAt: Double?

    public func toInspectJSON() -> JSONValue {
        .object([
            "current_version": .string(currentVersion),
            "latest_version": latestVersion.map(JSONValue.string) ?? .null,
            "update_available": .bool(enabled && updateAvailable),
            "release_url": .string(releaseURL), "update_command": .string(updateCommand),
            "checked_at": checkedAt.map { .string(UpdateChecker.formatISO8601($0)) } ?? .null,
            "enabled": .bool(enabled), "skipped_version": skippedVersion.map(JSONValue.string) ?? .null,
        ])
    }

    public func toCLIJSON(ok: Bool = true, action: String = "check") -> JSONValue {
        var dict: [String: JSONValue] = [
            "ok": .bool(ok), "action": .string(action), "enabled": .bool(enabled),
            "repo": .string(repo), "current_version": .string(currentVersion),
            "latest_version": latestVersion.map(JSONValue.string) ?? .null,
            "update_available": .bool(updateAvailable), "is_skipped": .bool(isSkipped),
            "skipped_version": skippedVersion.map(JSONValue.string) ?? .null,
            "release_url": .string(releaseURL), "release_notes": releaseNotes.map(JSONValue.string) ?? .null,
            "checked_at": checkedAt.map { .string(UpdateChecker.formatISO8601($0)) } ?? .null,
            "update_command": .string(updateCommand),
        ]
        if let err = lastError { dict["last_error"] = .string(err) }
        return .object(dict)
    }
}

private final class SafeUpdateSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let rejected = OSAllocatedUnfairLock<Bool>(initialState: false)
    var didRejectRedirect: Bool { rejected.withLock { $0 } }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url, UpdateChecker.isAllowedProbeURL(targetURL) else {
            rejected.withLock { $0 = true }
            task.cancel()
            completionHandler(nil)
            return
        }
        var stripped = request
        stripped.httpShouldHandleCookies = false
        completionHandler(stripped)
    }
}

/// Pure Foundation, zero-AppKit, zero-telemetry update checker storing state in SQLite `kv_meta`.
public enum UpdateChecker {
    public static let metaKey = "update_check_state_v1"
    public static let defaultUpdateCommand = "gdd update --apply"
    public static let errorBackoffSeconds: Double = 3_600.0
    public static let requestTimeoutSeconds: TimeInterval = 4.0
    internal static let maxResponseBytes = 256 * 1024
    private static let rawGitHubHost = "raw.githubusercontent.com"
    private static let githubAPIHost = "api.github.com"
    internal static let allowedHosts: Set<String> = [rawGitHubHost, githubAPIHost]
    internal static let inFlightTasksByDBPath = OSAllocatedUnfairLock<[String: Task<Void, Never>]>(initialState: [:])
    private static let inFlightTokensByDBPath = OSAllocatedUnfairLock<[String: UUID]>(initialState: [:])
    private static let backgroundFetchersByDBPath =
        OSAllocatedUnfairLock<[String: UpdateHTTPFetcher]>(initialState: [:])
    private static let ansiStringEscapeRegex = try! NSRegularExpression(
        pattern: #"(?:\u001B[\]PX^_]|[\u0090\u0098\u009D-\u009F])[^\u0007\u001B\u009C]*(?:\u0007|\u001B\\|\u009C|$)"#)
    private static let ansiCSIEscapeRegex = try! NSRegularExpression(
        pattern: #"(?:\u001B\[|\u009B)[0-?]*[ -/]*[@-~]?|\u001B[ -/]*[@-~]"#)

    public static func validateRepo(_ raw: String) -> String? {
        guard !raw.contains("\0"), !raw.contains("\n"), !raw.contains("\r") else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3, trimmed.count <= 200, !trimmed.contains(where: { $0.isWhitespace }) else {
            return nil
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        for segment in parts {
            if segment.isEmpty || segment == "." || segment == ".." { return nil }
            let valid = segment.utf8.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
                    || (b >= 0x61 && b <= 0x7A) || b == 0x2E || b == 0x5F || b == 0x2D
            }
            if !valid { return nil }
        }
        return trimmed
    }

    internal static func isAllowedProbeURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
            url.port == nil || url.port == 443,
            let host = url.host?.lowercased(), allowedHosts.contains(host)
        else { return false }
        return true
    }

    public static func userAgent(currentVersion: String = Tools.version) -> String {
        "gdd/\(SemVer.parse(currentVersion)?.normalizedString ?? Tools.version)"
    }
    public static func formatISO8601(_ epochSeconds: Double) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: epochSeconds))
    }
    public static func formatUpdateNotice(latestVersion: String, currentVersion: String) -> String {
        let cleanLatest = SemVer.parse(latestVersion)?.normalizedString ?? latestVersion
        let cleanCurrent = SemVer.parse(currentVersion)?.normalizedString ?? currentVersion
        return "[gdd] 检测到新版本 v\(cleanLatest)（当前 v\(cleanCurrent)），运行 gdd update 查看更新详情或 gdd update --apply 升级。"
    }
    public static func isVersionSkipped(_ remote: SemVer, skippedVersion: String?) -> Bool {
        guard let rawSkip = skippedVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSkip.isEmpty else {
            return false
        }
        if let skipSem = SemVer.parse(rawSkip) { return remote == skipSem }
        return remote.normalizedString.caseInsensitiveCompare(rawSkip) == .orderedSame
    }
    private static func stateMatchesRepo(_ state: UpdateCheckState?, validRepo: String) -> Bool {
        guard let state else { return false }
        if let stored = state.repo?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty {
            return stored.caseInsensitiveCompare(validRepo) == .orderedSame
        }
        return validRepo.caseInsensitiveCompare(UpdateCheckConfig.defaultRepo) == .orderedSame
    }
    public static func loadState(ledger: LedgerStore?) -> UpdateCheckState? {
        guard let raw = ledger?.getMetaValue(metaKey), let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(UpdateCheckState.self, from: data)
    }
    public static func saveState(_ state: UpdateCheckState, ledger: LedgerStore) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(state) else { return }
        let json = String(decoding: data, as: UTF8.self)
        try? ledger.setMetaValue(metaKey, json, updatedAt: max(state.checkedAt, Date().timeIntervalSince1970))
    }

    @discardableResult
    public static func mutateState(
        ledger: LedgerStore, updatedAt: Double = Date().timeIntervalSince1970,
        _ transform: (inout UpdateCheckState?) -> Bool
    ) -> Bool {
        let dec = JSONDecoder()
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return (try? ledger.mutateMetaValue(key: metaKey, updatedAt: updatedAt) { rawJSON in
            var cur = rawJSON?.data(using: .utf8).flatMap { try? dec.decode(UpdateCheckState.self, from: $0) }
            guard transform(&cur), let next = cur, let data = try? enc.encode(next) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }) ?? false
    }

    /// Pure local zero-network read (<0.2ms) for `HookEngine`, MCP `inspect`, `gdd doctor`, and `gdd version`.
    public static func cachedStatus(
        ledger: LedgerStore?, config: UpdateCheckConfig,
        currentVersion: String = Tools.version, now: Double = Date().timeIntervalSince1970
    ) -> UpdateStatusSnapshot {
        _ = now
        let validRepo = validateRepo(config.repo) ?? UpdateCheckConfig.defaultRepo
        let cleanCurrent = SemVer.parse(currentVersion)?.normalizedString ?? currentVersion
        let rawState = loadState(ledger: ledger)
        let state = stateMatchesRepo(rawState, validRepo: validRepo) ? rawState : nil
        let curSem = SemVer.parse(cleanCurrent)
        let latSem = state?.latestVersion.flatMap(SemVer.parse)
        let cleanLatest = latSem?.normalizedString ?? state?.latestVersion
        let isNewer = (curSem != nil && latSem != nil) ? (latSem! > curSem!) : false
        let skipped = (latSem != nil) ? isVersionSkipped(latSem!, skippedVersion: config.skippedVersion) : false
        let fallbackURL = buildHTTPSURL(host: "github.com", path: "/\(validRepo)/releases")?.absoluteString ?? ""
        return UpdateStatusSnapshot(
            enabled: config.enabled, updateAvailable: isNewer && !skipped, isSkipped: skipped,
            repo: validRepo, currentVersion: cleanCurrent,
            releaseURL: sanitizeHTTPSURL(state?.releaseURL, forRepo: validRepo) ?? fallbackURL,
            updateCommand: defaultUpdateCommand, latestVersion: cleanLatest,
            skippedVersion: config.skippedVersion.map { SemVer.parse($0)?.normalizedString ?? $0 },
            releaseNotes: state?.releaseNotes, lastError: state?.lastError,
            lastNotifiedVersion: state?.lastNotifiedVersion,
            checkedAt: (state?.checkedAt ?? 0) > 0 ? state?.checkedAt : nil, lastNotifiedAt: state?.lastNotifiedAt)
    }

    public static func isCheckDue(
        ledger: LedgerStore?, config: UpdateCheckConfig, now: Double = Date().timeIntervalSince1970
    ) -> Bool {
        guard config.enabled else { return false }
        let validRepo = validateRepo(config.repo) ?? UpdateCheckConfig.defaultRepo
        guard let state = loadState(ledger: ledger), stateMatchesRepo(state, validRepo: validRepo), state.checkedAt > 0
        else { return true }
        guard now >= state.checkedAt else { return false }
        let checkSeconds = Double(config.checkIntervalHours) * 3_600.0
        let requiredElapsed = (state.lastError == nil) ? checkSeconds : min(checkSeconds, errorBackoffSeconds)
        return (now - state.checkedAt) >= requiredElapsed
    }

    @discardableResult
    public static func checkIfDue(
        ledger: LedgerStore, config: UpdateCheckConfig, currentVersion: String = Tools.version,
        force: Bool = false, includeReleaseNotes: Bool = false,
        now: Double = Date().timeIntervalSince1970, fetcher: UpdateHTTPFetcher? = nil
    ) async -> UpdateStatusSnapshot {
        if !force && !isCheckDue(ledger: ledger, config: config, now: now) {
            return cachedStatus(ledger: ledger, config: config, currentVersion: currentVersion, now: now)
        }
        let validRepo = validateRepo(config.repo) ?? UpdateCheckConfig.defaultRepo
        let cleanCurrent = SemVer.parse(currentVersion)?.normalizedString ?? currentVersion
        let rawPrior = loadState(ledger: ledger)
        let prior = stateMatchesRepo(rawPrior, validRepo: validRepo) ? rawPrior : nil
        let outcome = await probeRemote(
            repo: config.repo, currentVersion: cleanCurrent, includeReleaseNotes: includeReleaseNotes,
            cachedState: prior, fetcher: fetcher ?? defaultHTTPFetcher)
        if case .cancelled = outcome {
            return cachedStatus(ledger: ledger, config: config, currentVersion: cleanCurrent, now: now)
        }
        _ = mutateState(ledger: ledger, updatedAt: max(now, Date().timeIntervalSince1970)) { current in
            let persisted = stateMatchesRepo(current, validRepo: validRepo) ? current : prior
            var next = UpdateCheckState(
                currentVersion: cleanCurrent, latestVersion: persisted?.latestVersion,
                releaseURL: persisted?.releaseURL, releaseNotes: persisted?.releaseNotes,
                checkedAt: now, lastError: nil, lastNotifiedAt: persisted?.lastNotifiedAt,
                lastNotifiedVersion: persisted?.lastNotifiedVersion, repo: validRepo)
            switch outcome {
            case .success(let ver, let url, let notes):
                (next.latestVersion, next.releaseURL, next.releaseNotes, next.lastError) = (ver, url, notes, nil)
            case .failure(let errMsg):
                next.lastError = Security.scrubSecrets(String(errMsg.prefix(200)))
            case .cancelled:
                return false
            }
            current = next
            return true
        }
        return cachedStatus(ledger: ledger, config: config, currentVersion: cleanCurrent, now: now)
    }

    public static func evaluateHookReminder(
        ledger: LedgerStore?, config: UpdateCheckConfig,
        currentVersion: String = Tools.version, now: Double = Date().timeIntervalSince1970
    ) -> (notice: String, latestVersion: String)? {
        guard let ledger, config.enabled else { return nil }
        let snap = cachedStatus(ledger: ledger, config: config, currentVersion: currentVersion, now: now)
        guard snap.updateAvailable, let latest = snap.latestVersion else { return nil }
        let remindSeconds = Double(config.remindIntervalHours) * 3_600.0
        let versionChanged = snap.lastNotifiedVersion != latest
        let intervalElapsed = snap.lastNotifiedAt.map { now < $0 || (now - $0) >= remindSeconds } ?? true
        guard versionChanged || intervalElapsed else { return nil }
        return (formatUpdateNotice(latestVersion: latest, currentVersion: snap.currentVersion), latest)
    }

    @discardableResult
    public static func recordHookNotification(
        writer: LedgerStore? = nil, stateDir: URL? = nil, latestVersion: String,
        currentVersion: String = Tools.version, repo: String? = nil, remindIntervalHours: Int? = nil, now: Double
    ) -> Bool {
        guard let target = writer ?? LedgerStore.openForHookWrite(stateDir: stateDir, busyTimeoutMs: 50),
            !target.isReadOnly
        else { return false }
        let validRepo = repo.flatMap(validateRepo) ?? UpdateCheckConfig.defaultRepo
        let cleanCurrent = SemVer.parse(currentVersion)?.normalizedString ?? currentVersion
        return mutateState(ledger: target, updatedAt: max(now, Date().timeIntervalSince1970)) { current in
            let sameRepo = stateMatchesRepo(current, validRepo: validRepo)
            if sameRepo, let cur = current, let remindHours = remindIntervalHours {
                let remindSec = Double(remindHours) * 3_600.0
                let verChanged = cur.lastNotifiedVersion != latestVersion
                let elapsed = cur.lastNotifiedAt.map { now < $0 || (now - $0) >= remindSec } ?? true
                if !verChanged && !elapsed { return false }
            }
            var st = sameRepo
                ? (current ?? UpdateCheckState(currentVersion: cleanCurrent, repo: validRepo))
                : UpdateCheckState(currentVersion: cleanCurrent, repo: validRepo)
            if st.latestVersion == nil { st.latestVersion = latestVersion }
            (st.repo, st.lastNotifiedAt, st.lastNotifiedVersion) = (validRepo, now, latestVersion)
            current = st
            return true
        }
    }

    public static func cancelAllBackgroundChecks(forDatabasePath dbPath: String? = nil) {
        if let dbPath {
            _ = inFlightTokensByDBPath.withLock { $0.removeValue(forKey: dbPath) }
            inFlightTasksByDBPath.withLock { $0.removeValue(forKey: dbPath) }?.cancel()
            return
        }
        inFlightTokensByDBPath.withLock { $0.removeAll() }
        let tasks = inFlightTasksByDBPath.withLock { map -> [Task<Void, Never>] in
            defer { map.removeAll() }
            return Array(map.values)
        }
        for task in tasks { task.cancel() }
    }

    internal static func withBackgroundFetcherForTesting<T>(
        databaseURL: URL, _ fetcher: @escaping UpdateHTTPFetcher, _ body: () async throws -> T
    ) async rethrows -> T {
        let dbKey = databaseURL.path
        backgroundFetchersByDBPath.withLock { $0[dbKey] = fetcher }
        defer { _ = backgroundFetchersByDBPath.withLock { $0.removeValue(forKey: dbKey) } }
        return try await body()
    }
    public static func triggerBackgroundTickIfDue(for executor: ToolExecutor) {
        triggerBackgroundTickIfDue(
            ledger: executor.pipeline.ledger, stateDir: executor.profileStateDir,
            environment: executor.environmentProvider(), now: executor.pipeline.nowProvider())
    }
    public static func triggerBackgroundTickIfDue(
        ledger: LedgerStore, stateDir: URL?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Double = Date().timeIntervalSince1970
    ) {
        let config = GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck
        guard isCheckDue(ledger: ledger, config: config, now: now) else { return }
        let dbKey = ledger.databaseURL.path
        let customFetcher = backgroundFetchersByDBPath.withLock { $0[dbKey] }
        if customFetcher == nil && isRunningUnderUnitTests(environment: environment) { return }
        scheduleDetachedBackgroundCheck(dbKey: dbKey, ledger: ledger, config: config, now: now, fetcher: customFetcher)
    }
    internal static func triggerBackgroundTickIfDue(
        ledger: LedgerStore, config: UpdateCheckConfig, environment: [String: String], now: Double
    ) async {
        guard isCheckDue(ledger: ledger, config: config, now: now) else { return }
        let dbKey = ledger.databaseURL.path
        if let testFetcher = backgroundFetchersByDBPath.withLock({ $0[dbKey] }) {
            _ = await checkIfDue(
                ledger: ledger, config: config, currentVersion: Tools.version, force: false, now: now,
                fetcher: testFetcher)
            return
        }
        if isRunningUnderUnitTests(environment: environment) { return }
        scheduleDetachedBackgroundCheck(dbKey: dbKey, ledger: ledger, config: config, now: now, fetcher: nil)
    }

    private static func scheduleDetachedBackgroundCheck(
        dbKey: String, ledger: LedgerStore, config: UpdateCheckConfig, now: Double, fetcher: UpdateHTTPFetcher?
    ) {
        let prio: TaskPriority = (fetcher != nil) ? .userInitiated : .utility
        inFlightTasksByDBPath.withLock { map in
            guard map[dbKey] == nil else { return }
            let token = UUID()
            inFlightTokensByDBPath.withLock { $0[dbKey] = token }
            map[dbKey] = Task.detached(priority: prio) {
                defer {
                    let matches = inFlightTokensByDBPath.withLock { tokens -> Bool in
                        guard tokens[dbKey] == token else { return false }
                        tokens.removeValue(forKey: dbKey)
                        return true
                    }
                    if matches { _ = inFlightTasksByDBPath.withLock { $0.removeValue(forKey: dbKey) } }
                }
                _ = await checkIfDue(
                    ledger: ledger, config: config, currentVersion: Tools.version, force: false, now: now,
                    fetcher: fetcher)
            }
        }
    }

    private static func isRunningUnderUnitTests(environment: [String: String]) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil { return true }
        let proc = ProcessInfo.processInfo.processName.lowercased()
        return proc.contains("xctest") || proc.contains("swiftpm-testing-helper")
    }

    public static func defaultHTTPFetcher(url: URL, headers: [String: String]) async throws -> UpdateHTTPResponse {
        try await performHTTPFetch(url: url, headers: headers)
    }

    internal static func performHTTPFetch(
        url: URL, headers: [String: String], maxBytes: Int = maxResponseBytes, protocolClasses: [AnyClass]? = nil
    ) async throws -> UpdateHTTPResponse {
        guard isAllowedProbeURL(url) else {
            throw CommandParseError.invalidInput("Blocked disallowed update check URL host.")
        }
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = requestTimeoutSeconds
        sessionCfg.timeoutIntervalForResource = requestTimeoutSeconds
        sessionCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionCfg.httpShouldSetCookies = false
        sessionCfg.httpCookieAcceptPolicy = .never
        (sessionCfg.urlCache, sessionCfg.urlCredentialStorage) = (nil, nil)
        if let protocolClasses { sessionCfg.protocolClasses = protocolClasses }
        let delegate = SafeUpdateSessionDelegate()
        let session = URLSession(configuration: sessionCfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeoutSeconds)
        req.httpMethod = "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (asyncBytes, resp): (URLSession.AsyncBytes, URLResponse)
        do {
            (asyncBytes, resp) = try await session.bytes(for: req)
        } catch {
            if delegate.didRejectRedirect {
                throw CommandParseError.invalidInput("Blocked disallowed HTTP redirect target.")
            }
            throw error
        }
        if delegate.didRejectRedirect {
            asyncBytes.task.cancel()
            throw CommandParseError.invalidInput("Blocked disallowed HTTP redirect target.")
        }
        guard let httpResp = resp as? HTTPURLResponse, let finalURL = httpResp.url, isAllowedProbeURL(finalURL) else {
            asyncBytes.task.cancel()
            throw CommandParseError.invalidInput("Blocked disallowed update check response URL.")
        }
        if httpResp.expectedContentLength > Int64(maxBytes) {
            asyncBytes.task.cancel()
            throw CommandParseError.invalidInput("Update response exceeds \(maxBytes) bytes limit.")
        }
        var body = Data()
        if httpResp.expectedContentLength > 0 {
            body.reserveCapacity(min(maxBytes, Int(httpResp.expectedContentLength)))
        }
        for try await byte in asyncBytes {
            if body.count >= maxBytes {
                asyncBytes.task.cancel()
                throw CommandParseError.invalidInput("Update response stream exceeded \(maxBytes) bytes limit.")
            }
            body.append(byte)
        }
        return UpdateHTTPResponse(statusCode: httpResp.statusCode, body: body)
    }

    private static func buildHTTPSURL(host: String, path: String) -> URL? {
        var comps = URLComponents()
        (comps.scheme, comps.host, comps.path) = ("https", host, path)
        return comps.url
    }

    private static func isCancellationError(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
    }

    private enum ProbeOutcome {
        case success(version: String, releaseURL: String, releaseNotes: String?)
        case failure(String)
        case cancelled
    }

    private static func probeRemote(
        repo: String, currentVersion: String, includeReleaseNotes: Bool,
        cachedState: UpdateCheckState?, fetcher: UpdateHTTPFetcher
    ) async -> ProbeOutcome {
        if Task.isCancelled { return .cancelled }
        guard let validRepo = validateRepo(repo),
            let rawURL = buildHTTPSURL(host: rawGitHubHost, path: "/\(validRepo)/main/plugin.json"),
            let apiURL = buildHTTPSURL(host: githubAPIHost, path: "/repos/\(validRepo)/releases/latest"),
            let relFallbackURL = buildHTTPSURL(host: "github.com", path: "/\(validRepo)/releases")?.absoluteString
        else { return .failure("Invalid GitHub repository format '\(repo)'. Expected 'owner/repo'.") }
        let ua = userAgent(currentVersion: currentVersion)
        let apiHeaders = ["User-Agent": ua, "Accept": "application/vnd.github+json"]
        var primaryFailureReason = "Primary plugin.json check failed."
        do {
            let primaryResp = try await fetcher(rawURL, ["User-Agent": ua])
            if primaryResp.statusCode == 200,
                let json = try? JSONDecoder().decode(JSONValue.self, from: primaryResp.body),
                let rawVer = json["version"]?.stringValue, let primarySem = SemVer.parse(rawVer)
            {
                var finalSem = primarySem
                var finalURL = sanitizeHTTPSURL(json["homepage"]?.stringValue, forRepo: validRepo) ?? relFallbackURL
                var finalNotes: String?
                if let cached = cachedState, cached.latestVersion.flatMap(SemVer.parse) == primarySem {
                    finalNotes = cached.releaseNotes
                    if let cachedURL = sanitizeHTTPSURL(cached.releaseURL, forRepo: validRepo),
                        cachedURL.lowercased().contains("/releases")
                    {
                        finalURL = cachedURL
                    }
                }
                if includeReleaseNotes {
                    do {
                        let relResp = try await fetcher(apiURL, apiHeaders)
                        if relResp.statusCode == 200,
                            let relJSON = try? JSONDecoder().decode(JSONValue.self, from: relResp.body),
                            let tagSem = relJSON["tag_name"]?.stringValue.flatMap(SemVer.parse), tagSem >= primarySem
                        {
                            finalSem = tagSem
                            finalURL = sanitizeHTTPSURL(relJSON["html_url"]?.stringValue, forRepo: validRepo)
                                ?? relFallbackURL
                            finalNotes = summarizeReleaseNotes(relJSON["body"]?.stringValue) ?? finalNotes
                        }
                    } catch {
                        if isCancellationError(error) || Task.isCancelled { return .cancelled }
                    }
                }
                return .success(version: finalSem.normalizedString, releaseURL: finalURL, releaseNotes: finalNotes)
            }
            primaryFailureReason = "Primary plugin.json HTTP \(primaryResp.statusCode) or invalid version."
        } catch {
            if isCancellationError(error) || Task.isCancelled { return .cancelled }
            primaryFailureReason = error.localizedDescription
        }
        if Task.isCancelled { return .cancelled }
        do {
            let relResp = try await fetcher(apiURL, apiHeaders)
            if relResp.statusCode == 200,
                let relJSON = try? JSONDecoder().decode(JSONValue.self, from: relResp.body),
                let tagSem = relJSON["tag_name"]?.stringValue.flatMap(SemVer.parse)
            {
                let url = sanitizeHTTPSURL(relJSON["html_url"]?.stringValue, forRepo: validRepo) ?? relFallbackURL
                return .success(
                    version: tagSem.normalizedString, releaseURL: url,
                    releaseNotes: summarizeReleaseNotes(relJSON["body"]?.stringValue))
            }
            return .failure("\(primaryFailureReason) Fallback releases/latest HTTP \(relResp.statusCode).")
        } catch {
            if isCancellationError(error) || Task.isCancelled { return .cancelled }
            return .failure("\(primaryFailureReason) Fallback error: \(error.localizedDescription)")
        }
    }

    internal static func sanitizeHTTPSURL(_ raw: String?, forRepo repo: String) -> String? {
        guard let validRepo = validateRepo(repo),
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
            !trimmed.contains("\\"),
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == " " })
        else { return nil }
        let lowerRaw = trimmed.lowercased()
        guard !lowerRaw.contains("%2e"), !lowerRaw.contains("%2f"), !lowerRaw.contains("%5c"),
            let comps = URLComponents(string: trimmed), comps.scheme?.lowercased() == "https",
            comps.user == nil, comps.password == nil, comps.host?.lowercased() == "github.com",
            comps.port == nil || comps.port == 443
        else { return nil }
        let rawSegments = comps.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !rawSegments.contains("."), !rawSegments.contains(".."), rawSegments.count >= 2 else { return nil }
        let repoParts = validRepo.split(separator: "/").map(String.init)
        guard repoParts.count == 2,
            rawSegments[0].caseInsensitiveCompare(repoParts[0]) == .orderedSame,
            rawSegments[1].caseInsensitiveCompare(repoParts[1]) == .orderedSame
        else { return nil }
        return trimmed
    }

    private static func stripANSIAndControlCharacters(_ raw: String) -> String {
        let s1 = ansiStringEscapeRegex.stringByReplacingMatches(
            in: raw, range: NSRange(raw.startIndex..<raw.endIndex, in: raw), withTemplate: "")
        let s2 = ansiCSIEscapeRegex.stringByReplacingMatches(
            in: s1, range: NSRange(s1.startIndex..<s1.endIndex, in: s1), withTemplate: "")
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(s2.unicodeScalars.count)
        for sc in s2.unicodeScalars {
            let v = sc.value
            if v == 0x09 || v == 0x0A || v == 0x0D || v == 0x20 {
                scalars.append(" ")
            } else if v >= 0x20 && v != 0x7F && !(v >= 0x80 && v <= 0x9F) {
                scalars.append(sc)
            }
        }
        return String(scalars)
    }

    public static func summarizeReleaseNotes(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let scrubbed = Security.scrubSecrets(stripANSIAndControlCharacters(raw))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scrubbed.isEmpty else { return nil }
        let compact = scrubbed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !compact.isEmpty else { return nil }
        return compact.count <= 240 ? compact : (String(compact.prefix(239)) + "…")
    }

    public static func manualUpgradeCommands(repo: String) -> [String] {
        let validRepo = validateRepo(repo) ?? UpdateCheckConfig.defaultRepo
        let cloneURL = buildHTTPSURL(host: "github.com", path: "/\(validRepo).git")?.absoluteString ?? ""
        let repoDirName = String(validRepo.split(separator: "/").last ?? "gemini-desktop-dispatch")
        return ["git clone \(cloneURL)", "cd \(repoDirName)", "./install.sh"]
    }
}
