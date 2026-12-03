# Gemini Desktop Dispatch (`gdd` v3.0.0)

**macOS 纯原生 Swift 6 单二进制（`./bin/gdd`）桌面端 `Gemini.app` ＋ 官方 `gemini-api` 智能并行派单引擎。**

零 Python、零 Node、零外部运行时依赖——通过 **3 项精简 Diamond MCP 工具**（工具上下文开销降低约 `75%`）、**12 行超薄全局规则 ＋ 按需加载的 `flash` 调度子代理**，将重度思考、异构多视角头脑风暴、双盲代码审查与四槽位隔离编码无感分流至本机桌面端 **`Gemini.app`** 与 **`gemini-api`**，等待生成期间消耗 **`0` 个主控令牌**，且全程不抢占前台焦点或剪贴板。

---

## 核心亮点（v3.0.0 Flagship）

- **纯血 macOS Swift 6 单二进制（`./bin/gdd`）**：单一原生可执行文件同时承载 MCP JSON-RPC 2.0 服务端（`gdd mcp`）与全功能 CLI。内存态汇总查询仅需 **`1–3 ms`**，`CFPreferences` 安全书签零界面读取已授权目录仅需 **`~75–90 ms`**。
- **3 项精简 Diamond MCP 工具（上下文减负 ~75%）**：将旧版 7 工具 130+ 参数浓缩为语义清晰的 **`dispatch`**、**`continue`**、**`inspect`** 三把瑞士军刀（序列化 Schema `< 7 KB`），同时在执行层 100% 兼容全部旧版工具名与短别名。
- **~12 行超薄全局规则 ＋ `flash` 按需调度子代理**：`rules/AGENTS.md` 仅保留 12 行核心触发与安全边界；首次派单时唤起无写权限的 MCP-only 子代理 `gemini-dispatcher`（`Model: "flash"`）按需读取 `SKILL.md` 完成语义路由与后台续等，主对话上下文清爽零膨胀。
- **事件驱动 `AXObserver` ＋ 浅层探针 ＋ PID 能力缓存**：
  - **浅层探针（`quickTurnProbe`）**：生成期间先做浅层按钮探测，若停止按钮仍在且无审批弹窗则直接返回 `running`，跳过 25 层消息树全量遍历，轮询 CPU 开销降低约 **`90%`**。
  - **真实 `AXObserver` 事件唤醒**：监听桌面端界面变更通知，生成完成或弹出审批后 **`<50 ms`** 即刻唤醒收口，告别盲目固定睡眠。
  - **PID 级能力缓存（`CachedCapabilities`）**：按 `Gemini.app` 进程 PID 缓存可用模型与思考深度（TTL `600s`，进程重启换 PID 自动失效），连续派单零重复点开模型菜单。
- **严格的 Ask vs Task 能力边界**：
  - **Ask 对话模式**（无本地挂载目录时默认）：精准选择 **模型 ＋ 思考深度（`low` / `medium` / `high`）**（`Auto` 模型无深度；单笔默认临时对话阅后即焚）。
  - **Task 任务模式**（挂载 `folder`、`source_repo`、`slot_mode` 或 `build` 意图时自动启用）：**仅选择模型，`level` 永远强制省略（`nil`）**——彻底消除无效的二级思考深度菜单点击与误报警告。
- **6 大语义意图 ＋ 双语异构多视角并发**：内置零依赖中英双语分类器（`auto` / `quick` / `deep` / `brainstorm` / `review` / `build`）。`brainstorm` 自动裂变为 **3 路异构视角并发**（稳妥落地派 / 架构天花板派 / 反方挑刺派），`review` 自动裂变为 **2 路互补独立盲审**（逻辑与体验边界 `Carbon` ＋ 安全与并发风险 `Neon`），并支持账号模型差异的平滑降级。
- **30 秒 `gdd setup` 向导 ＋ 3 套零代码配置档**：一行 `gdd setup` 完成辅助功能权限检查、`Gemini.app` 连通核验、`~/gemini-slots/slot-1..4` 初始化（保 `inode`）与授权核对；内置 **`balanced`**（开源默认）、**`power`**（重度多核 3 并发）、**`fast`**（极速优先）三档一键切换。
- **零焦点抢占与四槽位隔离工坊**：全程 `activates=false`；仅在切换不同已授权目录时非阻塞打开文件夹菜单 **`<250 ms`** 并以 `AXCancel` + `CGEventPostToPid(Escape)` 强制收尾；四槽位默认采用 **`clone`** 隔离分支（兼容 macOS Seatbelt 沙盒）配合 `code_test` / `html_check` / `ai_tone` 本地质检与 1 轮自动返工，结合 `gemini-api` 双引擎无锁分流。

---

## 快速安装与 30 秒初始化（macOS 14+）

### 环境要求

1. **macOS 14+**（Apple Silicon `arm64` 或 Intel `x86_64`）。
2. **Swift 6 工具链**（若未安装，运行 `xcode-select --install` 即可，零第三方依赖）。
3. 已安装并登录官方桌面端 **`Gemini.app`**（`https://gemini.google/desktop`）。
4. 在 **系统设置 → 隐私与安全性 → 辅助功能** 中授权你的终端与宿主客户端（如 Antigravity / Cursor / Claude Desktop）。

### 一键编译部署

```bash
git clone https://github.com/Esmeralda-11/gemini-desktop-dispatch.git
cd gemini-desktop-dispatch

./install.sh --check   # 可选：仅检查系统与工具链，不编译不写入
./install.sh           # Release 编译 -> 原子部署至 ~/.gemini/config/plugins/gemini-desktop-dispatch -> 自动运行 setup 自检
```

> 也可以直接在访达（Finder）中双击 **`install-mac.command`** 完成安装。发布通用二进制归档包（Universal Binary `arm64 + x86_64` + `.sha256` 校验文件）可执行 `./build-universal.sh`。

### 30 秒交互向导与零代码切档

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"

"$GDD" setup                     # 30 秒交互向导：辅助功能深链指引 + 初始化 slot-1..4 + 核对已授权目录
"$GDD" profile                   # 查看当前配置档（默认 balanced）
"$GDD" profile power             # 一键切换至 power（Carbon/Neon 重度 3 并发）或 fast / balanced
"$GDD" inspect summary           # 1–3ms 查看配置档、四槽位、异步工坊待审批项与接口池总览
```

---

## 三项 Diamond MCP 工具一览

| MCP 工具 | 核心参数 | 作用与延迟表现 |
|---|---|---|
| **`dispatch`** | `prompt` \| `tasks`, `intent` (`auto`\|`quick`\|`deep`\|`brainstorm`\|`review`\|`build`), `parallel`, `mode` (`ask`\|`task`), `model`, `level`, `folder`, `source_repo`, `slot_mode` (`git`\|`pack`\|`none`), `engine` (`auto`\|`desktop`\|`api`), `qc`, `files`, `repo`, `globs`, `diff`, `output_file`, `wait_seconds` | 统一智能派单入口：自动完成意图识别、双语多视角裂变、上下文脱敏打包、桌面端并发执行、四槽位隔离构建或 `gemini-api` 分流 |
| **`continue`** | `action` (`wait`\|`reply`\|`approve`\|`tick`\|`cancel`), `job_id`, `conversation_id`, `task_id`, `prompt`, `approve_button`, `files`, `repo`, `globs`, `diff`, `output_file`, `wait_seconds` | 事件驱动续等（`<50 ms` 唤醒）、原对话上下文追问、经用户明确确认后的审批点击，以及异步工坊 `tick` 推进与取消 |
| **`inspect`** | `scope` (`summary`\|`doctor`\|`slots`\|`factory`\|`api`\|`profile`), `include_models`, `list_folders`, `set_profile` (`balanced`\|`power`\|`fast`), `slot_action`, `slot`, `args` | `1–3 ms` 内存态总览快照（置顶提示 `needs_approval_tasks`）、`~75–90 ms` 零界面书签体检、槽位运维与配置档切换 |

---

## 三套零代码配置档（Profiles）与 Ask/Task 边界

可通过 `gdd profile <balanced|power|fast>`、`inspect({ scope: "profile", set_profile: "..." })` 或环境变量 `GDD_PROFILE` 切换：

| 配置档 | 适用人群与默认并发 | `quick` | `deep` | `brainstorm`（多视角并发） | `review`（独立盲审） | `build`（Task 模式，强制 `level: nil`） |
|---|---|---|---|---|---|---|
| **`balanced`** | 开源默认，兼顾深度与响应（并发 `2`） | `Hydrogen` · `medium` | `Neon` · `high` | 3 路 `Neon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（仅选模型） |
| **`power`** | 深度架构与重度并行编码（并发 `3`） | `Carbon` · `medium` | `Neon` · `high` | 3 路 `Carbon` + `Neon` + `Carbon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（仅选模型） |
| **`fast`** | 低延迟高频问答与快速草稿（并发 `2`） | `Hydrogen` · `low` | `Hydrogen` · `medium` | 2 路 `Hydrogen` · `medium` | 1 路 `Carbon` · `medium` | `Hydrogen`（仅选模型） |

> **高阶手动覆盖**：日常直接输入自然语言（如 `@g 盲审当前暂存改动`）即可自动路由；需要锁死指定模型与深度时可使用 `@g[carbon high] <提示词>` 或 `@g2[neon medium] <提示词>`（Ask 模式下严格校验不静默降级；Task 模式下自动仅应用模型并跳过 `level`）。

---

## 跨客户端 MCP 接入配置

运行 `./install.sh` 后，二进制默认位于 `~/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd`（将下方 `/Users/<you>` 替换为你的实际主目录路径即可在任意主流客户端接入）：

### 1. Antigravity（原生插件直装）

`./install.sh` 已自动部署完整插件包（含 `plugin.json`、`mcp_config.json`、12 行 `rules/AGENTS.md` 与按需 `SKILL.md`）至 `~/.gemini/config/plugins/gemini-desktop-dispatch`，新建对话即可直接使用：

```json
{
  "mcpServers": {
    "gdd": {
      "command": "./bin/gdd",
      "args": ["mcp"]
    }
  }
}
```

### 2. Claude Desktop（`~/Library/Application Support/Claude/claude_desktop_config.json`）

```json
{
  "mcpServers": {
    "gdd": {
      "command": "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd",
      "args": ["mcp"],
      "env": {
        "GDD_PROFILE": "balanced"
      }
    }
  }
}
```

### 3. Cursor（`~/.cursor/mcp.json`）

```json
{
  "mcpServers": {
    "gdd": {
      "command": "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd",
      "args": ["mcp"]
    }
  }
}
```

### 4. Codex CLI / App（`~/.codex/config.toml`）

```toml
[mcp_servers.gdd]
command = "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
args = ["mcp"]
```

---

## 安全、沙盒与隐私红线

- **严禁自动审批（`needs_approval` Hard-Stop）**：当桌面端任务请求工具/写入权限时，`gdd` 立即暂停并在 `inspect` 顶部高亮暴露审批详情，必须由人工拍板后方可继续。
- **路径、软链与 Seatbelt 强拦截**：统一通过 `lstat` 拒绝符号链接、路径越界、并发重叠目录挂载、系统目录、启动项（`LaunchAgents`）与 Shell 配置文件，并硬性拦截 `Gemini.app` 沙盒默认放行的 **7 个用户工具链目录**（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`）。
- **凭据拦截与出站自动脱敏**：严格拦截 `.ssh`、`.aws`、`.kube`、`.gcloud`、私钥与真实 `.env` / `.env.*` / `.env/`（精确放行 `.env.example` / `.env.sample` / `.env.template`）；所有发往外部及写入本地 `0600` 状态文件的文本自动将 API Key、Token 与私钥块脱敏为 `[REDACTED]`。
- **主工作区零污染**：四槽位 `git` 模式默认通过 `clone` 在 `~/gemini-slots/slot-1..4` 内创建独立分支 `gemini/slot-<n>-<slug>`，绝不触碰主分支 `main`/`master`；收回产物须经本地核验或测试通过后再合流。

---

## 致谢（Acknowledgements）

`gdd` 的纯原生 Swift 6 `AXUIElement` 无障碍驱动设计、Thinking Level 路由机制以及对话级 MCP-only 无写入 `gemini-dispatcher` 子代理协作范式，深受 **[WahkoJu](https://github.com/WahkoJu)**（MIT License）开源探索的启发，特此致谢。

## 许可证（License）

[MIT](./LICENSE)
