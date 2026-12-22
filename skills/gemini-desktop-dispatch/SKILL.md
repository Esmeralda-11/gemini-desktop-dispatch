---
name: gemini-desktop-dispatch
description: 调度本机 Mac Gemini.app（gdd v5.9.0）并发执行深度问答、@关联应用查询、6 路原生生图、6 槽隔离代码改写与全仓盲审。提供 dispatch、continue、inspect 三个 MCP 工具，以及 gdd wait、gdd stage、gdd gc、gdd update、gdd doctor --live-smoke 命令规范。
---

# `gemini-desktop-dispatch`（`gdd` v5.9.0）调度手册

`gdd` 是运行在 **Apple Silicon `macOS 15+`** 上的原生后台守护程序（宿主包 `~/Applications/gdd.app`，命令软链 `./bin/gdd`，监听本地套接字 `gdd.sock`，纯本机驱动、无云端付费 API 分支）：

- **会话隔离与按需单屏虚拟舞台**：所有问答、关联应用与槽位任务均使用独立侧边栏会话（按唯一会话编号 `c_...` 绑定）。基于内核显示角色 `DisplayRole`（读取 IOKit 物理帧缓冲与合盖状态）统一托管单一固定身份虚拟副屏（`0x4744:0x4402`）：纯无头空闲态保持 **0 块虚拟屏**，任务活跃期间按需租用单块 `1920x1080` 无头画布并在空闲 `15s` 后自动回收；有物理屏时自动停放在避开触发角的边角并与全部在线人类显示器保持零重叠，配低延迟光标空气墙（支持 `30s` 冷却熔断自愈，每小时上限 3 次）与 `0ms` 拓扑重配冻结；检测到 UU 远程等外部虚拟观察屏时自动解镜像、默认切换右下对角停靠并启用零硬件回弹钳制与舞台内点击/滚轮拦截（只读 `nsevent_fallback` 下诚实上报 `cursorWallActive: false`）；不支持虚拟副屏时退回 `@TaskLocal` 零回拉 `keep_behind` 模式。
- **共享队列、未锁屏息屏续跑、DarkWake/锁屏硬冻结与抗休眠单调租约**：Antigravity、Codex、Claude Desktop 与 Cursor 共享同一 SQLite WAL 账本与热加载配置文件 `<stateDir>/config.json`。单批支持 `1..12` 路任务（最多 6 个隔离槽位、6 路问答/关联应用或 6 路原生生图并发，超出部分按 FIFO 自动排队补位）；有在途负载期间按引用计数持有系统防休眠/App-Nap 断言（零亮屏脉冲，绝不闪亮息屏显示器），空闲或系统休眠 / `DarkWake` 时立即归零为 `0` 断言。未锁屏息屏且 `Gemini.app` 停靠在活跃虚拟副屏期间继续允许 File Bus 回收、队列推进与虚拟副屏 UI 自动化（不做拓扑变更）；锁屏与系统休眠 / `DarkWake` 严格冻结自动化与回收并保活租约及 `pending-` 绑定计时。槽位租约严格基于单调运行时间追踪累计活跃时长（`accumulatedActiveSeconds`，硬上限 `3h`，重启接单前同步预热 `300s` 保护窗口），并配合四态生成探测（`.indeterminate` 保守续租不误杀）；槽位意外中断时通过 APFS `clonefile` 秒级保存快照并自动续跑最多 `2` 次。
- **零令牌等待与零界面后台自洁**：生命周期钩子响应约 `7–14 ms`；槽位完成信号通过内核文件事件 `DispatchSource` 唤醒，等待期消耗 `0` 主控令牌。5 秒后台心跳**不做任何侧边栏菜单自动删除或右键消未读蓝点操作**，仅每 10 分钟纯磁盘清理超期重型快照、剥离超 7 天账本重字段并推进队列/恢复隔离槽位；侧边栏 `c_...` 托管会话按需通过 `gdd gc [--dry-run]` 回收（`inspect(summary)` 只读返回 `reclaimable_sidebar_chats`），绝不触碰个人聊天。

## 1. 标准工作流

1. **直接调用 `dispatch` 派单（Antigravity 内工具前缀为 `gemini-desktop-dispatch_gdd`）**：
   - **短中任务同步直调**：未传异步开关 `detach: true` 且未指定等待秒数 `wait_seconds` 时，按任务规模自动分级等待：
     - 单路或 `1..6` 路普通 Ask / 关联应用 / 桌面生图：默认等待 `100s`
     - `7..12` 路多波次 Ask / 关联应用 / 桌面生图：默认等待 `600s`
     - 隔离槽位任务或开启独立盲审 `review_gate: true`：默认等待 `1800s`（续等工具 `continue` 默认等待 `100s`）
   - **耗时重活或多路并发（单批 `1..12` 路 `tasks`）**：先调 `dispatch({ ..., detach: true })` 秒级拿到 `job_ids`（空闲授权槽位立即启动，其余以 `queued` 状态落盘排队），再按宿主客户端选择等回方式：
     - **Antigravity（支持后台命令完成唤醒）**：用后台命令 `run_command`（设 `WaitMsBeforeAsync: 500`，通知超时对齐内层等待上限；若提前唤醒且 `all_terminal: false` 则继续续等）执行：
       ```bash
       "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids <id1,id2,...> --timeout 1200
       ```
     - **Codex（已配置 `tool_timeout_sec = 1800`）**：优先用单条阻塞 MCP 调用一次等齐全部任务（0 轮询、严禁在 `all_terminal: false` 时半途交卷）：
       ```json
       {"action": "wait", "job_ids": ["<id1>", "<id2>"], "wait_mode": "all", "wait_seconds": 1500}
       ```
       仅在需边等边并行做本地检查时改跑终端 `gdd wait --timeout 1200`（上限 `1800`，每 60 秒输出一次 stderr 进度心跳）。
2. **主控限 2 步定界，日常留空 `folder` 走隔离槽位池**：
   - 日常代码与文档任务**留空目录参数 `folder`**，统一传槽位模式 `slot_mode: "git"` + 源仓库 `source_repo`（或 `slot_mode: "pack"` + `files`/`repo`），复用预授权的 `~/gemini-slots/slot-1..6`。不要把未在 `Gemini.app` 单独授权的业务原目录传给 `folder`。
   - **Git 槽位克隆与合入规则**：`slot_mode: "git"` 克隆源仓库最新已提交 `HEAD`（已追踪文件的未提交改动自动导出为 `inputs/WORKING_TREE.patch`，**未追踪文件不会进入槽位 `workspace/`**，派单前请先提交或用 `files` 传入）。完工后引擎将隔离分支 `gemini/slot-<n>-<slug>` 拉回源仓库本地并生成 `<stateDir>/runs/<job_id>/changes.patch`，核验无误后在源仓库执行 `git merge <branch>` 或 `git apply --3way <harvest.patch_path>` 即可合入。
   - 若用户暂仅授权 `slot-1..4`，引擎自动过滤并平稳调度已授权槽位；补授权 `slot-5`/`slot-6` 后自动升至 6 路并发。
3. **断点快照与最多 2 次自动续跑**：
   - 槽位任务说明 `BRIEF.md` 约定 20 分钟内阶段落盘。运行中若遇异常中断（`failed` / `conversationNotFound` / `emptyResponse`），引擎保留槽位现场，先生成 APFS 写时复制快照 `partial-attempt-<n>` 并轮换校验令牌 `run_nonce`，优先在原对话续跑，会话丢失则新开 Task 会话接力，最多自动续跑 `2` 次。
   - 命中限流或额度告警时写入档位冷却表 `tier_cooldowns`（冷却 15 分钟）并保存快照，不盲目重试。2 次续跑仍失败时保留 `partial-final` 快照并返回快照路径 `partial_snapshot_path`，后续可调 `continue({ action: "resume", job_id })` 恢复进空闲槽位继续完成。
4. **尊重路由档位，严守审批静默挂起与退槽先停**：
   - 调用 `dispatch` 时禁止私自降档传 `model: "hydrogen"` 或 `level: "low"`（仅用户原文显式写 `@g[...]` 方括号时放行）。
   - 常规工具/写入审批默认在后台静默挂起为 `status: "needs_approval"` 并续租槽位（不拽回主屏抢焦点，仅浏览器外跳或 OAuth 登录弹窗召回主屏）。单槽挂起审批不再全局堵死其余空闲槽位；仅窗口存在阻塞模态弹窗或人工召回驻留时，新任务自动安全排队（`queued_waiting_for_window_unblock`），非槽位 `needs_approval` 计入 6 路并发上限，且自动清理中断 GC 遗留的孤儿删对话确认框。收到 `needs_approval` 时立即停手（严禁自动点确认、严禁提前释槽），把弹窗说明 `approval_prompt`、按钮列表 `approval_buttons` 与任务编号 `job_id` 原样交给用户确认，再调用 `continue({ action: "approve", job_id, approve_button })` 按完整按钮名精确点击。
   - 取消任务或回收超时孤儿槽位前会先点击 `stop_button`（孤儿巡检按单调累计活跃时长 `3h` 封顶，窗口未就绪或弹窗遮挡返回 `.indeterminate` 时保守续租 `+300s` 防误杀）；若无法确认已停止生成，槽位转入 `quarantined` 隔离状态（后台每 180 秒重试确认、最长 10 分钟），防止新任务与残留写入冲突。
5. **本地核验后交付并保留尾注**：
   - 核查产出文件（`saved_to` / `outputs/` / `changes.patch`）、校验结果 `verify` 或独立盲审单号 `blind_review.review_run_id`，向用户交付时保留桌面端原始状态尾注。

## 2. 三项 MCP 工具与配套命令速查

### 2.1 派发工具 `dispatch`

- **输入与多路任务**：
  - `prompt` | `tasks`（`1..12` 路；元素可为提示词字符串，或单路配置对象 `{ prompt, output_file?, aspect_ratio?, input_files?, connected_app?, role? }`）
  - `intent`（`auto` | `quick` | `deep` | `brainstorm` | `review` | `build`）、`parallel`（`bool`）、`mode`（`ask` | `task`）、`model`、`level`（`low` | `medium` | `high`，Task 模式自动忽略）
- **槽位与上下文文件**：
  - `slot_mode`（`git` | `pack` | `none`）、`source_repo`、`repo`、`diff`、`folder`（**日常留空**）
  - `files`：路径字符串数组，或 `{ path, start_line?, end_line?, as_name? }`（支持文本行号切片，以及 `slot_mode: "pack"` 下二进制图片/文档 APFS 零拷贝入槽）
  - **满槽诚实排队与多路展开规则**：附带 `repo` 或 `files` 且超 `16 KB` 的上下文会自动升级为零截断隔离槽位，即使 6 个授权槽位全忙也会诚实进入 SQLite FIFO 队列等候，绝不静默退回 `90,000` 字符截断的普通问答（全仓代码审计建议显式传 `slot_mode: "git"` + `source_repo`，多文档工作包传 `slot_mode: "pack"`）。单条提示词的 `review` / `brainstorm` 默认单路执行，仅在显式传 `parallel: true`（或 `@g compare`）时展开多视角并发；其中槽位模式下传 `parallel: true` 需至少有 `2` 个空闲已授权槽位才会自动展开双视角，否则按单路入槽。
- **桌面原生生图池（`command: "image"`）**：
  - 支持 `1..12` 路统一 FIFO 队列（最多 6 路同时生成，超出自动排队；通过输入框「工具 / Tools」菜单开启生图）。
  - `aspect_ratio`：支持 10 种标准画幅（`1:1` | `16:9` | `9:16` | `21:9` | `4:3` | `3:4` | `3:2` | `2:3` | `4:5` | `5:4`）。
  - `input_files`：最多 6 张参考图（单张 `≤20 MB`，按是否含透明像素自动压缩为 JPEG 或无损 PNG 暂存）。粘贴采用本机专属双载荷瞬态防同步写入（`prepareForNewContents(with: [.currentHostOnly])` 阻断 iCloud 通用剪贴板 + `org.nspasteboard.*` 标记 + 图片数据与 `public.file-url`）及菜单栏直接粘贴，空闲检测仅看键盘与外部剪贴板静默（忽略远程桌面鼠标微抖动），重试前单次快照并结合 O(1) `changeCount` 与五重同源回声校验（确保远控回写不吞原内容、用户中途新复制不被覆写），在剪贴板锁内确认挂载后恢复原剪贴板，遇同源抢占自动退避重试最多 1 次（共尝试 2 次）。
  - `output_file`（单图，导出短边 `≥1024px` 原图：`.png` / `.tiff` 或 `0.92` 质量 `.jpg`/`.jpeg`）与 `output_dir`（**仅限 `command: "image"`**，批量输出 `cand-01.png..` 与清单文件 `manifest.json`）。
- **关联应用（`connected_app`）与多模态 Ask**：
  - `connected_app`：支持在 `dispatch`（顶层或 `1..12` 路 `tasks`，最多 6 路并发、超出 FIFO 排队）及 `continue(action: "reply")` 中调用桌面端 `@` 弹层内的关联应用（如 `Gemini Notebook`、`Google Workspace`、`Google Pomelli`、`Verify AI`），保留原生提及结构 `ToolMentionSpan`。
  - **正交互斥边界**：`connected_app` 仅支持桌面 Ask 模式，与 `command: "image"`、`aspect_ratio`、`output_dir` 及 Task/槽位模式严格互斥；**生图会话与关联应用会话正交隔离，续聊时不可互相切换**（关联应用会话之间或与普通 Ask 之间可正常追问切换）。
  - **诚实报错与提图降级**：目标应用不存在或未连接时直接返回 `CONNECTED_APP_UNAVAILABLE`（不静默回退）；授权弹窗、写入确认或「在浏览器中打开」外跳一律硬停返回 `needs_approval`；普通 Ask 与关联应用单轮回复若包含图片卡片会自动提图落盘（短边 `≥256px`），若仅返回文字或提图失败但有正文则干净交付正文（不生成伪生图批次 `manifest.json`）。
  - 普通文字 Ask 也支持传入参考图 `input_files` 看图问答（Task/槽位传二进制附件请统一用 `files`）。
- **校验、异步与超时**：
  - `verify`（固定枚举：`none` | `auto` | `build` | `test` | `html_check`；宿主机 `build` / `test` 仅限 `slot_mode: "git"`）
  - `review_gate`（`bool`：先快照释放槽位触发补位，再异步发起独立盲审，默认 `Neon`、冷却期切 `Carbon`，单号见 `blind_review.review_run_id`）
  - `detach`（`bool`）、`output_file`、`session_id`、`wait_seconds`（`15..1800`）

```json
// 示例 A：单页原型入槽 + HTML 静态校验（留空 folder）
{
  "prompt": "根据 inputs/ 需求简报制作可交互单页原型 HTML 并输出到 outputs/index.html",
  "intent": "build",
  "slot_mode": "pack",
  "files": ["/abs/path/to/brief.md"],
  "verify": "html_check",
  "detach": true
}

// 示例 B：多路全仓分块盲审（全仓访问统一用 slot_mode: "git" + source_repo，超出自动入 SQLite FIFO 队列）
{
  "tasks": [
    "模块 1 边界审计与修复方案",
    "模块 2 并发竞态排查",
    "模块 3 SQLite 账本兼容性核查",
    "模块 4 CLI 参数解析检查",
    "模块 5 安装脚本同步审计",
    "模块 6 单元测试覆盖率补齐清单"
  ],
  "slot_mode": "git",
  "source_repo": "/abs/path/to/repo",
  "detach": true
}

// 示例 C：隔离编码 + 宿主机测试 + 独立盲审
{
  "prompt": "重构配置解析模块并补齐边界测试",
  "intent": "build",
  "source_repo": "/abs/path/to/repo",
  "slot_mode": "git",
  "verify": "test",
  "review_gate": true,
  "detach": true
}
```

### 2.2 续等工具 `continue` 与命令行 `gdd wait`

- **命令行后台等待**（支持单个或多个逗号分隔单号，默认 `1200` 秒、有效区间 `15..1800` 秒，每 60 秒输出进度心跳并推进队列）：
  ```bash
  "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids job-1,job-2 --wait-mode all --timeout 1200
  ```
- **MCP `continue` 参数**（16 项正式参数）：
  `action`（`wait` | `reply` | `approve` | `tick` | `harvest` | `cancel` | `resume`）、`job_id`、`job_ids`、`wait_mode`（`all` | `any`）、`conversation_id`、`prompt`、`approve_button`、`files`、`input_files`、`connected_app`、`aspect_ratio`、`repo`、`diff`、`output_file`、`detach`、`wait_seconds`（`15..1800`，默认 `100`）。
  - `reply`：原会话追问，可补充文本 `files` / `repo` / `diff`、贴参考图 `input_files`、在 Ask/关联应用会话续调 `connected_app`，或在生图会话传 `aspect_ratio` 改画幅（生图会话与关联应用会话不可跨类互切）。
  - `approve`：对 `needs_approval` 任务按用户确认的完整按钮标签 `approve_button` 精确放行。
  - `resume`：把失败或取消任务留下的半成品快照 `partial_snapshot_path` 恢复进空闲槽位继续执行。
  - `tick`：清理超过 1 小时失联的非槽位陈旧 Ask 记录，并推进待入槽队列。

### 2.3 检查工具 `inspect` 与运维子命令（`stage` / `gc` / `update`）

- **`inspect` 参数**：`scope`（`summary` | `doctor` | `slots` | `profile`，省略时按其余参数自动推导）、`live_smoke`、`include_models`、`list_folders`、`set_profile`（`balanced` | `power` | `fast`）、`slot_action`（`init` | `status` | `release`）、`slot`（`slot-1..slot-6` 或 `lease_id`）。其中 `summary` 会一并输出排队计数 `counts.queued`、排队列表 `queued_tasks`、待审批列表 `needs_approval_tasks`、限流冷却 `tier_cooldowns`、只读可回收侧边栏会话数 `reclaimable_sidebar_chats`、6 槽状态与只读更新缓存快照 `update`。
- **虚拟副屏管理 `gdd stage`**：
  - 诊断：`gdd stage status [--json]`、`gdd stage doctor [--json]`（查看内核显示角色 `DisplayRole`、虚拟屏坐标、挂载边、四角留白、程序坞与触发角、空气墙后端 `cgeventtap` / `nsevent_fallback` / `disabled` 与熔断自愈状态）以及 `gdd doctor --live-smoke [--json]`（无损零发送四步实机自检，忙槽/前台/非活跃会话自动安全跳过返回退出码 `2`）。纯无头机器空闲时保持 `0` 块虚拟屏，输出 `stage: offline | mode=keep_behind` 属正常零占用待命态（此时执行 `gdd stage recall` 会返回 `primary_display_missing`）。开发维护者可运行 `bash scripts/verify-redlines.sh` 校验版本锚点与架构红线。
  - 控制：`gdd stage on`（纯无头空闲时仅启用按需模式并保持 `0` 屏，有任务时自动租用 `1920x1080` 无头画布）、`gdd stage off`（持久化写入 `backend = none`，重启也不自动拉起）、`gdd stage edge <auto|right|left|top|corner>`（检测到 UU 远程等外接虚拟屏时 `auto` 默认取右下对角）、`gdd stage wall <on|off>`、`gdd stage hotkey <ctrl+opt|opt|none>`、`gdd stage park`、`gdd stage recall`。
- **垃圾回收 `gdd gc`**：
  - 后台自动运行（零界面触碰）：磁盘快照每 10 分钟自动清理（保留 `outputs/` 与 `changes.patch`，完结副本 ≥24 小时、失败快照 ≥72 小时、总上限 4 GB），超 7 天账本重字段原地剥离；5 秒后台心跳**不执行任何侧边栏自动删除或右键消未读蓝点**。
  - 侧边栏按需预览或回收：`gdd gc [--dry-run] [--older-than <30m|2h|24h|0s>] [--include-images] [--limit <1..200>] [--state-dir <path>] [--socket <path>] [--json]`，执行前自动将窗口停靠至自有虚拟副屏，仅清理账本登记的 `c_...` 托管会话（完结隔离槽位 `0s`、失败/取消槽位保留 30 分钟，普通问答保留最近 10 条及 5 分钟宽限，生图保留最近 15 张及 10 分钟宽限，未落盘生图与个人聊天永不删除，前台任务到来时合作式让路）。
- **按需更新检测与升级 `gdd update`**：
  - 后台不做 24 小时自动联网轮询，也不在 `dispatch` 返回值中注入 `update_notice`；核查结果独立保存在私有文件 `<stateDir>/update_state.json`，供 `inspect`、`gdd doctor` 与 `gdd version` 只读展示。
  - 手动核查与升级：`gdd update --check [--json]` 按需联网核查官方清单 `plugin.json`；空闲时直接运行 `gdd update [--json]`（先校验无活跃/排队/待审批任务与占用槽位，若本地官方 `main` 源码目录干净完好则执行 `git pull --ff-only` 与 `./install.sh --upgrade`，若原源码目录已删除则自动浅克隆官方 `main` 到私有临时目录完成升级并清理；也可用 `gdd update --set-source <dir>` 更新源码路径）。

## 3. 路由档位与安全红线

统一配置文件：`<stateDir>/config.json`（默认 `~/.gemini/antigravity/plugin_data/gemini-desktop-dispatch/config.json`，支持 `GDD_STATE_DIR` 覆盖，修改按文件时间戳热生效）。引导定位环境变量仅保留 4 个：`GDD_STATE_DIR`、`GDD_SLOTS_ROOT`、`GDD_CLIENT_KIND`、`GDD_SESSION_ID`（另自动识别宿主 `CODEX_*` / `ANTIGRAVITY_*` 会话变量）。

| 档位 | 默认并发 | `quick` | `deep` | `brainstorm`（默认单路；`parallel: true` 展开） | `review`（默认单路；`parallel: true` 展开） | `build`（Task 模式，无 `level`） |
|---|---|---|---|---|---|---|
| **`balanced`**（默认） | `2` | `Hydrogen` · `medium` | `Neon` · `high` | `Neon` · `high`（展开 3 路 `Neon`） | `Carbon` · `high`（展开 2 路 `Carbon` + `Neon`） | `Carbon`（自动入槽） |
| **`power`** | `6` | `Carbon` · `medium` | `Neon` · `high` | `Carbon` · `high`（展开 3 路 `Carbon` + `Neon` + `Carbon`） | `Carbon` · `high`（展开 2 路 `Carbon` + `Neon`） | `Carbon`（自动入槽） |
| **`fast`** | `2` | `Hydrogen` · `low` | `Hydrogen` · `medium` | `Hydrogen` · `medium`（展开 2 路 `Hydrogen`） | `Carbon` · `medium`（展开 2 路 `Carbon` + `Neon`） | `Hydrogen`（自动入槽） |

- **双端技能自动同步**：运行 `./install.sh` 时若存在 `~/.codex`，自动创建或刷新 `~/.codex/skills/gemini-desktop-dispatch` 软链（用户自建非软链目录自动跳过不覆盖）。
- **模式边界**：Ask 模式设置模型与思考深度（`auto` 无深度）；Task 模式与槽位仅选模型、跳过 `level`。
- **安全红线**：校验参数 `verify` 仅接受固定枚举（`none` | `auto` | `build` | `test` | `html_check`）；严禁传入真实 `.env`、私钥与受限系统/工具链软链；在 `Gemini.app` 中仅逐个授权 `slot-1..6` 子目录，切勿授权整个用户主目录 `~`。
