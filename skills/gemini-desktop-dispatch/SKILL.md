---
name: gemini-desktop-dispatch
description: Apple Silicon macOS 15+ 纯原生 Swift 6 单引擎常驻守护进程插件（可执行文件 ./bin/gdd，版本 v5.5.0，零外部依赖）调度手册。通过派发工具 dispatch、续等工具 continue、检查工具 inspect 三项紧凑 MCP 工具、1..12 路统一 FIFO 队列与并发桌面对话生图池、单一热加载配置 config.json、零令牌后台等待命令 gdd wait、顶层虚拟舞台管理命令 gdd stage、零遥测更新检测与升级命令 gdd update、统一持久化侧边栏会话防串台、单一 SQLite WAL 共享账本与原生生命周期钩子，支持 Antigravity 与 Codex 协同调用本机桌面端应用 Gemini.app 6 槽位并发与自动排队执行重活。
---

# 桌面派单插件 `gemini-desktop-dispatch`（主程序 `gdd` v5.5.0）调度手册

所有功能由面向 **Apple Silicon `macOS 15+`** 的纯原生 Swift 6 单引擎常驻守护进程可执行文件 **`./bin/gdd`**（宿主应用包 `~/Applications/gdd.app`，采用辅助进程策略 `.accessory`，绑定统一本地套接字 `gdd.sock`，纯本机桌面驱动、零云端付费 API 分支）执行：问答与任务全链路统一走普通持久化侧边栏会话（原生会话唯一编号 `c_...` 防串台，完工后按 5 护栏自动消未读小蓝点并分层延时回收：普通任务/问答完工交付 ≥30 分钟自动清理，生图会话默认保护 ≥24 小时且至少最近 15 条，严格仅清理账本登记会话、绝不触碰个人对话，全部策略收敛至 `<stateDir>/config.json` 热加载并支持应急命令 `gdd gc`）；单一 SQLite WAL 账本跨 Antigravity 与 Codex 共享且重启不丢单，支持 **6 个物理隔离槽位 `slot-1..6` + 动态过滤已授权目录 + 1..12 路统一 FIFO 自动排队（含生图池与多路 `detach: true` 亚秒级预入队） + 全机型 6 档高度自适应避角虚拟舞台与会话层事件拦截器 `CGEventTap` 8ms/2pt 节流零黏滞光标空气墙防抢焦（支持权限恢复自动热升级） + 2 次分层自动续跑与原生 APFS `clonefile` 半成品快照保底**。生命周期钩子快返 `~7 ms`（激活 `~10–14 ms`），文件总线通过内核事件源 `DispatchSource` 唤醒，后台等待期消耗 `0` 主控令牌。

---

## 1. 标准工作流：直调派单 + 6 槽位整包入槽 + 满槽自动排队

1. **直接调用 `gdd` MCP 服务的 `dispatch`（Antigravity 内前缀为 `gemini-desktop-dispatch_gdd`；无需现建子代理，满槽自动入队不报错）**：
   - **短/中任务同步直调（按任务形态分级默认阻塞等待）**：未开启 `detach: true` 且未显式传 `wait_seconds` 时，普通 Ask 问答或 `1..6` 路单波次桌面生图默认等待 `100s`，`7..12` 路多波次桌面生图默认等待 `600s`，隔离槽位任务或开启独立盲审 `review_gate: true` 默认等待 `1800s`（续等工具 `continue` 默认等待 `100s`）。
   - **长重活或多路并发（单次最多 `12` 路 `tasks`，6 槽位并发）**：直调 `dispatch({ ..., detach: true, output_file: "/path/to/out.md" })` 秒级拿到全部 `job_ids`（空闲且已授权槽位立即点火，超出部分以 `status: "queued"` 原子落盘 SQLite WAL，槽位一释放按 FIFO 自动顶上），然后按宿主客户端选择最优零令牌等回方式：
     - **Antigravity（支持后台命令自动唤醒）**：用后台命令 `run_command`（设 `WaitMsBeforeAsync: 500`，并将宿主通知超时 `NotificationTimeoutSeconds` 设为与内层等待对齐或宿主允许上限；若宿主通知提前返回且 `all_terminal: false`，继续续等直至全部终态）执行：
       ```bash
       "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids <id1,id2,...> --timeout 1200
       ```
     - **Codex（无后台自动唤醒，已配 `tool_timeout_sec = 1800`）**：优先用**单条长阻塞 MCP 调用**一口气等齐全部并发路（0 轮询、0 令牌消耗、严禁在 `all_terminal: false` 时半路交卷）：
       ```json
       {"action": "wait", "job_ids": ["<id1>", "<id2>"], "wait_mode": "all", "wait_seconds": 1500}
       ```
       仅在需要边等边并行做本地检查时改用终端 `gdd wait --timeout 1200`（上限 `1800`，每 60 秒向 stderr 输出进度心跳），且必须等到 `all_terminal: true` 再汇总交卷。
     等待期间默认保持 `Gemini.app` 停靠避角虚拟舞台或底层常驻 `keep_behind` 不抢前台焦点，遇 `needs_approval` 或全部完成即刻返回并原子落盘 `output_file`。
2. **主控限 2 步定界 → 隔离槽位池整包交付（日常切勿手传 `folder`）**：
   - **防踩坑铁律**：日常代码与文档任务**留空 `folder`**，统一传 `slot_mode: "git"` + `source_repo`（或 `slot_mode: "pack"` + `files`/`repo`）走预授权隔离槽位池 `~/gemini-slots/slot-1..6`，切勿把未在 `Gemini.app` 单独授权的项目原目录传给 `folder`！
   - **代码槽位 `slot_mode: "git"` 克隆与合入闭环**：代码槽位克隆源仓库最新已提交 `HEAD`（已追踪文件的未提交修改自动导出为 `inputs/WORKING_TREE.patch`，**未追踪新文件 `untracked` 不会进入槽位 `workspace/`**，派单前请先提交或通过 `files` 显式传入）；完工回收会将隔离分支 `gemini/slot-<n>-<slug>` 拉回源仓库本地分支并生成 `<stateDir>/runs/<job_id>/changes.patch`，确认无误后在源仓库执行 `git merge <branch>` 或 `git apply --3way <harvest.patch_path>` 即可合入当前工作区。
   - 若 `slot-5`/`slot-6` 尚未在 `Gemini.app` 手动补授权，引擎会自动过滤并平稳调度已授权的 `slot-1..4`（零报错），补授权后自动解锁全部 6 槽并发。
3. **2 次分层自动续跑 + 原生 APFS `clonefile` 半成品保底 + 一键断点 `resume`**：
   - 槽位 `BRIEF.md` 内置 20 分钟阶段落盘契约；运行中若遇意外中断（`failed` / `conversationNotFound` / `emptyResponse`），引擎保留原槽位文件不清空，先通过原生 APFS `clonefile`（`CLONE_NOFOLLOW`）生成写时复制快照 `partial-attempt-<n>`、轮换 `run_nonce`，优先在原对话续跑（对话丢失则新开挂接同一槽位的 Task 对话接力），最多自动续跑 `2` 次。
   - 遇限流/额度告警自动写入档位冷却表 `tier_cooldowns`（冷却 15 分钟）并保存半成品快照，不盲目死磕；若 2 次续跑仍失败，最终保存 `partial-final` 快照并在返回 JSON 中暴露 `partial_snapshot_path`，随时可通过 `continue({ action: "resume", job_id: "<id>" })` 将半成品恢复进空闲槽位（满槽自动入队）继续完成。
4. **尊重用户路由档位，严守人工审批硬停**：
   - 调用 `dispatch` 时不要私自传 `model: "hydrogen"` 或 `level: "low"`（仅人类原文写 `@g[...]` 方括号覆盖时放行）。
   - 返回 `status: "needs_approval"` 时立即停止、绝不自动点击、绝不释槽，将 `approval_prompt`、`approval_buttons`、`job_id` 原样交用户拍板后再调 `continue({ action: "approve", job_id, approve_button })`。
5. **本地核验并保留尾注**：
   - 核查产出路径（`saved_to` / `outputs/` / `changes.patch` / `verify` / `blind_review.review_run_id`）后交付用户，保留桌面端原始状态尾注。

---

## 2. 三项 MCP 工具速查（`dispatch` / `continue` / `inspect`）

### 2.1 `dispatch` — 统一本机桌面派单（支持 1..12 路与自动入队）

- **核心参数**：
  - `prompt` | `tasks`（`1..12` 路并行，超出当前空闲授权槽位的任务自动进入 SQLite FIFO 队列；`tasks` 元素支持纯提示词字符串，或单路独立配置对象 `{ prompt, output_file?, aspect_ratio?, input_files?, role? }`）
  - `intent`（`auto` | `quick` | `deep` | `brainstorm` | `review` | `build`）
  - `parallel`（`bool`）、`mode`（`ask` | `task`）、`model`、`level`（Task 模式自动跳过）
  - `slot_mode`（`git` | `pack` | `none`）、`source_repo`（隔离 Git 克隆分支）、`repo`、`files`（支持路径字符串，或带行号切片与稳定别名的对象 `{ path, start_line?, end_line?, as_name? }`，支持文本切片及 `slot_mode: "pack"` 二进制图片/文档 APFS 零拷贝入槽）、`diff`
    - **满槽大体积盲审必看**：未显式传 `slot_mode` 时，超 `16 KB` 自动升级入槽及 `intent: "review"` 自动多槽展开（空闲槽 `≥2` 展开 2 路、`==1` 派 1 路）**仅在当前有空闲已授权槽位时触发**；若调用瞬间 6 槽全满且未显式指定 `slot_mode`，任务会退化为 `90,000` 字符预算（其中 `diff` 上限 `40,000` 字符）截断的普通问答。因此**全仓代码或长文档盲审请显式传 `slot_mode: "pack"`（或 `"git"`）**，确保满槽时进入零截断槽位队列等槽。
  - **桌面原生生图并发池与普通 Ask 看图问答**：`command: "image"` 纯本机驱动桌面端 Ask 模式原生「生成图片」（支持 `1..12` 路统一 FIFO 队列，最多 6 路并发、超出自动入队补位，零云端付费 API 分支）；配合 `aspect_ratio`（支持全部 **10 种标准画幅比例**：`1:1` | `16:9` | `9:16` | `21:9` | `4:3` | `3:4` | `3:2` | `2:3` | `4:5` | `5:4`）、`input_files`（最多 6 张参考图，单张 `≤20MB`，自动 `1536px` PNG 预处理与锁外空闲剪贴板守护）、`output_file`（单图，保存短边 `≥1024px` 原图：无损 `.png`/`.tiff` 或 `0.92` 高质量 `.jpg`/`.jpeg`）或 `output_dir`（批量自动输出 `cand-01.png..` + `manifest.json`）；普通文字 Ask（不传 `command: "image"`）亦支持直接传图片类 `input_files` 及原对话 `continue({ action: "reply", job_id, input_files })` 续图纯文本发问（不开生图芯片、不走提图分支，Task/槽位仍用 `files` 零拷贝入槽）。
  - `folder`（**日常留空**！仅在显式直挂已在 `Gemini.app` 手动授权的特定目录时使用；普通仓库/文件请用 `slot_mode` + `source_repo`/`repo`/`files`）
  - `verify`（闭集：`none` | `auto` | `build` | `test` | `html_check`；其中宿主机 `build` / `test` 严格仅限 `slot_mode: "git"`）、`review_gate`（先 APFS 快照释槽并触发队列补位，再异步派发独立 `Neon High` 盲审——`Neon` 冷却时自动切 `Carbon`——并在 `blind_review.review_run_id` 返回盲审单号）
  - `detach`（`bool`：长任务或多路并发推荐开启）、`output_file`、`output_dir`、`session_id`、`wait_seconds`（Schema 范围 `15..1800`；未传时按任务分级默认：普通 Ask / `≤6` 路生图 `100s`、`7..12` 路生图 `600s`、隔离槽位或 `review_gate` `1800s`；Codex 单次等齐多路推荐传 `1500`）

```json
// 示例 A：单页原型入槽 + 静态 HTML 校验 + 异步等回（留空 folder！）
{
  "prompt": "根据 inputs/ 需求简报制作可交互单页原型 HTML 并输出到 outputs/index.html",
  "intent": "build",
  "slot_mode": "pack",
  "files": ["/abs/path/to/brief.md"],
  "verify": "html_check",
  "detach": true
}

// 示例 B：6+ 路重活批量并发（空闲授权槽位立即执行，超出任务自动 SQLite FIFO 排队）
{
  "tasks": [
    "模块 1 边界审计与修复方案",
    "模块 2 并发竞态排查",
    "模块 3 SQLite 迁移兼容性核查",
    "模块 4 CLI 参数解析检查",
    "模块 5 安装脚本双端同步审计",
    "模块 6 单元测试覆盖率补齐清单"
  ],
  "slot_mode": "pack",
  "repo": "/abs/path/to/repo",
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

### 2.2 `continue` 与 `gdd wait` — 续等、队列推进、断点 `resume`、多模态追问与精确审批

- **CLI 零令牌后台等回（支持 1..12 个单号、默认 1200 秒、最长 1800 秒，每 60 秒输出 stderr 进度心跳并自动推进队列）**：
  ```bash
  "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids job-1,job-2,job-3,job-4,job-5,job-6 --wait-mode all --timeout 1200
  ```
- **MCP `continue`（完整 14 项正式入参，另兼容 `detach` / `no_wait`）**：
  `action`（`wait` | `reply` | `approve` | `tick` | `harvest` | `cancel` | `resume`）、`job_id`、`job_ids`、`wait_mode`（`all` | `any`）、`conversation_id`、`prompt`、`files`（支持路径字符串或 `{ path, start_line?, end_line?, as_name? }`）、`input_files`（最多 6 张参考图、单张 `≤20MB`）、`aspect_ratio`（10 种标准画幅比例）、`repo`、`diff`、`approve_button`、`output_file`、`wait_seconds`（Schema 范围 `15..1800`，默认 `100`；Codex 单条长阻塞等齐推荐 `1500`）。
  - `action: "reply"`：在原持久化对话继续追问，支持同时传 `files` / `repo` / `diff` 补充文本上下文，或传 `input_files` 贴参考图追问、在原对话生图追改时传 `aspect_ratio` 切换画幅比例。
  - `action: "resume"`：从失败或取消任务保存的 `partial_snapshot_path` 将半成品恢复至空闲授权槽位（满槽则自动入队）接力跑完。
  - `action: "tick"`：自动巡检回收超过 1 小时失联的非槽位僵尸 `Ask` 记录，并推进 FIFO 待入槽队列。

### 2.3 状态检查工具 `inspect` 与虚拟舞台管理命令 `gdd stage`

- 检查范围参数 `scope`（总览 `summary` | 诊断 `doctor` | 槽位 `slots` | 配置档 `profile`）、模型列表开关 `include_models`、授权目录列表开关 `list_folders`、切换配置档参数 `set_profile`（均衡档 `balanced` | 高并发档 `power` | 快速档 `fast`）、槽位操作参数 `slot_action`（初始化 `init` | 状态 `status` | 释放 `release`）、目标槽位参数 `slot`（槽位编号 `slot-1..slot-6` 或具体租约编号 `lease_id`）。
- 调用总览检查 `inspect({ scope: "summary" })` 自动清理超 1 小时失联的僵尸问答单，并输出排队计数字段 `counts.queued`、排队任务列表 `queued_tasks`、待审批任务列表 `needs_approval_tasks`、档位冷却状态 `tier_cooldowns` 与 6 槽实时状态。
- **顶层虚拟舞台管理命令 `gdd stage`**（旧版冗余别名 `gdd daemon stage-*`、`gdd batch`、`gdd followup` 已移除）：
  - 状态与诊断命令 `gdd stage status [--json]` / `gdd stage doctor [--json]`：展示辅助功能授权状态、自适应虚拟屏在线坐标与挂载边、四角纯物理硬墙留白、程序坞方向与四触发角状态、光标空气墙后端（会话拦截后端 `cgeventtap` / 全局监听降级后端 `nsevent_fallback` / 已停用 `disabled`）及熔断状态、统一配置文件 `config.json`。
  - 持久化控制命令：启用舞台 `gdd stage on`、彻底持久化关闭舞台 `gdd stage off`（写入后端偏好 `backend = none`，后续自动停靠与重启守护进程均不再自动拉起）、原地无闪烁换边 `gdd stage edge <auto|right|left|top|corner>`、开关光标空气墙 `gdd stage wall <on|off>`、设置穿透热键 `gdd stage hotkey <ctrl+opt|opt|none>`、手动停靠 `gdd stage park` 与召回主屏 `gdd stage recall`。
- **全自动零打扰回收与应急命令 `gdd gc`**：
  - **磁盘快照自动回收（纯文件、零界面、每 10 分钟）**：永久保留 `outputs/` 与 `changes.patch` 及运行中/待审批任务，自动清理已完结重型副本（≥24 小时）、失败断点快照（≥72 小时）并守住总上限 4 GB。
  - **侧栏会话自动回收（零水位线、空闲低速流控）**：严格仅处理账本登记的 `c_...` 托管会话（绝不触碰个人对话）；普通任务/问答 ≥30 分钟、生图 ≥24 小时且保护最新 15 条；消蓝点须键鼠空闲 ≥10 秒，删对话须键鼠空闲 ≥5 分钟、每轮仅 1 条、轮间冷却 60 秒，点击程序坞秒级抢占退场且切走后不抢回副屏。
  - 极客应急命令：`gdd gc [--dry-run] [--older-than <30m|2h|24h|0s>] [--include-images] [--limit <1..200>] [--json]`（同时预览/回收侧栏会话与磁盘重型快照）。
- **零遥测新版本自动检测与安全升级命令 `gdd update`**：
  - 守护进程冷启动首跳与后台每 12 小时异步检查远端版本（优先直读 `raw.githubusercontent.com/<repo>/main/plugin.json` 防 API 限流，状态存于既有 SQLite `kv_meta` 表、零新增状态目录文件、零阻塞 ~7ms 钩子），有新版本时在 Antigravity 钩子、Codex 钩子、MCP `inspect`/`dispatch` 及 `gdd doctor`/`gdd version` 共用 24 小时冷却提醒。
  - 常用命令：`gdd update --check [--json]`（只读联网查验）、`gdd update --apply`（先校验无在途/排队/待审批任务与非空闲槽位、核对 `main` 分支与 `origin` 仓库及拉取后 `install.sh` 非软链再安全升级）、`gdd update --skip <ver>` / `--clear-skip` / `--on` / `--off` / `--repo <owner/repo>`。

---

## 3. 路由档位、双端同步与安全边界

配置真相源：`<stateDir>/config.json`（默认展开路径为 `~/.gemini/antigravity/plugin_data/gemini-desktop-dispatch/config.json`，可通过 `GDD_STATE_DIR` 覆盖；按修改时间热加载生效，默认均衡档 `balanced`，可通过 `gdd profile` / `gdd stage` 修改；`GDD_*` 运行时配置环境变量收敛为 4 个引导定位变量 `GDD_STATE_DIR` / `GDD_SLOTS_ROOT` / `GDD_CLIENT_KIND` / `GDD_SESSION_ID`，另自动识别宿主注入的 `CODEX_*` / `ANTIGRAVITY_*` 会话标识变量）。

| 配置档 | 默认并发 | `quick` | `deep` | `brainstorm` | `review` | `build`（Task 模式，不传 `level`） |
|---|---|---|---|---|---|---|
| **`balanced`** | `2` | `Hydrogen` · `medium` | `Neon` · `high` | 3 路 `Neon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（自动入槽） |
| **`power`** | `6` | `Carbon` · `medium` | `Neon` · `high` | 3 路 `Carbon` + `Neon` + `Carbon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（自动入槽） |
| **`fast`** | `2` | `Hydrogen` · `low` | `Hydrogen` · `medium` | 2 路 `Hydrogen` · `medium` | 1 路 `Carbon` · `medium` | `Hydrogen`（自动入槽） |

- **Antigravity + Codex 双端自动同步**：运行 `./install.sh` 部署插件时，若检测到 `${HOME}/.codex`，会自动创建或刷新 `${HOME}/.codex/skills/gemini-desktop-dispatch` 软链指向最新安装目录（自建非软链目录自动跳过不误删），双端共享同一 `./bin/gdd`（指向唯一宿主包 `~/Applications/gdd.app`）与 SQLite WAL 队列。
- **Ask vs Task 边界**：Ask 选模型＋思考深度（`auto` 无深度）；Task 模式与 6 槽位仅选模型、永远跳过 `level`。
- **安全红线**：MCP 表面拒绝 `bin_path`/`shell_command`/`detect_py`；回收拦截 `.env` 与符号链接；在 `Gemini.app` 中仅逐个授权 `slot-1..6` 独立子目录与必要工作目录，不授权整个用户主目录 `~`。
