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
            !part.isEmpty
                && part.utf8.allSatisfy { b in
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
    public var latestVersion, releaseURL, releaseNotes, lastError, lastNotifiedVersion: String?
    public var checkedAt: Double
    public var lastNotifiedAt: Double?

    public init(
        currentVersion: String, latestVersion: String? = nil, releaseURL: String? = nil,
        releaseNotes: String? = nil, checkedAt: Double = 0, lastError: String? = nil,
        lastNotifiedAt: Double? = nil, lastNotifiedVersion: String? = nil
    ) {
        self.currentVersion = currentVersion
        self.latestVersion = latestVersion
        self.releaseURL = releaseURL
        self.releaseNotes = releaseNotes
        self.checkedAt = checkedAt
        self.lastError = lastError
        self.lastNotifiedAt = lastNotifiedAt
        self.lastNotifiedVersion = lastNotifiedVersion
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
            "release_url": .string(releaseURL),
            "update_command": .string(updateCommand),
            "checked_at": checkedAt.map { .string(UpdateChecker.formatISO8601($0)) } ?? .null,
            "enabled": .bool(enabled),
            "skipped_version": skippedVersion.map(JSONValue.string) ?? .null,
        ])
    }

    public func toCLIJSON(ok: Bool = true, action: String = "check") -> JSONValue {
        var dict: [String: JSONValue] = [
            "ok": .bool(ok), "action": .string(action), "enabled": .bool(enabled),
            "repo": .string(repo), "current_version": .string(currentVersion),
            "latest_version": latestVersion.map(JSONValue.string) ?? .null,
            "update_available": .bool(updateAvailable), "is_skipped": .bool(isSkipped),
            "skipped_version": skippedVersion.map(JSONValue.string) ?? .null,
            "release_url": .string(releaseURL),
            "release_notes": releaseNotes.map(JSONValue.string) ?? .null,
            "checked_at": checkedAt.map { .string(UpdateChecker.formatISO8601($0)) } ?? .null,
            "update_command": .string(updateCommand),
        ]
        if let err = lastError { dict["last_error"] = .string(err) }
        return .object(dict)
    }
}

/// Pure Foundation, zero-AppKit, zero-telemetry update checker storing state in SQLite `kv_meta`.
public enum UpdateChecker {
    public static let metaKey = "update_check_state_v1"
    public static let defaultUpdateCommand = "gdd update --apply"
    public static let errorBackoffSeconds: Double = 3_600.0
    public static let requestTimeoutSeconds: TimeInterval = 4.0
    private static let maxResponseBytes = 256 * 1024
    private static let rawGitHubHost = "raw.githubusercontent.com"
    private static let githubAPIHost = "api.github.com"
    private static let allowedHosts: Set<String> = [rawGitHubHost, githubAPIHost]
    private static let inFlightDBPaths = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private static let backgroundFetchersByDBPath =
        OSAllocatedUnfairLock<[String: UpdateHTTPFetcher]>(initialState: [:])

    public static func validateRepo(_ raw: String) -> String? {
        guard !raw.contains("\0"), !raw.contains("\n"), !raw.contains("\r") else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3, trimmed.count <= 200,
            !trimmed.contains(where: { $0.isWhitespace })
        else { return nil }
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

    /// Pure local zero-network read (<0.2ms) for `HookEngine`, MCP `inspect`, `gdd doctor`, and `gdd version`.
    public static func cachedStatus(
        ledger: LedgerStore?, config: UpdateCheckConfig,
        currentVersion: String = Tools.version, now: Double = Date().timeIntervalSince1970
    ) -> UpdateStatusSnapshot {
        _ = now
        let validRepo = validateRepo(config.repo) ?? UpdateCheckConfig.defaultRepo
        let cleanCurrent = SemVer.parse(currentVersion)?.normalizedString ?? currentVersion
        let state = loadState(ledger: ledger)
        let curSem = SemVer.parse(cleanCurrent)
        let latSem = state?.latestVersion.flatMap(SemVer.parse)
        let cleanLatest = latSem?.normalizedString ?? state?.latestVersion
        let isNewer = (curSem != nil && latSem != nil) ? (latSem! > curSem!) : false
        let skipped = (latSem != nil) ? isVersionSkipped(latSem!, skippedVersion: config.skippedVersion) : false
        let fallbackURL = buildHTTPSURL(host: "github.com", path: "/\(validRepo)")?.absoluteString ?? ""
        return UpdateStatusSnapshot(
            enabled: config.enabled, updateAvailable: isNewer && !skipped, isSkipped: skipped,
            repo: validRepo, currentVersion: cleanCurrent,
            releaseURL: sanitizeHTTPSURL(state?.releaseURL) ?? fallbackURL,
            updateCommand: defaultUpdateCommand, latestVersion: cleanLatest,
            skippedVersion: config.skippedVersion.map { SemVer.parse($0)?.normalizedString ?? $0 },
            releaseNotes: state?.releaseNotes, lastError: state?.lastError,
            lastNotifiedVersion: state?.lastNotifiedVersion,
            checkedAt: (state?.checkedAt ?? 0) > 0 ? state?.checkedAt : nil,
            lastNotifiedAt: state?.lastNotifiedAt
        )
    }

    public static func isCheckDue(
        ledger: LedgerStore?, config: UpdateCheckConfig, now: Double = Date().timeIntervalSince1970
    ) -> Bool {
        guard config.enabled else { return false }
        guard let state = loadState(ledger: ledger), state.checkedAt > 0 else { return true }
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
        let cleanCurrent = SemVer.parse(currentVersion)?.normalizedString ?? currentVersion
        let prior = loadState(ledger: ledger)
        let outcome = await probeRemote(
            repo: config.repo, currentVersion: cleanCurrent,
            includeReleaseNotes: includeReleaseNotes, cachedState: prior,
            fetcher: fetcher ?? defaultHTTPFetcher
        )
        let latestPersisted = loadState(ledger: ledger) ?? prior
        var next = UpdateCheckState(
            currentVersion: cleanCurrent, latestVersion: latestPersisted?.latestVersion,
            releaseURL: latestPersisted?.releaseURL, releaseNotes: latestPersisted?.releaseNotes,
            checkedAt: now, lastError: nil, lastNotifiedAt: latestPersisted?.lastNotifiedAt,
            lastNotifiedVersion: latestPersisted?.lastNotifiedVersion
        )
        switch outcome {
        case .success(let ver, let url, let notes):
            (next.latestVersion, next.releaseURL, next.releaseNotes, next.lastError) = (ver, url, notes, nil)
        case .failure(let errMsg):
            next.lastError = Security.scrubSecrets(String(errMsg.prefix(200)))
        }
        saveState(next, ledger: ledger)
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
        stateDir: URL?, latestVersion: String, currentVersion: String = Tools.version, now: Double
    ) -> Bool {
        guard let writer = LedgerStore.openForHookWrite(stateDir: stateDir, busyTimeoutMs: 50) else { return false }
        var st =
            loadState(ledger: writer)
            ?? UpdateCheckState(currentVersion: currentVersion, latestVersion: latestVersion)
        st.lastNotifiedAt = now
        st.lastNotifiedVersion = latestVersion
        saveState(st, ledger: writer)
        return true
    }

    internal static func withBackgroundFetcherForTesting<T>(
        databaseURL: URL, _ fetcher: @escaping UpdateHTTPFetcher, _ body: () async throws -> T
    ) async rethrows -> T {
        let dbKey = databaseURL.path
        backgroundFetchersByDBPath.withLock { $0[dbKey] = fetcher }
        defer { _ = backgroundFetchersByDBPath.withLock { $0.removeValue(forKey: dbKey) } }
        return try await body()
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
        let claimed = inFlightDBPaths.withLock { set -> Bool in
            if set.contains(dbKey) { return false }
            set.insert(dbKey)
            return true
        }
        guard claimed else { return }
        Task.detached(priority: .utility) {
            defer { _ = inFlightDBPaths.withLock { $0.remove(dbKey) } }
            _ = await checkIfDue(ledger: ledger, config: config, currentVersion: Tools.version, force: false, now: now)
        }
    }

    private static func isRunningUnderUnitTests(environment: [String: String]) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil { return true }
        let proc = ProcessInfo.processInfo.processName.lowercased()
        return proc.contains("xctest") || proc.contains("swiftpm-testing-helper")
    }

    public static func defaultHTTPFetcher(url: URL, headers: [String: String]) async throws -> UpdateHTTPResponse {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), allowedHosts.contains(host) else {
            throw CommandParseError.invalidInput("Blocked disallowed update check URL host.")
        }
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = requestTimeoutSeconds
        sessionCfg.timeoutIntervalForResource = requestTimeoutSeconds
        sessionCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionCfg.httpShouldSetCookies = false
        sessionCfg.httpCookieAcceptPolicy = .never
        sessionCfg.urlCache = nil
        sessionCfg.urlCredentialStorage = nil
        let session = URLSession(configuration: sessionCfg)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeoutSeconds)
        req.httpMethod = "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let capped = data.count > maxResponseBytes ? Data(data.prefix(maxResponseBytes)) : data
        return UpdateHTTPResponse(statusCode: code, body: capped)
    }

    private static func buildHTTPSURL(host: String, path: String) -> URL? {
        var comps = URLComponents()
        (comps.scheme, comps.host, comps.path) = ("https", host, path)
        return comps.url
    }

    private enum ProbeOutcome {
        case success(version: String, releaseURL: String, releaseNotes: String?)
        case failure(String)
    }

    private static func probeRemote(
        repo: String, currentVersion: String, includeReleaseNotes: Bool,
        cachedState: UpdateCheckState?, fetcher: UpdateHTTPFetcher
    ) async -> ProbeOutcome {
        guard let validRepo = validateRepo(repo),
            let rawURL = buildHTTPSURL(host: rawGitHubHost, path: "/\(validRepo)/main/plugin.json"),
            let apiURL = buildHTTPSURL(host: githubAPIHost, path: "/repos/\(validRepo)/releases/latest"),
            let repoURL = buildHTTPSURL(host: "github.com", path: "/\(validRepo)")?.absoluteString,
            let relFallbackURL = buildHTTPSURL(host: "github.com", path: "/\(validRepo)/releases")?.absoluteString
        else { return .failure("Invalid GitHub repository format '\(repo)'. Expected 'owner/repo'.") }
        let ua = userAgent(currentVersion: currentVersion)
        let apiHeaders = ["User-Agent": ua, "Accept": "application/vnd.github+json"]
        var primaryFailureReason = "Primary plugin.json check failed."

        do {
            let primaryResp = try await fetcher(rawURL, ["User-Agent": ua])
            if primaryResp.statusCode == 200,
                let json = try? JSONDecoder().decode(JSONValue.self, from: primaryResp.body),
                let rawVer = json["version"]?.stringValue,
                let primarySem = SemVer.parse(rawVer)
            {
                var (finalSem, finalURL, finalNotes) = (
                    primarySem, sanitizeHTTPSURL(json["homepage"]?.stringValue) ?? repoURL, String?.none
                )
                if let cached = cachedState, cached.latestVersion.flatMap(SemVer.parse) == primarySem {
                    finalNotes = cached.releaseNotes
                    if let cachedURL = sanitizeHTTPSURL(cached.releaseURL), cachedURL.contains("/releases") {
                        finalURL = cachedURL
                    }
                }
                if includeReleaseNotes,
                    let relResp = try? await fetcher(apiURL, apiHeaders), relResp.statusCode == 200,
                    let relJSON = try? JSONDecoder().decode(JSONValue.self, from: relResp.body),
                    let tagSem = relJSON["tag_name"]?.stringValue.flatMap(SemVer.parse), tagSem >= primarySem
                {
                    finalSem = tagSem
                    finalURL = sanitizeHTTPSURL(relJSON["html_url"]?.stringValue) ?? relFallbackURL
                    finalNotes = summarizeReleaseNotes(relJSON["body"]?.stringValue) ?? finalNotes
                }
                return .success(version: finalSem.normalizedString, releaseURL: finalURL, releaseNotes: finalNotes)
            }
            primaryFailureReason = "Primary plugin.json HTTP \(primaryResp.statusCode) or invalid version."
        } catch { primaryFailureReason = error.localizedDescription }

        do {
            let relResp = try await fetcher(apiURL, apiHeaders)
            if relResp.statusCode == 200,
                let relJSON = try? JSONDecoder().decode(JSONValue.self, from: relResp.body),
                let tagSem = relJSON["tag_name"]?.stringValue.flatMap(SemVer.parse)
            {
                let url = sanitizeHTTPSURL(relJSON["html_url"]?.stringValue) ?? relFallbackURL
                return .success(
                    version: tagSem.normalizedString, releaseURL: url,
                    releaseNotes: summarizeReleaseNotes(relJSON["body"]?.stringValue))
            }
            return .failure("\(primaryFailureReason) Fallback releases/latest HTTP \(relResp.statusCode).")
        } catch { return .failure("\(primaryFailureReason) Fallback error: \(error.localizedDescription)") }
    }

    internal static func sanitizeHTTPSURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
            let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
            let host = url.host, !host.isEmpty
        else { return nil }
        return trimmed
    }

    public static func summarizeReleaseNotes(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let scrubbed = Security.scrubSecrets(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scrubbed.isEmpty else { return nil }
        let compact = scrubbed.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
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
