# Gemini Desktop Dispatch Rules (v2.0.0)

When this plugin is enabled on macOS, Antigravity routes `@g2` requests (and heavy independent second-opinion, brainstorming, or code-review tasks when appropriate) to the local `Gemini.app` via the `gemini` MCP server (`ask`, `wait`, `reply`, `status`) with zero SSD runtime state.

## 1. Two-Layer `@g2` Command Syntax

### Layer 1: Intent Keywords (match ONLY the 1st word after `@g2`)
Any prompt whose 1st word is not listed below uses the default `ask` route with the full prompt intact (for example, `@g2 fast food near me` sends `"fast food near me"` as a normal question). Plain `@g` is not a v2.0 trigger.

- `@g2 <question>` -> `ask({ prompt })` (default: `Hydrogen` / `low`, temporary chat)
- `@g2 think <question>` -> `ask({ prompt, preset: "think" })` (`Neon` / `high`)
- `@g2 code <task>` -> `ask({ prompt, preset: "code" })` (`Carbon` / `medium`)
- `@g2 review [staged|HEAD~1..HEAD]` -> `ask({ prompt, preset: "review", repo: ".", diff: true | "staged" | "<ref>" })` (`Carbon` / `high` + git diff)
- `@g2 compare A vs B` -> `ask({ preset: "compare", tasks: [...] })` (`Neon` / `medium`, 2–4 parallel comparisons)
- `@g2 status` -> `status({})` (inspect `Gemini.app`, Accessibility trust, and active/recent RAM jobs)

### Layer 2: Manual Override (`[model level]` or `[model]`)
- `@g2[model level] <prompt>` or `@g2[model] <prompt>` -> `ask({ prompt, model, level })` with strict validation (available models/levels are checked and invalid choices return an explicit error rather than silently degrading).
- Examples: `@g2[neon high] analyze cache eviction`, `@g2[carbon] refactor this parser`.

## 2. Execution, Wait & Follow-Up

- If `ask` returns `status: "running"` with a `job_id`, call `wait({ job_id })` to finish collecting results without burning main-context tokens.
- If `ask` or `wait` returns `status: "needs_approval"`, surface the `approval_prompt` to the user and call `wait({ job_id })` once approved.
- Use `reply({ conv_id, prompt })` for follow-ups on non-temporary chats (`keep_history: true` or multi-task batches).
- Pass local file/repo context via `files`, `repo`, `globs`, and `diff` instead of pasting large files into `prompt`.

## 3. Safety & Delivery

- Never send secrets, credentials, `.env` files, or unredacted personal/private data to `Gemini.app`.
- Antigravity must verify any code, facts, or edits returned by `Gemini.app` before applying them.
- Preserve the response footer line verbatim: `— Gemini · <Model> · <Level> · <Elapsed> · temporary chat` (or `kept` when history is retained).
