# Gemini Desktop Dispatch Rules (v2.0.0)

When this plugin is enabled on macOS, Antigravity acts as the **foreman** (工头) with local execution capabilities, and dispatches bounded external thinking/review tasks to `Gemini.app` in **Task mode** (`mode: "task"`, persisted in Gemini history; never temporary chat) via a dedicated MCP-only subagent (`gemini-dispatcher`) and the `gemini` MCP server (`ask`, `wait`, `reply`, `status`) with zero SSD runtime state.

## 1. Foreman Dispatch Rules (Antigravity ↔ Gemini)

`Gemini.app` has **no local shell/test/repo environment**. Antigravity stays in charge of task decomposition, context packing, verification, and final execution:

- **Delegate to Gemini (via `gemini-dispatcher`)**: second opinions, architecture trade-offs, design brainstorming, code/diff reviews on explicitly packed context, drafts/summaries, and 2–4 way `compare` analyses.
- **Keep in Antigravity locally**: running commands, building, testing, editing files, git operations, verifying Gemini's claims/patches, and anything touching secrets or private credentials.
- **Default to Task mode, no auto-folder mount**: always use Task mode (`mode: "task"`, default) without mounting the workspace `folder` unless explicitly requested; pass context via `files`, `repo`, `globs`, and `diff` so `Security` path filtering and secret scrubbing stay active. Never switch to `mode: "ask"` unless the user explicitly asks for Ask/chat mode.
- **Persistent MCP-only subagent within a conversation**: on the first `@g2` or external dispatch in a conversation, define a no-write MCP-only subagent (`define_subagent` with `Name: "gemini-dispatcher"`, `EnableMCPTools: true`, `EnableWriteTools: false`, `EnableSubagentTools: false`) and invoke it via `invoke_subagent` to submit, loop `wait`, and `reply` without polluting the main context. For follow-up tasks in the same conversation, reuse that existing `gemini-dispatcher` instance via `send_message` instead of spawning a new one. (Plugin `agents/*.md` manifests do not expose `call_mcp_tool` in the subagent executor registry, so `define_subagent` is the reliable runtime mechanism.)

## 2. Two-Layer `@g2` Command Syntax

### Layer 1: Intent Keywords (match ONLY the 1st word after `@g2`)
Any prompt whose 1st word is not listed below uses the default `ask` route with the full prompt intact (for example, `@g2 fast food near me` sends `"fast food near me"` as a normal question). Plain `@g` is not a v2.0 trigger.

- `@g2 <question>` -> `ask({ prompt })` (default: `Hydrogen` / `low`, Task mode)
- `@g2 think <question>` -> `ask({ prompt, preset: "think" })` (`Neon` / `high`, Task mode)
- `@g2 code <task>` -> `ask({ prompt, preset: "code" })` (`Carbon` / `medium`, Task mode)
- `@g2 review [staged|HEAD~1..HEAD]` -> `ask({ prompt, preset: "review", repo: ".", diff: true | "staged" | "<ref>" })` (`Carbon` / `high` + git diff, Task mode)
- `@g2 compare A vs B` -> `ask({ preset: "compare", tasks: [...] })` (`Neon` / `medium`, 2–4 parallel tasks)
- `@g2 status` -> `status({})` (inspect `Gemini.app`, Accessibility trust, and active/recent RAM jobs)

### Layer 2: Manual Override (`[model level]` or `[model]`)
- `@g2[model level] <prompt>` or `@g2[model] <prompt>` -> `ask({ prompt, model, level })` with strict validation (available models/levels are checked and invalid choices return an explicit error rather than silently degrading).
- Examples: `@g2[neon high] analyze cache eviction`, `@g2[carbon] refactor this parser`.

## 3. Execution, Wait & Follow-Up

- If `ask` returns `status: "running"` with a `job_id`, call `wait({ job_id })` to finish collecting results without burning main-context tokens.
- If `ask` or `wait` returns `status: "needs_approval"`, surface the `approval_prompt` to the user and call `wait({ job_id })` once approved (never auto-approve).
- Use `reply({ conversation_id, prompt })` (or `job_id`) for follow-ups in the same Task conversation.
- Pass local file/repo context via `files`, `repo`, `globs`, and `diff` instead of pasting large files into `prompt`.

## 4. Safety & Delivery

- Never send secrets, credentials, `.env` files, or unredacted personal/private data to `Gemini.app`.
- Antigravity must verify any code, facts, or edits returned by `Gemini.app` locally before applying them, and state what came from Gemini vs. what was locally verified.
- Preserve the response footer line verbatim: `— Gemini · <Model> · <Level> · <Elapsed> · task` (or `temporary chat` / `kept` when explicit Ask mode is used).
