---
name: gemini-desktop-dispatch
description: macOS 纯原生 Swift 6 单二进制插件（./bin/gdd，v4.1.0，零外部依赖）调度手册。通过 dispatch / continue / inspect 三项紧凑 MCP 工具、零令牌后台等待命令 gdd wait、SQLite WAL 共享账本与原生生命周期钩子，支持 Antigravity 与 Codex 协同调用本机 Gemini.app 四槽位执行重活。
---

# `gemini-desktop-dispatch`（`gdd` v4.1.0）调度手册

所有功能由纯原生 macOS Swift 6 单二进制 **`./bin/gdd`** 进程内执行：SQLite WAL 账本跨 Antigravity 与 Codex 共享且重启不丢单，生命周期钩子快返 `~7 ms`（激活 `~10–14 ms`），零界面书签读取 `~75–90 ms`，File Bus 通过内核 `DispatchSource` 事件唤醒（配合低频无障碍兜底探测），后台等待期消耗 `0` 主控令牌。

---

## 1. 标准工作流：直调派单 + 整包入槽

1. **直接调用 `dispatch`（无需现建子代理）**：
   - **短/中任务**：直调 `dispatch`（默认阻塞等待 `100s`）。
   - **长重活（如 `Carbon` 深度分析、多路 `review`/`brainstorm`、四槽位 `build`）**：直调 `dispatch({ ..., detach: true, output_file: "/path/to/out.md" })` 秒级拿到 `job_ids`，再用后台命令 `run_command`（`WaitMsBeforeAsync: 500`, `NotificationTimeoutSeconds: 600`）执行：
     ```bash
     "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids <id1,id2> --timeout 600
     ```
     等待期间消耗 `0` 令牌，遇 `needs_approval` 或任务结束即刻唤醒，并自动原子落盘 `output_file`。
2. **主控限 2 步定界 → 四槽位整包交付**：
   - 交互原型/单页 HTML、长方案报告、跨 `≥3` 文件代码改造、全仓盲审或多方案比稿，主控最多花 1–2 步明确目录与范围，直接将目录（`repo`/`source_repo`）与参考文件（`files`）送入 `slot-1..4`。
   - 代码槽位（`slot_git` / `slot_readonly`）会同步将 `files` 拷贝进 `inputs/` 并自动导出脱敏差异补丁 `inputs/DIFF.patch`；超过 `16 KB` 的 `review` / `brainstorm` 在存在 `≥2` 空闲槽位时自动展开 2–3 路并发。
3. **尊重用户路由档位，不擅自降档**：
   - 调用 `dispatch` 时不要私自传 `model: "hydrogen"` 或 `level: "low"`，留空由 `RouteCompiler` 按用户档位（如 `power` / `balanced`）决策；仅当人类原文写了 `@g[...]` 方括号覆盖时放行。
4. **严格人工审批硬停**：
   - 返回 `status: "needs_approval"` 时立即停止，把 `approval_prompt`、`approval_buttons`、`job_id` 原样交用户确认；待用户明确答复按钮全名后再调 `continue({ action: "approve", job_id, approve_button })`。
5. **本地核验并保留尾注**：
   - 核查产出路径（`saved_to` / `outputs/` / `changes.patch` / `verify`）后交付用户，保留桌面端原始状态尾注。

---

## 2. 三项 MCP 工具速查（`dispatch` / `continue` / `inspect`）

### 2.1 `dispatch` — 统一桌面优先派单

- **核心参数**：
  - `prompt` | `tasks`（`1..4` 路并行）
  - `intent`（`auto` | `quick` | `deep` | `brainstorm` | `review` | `build`）
  - `parallel`（`bool`）、`mode`（`ask` | `task`）、`model`、`level`（Task 模式自动跳过）
  - `folder`（已授权目录直挂）、`source_repo`（隔离 Git 克隆分支）、`slot_mode`（`git` | `pack` | `none`）
  - `engine`（默认 `auto` = `desktop_first`）、`verify`（闭集：`none` | `auto` | `build` | `test` | `html_check`）、`review_gate`（先 APFS 快照释槽，再异步派发独立 `Neon High` 盲审并返回 `review_run_id`）
  - `detach`（`bool`：长任务推荐开启，配合 `gdd wait` 零令牌等回）
  - `files`、`repo`、`diff`、`output_file`、`session_id`（留空自动绑定当前活跃人类会话）、`wait_seconds`（`15..120`，默认 `100`）

```json
// 示例 A：单页原型入槽 + 静态 HTML 校验 + 异步等回
{
  "prompt": "根据 inputs/ 需求简报制作可交互单页原型 HTML 并输出到 outputs/index.html",
  "intent": "build",
  "slot_mode": "pack",
  "files": ["/abs/path/to/brief.md"],
  "verify": "html_check",
  "detach": true
}

// 示例 B：大仓库双槽位独立盲审（>16KB 自动展开 2 个独立只读槽位 Carbon + Neon）
{
  "prompt": "全面审计当前改动与架构边界，按严重度输出问题清单与修复建议",
  "intent": "review",
  "repo": "/abs/path/to/repo",
  "diff": "staged",
  "files": ["/abs/path/to/context.md"],
  "output_file": "/abs/path/to/review.md",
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

### 2.2 `continue` 与 `gdd wait` — 续等、追问、精确审批与回收

- **CLI 零令牌后台等回（支持最长 900 秒）**：
  ```bash
  "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd" wait --job-ids job-aaa,job-bbb --wait-mode all --timeout 600
  ```
- **MCP `continue`**（无命令行客户端或审批/追问/取消时使用）：
  `action`（`wait` | `reply` | `approve` | `tick` | `harvest` | `cancel`）、`job_id`、`job_ids`、`wait_mode`（`all` | `any`）、`conversation_id`、`prompt`、`approve_button`、`output_file`、`wait_seconds`。

### 2.3 `inspect` — SQLite WAL 状态总览与运维

- `scope`（`summary` | `doctor` | `slots` | `factory` | `api` | `profile`）、`include_models`、`list_folders`、`set_profile`（`balanced` | `power` | `fast`）、`slot_action`（`init` | `status` | `release`）、`slot`。

---

## 3. 路由档位与安全边界

优先级：`GDD_PROFILE` > `<stateDir>/profile.json` > `balanced`。

| 配置档 | 默认并发 | `quick` | `deep` | `brainstorm` | `review` | `build`（Task，无 `level`） |
|---|---|---|---|---|---|---|
| **`power`** | `4` | `Carbon` / `medium` | `Neon` / `high` | 3 路 `Carbon`+`Neon`+`Carbon` | 2 路 `Carbon`+`Neon` | `Carbon`（自动入槽） |
| **`balanced`** | `2` | `Hydrogen` / `medium` | `Neon` / `high` | 3 路 `Neon` | 2 路 `Carbon`+`Neon` | `Carbon`（自动入槽） |
| **`fast`** | `2` | `Hydrogen` / `low` | `Hydrogen` / `medium` | 2 路 `Hydrogen` | 1 路 `Carbon` | `Hydrogen`（自动入槽） |

- **Ask vs Task 边界**：Ask 选模型＋思考深度（`auto` 无深度）；Task 模式与四槽位仅选模型、永远跳过 `level`。
- **安全红线**：MCP 表面拒绝 `bin_path`/`shell_command`/`detect_py`；回收拦截 `.env` 与符号链接；建议在 `Gemini.app` 中仅授权 `slot-1..4` 与必要工作目录，不授权整个用户主目录 `~`。
