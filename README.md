# Gemini Desktop Dispatch (`gdd` v5.9.0)

**English** | [简体中文](./README.zh-CN.md)

**Use your local Mac `Gemini.app` as a fast, parallel background worker for your AI coding tools.**

Send deep research, multi-angle code reviews, isolated repo edits, Connected App (`@`) queries, and batch image generation from **Antigravity, Codex, Claude Desktop, or Cursor** straight to your own `Gemini.app`—with **no extra API bills** and **no stolen window focus**.

https://github.com/user-attachments/assets/886a368e-2fc5-4efa-b8d3-26e308f60925

```text
Antigravity / Codex / Claude Desktop / Cursor
   │  MCP tools (dispatch / continue / inspect)  +  lifecycle hooks (~7–14 ms)
   ▼
gdd (~7 MB native Swift 6 daemon · local SQLite WAL queue · no Python or Node)
   ├─ Ask & Connected Apps ───▶ Persistent Gemini.app chats (conversation-ID routing, @App popover selection)
   ├─ Native Image Pool ──────▶ Desktop "Generate Image" (up to 6 concurrent / 12 queued + full-res exports)
   └─ Isolated Code & Audits ─▶ ~/gemini-slots/slot-1..6 (git clones or zero-copy APFS workpacks)
                                ├─ FIFO queueing when all authorized slots are busy
                                ├─ Automatic checkpointing, APFS snapshots & up to 2 auto-resumes
                                └─ Optional host build/test verification & independent blind review
```

## Why `gdd`

- **Tiny native binary, zero runtime dependencies**: Compiles to a single ~7 MB Swift 6 app (`~/Applications/gdd.app`) with no Python or Node runtime. Lifecycle hooks finish in **~7–14 ms**, and the background daemon idles near zero CPU.
- **On-demand single virtual stage, zero focus theft & remote-desktop friendly**: Uses a single fixed-identity virtual display (`0x4744:0x4402`) driven by kernel `DisplayRole` classification (IOKit `IOMobileFramebuffer` / `IODisplayConnect` + clamshell state, no display-name guessing). Pure headless Macs stay at **0 virtual displays** while idle, lease one temporary `1920x1080` `HeadlessCanvas` on demand during active runs, and reclaim it back to `0` after `15s` idle. With physical monitors attached, `Gemini.app` parks on an off-corner virtual edge isolated from **all** online human displays behind a low-latency cursor barrier (with `30s` circuit-breaker self-heal, max 3/hour) and `0ms` topology-reconfig freeze; when an external virtual viewer such as NetEase UU Remote is online, `gdd` atomically unmirrors, defaults to the diagonal corner, and switches the barrier to zero-warp clamping with click/scroll suppression inside the stage (honestly reporting `cursorWallActive: false` under read-only `nsevent_fallback`). Click Gemini in the Dock anytime to bring it back to your main display, and `@TaskLocal` zero-bounce `FocusGuard` keeps `keep_behind` fallback from pulling you back when you switch apps.
- **6 parallel workers, 12-task FIFO batches & non-blocking modal gating**: Run up to 6 isolated workspace slots, 6 concurrent Ask / Connected App threads, or 6 native image generations at once. Submit up to 12 tasks per call—overflow tasks queue in SQLite WAL and start automatically as workers finish. A single slot paused in `needs_approval` no longer blocks other idle slots; only an open blocking window modal or active human recall hold pauses new UI submissions and safely queues incoming jobs (`queued_waiting_for_window_unblock`), while non-slot `needs_approval` threads count toward the 6-track pool cap.
- **Native desktop image pool, anti-sync paste & multimodal Ask**: Drives `Gemini.app`'s built-in image generator directly on your Mac via the composer **Tools** menu with **10 aspect ratios** and up to **6 reference images** (`≤20 MB` each, auto-staged as compact JPEG or lossless transparent PNG). Reference pasting writes local-only dual-payload transient clipboard entries (`prepareForNewContents(with: [.currentHostOnly])` blocking iCloud Universal Clipboard + `org.nspasteboard.*` markers + image bytes + `public.file-url`), waits only on keyboard + external clipboard quietness (ignoring remote-desktop mouse jitter), snapshots the user's original clipboard once before retries with O(1) `changeCount` + 5-guard same-origin echo verification so neither external echoes nor mid-paste user copies are ever clobbered, and confirms attachment mount inside the clipboard lock before restoring. Exports full-resolution files (`≥1024px` short edge as `.png`, `.tiff`, or `0.92` `.jpg`/`.jpeg`) plus `manifest.json` for image batches; plain Ask chats also accept `input_files`, and `slot_mode: "pack"` stages binary assets into Task slots with zero-copy APFS clones.
- **Connected Apps (`@` mentions)**: Pass `connected_app` (e.g. `Gemini Notebook`, `Google Workspace`, `Google Pomelli`, `Verify AI`) on `dispatch` (1–12 FIFO `tasks`) or `continue(action: "reply")`. `gdd` selects the app from `Gemini.app`'s `@` popover while preserving its native mention token, extracts returned image cards (or delivers text replies cleanly when no image is returned), stops for human approval on auth/write/browser dialogs, and returns `CONNECTED_APP_UNAVAILABLE` immediately if an app is missing or unconnected. Image-generation chats and Connected App chats stay separate and cannot switch into each other mid-thread.
- **Unlocked display-sleep continuation, DarkWake/lock freeze, zero-idle power assertions & auto-resume**: Slot tasks save progress within 20 minutes. While any job or RPC workload is active, `gdd` holds reference-counted system-sleep/App-Nap assertions (with **zero** display-wake pulses, never flashing an asleep monitor) and drops to **0 assertions** as soon as the daemon is idle or the Mac enters system sleep / `DarkWake`. When your monitor sleeps while macOS remains unlocked and `Gemini.app` is parked on the live virtual stage, `gdd` keeps harvesting File Bus results, draining queued jobs, and polling/submitting on the virtual stage without mutating display topology or waking the physical display; screen lock and system sleep / `DarkWake` freeze all UI automation and harvest cleanly while preserving leases and `pending-` bind timers. Slot leases track active monotonic uptime (`accumulatedActiveSeconds`, `3h` hard cap, plus a `300s` startup protection seed across daemon restarts) and use 4-state generation probing (`.indeterminate` never reaps blindly). If a run drops mid-flight, `gdd` snapshots partial work with APFS `clonefile` and retries up to **2 times** (reusing the thread first, then opening a relay chat on the same slot). Rate limits trigger a 15-minute model cooldown instead of retry loops, and failed runs can be restored anytime with `continue({ action: "resume", job_id })`.
- **Zero-UI background maintenance & on-demand sidebar GC**: The 5s background heartbeat never clicks sidebar menus or right-clicks unread dots. Disk snapshots trim automatically every 10 min under a 4 GB cap (`24h` completed / `72h` partial TTL, keeping `outputs/` and `changes.patch`) and `>7d` ledger heavy fields strip in place without touching `Gemini.app`. Sidebar cleanup runs strictly on demand via `gdd gc` (auto-parking `Gemini.app` onto its virtual display first; `gdd gc --dry-run` to preview; `inspect(scope: "summary")` reports read-only `reclaimable_sidebar_chats`), sweeping only `gdd`-recorded `c_*` threads (completed slots `0s`, failed/cancelled slots `30m`, Ask latest 10 + `5m` grace, image latest 15 + `10m` grace; unsaved image chats and personal chats are never deleted).
- **One shared daemon & on-demand updates**: All connected clients share one daemon, one FIFO queue, and one hot-reloaded `config.json` with zero background network polling. Check for new releases anytime via `gdd update --check` (cached in a standalone `0600` `update_state.json` and surfaced read-only in `inspect` / `gdd doctor` / `gdd version`) and upgrade when idle with `gdd update`.

## Quick Start (Apple Silicon · macOS 15+)

### Prerequisites

1. **Apple Silicon Mac (`arm64`, M1 or newer) running macOS 15+ (Sequoia or later)** — required by Google's official `Gemini.app`. Intel Macs and macOS 14 are not supported.
2. **[Gemini.app](https://gemini.google/desktop)** installed and signed in.
3. **Xcode Command Line Tools** (`xcode-select --install`) when building from source. Prebuilt release archives skip compilation.
4. **Accessibility permission for `~/Applications/gdd.app`**:
   - `./install.sh` packages the background daemon at **`~/Applications/gdd.app`**. All UI automation and virtual-stage management run through `gdd.app`, not your terminal.
   - Open **System Settings → Privacy & Security → Accessibility**, click **`+`**, press `Cmd + Shift + G`, enter `~/Applications/gdd.app`, and turn it on.
   - **macOS 26/27 & upgrade notes**: On macOS 15, Accessibility alone is enough. On macOS 26/27, if `gdd stage doctor` reports `nsevent_fallback`, also enable `~/Applications/gdd.app` under **Privacy & Security → Input Monitoring**—the cursor barrier upgrades back to `cgeventtap` live without a restart. On Macs without an `Apple Development` certificate, ad-hoc code signing changes the binary hash on rebuilds; if `gdd doctor` reports `ax_trusted: false` after an upgrade, remove and re-add `~/Applications/gdd.app` in Accessibility.

### 1. Install

```bash
git clone https://github.com/Esmeralda-11/gemini-desktop-dispatch.git
cd gemini-desktop-dispatch

./install.sh --check   # Check prerequisites without writing files
./install.sh           # Build, install ~/Applications/gdd.app & plugin files, and link Codex skill
```

Prefer Finder? Double-click **`install-mac.command`** (the window stays open until you press Enter).  
To build a release tarball and `.sha256`, run `./build-universal.sh` *(the universal `arm64 + x86_64` binary only lets Rosetta 2 host apps on Apple Silicon invoke `gdd`; `Gemini.app` itself still requires Apple Silicon + macOS 15+)*.

### 2. Authorize the 6 Workspace Slots Once in `Gemini.app`

`gdd setup` creates `~/gemini-slots/slot-1` through `slot-6`, and macOS requires a one-time folder grant inside `Gemini.app`:

1. Open `Gemini.app` and switch to **Task** mode.
2. Click **Folder → Add New Folder** below the composer and add `~/gemini-slots/slot-1` through `slot-6` **individually** (selecting only the parent `~/gemini-slots` directory will not authorize the child slots).
3. Confirm `6/6 authorized`:

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"

"$GDD" setup            # Check permissions, initialize slot-1..6, verify authorization
"$GDD" profile          # Show active routing profile (default: balanced)
"$GDD" profile power    # Switch profile: balanced | power (6-way) | fast
"$GDD" stage doctor          # Check DisplayRole, virtual stage (0 displays on pure headless idle), corner margins & cursor barrier
"$GDD" doctor --live-smoke   # Non-destructive zero-send live UI self-check on the virtual stage (skips safely if busy/frontmost/inactive)
"$GDD" stage edge left  # Move virtual display edge: auto | right | left | top | corner
"$GDD" stage wall on    # Toggle cursor barrier (also: hotkey ctrl+opt|opt|none, on|off, park, recall)
"$GDD" inspect summary  # View active profile, slot leases, FIFO queue, cooldowns & reclaimable chats
"$GDD" update --check   # Check GitHub for a new release (run "$GDD" update when idle to upgrade)
"$GDD" gc --dry-run     # Preview expired managed threads & disk snapshots without deleting
```

> Using `Gemini.app` with local coding guardrails and in-slot delivery skills? See [assets/gemini-app-skills/README-SETUP.md](./assets/gemini-app-skills/README-SETUP.md). If you previously authorized `slot-1..4`, `gdd` uses them right away until you add `slot-5` and `slot-6`.

## Connect Your AI Clients

`./install.sh` creates the CLI/MCP entrypoint at `~/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd` (symlinked to `~/Applications/gdd.app/Contents/MacOS/gdd`).

> **Important**:
> 1. Repo-root `mcp_config.json` and `hooks.json` are for **Antigravity**'s plugin loader. For Codex, Claude Desktop, and Cursor, always use your **expanded absolute path** (`/Users/<you>/...`)—**never `~` or `$HOME`**, because MCP hosts execute commands without a shell.
> 2. Keep `~/Applications/gdd.app` intact; removing it breaks the `bin/gdd` symlink.

### Antigravity

Installed automatically by `./install.sh` (`plugin.json`, `mcp_config.json`, `hooks.json`, `rules/AGENTS.md`, and `SKILL.md`). Restart Antigravity to load.

### Codex CLI / App (`~/.codex/config.toml` + optional `~/.codex/hooks.json`)

When `~/.codex` is present, `./install.sh` links `~/.codex/skills/gemini-desktop-dispatch` automatically. Add the MCP server to `~/.codex/config.toml`:

```toml
[mcp_servers.gdd]
command = "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
args = ["mcp"]
startup_timeout_sec = 30
tool_timeout_sec = 1800
```

Optional lifecycle hooks (~7 ms) in `~/.codex/hooks.json` bind session IDs and keep Codex from wrapping up early while background tracks are still running:

```json
{
  "hooks": {
    "UserPromptSubmit": [
      {
        "hooks": [{ "type": "command", "command": "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd hook codex-prompt" }]
      }
    ],
    "Stop": [
      {
        "hooks": [{ "type": "command", "command": "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd hook codex-stop" }]
      }
    ]
  }
}
```

### Claude Desktop (`~/Library/Application Support/Claude/claude_desktop_config.json`)

```json
{
  "mcpServers": {
    "gdd": {
      "command": "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd",
      "args": ["mcp"]
    }
  }
}
```

> Claude Desktop times out MCP calls after ~60s. Pass `"detach": true` for slot tasks or multi-track batches, then wait with `continue({ "action": "wait", "job_ids": [...] })`.

### Cursor (`~/.cursor/mcp.json`)

```json
{
  "mcpServers": {
    "gdd": {
      "command": "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd",
      "args": ["mcp"]
    }
  }
}
```

> Cursor also uses a ~60s MCP call timeout—use `"detach": true` + `continue(action: "wait")` for long jobs.

## MCP Tools & Routing Profiles

### 3 MCP Tools

| Tool | Key Parameters | What It Does |
|---|---|---|
| **`dispatch`** | `prompt` \| `tasks` (`1..12`), `intent`, `parallel`, `mode`, `model`, `level`, `slot_mode`, `source_repo`, `repo`, `files`, `diff`, `folder` *(leave empty for slots)*, `command` (`image`), `connected_app`, `aspect_ratio`, `input_files`, `output_file`, `output_dir` *(image batches)*, `verify`, `review_gate`, `detach`, `session_id`, `wait_seconds` | Run Ask chats, `@` Connected App queries, native image batches (10 aspect ratios + up to 6 reference images), or isolated 6-slot `git`/`pack` jobs with FIFO queueing, tiered default waits (`100s` / `600s` / `1800s`), up to 2 auto-resumes, build/test verification & optional blind review |
| **`continue`** | `action` (`wait`\|`reply`\|`approve`\|`tick`\|`harvest`\|`cancel`\|`resume`), `job_id`, `job_ids`, `wait_mode` (`all`\|`any`), `conversation_id`, `prompt`, `approve_button`, `files`, `input_files`, `connected_app`, `aspect_ratio`, `repo`, `diff`, `output_file`, `detach`, `wait_seconds` | Wait on single or batch runs (draining the FIFO queue), send follow-ups with context files, reference images, `@` Connected Apps, or new image aspect ratios, click exact human-approved dialog buttons, `resume` partial snapshots, harvest, or cancel |
| **`inspect`** | `scope` (`summary`\|`doctor`\|`slots`\|`profile`; auto-inferred when omitted), `live_smoke`, `include_models`, `list_folders`, `set_profile`, `slot_action` (`init`\|`status`\|`release`), `slot` (`slot-1..slot-6` or `lease_id`) | Query ledger, queue & `reclaimable_sidebar_chats` counts (auto-reaping >1h stale Ask runs), check `Gemini.app` health, authorized folders, or non-destructive `live_smoke` self-check, manage slot leases, or switch routing profiles |

**Three habits that save time**:
- **Leave `folder` empty**: Use `slot_mode: "git" | "pack"` with `source_repo`, `repo`, or `files` so jobs run inside your pre-authorized `slot-1..6` pool instead of requiring per-repo folder grants.
- **Zero silent truncation on `>16 KB` context**: Payloads over `16 KB` (with `repo` or `files`) auto-escalate to a zero-truncation slot and queue honestly in SQLite FIFO even when all authorized slots are busy—never silently degrading to a truncated 90,000-char Ask prompt. Pass `slot_mode: "git"` (with `source_repo`) or `slot_mode: "pack"` explicitly when you want full-repo git clones vs. zero-copy workpacks.
- **Merge `slot_mode: "git"` output cleanly**: Git slots clone committed `HEAD` and attach tracked uncommitted edits as `inputs/WORKING_TREE.patch` (commit untracked files first or pass them via `files`). Merge finished work back into your repo with `git merge <branch>` or `git apply --3way <harvest.patch_path>`.

### Routing Profiles & `@g` Shorthand

Configuration lives in `~/.gemini/antigravity/plugin_data/gemini-desktop-dispatch/config.json` (override with `GDD_STATE_DIR`; hot-reloaded on save). Default profile is `balanced`; switch anytime via `gdd profile <balanced|power|fast>`:

| Profile | Default Concurrency | `quick` | `deep` | `brainstorm` *(1x default; `parallel: true` expands)* | `review` *(1x default; `parallel: true` expands)* | `build` (Task mode, no `level`) |
|---|---|---|---|---|---|---|
| **`balanced`** *(default)* | `2` | `Hydrogen` · `medium` | `Neon` · `high` | `Neon` · `high` *(3x `Neon`)* | `Carbon` · `high` *(2x `Carbon` + `Neon`)* | `Carbon` (auto-slot) |
| **`power`** | `6` | `Carbon` · `medium` | `Neon` · `high` | `Carbon` · `high` *(3x `Carbon` + `Neon` + `Carbon`)* | `Carbon` · `high` *(2x `Carbon` + `Neon`)* | `Carbon` (auto-slot) |
| **`fast`** | `2` | `Hydrogen` · `low` | `Hydrogen` · `medium` | `Hydrogen` · `medium` *(2x `Hydrogen`)* | `Carbon` · `medium` *(2x `Carbon` + `Neon`)* | `Hydrogen` (auto-slot) |

- **`@g` shorthand**: Prefix prompts with `@g` for intent-based routing, or pin a model/level with `@g[carbon high] ...` / `@g[neon high] review staged ...`. Without explicit human brackets, `gdd` blocks unrequested model or thinking-level downgrades.
- **Proactive hooks**: Automatic heavy-task hints (without `@g`) and step-5 mid-turn nudges default to on in `power`; set `"proactive_hook": true` in `config.json` to enable them in `balanced` or `fast`.
- **Ask vs. Task & slot expansion**: Ask mode sets both model and thinking level (`auto` has no level); Task mode and slots set model only. Passing `parallel: true` in slot mode auto-expands into dual tracks only when at least `2` authorized slots are idle (otherwise runs a single track). Model aliases `fast`, `deep`, and `code` map to `Hydrogen`, `Neon`, and `Carbon`.

### Updating `gdd`

`gdd` performs no automatic background network polling. Run `gdd update --check` anytime for an on-demand version check against the official `plugin.json` manifest, or run `gdd update` when no runs or slots are active. If your original clean `main` git checkout is still on disk (or registered via `gdd update --set-source <dir>`), `gdd` fast-forwards it and runs `./install.sh --upgrade`; if that folder was moved or deleted, `gdd` automatically shallow-clones the official `main` branch into a temporary directory, upgrades, and cleans up.

## Safety & Isolation

- **Silent per-slot approval suspension, deferred display-sleep recall, modal attribution & stop-before-release**: Routine tool/write approval dialogs in `Gemini.app` pause only the affected run silently in the background (`needs_approval`, renewing its slot lease without yanking `Gemini.app` onto your main display or blocking other idle slots); only browser/OAuth handoff dialogs (`Open in browser`, OAuth sign-in) recall the window to the main display (and if the physical display is asleep unlocked, approval recall defers cleanly until wake so parked sibling tasks keep running). Modal approval attribution verifies the active sidebar selection before matching a dialog to a conversation, and orphan sidebar-delete sheets left by interrupted GC sweeps are dismissed automatically. `gdd` clicks only the exact label you approve—never substituting *"Always allow"* for *"Allow"*. Cancelling or reaping an orphaned slot clicks `stop_button` first and quarantines the slot (`quarantined`, 180s retry up to 10 min) if stopping cannot be confirmed, preventing queued jobs from colliding with a still-writing agent. Maintainers can run `bash scripts/verify-redlines.sh` to enforce formatting, version-anchor sync, and structural size redlines. Note: on pure headless Macs with no human viewer online, `gdd stage doctor` reports `stage: offline | mode=keep_behind` while idle (expected zero-footprint state) and `gdd stage recall` returns `primary_display_missing`.
- **Isolated git clones**: Code edits run on fresh `gemini/slot-*` branches inside `~/gemini-slots/slot-1..6`, leaving your working tree and `main` untouched.
- **Secret filtering & redaction**: Rejects `.ssh`, `.aws`, `.kube`, `.gcloud`, private keys, and `.env*` files (allowing only `.env.example`, `.env.sample`, and `.env.template`), and redacts detected tokens to `[REDACTED]` in patches and `0600` local logs.
- **Symlink & path boundaries**: Uses `lstat` checks to block symlink escapes, overlapping slots, system directories, `LaunchAgents`, shell startup files, and the 7 Seatbelt-readable toolchain paths (`~/.local`, `~/.npm`, `~/.nvm`, `~/.cache`, `~/.cargo`, `~/.bun`, `~/.deno`).
- **Fixed verification profiles**: `verify` accepts only `none`, `auto`, `build`, `test`, or `html_check`—never arbitrary shell strings. Host `build`/`test` runs only on `slot_mode: "git"` with stripped secret env vars and manifest tamper checks (inspect patches before running host tests on untrusted repos). Enabling `review_gate: true` snapshots and frees the slot first, then runs an async blind review (`Neon`, or `Carbon` during cooldown) returned under `blind_review.review_run_id`.
- **Minimal daemon environment**: Daemon bootstrap forwards only standard system variables plus 4 locator vars (`GDD_STATE_DIR`, `GDD_SLOTS_ROOT`, `GDD_CLIENT_KIND`, `GDD_SESSION_ID`); host `CODEX_*` / `ANTIGRAVITY_*` session identifiers are resolved locally inside the thin client for request scoping rather than injected into the daemon environment.

## Stop & Uninstall

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
"$GDD" stage off && "$GDD" daemon stop
rm -rf "$HOME/Applications/gdd.app" "$HOME/.gemini/config/plugins/gemini-desktop-dispatch" "$HOME/.codex/skills/gemini-desktop-dispatch"
# Optional: remove local SQLite ledger, config.json, snapshots, and the 6 slot folders
rm -rf "$HOME/.gemini/antigravity/plugin_data/gemini-desktop-dispatch" "$HOME/gemini-slots"
```

## Optional Companion

- **[gemini-usage-menubar](https://github.com/Esmeralda-11/gemini-usage-menubar)**: Standalone macOS menu bar popover for checking your Gemini web usage and weekly limits on demand, with configurable refresh intervals, a 60s manual cooldown, and multi-account switching.

## Credits & License

`gdd`'s macOS Accessibility driver and thinking-level routing drew inspiration from the MIT-licensed work of **[WahkoJu](https://github.com/WahkoJu)**. Thank you!

Licensed under [MIT](./LICENSE).
