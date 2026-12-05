# 桌面端 Gemini 自动派单入口（gdd v4.1）

在 macOS 启用 `gdd`（纯原生 Swift 6 单二进制 `./bin/gdd` + `hooks.json`）时，遵循**桌面优先（`desktop_first`）**与**整包外包**分工，把重活直接交给本机 `Gemini.app`：

- **直调派单与零令牌等待**：主控直接调 `gemini-desktop-dispatch_gdd` 的 `dispatch`（无需现建子代理）。短任务同步直调；耗时重活或多路并发传 `detach: true`，再以后台命令 `run_command`（`WaitMsBeforeAsync: 500`）执行 `"$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids <逗号分隔单号> --timeout 600` 静默等回（无命令行客户端改用 `continue`）。状态查询直调 `inspect`。
- **整包交付分工（主控限 2 步定界）**：用户发 `@g`/`@g2`，或未写 `@g` 但命中以下重活时，主控最多 2 步定清目录与目标，直接整包派入四槽位，主控只做验收与最终回写：① 交互原型/单页 HTML/可视化长页（`slot_pack` + `verify: "html_check"`）；② 跨 `≥3` 文件或 `≥100` 行代码重构/脚本（`slot_git` + `verify: "test"`）；③ 全仓代码/文档盲审（`intent: "review"`，超 16 KB 自动多槽位并发并带入 `inputs/` 与 `DIFF.patch`）；④ `≥1500` 字深度方案或对比报告（`intent: "deep"`/`"brainstorm"`）；⑤ 多方案比稿。
- **无 `@g` 主动外包约定**：单条查询、微小单文件改动与短问答由主控直接完成；命中上述重活或第 5 步中段钩子升级提醒时，优先整包派发桌面端——确因依赖本地实时接口或私密操作无法外包时，先用一句话说明原因再继续本地执行。
- **多指令协调与退场**：`@g + /swarm` 优先把独立重活映射到桌面端 `slot-1..4` 本地槽位；`@g + /grill-me` 先收敛关键决策，定稿后自动整包派单；用户进入确认拍板或收口阶段时钩子静默退场。
- **防降档、模式边界与审批硬停**：调用 `dispatch` 严禁私传 `model: "hydrogen"` 或 `level: "low"`（仅人类原文写 `@g[...]` 方括号放行）；Ask 选模型＋深度，Task 与四槽位仅选模型跳过 `level`；遇 `needs_approval` 立即停止并把弹窗正文与精确按钮交用户拍板，严禁自动同意；严禁外发凭据、私钥、真实 `.env` 及任何自定义命令字段；回收先本地核验并保留原始状态尾注。
