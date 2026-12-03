---
name: gemini-desktop-dispatch
description: Mac-only Swift MCP router for dispatching Antigravity prompts, repo/diff reviews, and 1-4 way comparisons to local Gemini.app via native AXUIElement with zero SSD runtime state.
---

# Gemini Desktop Dispatch (v2.0.0)

Native macOS Swift router (`gdd`) connecting Antigravity to local `Gemini.app` over stdio MCP pipes with `AXUIElement` automation — zero clipboard usage, zero focus stealing, and zero SSD runtime state (locks, job state, and metrics stay in RAM only).

## `@g2` Quickstart

- `@g2 <question>` — quick task (`Hydrogen` / `low`, Task mode)
- `@g2 think <question>` — deeper reasoning (`Neon` / `high`, Task mode)
- `@g2 code <task>` — implementation or debugging (`Carbon` / `medium`, Task mode)
- `@g2 review [staged|HEAD~1..HEAD]` — code review (`Carbon` / `high`, packs repo diff via `repo: "."`, `diff`, Task mode)
- `@g2 compare A vs B` — up to 4 parallel task comparisons (`Neon` / `medium`)
- `@g2 status` — check `Gemini.app`, Accessibility trust, and in-memory job status
- `@g2[model level] <prompt>` / `@g2[model] <prompt>` — strict manual model/level override (e.g. `@g2[neon high] ...`)

Only the 1st word after `@g2` is matched as an intent keyword; anything else stays part of the prompt. Plain `@g` is ignored by v2.0.

## Foreman Workflow & Persistent Subagent (`gemini-dispatcher`)

- `Gemini.app` has no local execution environment. Antigravity acts as the **foreman** (breaks down work, packs `files`/`repo`/`globs`/`diff`, avoids mounting `folder` by default so secret/path guards stay active, verifies and tests Gemini outputs locally).
- On first dispatch in a conversation, define an MCP-only, no-write `gemini-dispatcher` subagent via `define_subagent` (`EnableMCPTools: true`, `EnableWriteTools: false`) and reuse the same instance within that conversation via `send_message`.

## MCP Tools (4 Total)

1. **`ask`** — Submit 1 prompt or up to 4 parallel tasks to `Gemini.app` Task mode (default).
   - Common args: `prompt`, `preset` (`default` | `think` | `code` | `review` | `compare`), `tasks` (for `compare` / multi-task batches), `model` (`auto` | `hydrogen` | `neon` | `carbon`), `level` (`low` | `medium` | `high`), `mode` (`task` default | `ask` explicit only), `folder`, `keep_history`, `files`, `repo`, `globs`, `diff`, `output_file`, `wait_seconds` (capped at `120`).
2. **`wait`** — Resume waiting on an in-flight `job_id` (or continue after user approves a `needs_approval` prompt).
   - Args: `job_id`, `wait_seconds?`
3. **`reply`** — Send a follow-up to an existing conversation (`job_id` or `conversation_id`).
   - Args: `job_id?`, `conversation_id?`, `prompt`, `approve_button?`, `model?`, `level?`, `files?`, `repo?`, `globs?`, `diff?`, `output_file?`, `wait_seconds?`
4. **`status`** — Report `Gemini.app` availability, Accessibility trust (`AXIsProcessTrusted`), current/available models, and active/recent RAM-only job metrics.
   - Args: `include_models?`

## CLI Commands

```bash
./bin/gdd mcp              # Start stdio MCP server (default)
./bin/gdd doctor           # Check Gemini.app and Accessibility trust
./bin/gdd doctor --models  # Also inspect available models/levels
./bin/gdd ask "@g2 think why did this deadlock?"
```

## Notes & Safety

- Preserve the footer returned by `ask`/`reply`/`wait`: `— Gemini · <Model> · <Level> · <Elapsed> · task` (or `temporary chat` / `kept` when explicit Ask mode is used).
- Never pass secrets, `.ssh`, `.aws`, `.env` files, or unredacted private data; secret scrubbing and path validation run before dispatch (`*.env.example`, `*.env.sample`, `*.env.template` are allowed).
- Verify all code and factual claims locally before applying edits.
