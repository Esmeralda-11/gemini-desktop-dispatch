# Gemini Desktop Dispatch (`v2.0.0`)

A lightweight, **macOS-only Swift** MCP router that dispatches Antigravity prompts to your local **`Gemini.app`** using native `AXUIElement` automation.

- **Zero SSD runtime state**: Locks, job state, and bounded session metrics live strictly in RAM (`actor`-based). Logs go to `stderr` only.
- **Zero-dependency runtime**: Single compiled Swift binary (`./bin/gdd`) talking newline-delimited JSON-RPC 2.0 over stdio pipes — no Python, no Node.js, no `agent-desktop`, no clipboard mutations, and no focus stealing.
- **4 focused MCP tools**: `ask`, `wait`, `reply`, `status`.

---

## Requirements

- **macOS** (Apple Silicon or Intel, macOS 14+)
- **Swift toolchain** (Xcode Command Line Tools: `xcode-select --install`)
- **Google Gemini desktop app** (`Gemini.app` in `/Applications` or `~/Applications`, signed in)
- **Accessibility permission** enabled for **Terminal** and **Antigravity** in **System Settings → Privacy & Security → Accessibility**

---

## Installation

### Option A: `agy plugin install`

```bash
git clone https://github.com/Esmeralda-11/gemini-desktop-dispatch.git
cd gemini-desktop-dispatch
./install.sh --check   # optional preflight check
./install.sh           # builds release binary ./bin/gdd, deploys plugin, runs gdd doctor
agy plugin install .
```

### Option B: One-step script or Finder double-click

- In Terminal: `bash ./install.sh`
- In Finder: double-click `install-mac.command`

`install.sh` compiles `.build/release/gdd`, copies it to `./bin/gdd`, deploys the plugin bundle to `~/.gemini/config/plugins/gemini-desktop-dispatch/`, and runs `gdd doctor` to verify `Gemini.app` connectivity.

---

## `@g2` Command Quickstart

Only the **first word** after `@g2` is interpreted as an intent keyword; everything else stays part of your prompt. (`@g2` keeps v2.0 distinct from legacy v1.4.0 `@g`.)

| Command | Route | Model / Thinking Level |
|---|---|---|
| `@g2 <question>` | `ask` (default) | `Hydrogen` / `low` |
| `@g2 think <question>` | `ask` (`preset: "think"`) | `Neon` / `high` |
| `@g2 code <task>` | `ask` (`preset: "code"`) | `Carbon` / `medium` |
| `@g2 review [staged\|HEAD~1..HEAD]` | `ask` (`preset: "review"`, packs repo diff) | `Carbon` / `high` |
| `@g2 compare A vs B` | `ask` (`preset: "compare"`, 2–4 parallel tasks) | `Neon` / `medium` |
| `@g2 status` | `status` | — |
| `@g2[model level] <prompt>` | `ask` (strict manual override) | Explicit `model` & `level` |

Examples:
- `@g2 what is a mutex?`
- `@g2 think why does my cache hit rate drop at night?`
- `@g2 review staged`
- `@g2 compare Redis vs SQLite for a local cache`
- `@g2[carbon high] find concurrency bugs in this actor`

All `@g2` calls default to **Task mode** (`mode: "task"`, persisted in Gemini history; no temporary chat), and Antigravity acts as the **foreman** packing context via `files`/`repo`/`globs`/`diff` and dispatching via a conversation-scoped MCP-only `gemini-dispatcher` subagent (`define_subagent` + `send_message`). Every response ends with a status footer:

```text
— Gemini · Hydrogen · Low · 4.2s · task
```

---

## 4 MCP Tools

Configured in `mcp_config.json` as server `gemini` (`./bin/gdd mcp`):

1. **`ask`** — Dispatch a single prompt or 2–4 parallel tasks in Task mode (`prompt`, `preset`, `tasks`, `model`, `level`, `mode`, `folder`, `keep_history`, `files`, `repo`, `globs`, `diff`, `output_file`, `wait_seconds`). Bounded wait caps at `120s`; longer jobs return `status: "running"` with a `job_id`.
2. **`wait`** — Continue waiting on a running `job_id` (or resume after confirming a `needs_approval` dialog).
3. **`reply`** — Follow up in an existing conversation (`job_id` or `conversation_id`).
4. **`status`** — Check `Gemini.app` status, Accessibility trust, available models/levels (`include_models`), and in-memory job metrics.

---

## Security & Privacy

- **Path & symlink guardrails**: Rejects symlinks (`lstat`), path traversal outside `repo`, NUL bytes, system roots (`/`, `/Users`, `/Volumes`, `/Applications`, `/private/var`), shell RC/launch agent outputs, and sensitive directories/files (`.ssh`, `.aws`, `.kube`, `.gcloud`, `.env*`, keys). Example templates (`.env.example`, `.env.sample`, `.env.template`) are explicitly allowed.
- **Outbound secret scrubbing**: Redacts API keys, bearer/OAuth tokens, GitHub tokens, AWS keys, and PEM private key blocks to `[REDACTED]` before context leaves the router.
- **Verify locally**: Always review and test code or answers returned by `Gemini.app` before applying them.
