# Gemini Desktop Dispatch (`gdd`)

`gdd` 是一个面向 macOS 的纯原生 Swift 6 单二进制工具与 MCP 插件（`./bin/gdd`），用于将 Antigravity、Codex、Claude Desktop、Cursor 等宿主客户端的重活任务，直接派发给本机桌面端 `Gemini.app` 并发执行。

零 Python、零 Node、零外部运行时依赖。通过 3 个紧凑 MCP 工具（`dispatch` / `continue` / `inspect`）、跨客户端共享的 SQLite WAL 账本、原生生命周期钩子（`hooks.json`）、窗口焦点守卫（`FocusGuard`）与 4 个隔离工作槽位（`~/gemini-slots/slot-1..4`），尽量无感地在后台完成长文本分析、多视角比稿、全仓盲审与隔离代码改造。

```text
Antigravity / Codex / Claude Desktop / Cursor
   │  MCP (dispatch / continue / inspect)  +  hooks.json (~7–14 ms)
   ▼
./bin/gdd  (macOS Swift 6 单二进制 · SQLite3 WAL 跨端共享账本)
   ├─ 轻量问答 / 追问 ──▶ Gemini.app Ask 模式（模型 + 思考深度，AXObserver 事件唤醒）
   ├─ 隔离编码 / 工作包 ─▶ ~/gemini-slots/slot-1..4（git clone / pack File Bus + DispatchSource 事件唤醒）
   │                      └─ 可选宿主机闭集校验（VerifyGate）与异步独立 Neon 盲审
   └─ 多媒体 / 显式 API ─▶ 官方 gemini-api（仅按需路由，纯文本始终优先桌面端）
```

---

## 设计要点

- **零仪式直连与零令牌等待**：主控直接调用 `dispatch`；长任务传 `detach: true` 后，由后台命令 `gdd wait --job-ids ...` 监听内核文件事件等回并自动落盘，等待期间不消耗主控上下文令牌。
- **两段式精准触发与退场**：`PreInvocation` 钩子仅在首步与第 5 步介入，日常中间步骤零数据库快返；默认 `balanced` / `fast` 档位保持克制，仅响应显式 `@g` / `@g2`、待人工审批与未回收产物提醒；切至 `power` 档（或设 `GDD_PROACTIVE_HOOK=1`）后自动开启非 `@g` 复合重活提示与第 5 步升级，确认收口时静默退场。
- **跨客户端共享账本**：所有运行记录、槽位租约与审批状态统一落盘在 `0600` 权限的 `SQLite3 WAL` 数据库（`gdd.sqlite3`），Antigravity、Codex、Claude Desktop 共用同一槽位池与 `ui.lock` 串行锁，重启不丢单。
- **多槽位并发与 File Bus 上下文**：超过 `16 KB` 的仓库或文件分析自动升级到隔离槽位，原样写入 `inputs/` 与脱敏差异补丁 `inputs/DIFF.patch`，避免剪贴板/上下文截断；`review` 与 `brainstorm` 在空闲槽位充足时自动 2–3 路并行。
- **闭集校验与可选独立盲审**：`verify` 仅接受闭集枚举（`auto` / `build` / `test` / `html_check`），拒绝任意外部命令注入；开启 `review_gate: true` 时先用 APFS 写时复制快照 `cp -cR` 释放原槽位，再异步派发一条独立 `Neon` 盲审任务并返回 `review_run_id`（可由 `gdd wait` 或 `continue` 回收裁决），避免槽位互锁。
- **实测开销（Apple Silicon 本机 CLI 中位数）**：中间步骤快返钩子 `~7 ms`（不打开数据库），首步重活识别钩子 `~13–14 ms`，空闲结束钩子 `~9.5 ms`，`gdd inspect summary` 命令行 `~10 ms`（常驻 MCP 进程内查询约 `1–3 ms`）。

---

## 快速开始（macOS 14+）

### 前置条件

1. **macOS 14+**（Apple Silicon `arm64` 或 Intel `x86_64`）。
2. **Swift 6 工具链**（未安装时运行 `xcode-select --install`；预编译发布包可免编译直装）。
3. 已安装并登录官方桌面端 **`Gemini.app`**（`https://gemini.google/desktop`）。
4. 在 **系统设置 → 隐私与安全性 → 辅助功能** 中授权你的终端与宿主客户端（如 Antigravity / Cursor / Claude Desktop）。

### 安装与初始化

```bash
git clone https://github.com/Esmeralda-11/gemini-desktop-dispatch.git
cd gemini-desktop-dispatch

./install.sh --check   # 仅检查环境与工具链，不写入
./install.sh           # Release 编译并带备份回滚切换部署至 ~/.gemini/config/plugins/gemini-desktop-dispatch
```

也可以在访达（Finder）中双击 **`install-mac.command`** 完成安装；打包通用二进制归档（`arm64 + x86_64` + `.sha256`）请运行 `./build-universal.sh`。

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"

"$GDD" setup            # 交互向导：辅助功能检查、初始化 slot-1..4 与已授权目录核对
"$GDD" profile          # 查看当前路由档位（默认 balanced）
"$GDD" profile power    # 切换至 power / balanced / fast
"$GDD" inspect summary  # 查看配置档、四槽位、运行中任务与待审批状态
```

> 若要在 `Gemini.app` 内使用本地编码护栏与槽位交付技能，请参阅 [assets/gemini-app-skills/README-SETUP.md](./assets/gemini-app-skills/README-SETUP.md)。

---

## MCP 工具一览

| 工具 | 常用参数 | 用途 |
|---|---|---|
| **`dispatch`** | `prompt` \| `tasks` (`1..4`), `intent`, `parallel`, `mode`, `model`, `level`, `folder`, `source_repo`, `slot_mode`, `engine`, `verify`, `review_gate`, `detach`, `files`, `repo`, `diff`, `output_file`, `wait_seconds` | 统一桌面优先派单：防擅自降档、多视角并行、`>16 KB` 自动入槽、闭集校验与可选独立盲审 |
| **`continue`** | `action` (`wait`\|`reply`\|`approve`\|`tick`\|`harvest`\|`cancel`), `job_id`, `job_ids`, `wait_mode` (`all`\|`any`), `conversation_id`, `prompt`, `approve_button`, `output_file`, `wait_seconds` | 单路或批量事件驱动续等、原对话追问、精确匹配按钮的人工审批、回收产物或取消 |
| **`inspect`** | `scope` (`summary`\|`doctor`\|`slots`\|`factory`\|`api`\|`profile`), `include_models`, `list_folders`, `set_profile`, `slot_action`, `slot` | 查询 SQLite 账本总览、零界面读取已授权目录、管理槽位与切换档位 |

---

## 路由档位与 Ask / Task 边界

优先级：`GDD_PROFILE` 环境变量 > 本地配置 `profile.json` > 默认 `balanced`。

| 配置档 | 默认并发 | `quick` | `deep` | `brainstorm` | `review` | `build`（Task 模式，不传 `level`） |
|---|---|---|---|---|---|---|
| **`balanced`** | `2` | `Hydrogen` · `medium` | `Neon` · `high` | 3 路 `Neon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（自动入槽） |
| **`power`** | `4` | `Carbon` · `medium` | `Neon` · `high` | 3 路 `Carbon` + `Neon` + `Carbon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（自动入槽） |
| **`fast`** | `2` | `Hydrogen` · `low` | `Hydrogen` · `medium` | 2 路 `Hydrogen` · `medium` | 1 路 `Carbon` · `medium` | `Hydrogen`（自动入槽） |

- **模型名称说明**：`Hydrogen`（轻量日常）、`Neon`（深度分析）、`Carbon`（代码与复杂任务）对应桌面端 `Gemini.app` 模型选择器中的各档模型，也支持传 `fast` / `deep` / `code` 别名。
- **Ask vs Task 边界**：Ask 模式同时选择模型与思考深度（`auto` 档无深度）；Task 模式与隔离槽位只选模型，永远跳过 `level`。所有档位下的 `build` 意图在未强制指定 `mode: "ask"` 或 `slot_mode: "none"` 时均自动入槽隔离执行。
- **手动覆盖语法**：自然语言加 `@g` 即可自动路由；需要显式锁定模型或深度时，可用 `@g[carbon high] <内容>` 或 `@g[neon high] review staged <内容>`。未写方括号时，服务端拒绝非人工发起的降档请求。

---

## 客户端接入配置

运行 `./install.sh` 后，二进制位于 `~/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd`（下列配置请将 `/Users/<you>` 替换为你的实际主目录路径）：

### Antigravity

`./install.sh` 已自动部署完整插件目录（含 `plugin.json`、`mcp_config.json`、`hooks.json`、`rules/AGENTS.md` 与按需 `SKILL.md`），重启 Antigravity 即可生效。

### Claude Desktop（`~/Library/Application Support/Claude/claude_desktop_config.json`）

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

### Cursor（`~/.cursor/mcp.json`）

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

### Codex CLI / App（`~/.codex/config.toml`）

```toml
[mcp_servers.gdd]
command = "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
args = ["mcp"]
```

---

## 安全与沙盒边界

- **严禁自动审批**：遇到 `Gemini.app` 工具/写入授权提示时立即暂停并置顶暴露弹窗正文与按钮，必须人工确认后才按完整按钮名精确点击（绝不把 `"允许"` 误点为 `"始终允许"`）。
- **路径、软链与 Seatbelt 校验**：基于 `lstat` 拒绝符号链接越界、并发目录重叠、系统目录、`LaunchAgents`、Shell 启动文件，以及 `Gemini.app` 沙盒默认放行的 7 个工具链目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`）。
- **凭据隔离与脱敏**：拦截 `.ssh`、`.aws`、`.kube`、`.gcloud`、私钥与真实 `.env*` 文件（仅放行 `.env.example` / `.env.sample` / `.env.template`）；出站补丁与本地 `0600` 状态日志自动脱敏密钥为 `[REDACTED]`。
- **宿主机校验边界说明**：闭集验证拒绝自定义命令与可执行路径，执行前会剥离宿主机密钥环境变量并检查构建/依赖清单是否被篡改；注意 `build` / `test` 仍在宿主机用户态运行（非系统沙盒），若处理完全不可信的第三方仓库，建议先人工审阅补丁后再执行宿主机测试。
- **主分支只读隔离**：代码槽位通过独立 `git clone` 在 `~/gemini-slots/slot-1..4` 的 `gemini/slot-<n>-<slug>` 分支工作，不直接改动源仓库当前工作区或主分支。
- **前台焦点守卫（`FocusGuard`）**：纯文本输入与普通按钮通过无障碍直写后台执行；当槽位挂载文件夹菜单（`NSMenu`）或模型浮窗（`NSPopover`）触发 macOS 瞬时激活 `Gemini.app` 时，菜单关闭后立即归还你原先的前台应用与窗口层级（且绝不把你从刚切到的第三应用拉回）；若派单前已用 `⌘H` 隐藏 `Gemini.app`（或设置 `GDD_BACKGROUND_HIDE=1`），点火后自动重新隐藏。

---

## 可选配套小工具

如果你在多槽位高频派单的同时，想随时查看当前账号的 Gemini 网页额度（当前用量与每周限额），可按需配合独立的 macOS 菜单栏小工具：

- **[gemini-usage-menubar](https://github.com/Esmeralda-11/gemini-usage-menubar)**：原生 SwiftUI 菜单栏毛玻璃浮层，通过只读 Chrome 扩展与本地原生消息桥按需读取官方用量页；支持自定义自动刷新间隔、60 秒手动冷却与多账号切换，不在后台高频轮询。该工具独立维护与安装，完全可选，不影响 `gdd` 本身零外部运行时依赖的特性。

---

## 致谢

`gdd` 的原生 Swift 6 `AXUIElement` 无障碍驱动思路与 Thinking Level 路由机制，深受 **[WahkoJu](https://github.com/WahkoJu)**（MIT License）相关开源探索的启发，特此致谢。

## 许可证

[MIT](./LICENSE)
