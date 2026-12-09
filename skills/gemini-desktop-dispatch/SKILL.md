---
name: gemini-desktop-dispatch
description: macOS 纯原生 Swift 6 单引擎常驻守护进程插件（./bin/gdd，v5.1.0，零外部依赖）调度手册。通过 dispatch / continue / inspect 三项紧凑 MCP 工具、零令牌后台等待命令 gdd wait、统一持久化侧边栏会话防串台、SQLite WAL 共享账本与原生生命周期钩子，支持 Antigravity 与 Codex 协同调用本机 Gemini.app 6 槽位并发与自动排队执行重活。
---

# `gemini-desktop-dispatch`（`gdd` v5.1.0）调度手册

所有功能由纯原生 macOS Swift 6 单引擎常驻守护进程 **`./bin/gdd`**（统一 Unix 套接字 `gdd.sock`）执行：Ask 与 Task 全链路统一走普通持久化侧边栏会话（原生唯一编号 `c_...` 防串台，完工后按 5 护栏自动消未读小蓝点，可选环境变量 `GDD_AUTO_DELETE_MANAGED_ASK=1` 自动清理托管 Ask 会话，默认关闭）；SQLite WAL 账本跨 Antigravity 与 Codex 共享且重启不丢单，支持 **6 物理槽位（`slot-1..6`）+ 动态过滤已授权目录 + 满槽 FIFO 自动排队 + 原生虚拟舞台与底层常驻防抢焦 + 2 次分层自动续跑与 APFS 半成品快照保底**。生命周期钩子快返 `~7 ms`（激活 `~10–14 ms`），File Bus 通过内核 `DispatchSource` 事件唤醒，后台等待期消耗 `0` 主控令牌。

---

## 1. 标准工作流：直调派单 + 6 槽位整包入槽 + 满槽自动排队

1. **直接调用 `dispatch`（无需现建子代理，满槽自动入队不报错）**：
   - **短/中任务**：直调 `dispatch`（默认阻塞等待 `100s`）。
   - **长重活或多路并发（单次最多 `12` 路 `tasks`，6 槽位并发）**：直调 `dispatch({ ..., detach: true, output_file: "/path/to/out.md" })` 秒级拿到全部 `job_ids`（空闲且已授权槽位立即点火，超出部分以 `status: "queued"` 原子落盘 SQLite WAL，槽位一释放按 FIFO 自动顶上），然后按宿主客户端选择最优零令牌等回方式：
     - **Antigravity（支持后台命令自动唤醒）**：用后台命令 `run_command`（`WaitMsBeforeAsync: 500`, `NotificationTimeoutSeconds: 600`）执行：
       ```bash
       "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids <id1,id2,...> --timeout 1200
       ```
     - **Codex（无后台自动唤醒，已配 `tool_timeout_sec = 1800`）**：优先用**单条长阻塞 MCP 调用**一口气等齐全部并发路（0 轮询、0 令牌消耗、严禁在 `all_terminal: false` 时半路交卷）：
       ```json
       {"action": "wait", "job_ids": ["<id1>", "<id2>"], "wait_mode": "all", "wait_seconds": 1500}
       ```
       仅在需要边等边并行做本地检查时改用终端 `gdd wait --timeout 1800`（每 60 秒向 stderr 输出进度心跳），且必须等到 `all_terminal: true` 再汇总交卷。
     等待期间默认保持 `Gemini.app` 底层常驻不抢前台焦点（设置 `GDD_BACKGROUND_HIDE=1` 可回退自动隐藏），遇 `needs_approval` 或全部完成即刻返回并原子落盘 `output_file`。
2. **主控限 2 步定界 → 隔离槽位池整包交付（日常切勿手传 `folder`）**：
   - **防踩坑铁律**：日常代码与文档任务**留空 `folder`**，统一传 `slot_mode: "git"` + `source_repo`（或 `slot_mode: "pack"` + `files`/`repo`）走预授权隔离槽位池 `~/gemini-slots/slot-1..6`，切勿把未在 `Gemini.app` 单独授权的项目原目录传给 `folder`！
   - 若 `slot-5`/`slot-6` 尚未在 `Gemini.app` 手动补授权，引擎会自动过滤并平稳调度已授权的 `slot-1..4`（零报错），补授权后自动解锁全部 6 槽并发。
3. **2 次分层自动续跑 + APFS 半成品保底 + 一键断点 `resume`**：
   - 槽位 `BRIEF.md` 内置 20 分钟阶段落盘契约；运行中若遇意外中断（`failed` / `conversationNotFound` / `emptyResponse`），引擎保留原槽位文件不清空，先做 APFS 写时复制快照 `partial-attempt-<n>`、轮换 `run_nonce`，优先在原对话续跑（对话丢失则新开挂接同一槽位的 Task 对话接力），最多自动续跑 `2` 次。
   - 遇限流/额度告警自动写入 `tierCooldowns` 冷却并保存半成品快照，不盲目死磕；若 2 次续跑仍失败，最终保存 `partial-final` 快照并在返回 JSON 中暴露 `partial_snapshot_path`，随时可通过 `continue({ action: "resume", job_id: "<id>" })` 将半成品恢复进空闲槽位（满槽自动入队）继续完成。
4. **尊重用户路由档位，严守人工审批硬停**：
   - 调用 `dispatch` 时不要私自传 `model: "hydrogen"` 或 `level: "low"`（仅人类原文写 `@g[...]` 方括号覆盖时放行）。
   - 返回 `status: "needs_approval"` 时立即停止、绝不自动点击、绝不释槽，将 `approval_prompt`、`approval_buttons`、`job_id` 原样交用户拍板后再调 `continue({ action: "approve", job_id, approve_button })`。
5. **本地核验并保留尾注**：
   - 核查产出路径（`saved_to` / `outputs/` / `changes.patch` / `verify`）后交付用户，保留桌面端原始状态尾注。

---

## 2. 三项 MCP 工具速查（`dispatch` / `continue` / `inspect`）

### 2.1 `dispatch` — 统一桌面优先派单（支持 1..12 路与自动入队）

- **核心参数**：
  - `prompt` | `tasks`（`1..12` 路并行，超出当前空闲授权槽位的任务自动进入 SQLite FIFO 队列）
  - `intent`（`auto` | `quick` | `deep` | `brainstorm` | `review` | `build`）
  - `parallel`（`bool`）、`mode`（`ask` | `task`）、`model`、`level`（Task 模式自动跳过）
  - `slot_mode`（`git` | `pack` | `none`）、`source_repo`（隔离 Git 克隆分支）、`repo`、`files`、`diff`
  - `folder`（**日常留空**！仅在显式直挂已在 `Gemini.app` 手动授权的特定目录时使用；普通仓库/文件请用 `slot_mode` + `source_repo`/`repo`/`files`）
  - `engine`（默认 `auto` = `desktop_first`）、`verify`（闭集：`none` | `auto` | `build` | `test` | `html_check`）、`review_gate`（先 APFS 快照释槽并触发队列补位，再异步派发独立 `Neon High` 盲审）
  - `detach`（`bool`：长任务推荐开启）、`output_file`、`session_id`、`wait_seconds`（Schema 上限 `15..1800`，默认 `100`；Codex 单次等齐多路推荐传 `1500`）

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

// 示例 C：隔离编码 + 宿主机测试 + 独立 Neon 盲审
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

### 2.2 `continue` 与 `gdd wait` — 续等、队列推进、断点 `resume`、追问与精确审批

- **CLI 零令牌后台等回（支持 1..12 个单号、最长 1800 秒，默认 1200 秒，每 60 秒输出 stderr 进度心跳并自动推进队列）**：
  ```bash
  "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids job-1,job-2,job-3,job-4,job-5,job-6 --wait-mode all --timeout 1800
  ```
- **MCP `continue`**：
  `action`（`wait` | `reply` | `approve` | `tick` | `harvest` | `cancel` | `resume`）、`job_id`、`job_ids`、`wait_mode`（`all` | `any`）、`conversation_id`、`prompt`、`approve_button`、`output_file`、`wait_seconds`（Schema 上限 `15..1800`，Codex 单条长阻塞等齐推荐 `1500`）。
  - `action: "resume"`：从失败任务保存的 `partial_snapshot_path` 将半成品恢复至空闲授权槽位（满槽则自动入队）接力跑完。
  - `action: "tick"`：自动巡检回收超过 1 小时失联的非槽位僵尸 `Ask` 记录，并推进 FIFO 待入槽队列。

### 2.3 `inspect` — SQLite WAL 状态总览、队列视图与 6 槽运维

- `scope`（`summary` | `doctor` | `slots` | `api` | `profile`）、`include_models`、`list_folders`、`set_profile`（`balanced` | `power` | `fast`）、`slot_action`（`init` | `status` | `release`）、`slot`（`slot-1..slot-6`）。
- `inspect({ scope: "summary" })` 自动清理超 1 小时失联的僵尸 `Ask` 单，并输出 `counts.queued`、`queued_tasks`、`needs_approval_tasks` 与 6 槽实时状态。

---

## 3. 路由档位、双端同步与安全边界

优先级：`GDD_PROFILE` > `<stateDir>/profile.json` > `balanced`。

| 配置档 | 默认并发 | `quick` | `deep` | `brainstorm` | `review` | `build`（Task，无 `level`） |
|---|---|---|---|---|---|---|
| **`power`** | `6` | `Carbon` / `medium` | `Neon` / `high` | 3 路 `Carbon`+`Neon`+`Carbon` | 2 路 `Carbon`+`Neon` | `Carbon`（自动入槽） |
| **`balanced`** | `2` | `Hydrogen` / `medium` | `Neon` / `high` | 3 路 `Neon` | 2 路 `Carbon`+`Neon` | `Carbon`（自动入槽） |
| **`fast`** | `2` | `Hydrogen` / `low` | `Hydrogen` / `medium` | 2 路 `Hydrogen` | 1 路 `Carbon` | `Hydrogen`（自动入槽） |

- **Antigravity + Codex 双端自动同步**：运行 `./install.sh` 部署插件时，若检测到 `${HOME}/.codex`，会自动创建或刷新 `${HOME}/.codex/skills/gemini-desktop-dispatch` 软链指向最新安装目录（自建非软链目录自动跳过不误删），双端共享同一 `./bin/gdd` 与 SQLite WAL 队列。
- **Ask vs Task 边界**：Ask 选模型＋思考深度（`auto` 无深度）；Task 模式与 6 槽位仅选模型、永远跳过 `level`。
- **安全红线**：MCP 表面拒绝 `bin_path`/`shell_command`/`detect_py`；回收拦截 `.env` 与符号链接；在 `Gemini.app` 中仅授权 `slot-1..6` 子目录与必要工作目录，不授权整个用户主目录 `~`。
