@preconcurrency import CoreFoundation
import Foundation
import GDDCore

/// Zero-UI macOS bookmark reader for `com.google.GeminiMacOS` authorized Task-mode folders.
///
/// Determines the active Gemini.app account alias via 4-tier resolution without reading auth secrets:
/// 1. `~/Library/Application Support/com.google.GeminiMacOS/account_config` (protobuf field 4 -> `^user\d+$`)
/// 2. Newest `~/Library/Caches/com.google.GeminiMacOS/Gemini/user*/ChatInfo2.store*` mtime
/// 3. Newest stat-only `~/Library/Application Support/com.google.GeminiMacOS/Data/user*/auth` mtime
/// 4. Fallback scan of `user\d+_connected_folders_bookmarks` keys in preferences/plist
///
/// Decodes security-scoped bookmark `Data` blobs using `CFURLCreateResourcePropertyForKeyFromBookmarkData`
/// and `URL(resolvingBookmarkData:options:[.withoutUI, .withoutMounting], ...)` with zero UI interaction.
public enum BookmarkReader {
    public static let geminiBundleIdentifier = "com.google.GeminiMacOS"
    private static let bookmarkKeySuffix = "_connected_folders_bookmarks"
    private static let bookmarkMagic: [UInt8] = [0x62, 0x6F, 0x6F, 0x6B] // "book"

    public enum AliasSource: String, Sendable, Equatable {
        case accountConfig
        case chatStoreMtime
        case authMtime
        case plistKeys
        case defaultFallback
    }

    // MARK: - Public API

    /// Reads deduplicated authorized folders for the active Gemini.app account using zero-UI CoreFoundation APIs.
    public static func readAuthorizedFolders(
        plistURL: URL? = nil,
        appSupportDir: URL? = nil,
        cachesDir: URL? = nil,
        requireExistingDirectory: Bool = true
    ) -> [AuthorizedFolderEntry] {
        // Explicit disk plist override (primarily for deterministic offline unit tests).
        if let plistURL {
            guard let plistDict = loadPlistDictionary(at: plistURL) else {
                return []
            }
            let (alias, _) = detectActiveUserAlias(
                plistDict: plistDict,
                appSupportDir: appSupportDir,
                cachesDir: cachesDir
            )
            guard let bookmarkDict = plistDict["\(alias)\(bookmarkKeySuffix)"] as? [String: Any] else {
                return []
            }
            return decodeBookmarkDictionary(bookmarkDict, requireExistingDirectory: requireExistingDirectory)
        }

        // Tier 1-3 active account resolution before querying cfprefsd.
        let (alias, source) = detectActiveUserAlias(
            plistDict: nil,
            appSupportDir: appSupportDir,
            cachesDir: cachesDir
        )
        let bundleID = geminiBundleIdentifier as CFString
        CFPreferencesAppSynchronize(bundleID)

        // 1. Live cfprefsd lookup for the active user's bookmark dictionary.
        let primaryKey = "\(alias)\(bookmarkKeySuffix)" as CFString
        if let rawPref = CFPreferencesCopyAppValue(primaryKey, bundleID),
           let bookmarkDict = rawPref as? [String: Any] {
            return decodeBookmarkDictionary(bookmarkDict, requireExistingDirectory: requireExistingDirectory)
        }

        // 2. Fallback scan of all `user\d+_connected_folders_bookmarks` keys in cfprefsd.
        if let keyList = CFPreferencesCopyKeyList(
            bundleID,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? [String] {
            let matchingKeys = keyList.filter { extractBookmarkKeyAlias($0) != nil }
            if !matchingKeys.isEmpty {
                if source != .defaultFallback {
                    // Active account was resolved authoritatively, and preferences exist for other accounts;
                    // this active account simply has zero authorized folders.
                    return []
                }
                if let bestDict = selectBestPreferenceBookmarkDict(keys: matchingKeys, bundleID: bundleID) {
                    return decodeBookmarkDictionary(bestDict, requireExistingDirectory: requireExistingDirectory)
                }
            }
        }

        // 3. Disk plist fallback (`~/Library/Preferences/com.google.GeminiMacOS.plist`).
        let defaultPlistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(geminiBundleIdentifier).plist")
        guard let plistDict = loadPlistDictionary(at: defaultPlistURL) else {
            return []
        }

        let resolvedAlias: String
        if source == .defaultFallback {
            resolvedAlias = detectActiveUserAlias(
                plistDict: plistDict,
                appSupportDir: appSupportDir,
                cachesDir: cachesDir
            ).alias
        } else {
            resolvedAlias = alias
        }

        guard let bookmarkDict = plistDict["\(resolvedAlias)\(bookmarkKeySuffix)"] as? [String: Any] else {
            return []
        }
        return decodeBookmarkDictionary(bookmarkDict, requireExistingDirectory: requireExistingDirectory)
    }

    /// Parses `AccountManagerConfig.active_user_alias` (protobuf field 4, wire type 2).
    /// Strictly validates `^user\d+$` and ignores all other fields.
    public static func parseAccountConfigActiveAlias(_ raw: Data) -> String? {
        let bytes = [UInt8](raw)
        var pos = 0
        let count = bytes.count

        while pos < count {
            guard let tag = readVarint(bytes, pos: &pos) else { break }
            let fieldNum = tag >> 3
            let wireType = tag & 0x7

            switch wireType {
            case 0: // varint
                guard readVarint(bytes, pos: &pos) != nil else { return nil }
            case 1: // 64-bit fixed
                guard pos + 8 <= count else { return nil }
                pos += 8
            case 2: // length-delimited
                guard let len64 = readVarint(bytes, pos: &pos) else { return nil }
                guard len64 <= UInt64(count - pos) else { return nil }
                let len = Int(len64)
                let slice = bytes[pos..<(pos + len)]
                pos += len
                if fieldNum == 4 {
                    if let cand = String(bytes: slice, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       isValidUserAlias(cand) {
                        return cand
                    }
                }
            case 5: // 32-bit fixed
                guard pos + 4 <= count else { return nil }
                pos += 4
            default:
                return nil
            }
        }
        return nil
    }

    /// Resolves the active Gemini.app user alias via 4-tier fallback without reading auth file contents.
    public static func detectActiveUserAlias(
        plistDict: [String: Any]? = nil,
        appSupportDir: URL? = nil,
        cachesDir: URL? = nil
    ) -> (alias: String, source: AliasSource) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let appSupport = appSupportDir
            ?? home.appendingPathComponent("Library/Application Support/\(geminiBundleIdentifier)")
        let caches = cachesDir
            ?? home.appendingPathComponent("Library/Caches/\(geminiBundleIdentifier)/Gemini")

        // Tier 1: authoritative protobuf `account_config` field 4.
        let accountConfigURL = appSupport.appendingPathComponent("account_config")
        if let raw = try? Data(contentsOf: accountConfigURL),
           let alias = parseAccountConfigActiveAlias(raw) {
            return (alias, .accountConfig)
        }

        // Tier 2: newest `Caches/com.google.GeminiMacOS/Gemini/user*/ChatInfo2.store*` mtime.
        if let children = try? fm.contentsOfDirectory(at: caches, includingPropertiesForKeys: [.isDirectoryKey]) {
            var candidates: [(mtime: TimeInterval, userNum: Int, alias: String)] = []
            let storeNames = ["ChatInfo2.store-wal", "ChatInfo2.store", "ChatInfo2.store-shm"]
            for child in children {
                let name = child.lastPathComponent
                guard let userNum = extractUserNumber(from: name) else { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
                for storeName in storeNames {
                    let storeURL = child.appendingPathComponent(storeName)
                    if let attrs = try? fm.attributesOfItem(atPath: storeURL.path),
                       let mtime = attrs[.modificationDate] as? Date {
                        candidates.append((mtime.timeIntervalSince1970, userNum, name))
                    }
                }
            }
            if let best = candidates.max(by: { lhs, rhs in
                if lhs.mtime != rhs.mtime { return lhs.mtime < rhs.mtime }
                return lhs.userNum < rhs.userNum
            }) {
                return (best.alias, .chatStoreMtime)
            }
        }

        // Tier 3: newest stat-only `Application Support/com.google.GeminiMacOS/Data/user*/auth` mtime.
        let dataDir = appSupport.appendingPathComponent("Data")
        if let children = try? fm.contentsOfDirectory(at: dataDir, includingPropertiesForKeys: [.isDirectoryKey]) {
            var candidates: [(mtime: TimeInterval, userNum: Int, alias: String)] = []
            for child in children {
                let name = child.lastPathComponent
                guard let userNum = extractUserNumber(from: name) else { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let authURL = child.appendingPathComponent("auth")
                if let attrs = try? fm.attributesOfItem(atPath: authURL.path),
                   let mtime = attrs[.modificationDate] as? Date {
                    candidates.append((mtime.timeIntervalSince1970, userNum, name))
                }
            }
            if let best = candidates.max(by: { lhs, rhs in
                if lhs.mtime != rhs.mtime { return lhs.mtime < rhs.mtime }
                return lhs.userNum < rhs.userNum
            }) {
                return (best.alias, .authMtime)
            }
        }

        // Tier 4: scan `user\d+_connected_folders_bookmarks` keys in plist dictionary.
        if let plistDict {
            var candidates: [(hasItems: Int, userNum: Int, alias: String)] = []
            for (key, value) in plistDict {
                guard let alias = extractBookmarkKeyAlias(key),
                      let userNum = extractUserNumber(from: alias),
                      let dict = value as? [String: Any] else {
                    continue
                }
                candidates.append((dict.isEmpty ? 0 : 1, userNum, alias))
            }
            if let best = candidates.max(by: { lhs, rhs in
                if lhs.hasItems != rhs.hasItems { return lhs.hasItems < rhs.hasItems }
                return lhs.userNum < rhs.userNum
            }) {
                return (best.alias, .plistKeys)
            }
        }

        return ("user1", .defaultFallback)
    }

    /// Decodes a macOS security-scoped bookmark `Data` blob into a POSIX path with zero UI and zero mounting.
    public static func decodeBookmarkPath(_ data: Data) -> String? {
        // Modern macOS URL/security-scoped bookmarks begin with the 4-byte ASCII signature "book".
        // Rejecting short/non-"book" blobs prevents Foundation/Alias fallback from resolving junk bytes to "/".
        guard data.count >= 16, data.prefix(4).elementsEqual(Self.bookmarkMagic) else {
            return nil
        }

        // Primary: CoreFoundation bookmark property extraction (does not consume sandbox extensions).
        if let unmanaged = CFURLCreateResourcePropertyForKeyFromBookmarkData(
            kCFAllocatorDefault,
            kCFURLPathKey,
            data as CFData
        ) {
            let value = unmanaged.takeRetainedValue()
            if let path = value as? String, path.hasPrefix("/") {
                return path
            }
        }

        // Secondary: Foundation resource values wrapper.
        if let values = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data),
           let path = values.path, path.hasPrefix("/") {
            return path
        }

        // Tertiary: zero-UI, zero-mount URL bookmark resolution.
        var isStale = false
        if let resolved = try? URL(
            resolvingBookmarkData: data,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            let path = resolved.path
            if path.hasPrefix("/") {
                return path
            }
        }
        return nil
    }

    /// Canonicalizes a POSIX path (expands `~`, resolves symlinks/case via longest existing ancestor, strips trailing `/`).
    public static func normalizePath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path

        if let resolved = resolveRealPath(standardized) {
            return stripTrailingSlash(resolved)
        }

        var current = URL(fileURLWithPath: standardized)
        var missingTail: [String] = []
        while current.path != "/" && !current.path.isEmpty {
            let component = current.lastPathComponent
            if component.isEmpty || component == "/" { break }
            missingTail.append(component)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
            if let resolvedParent = resolveRealPath(current.path) {
                var rebuilt = URL(fileURLWithPath: resolvedParent)
                for comp in missingTail.reversed() {
                    rebuilt.appendPathComponent(comp)
                }
                return stripTrailingSlash(rebuilt.standardizedFileURL.path)
            }
        }
        return stripTrailingSlash(standardized)
    }

    /// Exact normalized path match against authorized folders. NEVER matches by basename alone.
    public static func matchAuthorizedFolder(
        _ requestedFolder: String,
        in authorizedFolders: [AuthorizedFolderEntry]
    ) -> AuthorizedFolderEntry? {
        let trimmed = requestedFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Reject bare folder basenames (must be an explicit path starting with `/`, `~`, `./`, `../`, or `.`).
        guard trimmed.hasPrefix("/")
            || trimmed.hasPrefix("~")
            || trimmed.hasPrefix("./")
            || trimmed.hasPrefix("../")
            || trimmed == "." else {
            return nil
        }
        let targetNorm = normalizePath(trimmed).lowercased()
        guard !targetNorm.isEmpty else { return nil }
        return authorizedFolders.first { normalizePath($0.path).lowercased() == targetNorm }
    }

    /// Pre-validates `requestedFolder` against `authorizedFolders` via normalized exact path comparison.
    /// Throws `DriverError.unauthorizedFolder` immediately if unauthorized.
    public static func validateAuthorizedFolder(
        _ requestedFolder: String,
        authorizedFolders: [AuthorizedFolderEntry]
    ) throws -> AuthorizedFolderEntry {
        let trimmed = requestedFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DriverError.unauthorizedFolder("Requested folder path is empty.")
        }

        if let matched = matchAuthorizedFolder(trimmed, in: authorizedFolders) {
            return AuthorizedFolderEntry(path: normalizePath(matched.path), name: matched.name)
        }

        // Privacy guard: only display isolated slot paths in error messages; omit personal authorized paths
        // (callers can still inspect the full list explicitly via `gdd doctor --list-folders`).
        let slotFolders = authorizedFolders.filter { isIsolatedSlotPath($0.path) }
        let hiddenCount = authorizedFolders.count - slotFolders.count
        let availSummary: String
        if authorizedFolders.isEmpty {
            availSummary = "none"
        } else {
            var parts: [String] = []
            if !slotFolders.isEmpty {
                parts.append(slotFolders.map { "\($0.name) (\($0.path))" }.joined(separator: ", "))
            }
            if hiddenCount > 0 {
                parts.append("\(hiddenCount) other authorized folder(s) omitted for privacy; run 'gdd doctor --list-folders' to inspect")
            }
            availSummary = parts.joined(separator: "; ")
        }

        var parentHint = ""
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") {
            let normTarget = normalizePath(trimmed).lowercased()
            if let parent = authorizedFolders.first(where: { entry in
                let pNorm = normalizePath(entry.path).lowercased()
                let prefix = pNorm == "/" ? "/" : (pNorm + "/")
                return normTarget.hasPrefix(prefix)
            }) {
                parentHint = " Hint: path is inside authorized folder '\(parent.path)'; mount that parent folder and reference the subpath in your prompt."
            }
        }

        throw DriverError.unauthorizedFolder(
            "Folder '\(trimmed)' is not authorized in Gemini.app (exact normalized path match required; basename match is forbidden). Authorized slots/folders: \(availSummary).\(parentHint) Authorize it once via Gemini.app Task mode -> Folder -> Add new folder."
        )
    }

    private static func isIsolatedSlotPath(_ rawPath: String) -> Bool {
        let lower = normalizePath(rawPath).lowercased()
        return lower.contains("/gemini-slots/slot-")
    }

    // MARK: - Private Helpers

    internal static func isValidUserAlias(_ value: String) -> Bool {
        guard value.hasPrefix("user") else { return false }
        let digits = value.dropFirst(4)
        return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    internal static func extractUserNumber(from alias: String) -> Int? {
        guard isValidUserAlias(alias) else { return nil }
        return Int(alias.dropFirst(4))
    }

    internal static func extractBookmarkKeyAlias(_ key: String) -> String? {
        guard key.hasSuffix(bookmarkKeySuffix) else { return nil }
        let prefix = String(key.dropLast(bookmarkKeySuffix.count))
        return isValidUserAlias(prefix) ? prefix : nil
    }

    private static func selectBestPreferenceBookmarkDict(
        keys: [String],
        bundleID: CFString
    ) -> [String: Any]? {
        var candidates: [(hasItems: Int, userNum: Int, dict: [String: Any])] = []
        for key in keys {
            guard let alias = extractBookmarkKeyAlias(key),
                  let userNum = extractUserNumber(from: alias),
                  let rawPref = CFPreferencesCopyAppValue(key as CFString, bundleID),
                  let dict = rawPref as? [String: Any] else {
                continue
            }
            candidates.append((dict.isEmpty ? 0 : 1, userNum, dict))
        }
        return candidates.max(by: { lhs, rhs in
            if lhs.hasItems != rhs.hasItems { return lhs.hasItems < rhs.hasItems }
            return lhs.userNum < rhs.userNum
        })?.dict
    }

    private static func loadPlistDictionary(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any] else {
            return nil
        }
        return dict
    }

    private static func decodeBookmarkDictionary(
        _ dict: [String: Any],
        requireExistingDirectory: Bool
    ) -> [AuthorizedFolderEntry] {
        var rawPaths: [String] = []
        rawPaths.reserveCapacity(dict.count)
        for value in dict.values {
            if let blob = value as? Data, let decoded = decodeBookmarkPath(blob) {
                rawPaths.append(decoded)
            }
        }
        return formatEntries(rawPaths: rawPaths, requireExistingDirectory: requireExistingDirectory)
    }

    internal static func formatEntries(
        rawPaths: [String],
        requireExistingDirectory: Bool
    ) -> [AuthorizedFolderEntry] {
        let fm = FileManager.default
        var seen: Set<String> = []
        var entries: [AuthorizedFolderEntry] = []

        for raw in rawPaths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if requireExistingDirectory {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: trimmed, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
            }
            let canonical = normalizePath(trimmed)
            guard !canonical.isEmpty, seen.insert(canonical).inserted else { continue }
            let last = URL(fileURLWithPath: canonical).lastPathComponent
            let name = last.isEmpty ? canonical : last
            entries.append(AuthorizedFolderEntry(path: canonical, name: name))
        }

        entries.sort { lhs, rhs in
            let lName = lhs.name.lowercased()
            let rName = rhs.name.lowercased()
            if lName != rName { return lName < rName }
            return lhs.path < rhs.path
        }
        return entries
    }

    private static func readVarint(_ bytes: [UInt8], pos: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while pos < bytes.count {
            let b = bytes[pos]
            pos += 1
            value |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return value
            }
            shift += 7
            if shift > 63 {
                return nil
            }
        }
        return nil
    }

    private static func resolveRealPath(_ path: String) -> String? {
        path.withCString { cPath in
            guard let ptr = Darwin.realpath(cPath, nil) else { return nil }
            defer { Darwin.free(ptr) }
            return String(cString: ptr)
        }
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        var out = path
        while out.count > 1 && out.hasSuffix("/") {
            out.removeLast()
        }
        return out
    }
}
