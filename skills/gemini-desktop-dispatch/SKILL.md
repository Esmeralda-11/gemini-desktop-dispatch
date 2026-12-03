---
name: gemini-desktop-dispatch
description: macOS 纯原生 Swift 6 单二进制插件（./bin/gdd，v3.0.0，零 Python/Node 依赖）按需调度手册。专供 flash 级无写入 MCP-only 子代理 gemini-dispatcher 加载，通过 3 项精简 Diamond MCP 工具（dispatch / continue / inspect）完成 6 大语义意图路由、双语异构多视角并发、严格 Ask/Task 能力边界控制、3 套零代码配置档切换、四槽位 clone 隔离编码 + 异步本地质检及 gemini-api 双引擎分流。
---

# `gemini-desktop-dispatch`（`gdd` v3.0.0）调度员操作手册

本手册仅供无写入权限的对话级 MCP-only 子代理 **`gemini-dispatcher`**（`Model: "flash"`）按需读取，避免主控对话常驻长规则消耗上下文。所有能力均由纯原生 macOS Swift 6 单二进制 **`./bin/gdd`** 进程内执行（状态查询 `1–3 ms`，零界面书签读取 `~75–90 ms`，事件驱动唤醒 `<50 ms`，等待期消耗 `0` 个主控令牌）。

---

## 1. 子代理职责与标准工作流

1. **创建与复用（主控工头侧）**：
   - 首次派单：`define_subagent`（`Name: "gemini-dispatcher"`, `Model: "flash"`, `EnableMCPTools: true`, `EnableWriteTools: false`, `EnableSubagentTools: false`）→ `invoke_subagent`。
   - 同会话后续派单：直接 `send_message` 复用已有 `gemini-dispatcher` 实例，不重复新建。
   - 纯状态速查：主控可直接调 `inspect({ scope: "summary" })`（`1–3 ms`），无需唤醒子代理。
2. **标准调度闭环（`gemini-dispatcher` 侧）**：
   - **选意图**：将用户诉求映射为 6 大语义意图之一（或传 `intent: "auto"` 交由 `SmartRouter` 双语分类）。
   - **发任务**：优先用 `dispatch`（大段代码走 `repo` / `globs` / `diff` / `files` 直塞，长文产出设 `output_file` 原子落盘）。
   - **等收口**：若返回 `status: "running"`，循环调用 `continue({ action: "wait", job_id })` 或 `continue({ action: "tick" })` 直至终态。
   - **严守审批**：若返回 `status: "needs_approval"`，**立即停止轮询**，原样回传 `approval_prompt`、候选按钮与 `job_id`/`conversation_id`，绝不自动同意。
   - **结构化回交**：向主控汇报核心结论、`output_file` / 隔离分支名、`conversation_id` 及原始状态尾注（`— Gemini · <Model> · <Level> · <Elapsed> · <temporary chat|kept|task>`），由主控完成本地事实核查或测试验收。

---

## 2. 三项 Diamond MCP 工具速查与示例（`dispatch` / `continue` / `inspect`）

`gdd` v3.0.0 仅向 MCP 客户端暴露 **3 项精简工具**（工具 Schema 体积缩减约 `75%`；旧版 7 项工具名与短别名在 `ToolExecutor` 内部保持 100% 向后兼容）。

### 2.1 `dispatch` — 统一智能派单入口

支持单条 `prompt` 或 `1..4` 路显式 `tasks`，自动结合当前 `RoutingProfile`、本机模型能力缓存与双引擎状态完成路由：

- **核心参数**：`prompt` | `tasks`、`intent`（`auto`|`quick`|`deep`|`brainstorm`|`review`|`build`）、`parallel`（`bool`）、`mode`（`ask`|`task`）、`model`、`level`、`folder`、`source_repo`、`slot_mode`（`git`|`pack`|`none`）、`engine`（`auto`|`desktop`|`api`）、`qc`（`none`|`code_test`|`html_check`|`ai_tone`）、`files`、`repo`、`globs`、`diff`、`output_file`、`wait_seconds`（`15..120`，默认 `100`）。
- **自动分流规则**：
  - 设 `slot_mode: "git"|"pack"` 或传 `source_repo` → 自动转入 `FactoryScheduler`（`enqueue` + `tick`）借用 `slot-1..4` 隔离执行并跑本地 `qc` 质检。
  - 设 `engine: "api"`（或 `engine: "auto"` 且无本地目录/槽位、纯文本/多模态且 `gemini-api` 已鉴权）→ 走 `ApiPool` 零界面锁执行。
  - 其余走桌面端 `Gemini.app`（`GeminiAX`），返回 `routing: { intent, profile, mode, track_count, roles }` 与各路结果。

```json
// 示例 A：异构三视角头脑风暴（自动展开 Pragmatic MVP / Ambitious Craft / Devil's Advocate）
{ "prompt": "设计一套离线优先的笔记同步冲突解决机制", "intent": "brainstorm" }

// 示例 B：代码改动双路互补盲审（Carbon/high 审逻辑体验 + Neon/high 审安全并发，零文件夹挂载）
{ "prompt": "审查本次重构的边界条件与并发安全性", "intent": "review", "repo": ".", "diff": "staged" }

// 示例 C：四槽位 clone 隔离编码 + 本地元测门禁（Task 模式自动跳过 level）
{
  "prompt": "修复 URL 解析器对百分号编码的边界崩溃并补齐单测",
  "intent": "build",
  "source_repo": "/path/to/repo",
  "slot_mode": "git",
  "qc": "code_test"
}
```

### 2.2 `continue` — 续等、追问、人工审批与工坊推进

- **核心参数**：`action`（`wait`|`reply`|`approve`|`tick`|`cancel`）、`job_id`、`conversation_id`、`task_id`、`prompt`、`approve_button`、`files`、`repo`、`globs`、`diff`、`output_file`、`wait_seconds`。
- **默认动作推导**：传 `approve_button` 默认 `approve`；传 `prompt` 默认 `reply`；未传 `job_id`/`conversation_id`/`task_id` 默认 `tick`；其余默认 `wait`。

```json
// 1) 事件驱动续等进行中的桌面任务（AXObserver <50ms 唤醒）
{ "action": "wait", "job_id": "job_abc123", "wait_seconds": 90 }

// 2) 在原对话上下文内低成本追问微调
{ "action": "reply", "conversation_id": "conv_xyz789", "prompt": "把第 2 节改成对比表格，保留其余结论" }

// 3) 仅在用户明确拍板后，点击指定审批按钮继续执行
{ "action": "approve", "job_id": "job_abc123", "approve_button": "Allow once" }

// 4) 推进四槽位异步工坊队列（检查完成、触发本地 QC 与单轮自动返工）
{ "action": "tick", "wait_seconds": 60 }
```

### 2.3 `inspect` — `1–3 ms` 全栈诊断、槽位运维与配置档管理

- **核心参数**：`scope`（`summary`|`doctor`|`slots`|`factory`|`api`|`profile`，默认 `summary`）、`include_models`、`list_folders`、`set_profile`（`balanced`|`power`|`fast`）、`slot_action`（`init`|`status`|`acquire`|`bind`|`harvest`|`release`）、`slot`、`args`。

```json
// 1) 1–3ms 汇总快照（置顶返回 needs_approval_tasks、当前 profile、四槽位、工坊与接口池状态）
{ "scope": "summary" }

// 2) 零界面检查 Gemini.app 辅助功能权限与 CFPreferences 已授权文件夹清单（~75–90ms）
{ "scope": "doctor", "list_folders": true, "include_models": true }

// 3) 原子切换全局零代码配置档（0600 持久化至 profile.json）
{ "scope": "profile", "set_profile": "power" }
```

---

## 3. 六大语义意图与异构多视角并发扩展

当 `intent: "auto"` 时，`SmartRouter` 按严格优先级 **`build > review > brainstorm > deep > quick`** 进行零依赖中英双语分类；并自动检测提示词语言（含中文字符用中文角色前缀，否则用英文前缀）：

| 语义意图 | 典型触发场景 | 默认并发行为（`ask` 无目录且 `parallel != false`） |
|---|---|---|
| `quick` | 概念速查、短问答、轻量改写 | 单路快速直答（临时对话阅后即焚，`keep_history: false`） |
| `deep` | 深度长文（`>600` 字）、架构权衡、系统性调研报告 | 单路高阶推理（建议配 `output_file` 直接落盘） |
| `brainstorm` | 头脑风暴、多方案对比、技术选型、优缺点发散 | **自动裂变为 3 路（`fast` 档为 2 路）异构视角并发**，侧边栏留档 |
| `review` | 代码审查、`git diff` 排雷、文档挑刺、安全审计 | **自动裂变为 2 路互补视角独立盲审**（`fast` 档默认单路，传 `parallel: true` 可开双路） |
| `build` | 写代码、修 Bug、重构、做页面、传 `folder`/`source_repo` | 自动切入 **Task 模式**（或借用 `slot-1..4` 隔离克隆分支），**强制 `level = nil`** |
| `auto` | 未显式指定意图时的智能入口 | 自动识别并归入上述 5 类具体意图 |

- **`brainstorm` 三路异构视角**：
  1. `① 最小成本稳妥落地派` / `Pragmatic MVP`（最低改动成本、最快交付、低风险落地）
  2. `② 体验与架构天花板派` / `Ambitious Craft`（跳出局部约束，追求体验上限与长期扩展性）
  3. `③ 反方挑刺与避坑派` / `Devil's Advocate`（挑战隐含假设，直指失败模式、隐性代价与替代路线）
- **`review` 双路互补盲审视角**：
  1. `① 逻辑、体验与业务边界盲审` / `Logic, UX & Edge Cases`（默认 `Carbon`）
  2. `② 安全、性能与隐性风险盲审` / `Security, Performance & Hidden Risks`（默认 `Neon`）
- **抑制自动裂变**：当显式传 `parallel: false`、挂载了 `folder` 或传入自定义 `tasks` 数组时，严格保持 `1:1` 通道，不额外倍增任务数。
- **动态模型与深度降级链**：面对不同账号模型差异自动平滑回退（`carbon → neon → auto → 首可用`、`neon → carbon → auto → 首可用`、`hydrogen → auto → 首可用`；深度 `high → medium → low → nil`），绝不因账号缺少某一模型崩溃。

---

## 4. 严格的 Ask vs Task 能力边界（核心铁律）

`Gemini.app` 的对话模式（Ask）与任务模式（Task）在原生界面上具有完全不同的模型选择器结构，`gdd` v3.0.0 在路由层与驱动层双重强制执行以下边界：

1. **Ask 模式（`mode: "ask"`，无本地挂载目录时的默认模式）**：
   - 同时支持 **模型（Model）＋ 思考深度（Thinking Level：`low` / `medium` / `high`）** 双维选择。
   - 当模型为 `Auto` 时无思考深度（`level = nil`）。
   - 单路 Ask 默认开启临时对话（`keep_history: false`）；多路并发或显式 `keep_history: true` 时保留历史以供 `continue(action:"reply")` 追问。
2. **Task 模式（`mode: "task"`，凡设 `folder`、`source_repo`、`slot_mode` 或 `intent: "build"` 自动启用）**：
   - **仅选择模型（Model ONLY），`level` 永远强制省略为 `nil`！**
   - `GeminiDriver` 在 Task 模式下严格跳过第 2 步思考深度弹窗，实现 **0 次多余二级菜单点击、0 条虚假降级告警**。若调用方显式传入了 `level`，系统会自动忽略并附带干净说明 `"Task mode selects model only; thinking level '<lvl>' skipped"`，绝不抛错中断。

---

## 5. 三套零代码全局配置档（`balanced` / `power` / `fast`）

优先级：环境变量 `GDD_PROFILE` > `<stateDir>/profile.json`（`0600` 原子读写）> 开源默认值 **`balanced`**。可通过 `gdd profile <name>` 或 `inspect({ scope: "profile", set_profile: "<name>" })` 即时切换：

| 配置档 | 定位与默认并发 | `quick` / `auto` | `deep` | `brainstorm` | `review` | `build`（Task，无 `level`） |
|---|---|---|---|---|---|---|
| **`balanced`**（默认） | 质量与速度均衡，并发 `2` | `Hydrogen` / `medium` | `Neon` / `high` | 3 路 `Neon` / `high` | 2 路 `Carbon`+`Neon` / `high` | `Carbon`（`level: nil`） |
| **`power`** | 重度多核主力，并发 `3` | `Carbon` / `medium` | `Neon` / `high` | 3 路 `Carbon`+`Neon`+`Carbon` / `high` | 2 路 `Carbon`+`Neon` / `high` | `Carbon`（`level: nil`） |
| **`fast`** | 极速响应优先，并发 `2` | `Hydrogen` / `low` | `Hydrogen` / `medium` | 2 路 `Hydrogen` / `medium` | 1 路 `Carbon` / `medium` | `Hydrogen`（`level: nil`） |

---

## 6. 零焦点抢占、事件驱动 AX 与运行护栏

1. **零焦点抢占与 `<250 ms` 文件夹菜单边界**：
   - 全程 `activates=false, hides=false`，不激活窗口、不抢鼠标键盘、不写系统剪贴板。
   - `PID` 级模型能力缓存（`CachedCapabilities`，TTL `600s`，`Gemini.app` 重启换 PID 自动失效）避免连续派单重复点开模型弹窗。
   - 轮询期先跑浅层探针 `quickTurnProbe`（检测到停止生成按钮且无审批按钮时直接返回 `running`，跳过 25 层深树扫描，CPU 开销降低约 `90%`），并结合真实 `AXObserver`（`waitForTurnSignal`）在生成结束 `<50 ms` 内即时唤醒。
   - 已授权目录通过 `CFPreferences` 安全书签零界面读取（`~75–90 ms`），目标目录已唯一挂载时直接跳过菜单；仅在切换至其他已授权目录时，非阻塞打开 `ConnectedFolderNSMenu` **`<250 ms`**，并由 `defer` `AXCancel` + `CGEventPostToPid(Escape)` 强制收尾。未授权目录绝不弹窗，直接提示用户在 `Gemini.app` 授权一次。
2. **四槽位 `clone` 隔离、异步本地质检与单轮返工**：
   - 常驻 `~/gemini-slots/slot-1..4`（释放时仅清空子项以保留目录 `inode`，确保书签永不失效）。
   - 代码仓库默认采用 **`clone`** 隔离策略并检出独立分支 `gemini/slot-<n>-<slug>`（100% 兼容 macOS Seatbelt 沙盒内 Git 操作，严禁触碰 `main`/`master`）；文档/调研可走 `pack` 工作包模式（`BRIEF.md`/`inputs/`/`outputs/`/`STATUS.json`）。
   - `FactoryScheduler` 支持 `code_test`、`html_check`、`ai_tone` 本地质检，未通过自动发起最多 **`1` 轮**带具体报错摘要的精准返工；遇到瞬时窗口失联（`WINDOW_NOT_FOUND` / `recoverable: true`）连续 `<3` 次自动护槽不清场。
3. **`needs_approval` 硬停铁律**：
   - 任何任务出现 `needs_approval` 时，严禁猜测或自动点击同意；必须交由人工确认后，再用 `continue({ action: "approve", approve_button: "..." })` 或用户在桌面端手动点按后调 `continue({ action: "wait" })` 恢复。
4. **`gemini-api` 双引擎无锁分流与 `/swarm` 单桥接原则**：
   - `ApiPool` 独立于桌面 `ui.lock`；凡带 `folder` / `source_repo` / `slot_mode` 的任务固定走 `desktop`；纯文本批处理、多模态与深度研究在 `gemini-api` 已鉴权时自动走 `api`，未配置密钥时无缝回退 `desktop`（严禁自动执行交互式 `gemini-api configure`）。
   - 在 `/swarm` 蜂群中，全局最多仅设 **1 个** 桌面桥接工位（`workspace: "inherit"`）串行持有 `ui.lock` 驱动四槽位，留言板回传控制在 `≤5` 行。
5. **安全与脱敏红线**：
   - 放行 `.env.example` / `.env.sample` / `.env.template`；严格拦截 `.env` / `.env.*` / `.env/`、`.ssh`、`.aws`、`.kube`、`.gcloud`、私钥、符号链接（`lstat`）、并发重叠挂载路径及 7 个 macOS Seatbelt 工具链目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`）；出站文本与本地账本自动将各类密钥脱敏为 `[REDACTED]`。

---

## 附录：高阶用户 `@g[model level]` 手动覆盖与原生 CLI

- **`@g` / `@g2` 口令解析**：同时支持 `@g` 与 `@g2`（大小写不敏感）。前缀后首词兼容快捷意图（`think`、`code`、`review [working|staged|<ref>]`、`compare A vs B`、`status`、`状态`）。
- **方括号严格覆盖（`@g[model level] <prompt>`）**：支持模型 `auto`、`hydrogen`（`fast`）、`neon`（`deep`）、`carbon`（`code`）与深度 `low`（`lo`）、`medium`（`mid`/`standard`）、`high`（`hi`）。在 **Ask 模式**下若显式指定的模型或深度不存在，直接返回精确报错而不静默篡改；在 **Task 模式**下仍遵循“仅选模型、自动跳过 `level`”铁律。
- **常用原生 CLI**：
  ```bash
  gdd setup [--non-interactive] [--profile balanced|power|fast] [--open-settings] [--json]
  gdd profile [balanced|power|fast] [--json]
  gdd inspect [summary|doctor|slots|factory|api|profile] [--json]
  gdd dispatch --stdin-json < request.json
  gdd continue --stdin-json < followup.json
  ```
