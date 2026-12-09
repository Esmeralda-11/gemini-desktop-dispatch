# 桌面端 Gemini 自动派单入口（gdd v5.1）

在 macOS 启用 `gdd`（纯原生 Swift 6 单引擎常驻守护进程 `./bin/gdd` + `hooks.json`）时，遵循**桌面优先（`desktop_first`）**与**整包外包**分工，把重活直接交给本机 `Gemini.app`（6 物理槽位 `slot-1..6` + SQLite WAL 自动排队 + Ask/Task 统一持久化侧边栏会话防串台 + 虚拟舞台底层隔离防抢焦）：

- **直调派单、满槽自动排队与零令牌等待**：主控直接调 `gemini-desktop-dispatch_gdd` 的 `dispatch`（无需现建子代理，单次支持 `1..12` 路 `tasks` 或 `@g compare`）。即使当前已授权槽位全满，超出任务也会自动以 `queued` 落盘排队并按 FIFO 自动顶上，绝不报错干等。短任务同步直调；耗时重活或多路并发传 `detach: true`，再以后台命令 `run_command`（`WaitMsBeforeAsync: 500`）执行 `"$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids <逗号分隔单号> --timeout 600` 静默等回（无命令行客户端改用 `continue`）。状态与排队查询直调 `inspect`（`summary` 自动回收超 1 小时僵尸 Ask 单并展示 `queued_tasks`）。
- **整包交付分工（主控限 2 步定界，日常留空 `folder`）**：用户发 `@g`/`@g2`，或未写 `@g` 但命中以下重活时，主控最多 2 步定清目录与目标，**留空 `folder`**，通过 `slot_mode` + `source_repo`/`repo`/`files` 直接整包派入 `slot-1..6`（未授权 `slot-5`/`slot-6` 时自动平稳只用已授权槽位，切勿把未授权项目原目录传给 `folder`）：① 交互原型/单页 HTML/可视化长页（`slot_pack` + `verify: "html_check"`）；② 跨 `≥3` 文件或 `≥100` 行代码重构/脚本（`slot_git` + `verify: "test"`）；③ 全仓代码/文档盲审（`intent: "review"`，超 16 KB 自动多槽位并发并带入 `inputs/` 与 `DIFF.patch`）；④ `≥1500` 字深度方案或对比报告（`intent: "deep"`/`"brainstorm"`）；⑤ 多方案比稿。
- **分层自动续跑与半成品保底**：槽位异常中断时引擎自动保留半成品并最多续跑 `2` 次（优先原对话，对话丢失则新窗挂接同一槽位接力；遇限流/额度自动冷却不死磕）；若仍失败会输出 APFS 快照路径 `partial_snapshot_path`，可随时调用 `continue({ action: "resume", job_id })` 恢复进空闲槽位继续跑完。
- **无 `@g` 主动外包与多指令协调**：单条查询、微小单文件改动与短问答由主控直接完成；命中重活或第 5 步中段钩子提醒时优先整包派发桌面端（确因依赖本地实时接口无法外包时先一句话说明原因）。`@g + /swarm` 优先把独立重活分片映射到桌面端 6 槽池（满槽自动排队）；`@g + /grill-me` 先收敛关键决策，定稿后整包派单；确认收口阶段钩子静默退场。
- **防降档、模式边界与审批硬停**：调用 `dispatch` 严禁私传 `model: "hydrogen"` 或 `level: "low"`（仅人类原文写 `@g[...]` 方括号放行）；Ask 选模型＋深度，Task 与 6 槽位仅选模型跳过 `level`；遇 `needs_approval` 立即硬停（绝不自动同意、绝不释槽），把弹窗正文与精确按钮交用户拍板；严禁外发凭据、私钥、真实 `.env` 及自定义命令字段；回收先本地核验并保留原始状态尾注。
