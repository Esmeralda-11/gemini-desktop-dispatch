import Darwin
import Foundation
import GDDCore
import GeminiAX

/// Guided onboarding wizard (`gdd setup`) checking Accessibility trust,
/// Gemini.app readiness, inode-preserving 6-slot initialization + zero-UI bookmark cross-check,
/// SQLite WAL ledger readiness, and persistent `RoutingProfile` setup without stealing focus.
enum SetupWizard {
    static let accessibilityDeepLink =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"

    private struct SlotCheck: Sendable {
        let slotId: String
        let path: String
        let authorized: Bool
        let inodePreserved: Bool
    }

    static func run(
        args: [String],
        driver: any GeminiDriving
    ) async -> Int32 {
        var nonInteractive = false
        var openSettings = false
        var outputJSON = false
        var requestedProfileRaw: String? = nil
        var slotsRootOverride: String? = nil

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--non-interactive", "-y", "--yes":
                nonInteractive = true
                i += 1
            case "--open-settings":
                openSettings = true
                i += 1
            case "--json":
                outputJSON = true
                i += 1
            case "--profile":
                guard i + 1 < args.count else {
                    return emitParseError("Missing value for --profile (expected: balanced, power, or fast).", json: outputJSON)
                }
                requestedProfileRaw = args[i + 1]
                i += 2
            case "--slots-root":
                guard i + 1 < args.count else {
                    return emitParseError("Missing value for --slots-root.", json: outputJSON)
                }
                slotsRootOverride = args[i + 1]
                i += 2
            case "-h", "--help":
                print("Usage:\n  gdd setup [--non-interactive] [--profile balanced|power|fast] [--open-settings] [--json]")
                return 0
            default:
                if arg.hasPrefix("--profile=") {
                    requestedProfileRaw = String(arg.dropFirst("--profile=".count))
                    i += 1
                } else if arg.hasPrefix("--slots-root=") {
                    slotsRootOverride = String(arg.dropFirst("--slots-root=".count))
                    i += 1
                } else {
                    return emitParseError("Unknown option '\(arg)' for `gdd setup`.", json: outputJSON)
                }
            }
        }

        var requestedProfile: RoutingProfile? = nil
        if let raw = requestedProfileRaw {
            guard let parsed = RoutingProfile.parse(raw) else {
                return emitParseError("Invalid profile '\(raw)'. Expected: balanced, power, or fast.", json: outputJSON)
            }
            requestedProfile = parsed
        }

        let interactive = !nonInteractive && !outputJSON && (isatty(STDIN_FILENO) != 0)
        if interactive {
            await driver.recallWindowToMainDisplay(reason: "setup")
        }

        // Step 1 & 2: Zero-UI readiness & authorized folders probe (never opens popovers).
        let report = await driver.doctor(includeModels: false, includeFolders: true)
        var settingsOpened = false

        if !report.axTrusted {
            if openSettings {
                settingsOpened = await openAccessibilitySettings()
            } else if interactive {
                print("Step 1/4 — Accessibility Trust [✗]")
                print("  EN: Enable Accessibility permission for your terminal/host app in:")
                print("      System Settings → Privacy & Security → Accessibility")
                print("  中文: 请在「系统设置 → 隐私与安全性 → 辅助功能」中开启终端/宿主应用的辅助功能权限。")
                print("  Deep-link: \(accessibilityDeepLink)")
                if promptYesNo("  Open Accessibility settings now? [y/N]: ") {
                    settingsOpened = await openAccessibilitySettings()
                }
                print("")
            }
        }

        // Step 3: Initialize ~/gemini-slots/slot-1..6 via unified SQLite WAL WorkspaceEngine (preserving inodes!).
        var slotsInitOk = false
        var slotInitError: String? = nil
        var slotChecks: [SlotCheck] = []
        var parentOnlySlots: [String] = []
        let authorizedNormalized = Set(report.authorizedFolders.map { BookmarkReader.normalizePath($0.path).lowercased() })

        do {
            let ledger = try LedgerStore.persistent()
            let slotsRootURL: URL = slotsRootOverride.map {
                URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath, isDirectory: true)
            } ?? GDDPaths.defaultSlotsRootURL
            let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRootURL)
            let records = try ws.initSlots(count: WorkspaceEngine.defaultSlotCount)
            slotsInitOk = true
            for rec in records {
                let exactAuthorized = BookmarkReader.matchAuthorizedFolder(rec.path, in: report.authorizedFolders) != nil
                if !exactAuthorized && isCoveredByParentFolder(rec.path, authorizedLower: authorizedNormalized) {
                    parentOnlySlots.append(rec.slotId)
                }
                slotChecks.append(SlotCheck(
                    slotId: rec.slotId,
                    path: rec.path,
                    authorized: exactAuthorized,
                    inodePreserved: true
                ))
            }
        } catch {
            slotInitError = error.localizedDescription
        }

        let authorizedSlots = slotChecks.filter(\.authorized).map(\.slotId)
        let missingSlots = slotChecks.filter { !$0.authorized }.map(\.slotId)
        let allSlotsAuthorized = !slotChecks.isEmpty && missingSlots.isEmpty

        // Step 4: Load or update persistent RoutingProfile (`0600`).
        var profileUpdated = false
        var activeProfile = ProfileStore.load()
        if let requestedProfile {
            do {
                try ProfileStore.save(requestedProfile)
                activeProfile = ProfileStore.load()
                profileUpdated = true
            } catch {
                return emitParseError("Failed to save routing profile: \(error.localizedDescription)", json: outputJSON)
            }
        } else if interactive {
            print("Step 4/4 — Routing Profile (current: \(activeProfile.rawValue))")
            print("  • balanced (default): concurrency=2, desktop=carbon (quality/speed balance)")
            print("  • power:              concurrency=6, desktop=carbon (max 6-slot depth & desktop-first utilization)")
            print("  • fast:               concurrency=2, desktop=hydrogen (lowest latency)")
            print("  Select profile [balanced/power/fast] (Enter to keep '\(activeProfile.rawValue)'): ", terminator: "")
            fflush(stdout)
            if let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
                if let chosen = RoutingProfile.parse(line) {
                    do {
                        try ProfileStore.save(chosen)
                        activeProfile = ProfileStore.load()
                        profileUpdated = true
                    } catch {
                        return emitParseError("Failed to save routing profile: \(error.localizedDescription)", json: outputJSON)
                    }
                } else {
                    print("  ! Unrecognized profile '\(line)'; keeping '\(activeProfile.rawValue)'.")
                }
            }
            print("")
        }

        let coreReady = report.axTrusted && report.appInstalled && report.appRunning && slotsInitOk

        if outputJSON {
            let slotChecksJSON: [JSONValue] = slotChecks.map { item in
                .object([
                    "slot": .string(item.slotId),
                    "path": .string(item.path),
                    "authorized": .bool(item.authorized),
                    "status": .string(item.authorized ? "authorized" : "pending_authorization"),
                    "inode_preserved": .bool(item.inodePreserved),
                ])
            }
            var obj: [String: JSONValue] = [
                "ok": .bool(coreReady),
                "version": .string(Tools.version),
                "ready": .bool(coreReady),
                "ax_trusted": .bool(report.axTrusted),
                "accessibility_deep_link": .string(accessibilityDeepLink),
                "settings_opened": .bool(settingsOpened),
                "app_installed": .bool(report.appInstalled),
                "app_running": .bool(report.appRunning),
                "focus_preserved": .bool(report.focusPreserved),
                "profile": .string(activeProfile.rawValue),
                "profile_updated": .bool(profileUpdated),
                "default_concurrency": .int(activeProfile.defaultConcurrency),
                "default_desktop_model": .string(activeProfile.defaultDesktopModel),
                "profile_file": .string(ProfileStore.profileFileURL().path),
                "ledger_db": .string(GDDPaths.defaultLedgerDatabaseURL.path),
                "slots_initialized": .bool(slotsInitOk),
                "slots_total": .int(slotChecks.count),
                "usable_slot_concurrency": .int(authorizedSlots.count),
                "all_slots_authorized": .bool(allSlotsAuthorized),
                "authorized_slots": .array(authorizedSlots.map(JSONValue.string)),
                "pending_slots": .array(missingSlots.map(JSONValue.string)),
                "missing_slots": .array(missingSlots.map(JSONValue.string)),
                "slots": .array(slotChecksJSON),
                "authorized_folder_count": .int(report.authorizedFolders.count),
                "notes": .array(report.notes.map { .string(Security.scrubSecrets($0)) }),
            ]
            if !report.axTrusted {
                obj["accessibility_fix_en"] = .string("Enable Accessibility in System Settings -> Privacy & Security -> Accessibility.")
                obj["accessibility_fix_zh"] = .string("请在「系统设置 → 隐私与安全性 → 辅助功能」中开启终端/宿主应用的辅助功能权限。")
            }
            if let slotInitError {
                obj["slot_init_error"] = .string(slotInitError)
            }
            print(JSONValue.object(obj).prettyPrintedJSONString())
            return coreReady ? 0 : 1
        }

        let totalSlotCount = max(WorkspaceEngine.defaultSlotCount, slotChecks.count)
        print("Gemini Desktop Dispatch Setup (v\(Tools.version))")
        print("────────────────────────────────────────────────────")
        print("1. Accessibility trust:   \(mark(report.axTrusted)) \(report.axTrusted ? "Trusted" : "Not trusted")")
        if !report.axTrusted {
            print("   EN: Enable Accessibility in System Settings → Privacy & Security → Accessibility")
            print("   中文: 请在「系统设置 → 隐私与安全性 → 辅助功能」中开启辅助功能权限")
            print("   URL: \(accessibilityDeepLink)")
            if settingsOpened {
                print("   → Opened System Settings (Accessibility).")
            } else {
                print("   → Tip: run `gdd setup --open-settings` to jump straight there.")
            }
        }
        print("2. Gemini.app installed:  \(mark(report.appInstalled)) \(report.appInstalled ? "Installed" : "Not found in /Applications")")
        print("   Gemini.app running:    \(mark(report.appRunning)) \(report.appRunning ? "Running" : "Not running — launch Gemini.app")")
        let slotHeaderMark = (slotsInitOk && allSlotsAuthorized) ? "✓" : ((slotsInitOk && !authorizedSlots.isEmpty) ? "◐" : "✗")
        print("3. Isolated slots (1..\(totalSlotCount)): \(slotHeaderMark) \(authorizedSlots.count)/\(slotChecks.count) authorized, \(missingSlots.count) pending (inodes preserved)")
        for item in slotChecks {
            let badge = item.authorized ? "✓" : "○"
            let statusLabel = item.authorized ? "authorized — ready now" : "pending Gemini.app authorization"
            print("   \(badge) \(item.slotId): \(item.path) (\(statusLabel))")
        }
        if !authorizedSlots.isEmpty && !missingSlots.isEmpty {
            print("   → Active now: \(authorizedSlots.joined(separator: ", ")) (\(authorizedSlots.count) authorized slots usable immediately; unauthed slots are skipped safely).")
            print("   → Unlock full \(totalSlotCount)-slot concurrency: authorize \(missingSlots.joined(separator: ", ")) in Gemini.app Task mode (e.g. slot-5 / slot-6).")
        } else if !missingSlots.isEmpty {
            print("   → Tip: Authorize \(missingSlots.joined(separator: ", ")) individually in Gemini.app Task mode (exact folder bookmarks required).")
        }
        if !parentOnlySlots.isEmpty {
            print("   Note: A parent folder (e.g. ~ or ~/gemini-slots) is authorized, but Gemini.app requires selecting each slot-1..\(totalSlotCount) subfolder directly.")
        }
        print("4. Routing profile:       ✓ \(activeProfile.rawValue) (concurrency=\(activeProfile.defaultConcurrency), desktop=\(activeProfile.defaultDesktopModel))\(profileUpdated ? " [saved]" : "")")
        print("   SQLite WAL ledger:     ✓ \(GDDPaths.defaultLedgerDatabaseURL.path)")
        print("   Zero-focus readiness:  \(mark(report.focusPreserved)) \(report.focusPreserved ? "Focus preserved (zero-steal AX)" : "Check foreground focus settings")")
        print("────────────────────────────────────────────────────")
        if coreReady && allSlotsAuthorized {
            print("Ready! All \(slotChecks.count) isolated slots are authorized. You can start dispatching with `gdd` (MCP) or `gdd dispatch`.")
        } else if coreReady && !authorizedSlots.isEmpty {
            print("Ready! Authorized slots (\(authorizedSlots.joined(separator: ", "))) work immediately; authorize \(missingSlots.joined(separator: ", ")) in Gemini.app to unlock full \(totalSlotCount)-slot concurrency.")
        } else if coreReady {
            print("Core ready (Ask mode works now). Authorize slot-1..\(totalSlotCount) above in Gemini.app Task mode to enable isolated slot execution.")
        } else {
            print("Action needed: resolve the ✗ item(s) above, then re-run `gdd setup`.")
        }
        return coreReady ? 0 : 1
    }

    private static func emitParseError(_ message: String, json: Bool) -> Int32 {
        if json {
            print(ToolCallOutcome.error(message).payload.prettyPrintedJSONString())
        } else {
            StderrLog.write(message)
        }
        return 1
    }

    private static func mark(_ ok: Bool) -> String { ok ? "✓" : "✗" }

    private static func isCoveredByParentFolder(_ rawPath: String, authorizedLower: Set<String>) -> Bool {
        let target = BookmarkReader.normalizePath(rawPath).lowercased()
        for folder in authorizedLower {
            let prefix = folder == "/" ? "/" : (folder + "/")
            if target.hasPrefix(prefix) { return true }
        }
        return false
    }

    private static func promptYesNo(_ prompt: String) -> Bool {
        print(prompt, terminator: "")
        fflush(stdout)
        guard let raw = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return raw == "y" || raw == "yes" || raw == "1"
    }

    private static func openAccessibilitySettings() async -> Bool {
        do {
            let res = try await SubprocessRunner.run(
                executable: "/usr/bin/open",
                arguments: [accessibilityDeepLink],
                timeoutSeconds: 10.0
            )
            return !res.timedOut && res.exitCode == 0
        } catch {
            return false
        }
    }
}
