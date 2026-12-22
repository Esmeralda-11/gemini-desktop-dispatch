# 桌面端自动派单规则（`gdd` v5.9.0）

在 Apple Silicon `macOS 15+` 环境启用 `gdd`（命令入口 `./bin/gdd` + 生命周期钩子 `hooks.json`）时，统一走**纯本机桌面驱动**（无云端付费 API 依赖），把耗时重活整包交给本机 `Gemini.app` 并发执行（6 个隔离槽位 `slot-1..6` + 本地 SQLite WAL 队列 `1..12` 路 FIFO 排队 + 按需单屏隐形虚拟舞台与光标空气墙防抢焦，纯无头空闲 0 屏、兼容 UU 远程等外接虚拟屏、未锁屏息屏且已停靠虚拟副屏可静默续跑且零亮屏脉冲、锁屏与系统休眠/DarkWake 硬冻结且空闲/休眠零断言，可通过 `gdd stage [status|doctor|on|off|edge|wall|hotkey|park|recall]` 与 `gdd doctor --live-smoke` 检查或调节）：

## 1. 直调派单、满槽排队与零令牌等待

- **直接调 `dispatch`**：主控直接调用 `gdd` MCP 的派发工具 `dispatch`（Antigravity 内前缀为 `gemini-desktop-dispatch_gdd`；无需先建子代理，单批支持 `1..12` 路 `tasks` 或 `@g compare`）。满槽或窗口存在阻塞弹窗/人工召回驻留时，超出或受阻任务自动以 `queued` 落盘排队并按 FIFO 补位（阻塞标记 `queued_waiting_for_window_unblock`），不会报错中断。
- **异步等待方式**：短任务同步直调；长任务或多路并发传 `detach: true`：
  - **Antigravity**：通过后台命令 `run_command`（`WaitMsBeforeAsync: 500`，通知超时设为宿主上限；提前返回且 `all_terminal: false` 时继续续等）执行 `"$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids <逗号分隔单号> --timeout 1200`。
  - **Codex 或无终端客户端**：调用单条阻塞 MCP `continue({ action: "wait", job_ids: [...], wait_mode: "all", wait_seconds: 1500 })` 等齐全部终态。
- **状态查询**：直接调用检查工具 `inspect`（`summary` 自动清理超 1 小时失联问答单并返回 `queued_tasks`、`needs_approval_tasks`、`tier_cooldowns`、只读可回收侧边栏会话数 `reclaimable_sidebar_chats` 与槽位状态）。

## 2. 整包外包分工（主控限 2 步定界，日常留空 `folder`）

用户发送 `@g` / `@g2`，或未写 `@g` 但命中以下重活时，主控最多用 2 步确认目录与目标，**留空 `folder`**，通过 `slot_mode` + `source_repo`/`repo`/`files` 整包派入 `slot-1..6`（若仅授权 `slot-1..4` 会自动只用已授权槽位；严禁把未授权业务原目录传给 `folder`）：

1. **交互原型 / 单页 HTML / 可视化长页**：传 `slot_mode: "pack"` + `verify: "html_check"`。
2. **跨 `≥3` 文件或 `≥100` 行代码重构与脚本**：传 `slot_mode: "git"` + `verify: "test"`。代码槽位克隆源仓库已提交 `HEAD`（未追踪新文件请先提交或用 `files` 传入），完工后在源仓库执行 `git merge <branch>` 或 `git apply --3way <harvest.patch_path>` 合入。
3. **全仓代码或长文档盲审**：传 `intent: "review"` 并建议显式指定 `slot_mode: "git"`（配 `source_repo`）或 `"pack"`（附带 `repo` 或 `files` 且超 `16 KB` 时会自动升级入槽，满槽时诚实进入 SQLite FIFO 队列等候零截断槽位，绝不静默退回 `90,000` 字符截断问答；单条提示词默认单路执行，显式传 `parallel: true` 展开双视角并发时，槽位模式需至少 `2` 个空闲已授权槽位，否则退回单路入槽）。
4. **`≥1500` 字深度方案、调研或架构对比**：传 `intent: "deep"`，或传 `intent: "brainstorm"`（默认单路，显式传 `parallel: true` 或 `@g compare A vs B` 展开多视角比稿）。
5. **桌面原生批量生图（`command: "image"`）**：`dispatch({ command: "image", tasks: [...], output_dir, aspect_ratio, input_files })` 支持 `1..12` 路队列（最多 6 路并发）、10 种画幅与最多 6 张参考图（单张 `≤20 MB`），本机导出短边 `≥1024px` 原图（`.png` / `.tiff` 或 `0.92` `.jpg`/`.jpeg`）与批量清单 `manifest.json`（`output_dir` 仅限生图模式）。
6. **关联应用（`connected_app`）与多模态看图问答**：
   - 调用桌面端 `@` 关联应用（如 `Gemini Notebook`、`Google Workspace`、`Google Pomelli`、`Verify AI`）时传 `connected_app`（支持 `dispatch` 1..12 路队列及 `continue({ action: "reply" })`）。
   - `connected_app` 与 `command: "image"`、`aspect_ratio`、`output_dir` 及 Task/槽位严格互斥；**生图会话与关联应用会话正交隔离，续聊不可互相切换**。
   - 应用缺失或未连接时直接返回 `CONNECTED_APP_UNAVAILABLE`；遇到授权、写入或外链跳转弹窗严格走 `needs_approval` 硬停；普通 Ask 与关联应用回复若带图片卡片自动提图落盘，纯文本或提图失败但有正文时直接交付正文。
   - 普通 Ask 支持传 `input_files` 贴参考图追问；要把多张图片送进任务槽做对比打分时，用 `slot_mode: "pack"` 配合 `files: [{ path, as_name }]` 零拷贝入槽。

## 3. 自动续跑、主动钩子与后台自洁

- **断点快照与最多 2 次自动续跑**：槽位意外中断时自动保留现场、生成 APFS `clonefile` 快照并续跑最多 `2` 次（优先原会话，丢失则新窗挂接同一槽位；遇限流写入 `tier_cooldowns` 冷却 15 分钟）。仍失败时返回快照路径 `partial_snapshot_path`，可用 `continue({ action: "resume", job_id })` 恢复。
- **无 `@g` 主动外包与多技能配合**：单条查询、小幅单文件修改与简短问答由主控直接完成。无 `@g` 首步重活提醒与第 5 步中段钩子默认在 `power` 档开启（`balanced` / `fast` 档可在 `config.json` 设 `"proactive_hook": true` 开启；若因依赖本地实时环境无法外包，先一句话说明原因）。`@g + /swarm` 将独立重活分片派入 6 槽池；`@g + /grill-me` 先收敛关键决策再整包派单。
- **后台零界面自洁与按需 `gdd gc`**：5 秒后台心跳**不做任何侧边栏自动删除或右键消未读蓝点操作**，仅执行每 10 分钟纯磁盘超期重型快照清理（总上限 4 GB，完结副本 24 小时、半成品 72 小时，永久保留 `outputs/` 与 `changes.patch`）、超 7 天历史记录重字段原地剥离、队列推进、空闲 15 秒无头单画布回收与孤儿/隔离槽位巡检（采用抗休眠单调累计活跃时长上限 3 小时 + 守护进程启动 300 秒保护窗口，四态生成探测遇 `.indeterminate` 保守续租不误杀并自动清理残留删对话弹窗；退槽前先点 `stop_button`，未确认停妥则置为 `quarantined` 每 180 秒重试恢复、上限 10 分钟）。侧边栏 `c_*` 托管会话统一通过 `gdd gc [--dry-run]` 按需清理（执行前自动停靠至自有虚拟副屏，完结槽位 `0s`、失败/取消槽位保留 30 分钟、普通问答留最近 10 条 + 5 分钟、生图留最近 15 张 + 10 分钟，未落盘生图与个人对话永不删除），`inspect(summary)` 通过只读字段 `reclaimable_sidebar_chats` 安静提示可回收数量。

## 4. 防降档、审批硬停、更新升级与安全红线

- **严禁私自降档**：调用 `dispatch` 不得私传 `model: "hydrogen"` 或 `level: "low"`（仅用户原文写 `@g[...]` 方括号时放行）。Ask 选模型＋深度，Task 与槽位仅选模型、跳过 `level`。
- **按槽静默挂起审批与严格硬停**：常规工具调用或文件写入确认默认在后台按槽静默挂起为 `needs_approval`（自动续租当前槽位、不把 `Gemini.app` 拽回主屏抢焦点，也不阻断其余空闲槽位继续排队执行），仅浏览器外跳或 OAuth 登录授权弹窗召回主屏（未锁屏息屏时延迟至亮屏且仍待审批再召回，不打断虚拟副屏续跑）；窗口存在阻塞弹窗或人工召回驻留时，后续派单平滑入队等待（`queued_waiting_for_window_unblock`），跨会话弹窗归因校验防止张冠李戴；收到 `needs_approval` 时立即停手（绝不代点确认、绝不提前释槽），将弹窗文本与按钮原样交用户拍板后再调 `continue({ action: "approve", job_id, approve_button })`。
- **按需核查与一键升级**：后台不做 24 小时定时联网轮询，也不在 `dispatch` 注入 `update_notice`。需要检查更新时运行 `gdd update --check`（结果写入独立私有文件 `update_state.json`，供 `inspect` / `gdd doctor` / `gdd version` 只读展示）；用户要求升级或手动执行时，在空闲状态运行 `gdd update` 即可自动升级（原源码目录已删时自动浅克隆官方 `main` 完成升级）。
- **凭据与交付核验**：严禁外发私钥、凭据与真实 `.env`，校验参数 `verify` 仅接受固定枚举（`none` | `auto` | `build` | `test` | `html_check`）；回收结果先在本地核验，交付时保留桌面端原始状态尾注。
