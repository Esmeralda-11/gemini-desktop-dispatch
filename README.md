# Gemini Desktop Dispatch (`gdd` v5.5.0)

**English** | [简体中文](./README.zh-CN.md)

**Turn your local Mac `Gemini.app` into a fast, parallel background worker for your AI coding tools.**

Offload deep analysis, multi-angle reviews, full-repo audits, isolated code changes, and batch image generation from **Antigravity, Codex, Claude Desktop, or Cursor** straight to your own `Gemini.app`—with **zero extra API bills** and **zero window stealing**.

https://github.com/user-attachments/assets/886a368e-2fc5-4efa-b8d3-26e308f60925

```text
Antigravity / Codex / Claude Desktop / Cursor
   │  MCP tools (dispatch / continue / inspect)  +  fast hooks (~7–14 ms)
   ▼
gdd (~7 MB native macOS daemon · millisecond latency · SQLite FIFO queue · zero Python/Node)
   ├─ Deep Ask / Follow-ups ──▶ Persistent Gemini.app chats (ID-bound anti-cross-talk, auto unread-dot clear)
   ├─ Batch Image Pool ───────▶ Native "Generate Image" pool (up to 6 concurrent / 12 queued + hi-res outputs)
   └─ Isolated Code / Audits ─▶ ~/gemini-slots/slot-1..6 (isolated git clones or zero-copy pack workspaces)
                                ├─ Automatic FIFO queueing when all slots are busy
                                ├─ Up to 2x auto-resume + instant APFS clonefile partial snapshots
                                └─ Optional closed-set build/test verification & async blind review
```

---

## Why It's Fast, Reliable, and Unobtrusive

- **Fast, lightweight, zero runtime bloat**: Compiles to a single ~7 MB native macOS app with no Python, Node, or external runtime dependencies. Lifecycle hooks finish in **~7–14 ms**, and the resident background daemon idles with minimal CPU and memory.
- **Truly out of your way**: Automatically parks `Gemini.app` on an adaptive corner-avoiding invisible virtual display with a low-latency cursor air-wall that protects macOS hot corners. Keep working undisturbed on your main screen, or click Gemini in the Dock to bring it right back (gracefully falls back to non-intrusive `keep_behind` focus recovery if virtual displays are unavailable).
- **Up to 6 parallel slots, 12 queued tasks**: Run up to 6 isolated coding/review slots—or 6 concurrent native image generations—at once. Submit up to 12 tasks in a single batch; overflow tasks queue cleanly in SQLite WAL and launch automatically in FIFO order as slots free up.
- **Native desktop image pool + multimodal Ask + visual review**: Drives `Gemini.app`'s native image generation locally (no paid API dependency or fallback), supporting **10 aspect ratios** and up to **6 reference images** (`≤20 MB` each), saving full-resolution outputs (`min(w, h) >= 1024px`, lossless `.png`/`.tiff` or `0.92` quality `.jpg`/`.jpeg`) plus `manifest.json` via an atomic clipboard guard. Regular text Ask also accepts reference images (`input_files`), and `slot_mode: "pack"` zero-copies images into Task slots via APFS for multi-image scoring and follow-up edits.
- **Resilient against mid-run drops**: Slot briefs enforce 20-minute staged checkpointing. On transient failures, `gdd` preserves all partial work via instant APFS `clonefile` snapshots and auto-resumes up to **2 times** (same conversation first, then a relay chat bound to the same slot). Rate-limit hits trigger a 15-minute `tier_cooldowns` backoff without retry storms, and exhausted runs can be recovered anytime via `continue({ action: "resume", job_id })`.
- **Automatic background cleanup—personal chats stay untouched**: Only managed conversations recorded in the `0600` SQLite ledger are touched. Clears unread dots after ≥10s idle, slowly deletes expired managed sidebar threads (Ask/Task ≥30 min; images ≥24h while always keeping the latest 15; only when keyboard/mouse are idle ≥5 min, max 1 per tick, 60s cooldown), and prunes heavy disk snapshots every 10 min (keeping lightweight `outputs/` and `changes.patch` under a 4 GB cap). Preview anytime with `gdd gc --dry-run`.
- **Shared state & zero-telemetry update alerts**: Antigravity, Codex, Claude Desktop, and Cursor share one resident daemon, queue, and hot-reloaded `config.json`. The daemon silently checks for new releases every 12h (zero telemetry, cached in SQLite `kv_meta`, never slowing down ~7 ms hooks) and surfaces a 24h rate-limited notice across hooks, MCP `inspect`/`dispatch`, and CLI (`gdd update --check`, `gdd update --apply`, `--skip`, `--off`).

---

## Quick Start (Apple Silicon · macOS 15+)

### Prerequisites

1. **Apple Silicon Mac (M1 or newer) + macOS 15+ (Sequoia or later)**: Google's official `Gemini.app` for macOS is Apple Silicon (`arm64`) only and requires macOS 15.0+. Intel Macs and macOS 14 are not supported.
2. Official **[Gemini.app](https://gemini.google/desktop)** installed and signed in.
3. Xcode Command Line Tools (`xcode-select --install`) if building from source (skipped when using a prebuilt release archive).
4. **macOS Accessibility permission (important)**:
   - Running `./install.sh` installs the canonical background app at **`~/Applications/gdd.app`**. All UI automation and virtual-stage actions run under `gdd.app`, not your terminal.
   - Open **System Settings → Privacy & Security → Accessibility**, click **`+`**, press `Cmd + Shift + G`, enter `~/Applications/gdd.app`, and toggle it on (it runs silently without prompting; you can also enable your terminal/host client as an offline diagnostic fallback).
   - **macOS 26/27 & Ad-hoc signing tip**: On macOS 15, Accessibility is enough. On macOS 26/27, if `gdd stage doctor` shows the cursor air-wall fell back to `nsevent_fallback`, also enable `~/Applications/gdd.app` under **Privacy & Security → Input Monitoring** (or the equivalent input/device-control privacy pane)—it hot-upgrades back to `cgeventtap` without restarting. If your Mac has no local `Apple Development` certificate, ad-hoc re-signing changes the binary hash on upgrades; if `ax_trusted` becomes `false` after upgrading, remove and re-add `~/Applications/gdd.app` in Accessibility.

### 1. Install

```bash
git clone https://github.com/Esmeralda-11/gemini-desktop-dispatch.git
cd gemini-desktop-dispatch

./install.sh --check   # Dry-run prerequisite check (writes nothing)
./install.sh           # Build and install to ~/.gemini/config/plugins/gemini-desktop-dispatch (+ sync Codex skill symlink)
```

You can also double-click **`install-mac.command`** in Finder (stays open on both success and errors until you press Enter).  
To package a release archive with `.sha256`, run `./build-universal.sh` *(note: universal `arm64 + x86_64` packaging applies only to `gdd` itself so Rosetta 2 host clients on Apple Silicon can invoke it; the controlled `Gemini.app` still requires Apple Silicon + macOS 15+)*.

### 2. First-Time Required Step: Authorize the 6 Slots in `Gemini.app`

`gdd setup` creates `~/gemini-slots/slot-1` through `slot-6` on disk, but macOS requires you to grant Security-Scoped Bookmarks inside `Gemini.app` once:

1. Open `Gemini.app` and switch to **Task** mode.
2. Click **Folder → Add New Folder** below the composer, and add `~/gemini-slots/slot-1` through `slot-6` **one by one** (once per folder, permanently reused; adding only the parent `~/gemini-slots` folder does not work).
3. Verify `6/6 authorized` in your terminal:

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"

"$GDD" setup            # Check permissions, initialize slot-1..6, verify authorization
"$GDD" profile          # Show active routing profile (default: balanced)
"$GDD" profile power    # Switch to power (6-way concurrency) / balanced / fast
"$GDD" stage doctor     # Inspect virtual stage geometry, corner margins & cursor air-wall
"$GDD" stage edge left  # Move virtual stage edge (auto | right | left | top | corner)
"$GDD" stage wall on    # Toggle cursor air-wall (also: gdd stage hotkey ctrl+opt|opt|none, gdd stage on|off)
"$GDD" inspect summary  # View profile, 6 slots, queue, cooldowns & active runs
"$GDD" update --check   # Check for newer releases (use --apply to safely pull & upgrade when idle)
"$GDD" gc --dry-run     # Preview expired managed chats & disk snapshots (read-only)
```

> Want optional in-slot coding guardrails and delivery skills inside `Gemini.app`? See [assets/gemini-app-skills/README-SETUP.md](./assets/gemini-app-skills/README-SETUP.md). Upgrading users who already authorized `slot-1..4` can use them immediately and add `slot-5`/`slot-6` anytime for full 6-way concurrency.

---

## Connect Your AI Clients

After running `./install.sh`, the binary symlink lives at `~/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd` (pointing to `~/Applications/gdd.app/Contents/MacOS/gdd`).

> **Setup gotchas to avoid**:
> 1. The repo-root `mcp_config.json` and `hooks.json` are for **Antigravity**'s plugin loader only. For Codex, Claude Desktop, and Cursor, use the snippets below with your **full expanded absolute path**—**never use `~` or `$HOME`** (host clients spawn binaries directly without shell expansion and will fail with `ENOENT`).
> 2. Keep `~/Applications/gdd.app` in place; deleting it breaks all client symlinks.

### Antigravity

`./install.sh` automatically deploys the full plugin bundle (`plugin.json`, `mcp_config.json`, `hooks.json`, `rules/AGENTS.md`, and `SKILL.md`). Restart Antigravity to activate.

### Codex CLI / App (`~/.codex/config.toml` + optional `~/.codex/hooks.json`)

If `~/.codex` exists, `./install.sh` automatically links `~/.codex/skills/gemini-desktop-dispatch`. Add the MCP entry to `~/.codex/config.toml` with a generous per-server timeout for multi-track waits:

```toml
[mcp_servers.gdd]
command = "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
args = ["mcp"]
startup_timeout_sec = 30
tool_timeout_sec = 1800
```

Optional: attach fast lifecycle hooks (~7 ms) in `~/.codex/hooks.json` to bind session context and prevent early stops while parallel tracks are still running:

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

> Note: Claude Desktop's default MCP tool timeout is ~60s. Pass `"detach": true` for slot builds or batch runs, then collect results with `continue({ "action": "wait", "job_ids": [...] })`.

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

> Note: Cursor's default MCP tool timeout is also ~60s—use `"detach": true` plus `continue(action: "wait")` for long-running tasks.

---

## MCP Tools & Routing Profiles

### 3 Compact MCP Tools

| Tool | Key Parameters | Purpose |
|---|---|---|
| **`dispatch`** | `prompt` \| `tasks` (`1..12`), `intent`, `parallel`, `mode`, `model`, `level`, `slot_mode`, `source_repo`, `repo`, `files`, `diff`, `folder` *(leave empty for slots)*, `command` (`image`), `aspect_ratio`, `input_files`, `verify`, `review_gate`, `detach`, `output_file`, `output_dir`, `session_id`, `wait_seconds` | Dispatch desktop Ask, native batch image generation (10 aspect ratios + up to 6 reference images), or isolated 6-slot git/pack tasks with FIFO queueing, tiered default waits (`100s` / `600s` / `1800s`), 2x auto-resume, closed-set verification & optional blind review |
| **`continue`** | `action` (`wait`\|`reply`\|`approve`\|`tick`\|`harvest`\|`cancel`\|`resume`), `job_id`, `job_ids`, `wait_mode` (`all`\|`any`), `conversation_id`, `prompt`, `files`, `input_files`, `aspect_ratio`, `repo`, `diff`, `approve_button`, `output_file`, `wait_seconds` *(also accepts `detach` / `no_wait`)* | Event-driven single/batch wait (drains FIFO queue), in-thread follow-ups with files/reference images/aspect-ratio edits, exact-label approval clicks, snapshot `resume`, harvest, or cancel |
| **`inspect`** | `scope` (`summary`\|`doctor`\|`slots`\|`profile`), `include_models`, `list_folders`, `set_profile`, `slot_action`, `slot` (`slot-1..slot-6` or `lease_id`) | Inspect SQLite ledger & queue (auto-reaps >1h stale Ask jobs), read authorized folders zero-UI, manage slot leases, or switch routing profiles |

**3 practical rules of thumb**:
- **Leave `folder` empty by default**: Pass `slot_mode: "git" | "pack"` with `source_repo` / `repo` / `files` to use your pre-authorized `slot-1..6` pool instead of authorizing every repo individually.
- **Pass `slot_mode` explicitly for large full-repo reviews**: Without an explicit `slot_mode`, automatic `>16 KB` slot escalation only triggers when an idle slot is immediately available; passing `slot_mode: "pack"` (or `"git"`) ensures zero-truncation queueing even when all 6 slots are busy instead of falling back to 90,000-char truncated Ask.
- **Merging `slot_mode: "git"` changes**: Slots clone your repo's committed `HEAD` (tracked uncommitted edits are attached as `inputs/WORKING_TREE.patch`; commit untracked files first or pass them via `files`). When done, merge back in your source repo with `git merge <branch>` or `git apply --3way <harvest.patch_path>`.

### Routing Profiles & `@g` Shorthand

Config source of truth: `~/.gemini/antigravity/plugin_data/gemini-desktop-dispatch/config.json` (overridable via `GDD_STATE_DIR`, hot-reloaded on save). Default profile is `balanced`; switch anytime with `gdd profile <balanced|power|fast>`:

| Profile | Concurrency | `quick` | `deep` | `brainstorm` | `review` | `build` (Task mode, no `level`) |
|---|---|---|---|---|---|---|
| **`balanced`** *(default)* | `2` | `Hydrogen` · `medium` | `Neon` · `high` | 3x `Neon` · `high` | 2x `Carbon` + `Neon` · `high` | `Carbon` (auto-slot) |
| **`power`** | `6` | `Carbon` · `medium` | `Neon` · `high` | 3x `Carbon` + `Neon` + `Carbon` · `high` | 2x `Carbon` + `Neon` · `high` | `Carbon` (auto-slot) |
| **`fast`** | `2` | `Hydrogen` · `low` | `Hydrogen` · `medium` | 2x `Hydrogen` · `medium` | 1x `Carbon` · `medium` | `Hydrogen` (auto-slot) |

- **`@g` shorthand**: Prefix a prompt with `@g` for automatic routing, or lock a model/level explicitly with `@g[carbon high] ...` / `@g[neon high] review staged ...`. Without explicit brackets, non-human downgrade requests are blocked automatically.
- **Proactive hooks**: Non-`@g` heavy-task reminders and mid-turn (step 5) suggestions are enabled by default in `power` profile; on `balanced` / `fast`, set `"proactive_hook": true` in `config.json` to opt in.
- **Ask vs Task**: Ask mode selects both model and thinking level (`auto` has no level); Task mode and isolated slots select model only and always skip `level`. Aliases `fast` / `deep` / `code` map to `Hydrogen` / `Neon` / `Carbon`.

---

## Safety & Isolation

- **Human approval hard-stop**: Whenever `Gemini.app` shows a tool/write approval prompt, `gdd` pauses immediately, surfaces the prompt text and buttons, and clicks only the exact label you confirm (never clicks *"Always allow"* for *"Allow"*).
- **Source-repo isolation**: Code slots always run inside fresh `git clone` branches under `~/gemini-slots/slot-1..6`, never touching your active working tree or `main`.
- **Secret blocking & scrubbing**: Blocks `.ssh`, `.aws`, `.kube`, `.gcloud`, private keys, and real `.env*` files (allowing only `.env.example` / `.env.sample` / `.env.template`); scrubs detected tokens to `[REDACTED]` in patches and `0600` local logs.
- **Symlink & sandbox path guards**: Uses `lstat` to reject symlink escapes, overlapping slot paths, system paths, `LaunchAgents`, shell startup files, and the 7 Seatbelt-exposed toolchain directories (`~/.local`, `~/.npm`, `~/.nvm`, `~/.cache`, `~/.cargo`, `~/.bun`, `~/.deno`).
- **Closed-set verification**: `verify` accepts only `none` / `auto` / `build` / `test` / `html_check` (no arbitrary shell commands). Host `build`/`test` runs only on `slot_mode: "git"` after stripping secret env vars and verifying build manifests weren't tampered with (for untrusted third-party repos, review the patch before running host tests). With `review_gate: true`, `gdd` snapshots and frees the slot first, then dispatches an async independent blind review (`Neon`, or `Carbon` during cooldown) and exposes `blind_review.review_run_id`.
- **Minimal environment surface**: Daemon bootstrap forwards only 4 `GDD_*` locator variables (`GDD_STATE_DIR`, `GDD_SLOTS_ROOT`, `GDD_CLIENT_KIND`, `GDD_SESSION_ID`, plus host `CODEX_*` / `ANTIGRAVITY_*` session IDs).

---

## Stop & Uninstall

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
"$GDD" stage off && "$GDD" daemon stop
rm -rf "$HOME/Applications/gdd.app" "$HOME/.gemini/config/plugins/gemini-desktop-dispatch" "$HOME/.codex/skills/gemini-desktop-dispatch"
# Optional: also wipe local SQLite ledger/config and the 6 slot directories:
rm -rf "$HOME/.gemini/antigravity/plugin_data/gemini-desktop-dispatch" "$HOME/gemini-slots"
```

---

## Optional Companion

Want a quick glance at your Gemini web quota and weekly limits from the macOS menu bar while running parallel slots?

- **[gemini-usage-menubar](https://github.com/Esmeralda-11/gemini-usage-menubar)**: Lightweight macOS menu bar popover that reads your official usage page on demand with configurable intervals, 60s manual cooldown, and multi-account switching (100% optional and independent).

---

## Credits & License

`gdd`'s macOS Accessibility driver and Thinking Level routing were inspired by the MIT-licensed open-source work of **[WahkoJu](https://github.com/WahkoJu)**. Thank you!

Licensed under [MIT](./LICENSE).
