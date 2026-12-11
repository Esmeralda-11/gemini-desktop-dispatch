@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

/// Zero-UI macOS bookmark reader for `com.google.GeminiMacOS` authorized Task-mode folders.
public enum BookmarkReader {
    public static let geminiBundleIdentifier = "com.google.GeminiMacOS"
    private static let bookmarkKeySuffix = "_connected_folders_bookmarks"
    private static let bookmarkMagic: [UInt8] = [0x62, 0x6F, 0x6F, 0x6B]
    private static let liveCacheTTLNanoseconds: UInt64 = 3_000_000_000
    private struct LiveFolderCache: Sendable {
        var fetchedAtUptimeNs: UInt64 = 0
        var plistMtime: TimeInterval?
        var accountConfigMtime: TimeInterval?
        var entries: [AuthorizedFolderEntry] = []
        var valid = false
    }
    private static let liveCache = OSAllocatedUnfairLock<LiveFolderCache>(initialState: LiveFolderCache())

    public static func invalidateLiveCache() {
        liveCache.withLock {
            $0.valid = false
            $0.entries = []
        }
    }

    public enum AliasSource: String, Sendable, Equatable {
        case accountConfig, chatStoreMtime, authMtime, plistKeys, defaultFallback
    }

    private static func defaultLiveCacheMtimes() -> (plist: TimeInterval?, accountConfig: TimeInterval?) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let plistURL = home.appendingPathComponent("Library/Preferences/\(geminiBundleIdentifier).plist")
        let acctURL = home.appendingPathComponent(
            "Library/Application Support/\(geminiBundleIdentifier)/account_config")
        let plistMtime = (try? plistURL.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate?.timeIntervalSince1970
        let acctMtime = (try? acctURL.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate?.timeIntervalSince1970
        return (plistMtime, acctMtime)
    }

    public static func readAuthorizedFolders(
        plistURL: URL? = nil, appSupportDir: URL? = nil, cachesDir: URL? = nil, requireExistingDirectory: Bool = true
    ) -> [AuthorizedFolderEntry] {
        if let plistURL {
            return resolveFromPlist(
                at: plistURL, fallbackAlias: nil, appSupportDir: appSupportDir, cachesDir: cachesDir,
                requireExistingDirectory: requireExistingDirectory)
        }
        let useLiveCache = (appSupportDir == nil && cachesDir == nil && requireExistingDirectory)
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let curMtimes: (plist: TimeInterval?, accountConfig: TimeInterval?) =
            useLiveCache ? defaultLiveCacheMtimes() : (nil, nil)
        if useLiveCache,
            let cached = liveCache.withLock({ c -> [AuthorizedFolderEntry]? in
                guard c.valid, nowNs >= c.fetchedAtUptimeNs,
                    (nowNs - c.fetchedAtUptimeNs) < liveCacheTTLNanoseconds,
                    c.plistMtime == curMtimes.plist,
                    c.accountConfigMtime == curMtimes.accountConfig
                else { return nil }
                return c.entries
            })
        {
            return cached
        }
        let (alias, source) = detectActiveUserAlias(plistDict: nil, appSupportDir: appSupportDir, cachesDir: cachesDir)
        let bundleID = geminiBundleIdentifier as CFString
        CFPreferencesAppSynchronize(bundleID)
        let resolved: [AuthorizedFolderEntry]
        if let dict = CFPreferencesCopyAppValue("\(alias)\(bookmarkKeySuffix)" as CFString, bundleID) as? [String: Any]
        {
            resolved = decodeBookmarkDictionary(dict, requireExistingDirectory: requireExistingDirectory)
        } else if let keys =
            (CFPreferencesCopyKeyList(bundleID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String])?.filter(
                { extractBookmarkKeyAlias($0) != nil }), !keys.isEmpty
        {
            if source == .defaultFallback,
                let best = bestRankedBookmarkEntry(
                    keys: keys, lookup: { CFPreferencesCopyAppValue($0 as CFString, bundleID) as? [String: Any] })
            {
                resolved = decodeBookmarkDictionary(best.dict, requireExistingDirectory: requireExistingDirectory)
            } else {
                resolved = []
            }
        } else {
            let defaultPlist = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Preferences/\(geminiBundleIdentifier).plist")
            resolved = resolveFromPlist(
                at: defaultPlist, fallbackAlias: source == .defaultFallback ? nil : alias, appSupportDir: appSupportDir,
                cachesDir: cachesDir, requireExistingDirectory: requireExistingDirectory)
        }
        if useLiveCache {
            liveCache.withLock {
                $0.fetchedAtUptimeNs = nowNs
                $0.plistMtime = curMtimes.plist
                $0.accountConfigMtime = curMtimes.accountConfig
                $0.entries = resolved
                $0.valid = true
            }
        }
        return resolved
    }

    public static func parseAccountConfigActiveAlias(_ raw: Data) -> String? {
        let bytes = [UInt8](raw)
        var pos = 0
        func nextVarint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while pos < bytes.count, shift <= 63 {
                let b = bytes[pos]
                pos += 1
                value |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return value }
                shift += 7
            }
            return nil
        }
        while pos < bytes.count, let tag = nextVarint() {
            switch tag & 0x7 {
            case 0:
                guard nextVarint() != nil else { return nil }
            case 1, 5:
                let step = (tag & 0x7) == 1 ? 8 : 4
                guard pos + step <= bytes.count else { return nil }
                pos += step
            case 2:
                guard let len64 = nextVarint(), len64 <= UInt64(bytes.count - pos) else { return nil }
                let end = pos + Int(len64)
                defer { pos = end }
                if (tag >> 3) == 4,
                    let cand = String(bytes: bytes[pos..<end], encoding: .utf8)?.trimmingCharacters(
                        in: .whitespacesAndNewlines), isValidUserAlias(cand)
                {
                    return cand
                }
            default:
                return nil
            }
        }
        return nil
    }

    public static func detectActiveUserAlias(
        plistDict: [String: Any]? = nil, appSupportDir: URL? = nil, cachesDir: URL? = nil
    ) -> (alias: String, source: AliasSource) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let appSupport =
            appSupportDir ?? home.appendingPathComponent("Library/Application Support/\(geminiBundleIdentifier)")
        let caches = cachesDir ?? home.appendingPathComponent("Library/Caches/\(geminiBundleIdentifier)/Gemini")
        if let raw = try? Data(contentsOf: appSupport.appendingPathComponent("account_config")),
            let alias = parseAccountConfigActiveAlias(raw)
        {
            return (alias, .accountConfig)
        }
        if let alias = newestModifiedUserAlias(
            in: caches, fileNames: ["ChatInfo2.store-wal", "ChatInfo2.store", "ChatInfo2.store-shm"])
        {
            return (alias, .chatStoreMtime)
        }
        if let alias = newestModifiedUserAlias(in: appSupport.appendingPathComponent("Data"), fileNames: ["auth"]) {
            return (alias, .authMtime)
        }
        if let plistDict,
            let best = bestRankedBookmarkEntry(keys: Array(plistDict.keys), lookup: { plistDict[$0] as? [String: Any] })
        {
            return (best.alias, .plistKeys)
        }
        return ("user1", .defaultFallback)
    }

    public static func decodeBookmarkPath(_ data: Data) -> String? {
        guard data.count >= 16, data.prefix(4).elementsEqual(Self.bookmarkMagic) else { return nil }
        let cfPath =
            CFURLCreateResourcePropertyForKeyFromBookmarkData(kCFAllocatorDefault, kCFURLPathKey, data as CFData)?
            .takeRetainedValue() as? String
        if let hit = [cfPath, URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data)?.path].compactMap({ $0 })
            .first(where: { $0.hasPrefix("/") })
        {
            return hit
        }
        var isStale = false
        let resolved = try? URL(
            resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil,
            bookmarkDataIsStale: &isStale)
        return (resolved?.path).flatMap { $0.hasPrefix("/") ? $0 : nil }
    }

    public static func normalizePath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let standardized = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
        var out = standardized
        var current = URL(fileURLWithPath: standardized)
        var missingTail: [String] = []
        while true {
            if let ptr = current.path.withCString({ Darwin.realpath($0, nil) }) {
                defer { Darwin.free(ptr) }
                let base = String(cString: ptr)
                out =
                    missingTail.isEmpty
                    ? base
                    : missingTail.reversed().reduce(URL(fileURLWithPath: base)) { $0.appendingPathComponent($1) }
                        .standardizedFileURL.path
                break
            }
            let comp = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if current.path == "/" || comp.isEmpty || comp == "/" || parent.path == current.path { break }
            missingTail.append(comp)
            current = parent
        }
        while out.count > 1 && out.hasSuffix("/") { out.removeLast() }
        return out
    }

    public static func matchAuthorizedFolder(_ requestedFolder: String, in authorizedFolders: [AuthorizedFolderEntry])
        -> AuthorizedFolderEntry?
    {
        let trimmed = requestedFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isExplicitPath(trimmed, allowSingleDot: true) else { return nil }
        let targetNorm = normalizePath(trimmed).lowercased()
        return targetNorm.isEmpty ? nil : authorizedFolders.first { normalizePath($0.path).lowercased() == targetNorm }
    }

    public static func validateAuthorizedFolder(_ requestedFolder: String, authorizedFolders: [AuthorizedFolderEntry])
        throws -> AuthorizedFolderEntry
    {
        let trimmed = requestedFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DriverError.unauthorizedFolder("Requested folder path is empty.") }
        if let matched = matchAuthorizedFolder(trimmed, in: authorizedFolders) {
            return AuthorizedFolderEntry(path: normalizePath(matched.path), name: matched.name)
        }
        let slotFolders = authorizedFolders.filter { Security.isIsolatedSlotPath($0.path) }
        let hiddenCount = authorizedFolders.count - slotFolders.count
        let slotText = slotFolders.map { "\($0.name) (\($0.path))" }.joined(separator: ", ")
        let hiddenText =
            hiddenCount > 0
            ? "\(hiddenCount) other authorized folder(s) omitted for privacy; run 'gdd doctor --list-folders --include-private-folders' to inspect locally"
            : ""
        let availSummary =
            authorizedFolders.isEmpty ? "none" : [slotText, hiddenText].filter { !$0.isEmpty }.joined(separator: "; ")
        let normTarget = normalizePath(trimmed).lowercased()
        let parent =
            isExplicitPath(trimmed, allowSingleDot: false)
            ? authorizedFolders.first {
                let pNorm = normalizePath($0.path).lowercased()
                return normTarget.hasPrefix(pNorm == "/" ? "/" : (pNorm + "/"))
            } : nil
        let parentHint =
            parent.map {
                Security.isIsolatedSlotPath($0.path)
                    ? " Hint: path is inside authorized folder '\($0.path)'; mount that parent folder and reference the subpath in your prompt."
                    : " Hint: path is inside authorized folder (private path omitted for privacy); mount that parent folder and reference the subpath in your prompt."
            } ?? ""
        throw DriverError.unauthorizedFolder(
            "Folder '\(trimmed)' is not authorized in Gemini.app (exact normalized path match required; basename match is forbidden). Authorized slots/folders: \(availSummary).\(parentHint) Authorize it once via Gemini.app Task mode -> Folder -> Add new folder."
        )
    }

    internal static func isValidUserAlias(_ value: String) -> Bool {
        let digits = value.dropFirst(4)
        return value.hasPrefix("user") && !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    internal static func extractUserNumber(from alias: String) -> Int? {
        isValidUserAlias(alias) ? Int(alias.dropFirst(4)) : nil
    }

    internal static func extractBookmarkKeyAlias(_ key: String) -> String? {
        let prefix = String(key.dropLast(bookmarkKeySuffix.count))
        return key.hasSuffix(bookmarkKeySuffix) && isValidUserAlias(prefix) ? prefix : nil
    }

    internal static func formatEntries(rawPaths: [String], requireExistingDirectory: Bool) -> [AuthorizedFolderEntry] {
        let fm = FileManager.default
        var seen: Set<String> = []
        return rawPaths.compactMap { raw -> AuthorizedFolderEntry? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var isDir: ObjCBool = false
            guard !trimmed.isEmpty,
                !requireExistingDirectory || (fm.fileExists(atPath: trimmed, isDirectory: &isDir) && isDir.boolValue)
            else { return nil }
            let canonical = normalizePath(trimmed)
            guard !canonical.isEmpty, seen.insert(canonical).inserted else { return nil }
            let last = URL(fileURLWithPath: canonical).lastPathComponent
            return AuthorizedFolderEntry(path: canonical, name: last.isEmpty ? canonical : last)
        }.sorted { ($0.name.lowercased(), $0.path) < ($1.name.lowercased(), $1.path) }
    }

    private static func isExplicitPath(_ path: String, allowSingleDot: Bool) -> Bool {
        path.hasPrefix("/") || path.hasPrefix("~") || path.hasPrefix("./") || path.hasPrefix("../")
            || (allowSingleDot && path == ".")
    }

    private static func newestModifiedUserAlias(in rootDir: URL, fileNames: [String]) -> String? {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil) else { return nil }
        return dirs.compactMap { dir -> ((TimeInterval, Int), String)? in
            var isDir: ObjCBool = false
            let alias = dir.lastPathComponent
            guard let num = extractUserNumber(from: alias), fm.fileExists(atPath: dir.path, isDirectory: &isDir),
                isDir.boolValue,
                let mtime = fileNames.compactMap({
                    ((try? fm.attributesOfItem(atPath: dir.appendingPathComponent($0).path))?[.modificationDate]
                        as? Date)?.timeIntervalSince1970
                }).max()
            else { return nil }
            return ((mtime, num), alias)
        }.max { $0.0 < $1.0 }?.1
    }

    private static func bestRankedBookmarkEntry(keys: [String], lookup: (String) -> [String: Any]?) -> (
        alias: String, dict: [String: Any]
    )? {
        keys.compactMap { key -> ((Int, Int), String, [String: Any])? in
            guard let alias = extractBookmarkKeyAlias(key), let num = extractUserNumber(from: alias),
                let dict = lookup(key)
            else { return nil }
            return ((dict.isEmpty ? 0 : 1, num), alias, dict)
        }.max { $0.0 < $1.0 }.map { ($0.1, $0.2) }
    }

    private static func resolveFromPlist(
        at url: URL, fallbackAlias: String?, appSupportDir: URL?, cachesDir: URL?, requireExistingDirectory: Bool
    ) -> [AuthorizedFolderEntry] {
        guard let data = try? Data(contentsOf: url),
            let plistDict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil))
                as? [String: Any]
        else { return [] }
        let alias =
            fallbackAlias
            ?? detectActiveUserAlias(plistDict: plistDict, appSupportDir: appSupportDir, cachesDir: cachesDir).alias
        return (plistDict["\(alias)\(bookmarkKeySuffix)"] as? [String: Any]).map {
            decodeBookmarkDictionary($0, requireExistingDirectory: requireExistingDirectory)
        } ?? []
    }

    private static func decodeBookmarkDictionary(_ dict: [String: Any], requireExistingDirectory: Bool)
        -> [AuthorizedFolderEntry]
    {
        formatEntries(
            rawPaths: dict.values.compactMap { ($0 as? Data).flatMap(decodeBookmarkPath) },
            requireExistingDirectory: requireExistingDirectory)
    }
}
