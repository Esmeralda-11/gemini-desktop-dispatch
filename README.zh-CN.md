# Gemini Desktop Dispatch（`gdd` v5.8.0）

[English](./README.md) | **简体中文**

**把 Mac 上的官方 `Gemini.app` 变成 AI 编程工具的后台并发引擎。**

在 Antigravity、Codex、Claude Desktop 或 Cursor 里工作时，把深度调研、多视角评审、隔离改代码、`@` 关联应用查询和批量生图直接交给本机 `Gemini.app` 在后台并行跑完——**不花额外 API 费用，也不抢当前窗口和鼠标焦点**。

https://github.com/user-attachments/assets/857d1c37-d3e8-4cef-916b-aa62a6c27c33

```text
Antigravity / Codex / Claude Desktop / Cursor
   │  MCP 工具 (dispatch / continue / inspect)  +  生命周期钩子 (~7–14 ms)
   ▼
gdd（约 7 MB 原生 Swift 6 常驻程序 · 本地 SQLite 队列 · 无 Python/Node 依赖）
   ├─ 深度问答 & @关联应用 ──▶ Gemini.app 持久化会话（独立编号隔离，@弹层点选关联应用）
   ├─ 桌面原生生图池 ────────▶ 原生「生成图片」（最多 6 路并发 / 12 路排队 + 高清原图落盘）
   └─ 隔离改代码 & 全仓盲审 ─▶ ~/gemini-slots/slot-1..6（独立 Git 克隆或 APFS 零拷贝工作包）
                              ├─ 满槽自动排队，空出即补位
                              ├─ 20 分钟阶段落盘、秒级快照保底与最多 2 次自动续跑
                              └─ 可选本地构建测试校验与异步独立盲审
```

## 核心亮点

- **体积小，启动快，零运行时依赖**：编译后只有一个约 **7 MB** 的 macOS 原生应用（`~/Applications/gdd.app`），不需要装 Python 或 Node。钩子响应仅 **7–14 ms**，后台空闲时几乎不占 CPU 和内存。
- **安静待在后台，不抢屏幕焦点**：自动在屏幕边角挂载自有隐形虚拟副屏停放 `Gemini.app`（绝不占用第三方虚拟显示器），配低延迟光标空气墙护住系统触发角。你在主屏照常写代码，点一下程序坞里的 Gemini 图标就能随时召回主屏；不支持虚拟副屏时自动退回后台防抢焦模式 `keep_behind`。
- **6 路并发执行，12 路自动排队**：支持同时跑 6 个隔离工作槽、6 路问答/关联应用或 6 路桌面生图。单次最多提交 12 个任务，超出部分自动进入本地 SQLite WAL 队列，前序任务一结束立刻按顺序补位。
- **桌面原生生图池与多模态看图问答**：本机直接驱动 `Gemini.app` 原生「生成图片」，支持 **10 种画幅比例**与最多 **6 张参考图**（单张 `≤20 MB`，自动按透明度智能压缩为 JPEG 或无损 PNG 暂存）。生图完成后保护系统剪贴板，自动导出短边 `≥1024px` 高清原图（`.png`、`.tiff` 或 `0.92` 质量 `.jpg`/`.jpeg`），批量任务同步生成清单文件 `manifest.json`。普通问答也支持通过参考图参数 `input_files` 贴图追问，或通过工作包模式 `slot_mode: "pack"` 将图片零拷贝送入任务槽做多图打分。
- **结构化调用关联应用（`@` 菜单）**：在派单工具 `dispatch`（支持 1–12 路队列）或续等工具 `continue(action: "reply")` 中传入关联应用参数 `connected_app`（如 `Gemini Notebook`、`Google Workspace`、`Google Pomelli`、`Verify AI`），即可自动从 `@` 弹层点选应用并保留原生提及标签。单轮回复带图时自动提图落盘，纯文本回复直接交付正文；未连接或不可用时如实返回错误码 `CONNECTED_APP_UNAVAILABLE`，遇到授权、写入或浏览器外跳弹窗一律硬停等待人工确认。生图会话与关联应用会话彼此独立，续聊时不能互相切换。
- **意外断线不丢进度，自动接力续跑**：槽位任务内置 20 分钟阶段落盘约定。遇到中途异常时，先用 APFS 写时复制（`clonefile`）秒级保存快照，再自动续跑最多 **2 次**（优先原会话接力，会话丢失则新开对话挂接同一槽位）。碰到限流自动冷却 15 分钟，不会反复重试刷爆额度；中断任务随时可通过 `continue({ action: "resume", job_id })` 恢复续跑。
- **零界面打扰后台自洁，侧边栏按需回收**：后台 5 秒心跳**零侧边栏菜单点击、零右键消未读蓝点**。每 10 分钟纯磁盘清理超期重型快照（总上限 4 GB，完结副本 24 小时、半成品 72 小时，永久保留产物目录 `outputs/` 与差异补丁 `changes.patch`）并原地剥离超 7 天历史记录的重字段；侧边栏仅在手动运行 `gdd gc` 时按需回收（执行前自动停靠至自有虚拟副屏），仅清理本地 `0600` 账本登记过的 `c_*` 托管会话（已完成隔离槽位 `0s` 宽限，失败/取消槽位保留 30 分钟排障期，普通问答保留最近 10 条及 5 分钟宽限，生图保留最近 15 张及 10 分钟宽限，未落盘保存的生图对话与个人聊天永不删除）。`inspect(scope: "summary")` 提供只读字段 `reclaimable_sidebar_chats` 安静提示可回收数量，也可随时用 `gdd gc --dry-run` 离线预览。
- **多客户端共享后台，按需检查与一键升级**：Antigravity、Codex、Claude Desktop 与 Cursor 共用同一常驻守护进程、排队队列与热加载配置文件 `config.json`。后台默认零定时联网轮询，不在 `dispatch` 结果注入更新提示；随时运行 `gdd update --check` 联网核查新版本（缓存在独立私有文件 `update_state.json`，供 `inspect` / `gdd doctor` / `gdd version` 只读展示），空闲时运行 `gdd update` 一键升级。

## 快速开始（Apple Silicon · macOS 15+）

### 准备条件

1. **Apple Silicon Mac（M1 及以上）+ macOS 15+（Sequoia 及以上）**：官方桌面端 `Gemini.app` 仅支持 `arm64` 架构与 macOS 15.0+，不支持 Intel Mac 和 macOS 14。
2. 已安装并登录官方 **[Gemini.app](https://gemini.google/desktop)**。
3. 源码安装需配备 Xcode 命令行工具（运行 `xcode-select --install`；预编译发布包免此步）。
4. **为 `~/Applications/gdd.app` 开启辅助功能权限**：
   - 运行 `./install.sh` 后会生成常驻应用 **`~/Applications/gdd.app`**。桌面操控与虚拟副屏均由它执行，不继承终端权限。
   - 打开 **系统设置 → 隐私与安全性 → 辅助功能**，点击左下角 **`+`**，按 `Cmd + Shift + G` 输入 `~/Applications/gdd.app` 添加并打开开关。
   - **macOS 26/27 与重编升级提示**：macOS 15 只需开「辅助功能」。在 macOS 26/27 上，若 `gdd stage doctor` 显示空气墙降级为监听模式 `nsevent_fallback`，请在 **隐私与安全性 → 输入监控** 中一并勾选 `~/Applications/gdd.app`，无需重启即可自动切回拦截模式 `cgeventtap`。若本机无 `Apple Development` 开发者证书，升级重编会改变临时签名哈希；一旦 `gdd doctor` 显示辅助功能状态 `ax_trusted: false`，在「辅助功能」里把 `~/Applications/gdd.app` 移除再重加一次即可。

### 1. 安装

```bash
git clone https://github.com/Esmeralda-11/gemini-desktop-dispatch.git
cd gemini-desktop-dispatch

./install.sh --check   # 环境预检，不写入任何文件
./install.sh           # 编译安装至 ~/.gemini/config/plugins/gemini-desktop-dispatch 并同步 Codex 技能软链
```

也可以在访达（Finder）中双击 **`install-mac.command`** 安装，执行完会停留显示日志，按回车关闭。  
如需自行打包发布归档与 `.sha256` 校验文件，运行 `./build-universal.sh`（通用二进制仅用于让 Apple Silicon 上的 Rosetta 2 宿主客户端顺利调用 `gdd`，受控端 `Gemini.app` 仍要求 Apple Silicon + macOS 15+）。

### 2. 首次必做：在 `Gemini.app` 授权 6 个工作槽目录

`gdd setup` 会在本地创建 `~/gemini-slots/slot-1` 至 `slot-6`。由于 macOS 安全书签必须由用户本人点选，首次跑代码或工作包任务前请做一次授权：

1. 打开 `Gemini.app`，切到 **任务（Task）** 模式。
2. 点击输入框下方的 **文件夹 → 添加新文件夹**，把 `~/gemini-slots/slot-1` 到 `slot-6` **逐个添加一次**（每个目录点一次即可长期复用；只选父目录 `~/gemini-slots` 无法生效）。
3. 回到终端确认 `6/6 authorized`：

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"

"$GDD" setup            # 检查权限、初始化 slot-1..6 并核对授权数
"$GDD" profile          # 查看当前路由档位（默认 balanced）
"$GDD" profile power    # 切换档位：balanced / power（6 并发）/ fast
"$GDD" stage doctor     # 查看虚拟副屏位置、四角留白与光标空气墙状态
"$GDD" stage edge left  # 切换虚拟副屏停靠边：auto | right | left | top | corner
"$GDD" stage wall on    # 开关光标空气墙（另支持 hotkey ctrl+opt|opt|none、on|off、park、recall）
"$GDD" inspect summary  # 查看档位、6 槽租约、排队任务、限流冷却与可回收会话数
"$GDD" update --check   # 联网核查新版本（空闲时直接运行 "$GDD" update 自动升级）
"$GDD" gc --dry-run     # 预览可回收的过期托管会话与磁盘快照（只读不删）
```

> 想在 `Gemini.app` 内配合本地沙盒编码护栏与槽位交付技能，可查看 [assets/gemini-app-skills/README-SETUP.md](./assets/gemini-app-skills/README-SETUP.md)。已授权过 `slot-1..4` 的老用户升级后可直接使用，补选 `slot-5`、`slot-6` 即刻解锁 6 路并发。

## 接入你的 AI 客户端

安装完成后，命令行与 MCP 入口位于 `~/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd`（软链指向 `~/Applications/gdd.app/Contents/MacOS/gdd`）。

> **两个常见踩坑提醒**：
> 1. 仓库根目录的 `mcp_config.json` 与 `hooks.json` 仅供 **Antigravity** 插件加载器使用。配置 Codex、Claude Desktop 与 Cursor 时，请把下方 `/Users/<you>` 替换成**展开后的完整绝对路径**，**切勿填写 `~` 或 `$HOME`**（客户端直接拉起子进程，不经过 Shell 展开，写波浪号会报找不到文件）。
> 2. 请勿删除 `~/Applications/gdd.app`，否则各客户端的命令软链会一并失效。

### Antigravity

`./install.sh` 已自动部署全部插件清单、规则与生命周期钩子，重启 Antigravity 即可启用。

### Codex CLI / App（`~/.codex/config.toml` + 可选 `~/.codex/hooks.json`）

本机存在 `~/.codex` 时，安装脚本会自动建立 `~/.codex/skills/gemini-desktop-dispatch` 技能软链。在 `~/.codex/config.toml` 中加入 MCP 配置并放宽长任务超时：

```toml
[mcp_servers.gdd]
command = "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
args = ["mcp"]
startup_timeout_sec = 30
tool_timeout_sec = 1800
```

可选：在 `~/.codex/hooks.json` 挂载轻量生命周期钩子（约 7 ms），自动绑定会话并防止后台还有并行任务未跑完时提前收尾：

```json
{
  "hooks": {
    "UserPromptSubmit": [
      {
        "hooks": [{ "type": "command", "command": "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd hook codex-prompt" }]
      }
    ],
    "Stop": [
      {
        "hooks": [{ "type": "command", "command": "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd hook codex-stop" }]
      }
    ]
  }
}
```

### Claude Desktop（`~/Library/Application Support/Claude/claude_desktop_config.json`）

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

> Claude Desktop 单次 MCP 工具调用默认约 60 秒超时；跑隔离槽位或多路批量任务时请传 `"detach": true`，再用 `continue({ "action": "wait", "job_ids": [...] })` 等回结果。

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

> Cursor 默认 MCP 超时同样约 60 秒，长任务或批量生图请开启 `"detach": true` 并配合 `continue(action: "wait")` 收取结果。

## MCP 工具与路由档位

### 3 个核心工具

| 工具 | 常用参数 | 用途说明 |
|---|---|---|
| **`dispatch`** | `prompt` \| `tasks` (`1..12`), `intent`, `parallel`, `mode`, `model`, `level`, `slot_mode`, `source_repo`, `repo`, `files`, `diff`, `folder`（日常留空）, `command` (`image`), `connected_app`, `aspect_ratio`, `input_files`, `output_file`, `output_dir`（仅批量生图）, `verify`, `review_gate`, `detach`, `session_id`, `wait_seconds` | 派发桌面问答、`@` 关联应用查询、原生批量生图（10 种画幅 + 最多 6 张参考图）或 6 槽隔离 `git`/`pack` 任务；自带满槽排队、分级默认等待（`100s` / `600s` / `1800s`）、最多 2 次自动续跑、构建测试校验与可选独立盲审 |
| **`continue`** | `action` (`wait`\|`reply`\|`approve`\|`tick`\|`harvest`\|`cancel`\|`resume`), `job_id`, `job_ids`, `wait_mode` (`all`\|`any`), `conversation_id`, `prompt`, `approve_button`, `files`, `input_files`, `connected_app`, `aspect_ratio`, `repo`, `diff`, `output_file`, `detach`, `wait_seconds` | 单路或批量等待（自动推进队列）、原对话追问（可补代码切片、贴参考图、调 `@` 关联应用或生图改画幅）、人工审批精确点击、断点快照恢复 `resume`、手动回收或取消 |
| **`inspect`** | `scope` (`summary`\|`doctor`\|`slots`\|`profile`), `include_models`, `list_folders`, `set_profile`, `slot_action` (`init`\|`status`\|`release`), `slot` (`slot-1..slot-6` 或 `lease_id`) | 查看账本、排队与只读可回收侧边栏会话数 `reclaimable_sidebar_chats`（自动清理超 1 小时失联问答单）、无界面读取授权目录、管理槽位租约或切换路由档位 |

**三条高频实用经验**：
- **日常留空目录参数 `folder`**：处理本地代码或文档时传槽位模式 `slot_mode: "git" | "pack"` 搭配 `source_repo` / `repo` / `files`，直接复用预授权的 6 个常驻槽位，不必为每个项目单独点选授权。
- **超 `16 KB` 大上下文满槽诚实排队零截断**：附带 `repo` 或 `files` 且超 `16 KB` 的上下文会自动升级为零截断隔离槽位，即使 6 个槽位全忙也会诚实进入本地 SQLite FIFO 队列等候，绝不静默退化成 `90,000` 字符截断的普通问答；需要完整克隆代码仓或打包多文档时，建议显式传 `slot_mode: "git"`（配 `source_repo`）或 `slot_mode: "pack"`。
- **代码槽位改动一键合回**：Git 槽位会克隆源仓库最新已提交 `HEAD`，并把已追踪的未提交修改附在 `inputs/WORKING_TREE.patch`（未追踪新文件请先提交或经 `files` 传入）。跑完后在源仓库执行 `git merge <branch>` 或 `git apply --3way <harvest.patch_path>` 即可合入。

### 路由档位与 `@g` 快捷指令

统一配置文件位于 `~/.gemini/antigravity/plugin_data/gemini-desktop-dispatch/config.json`（可通过环境变量 `GDD_STATE_DIR` 覆盖，保存即热生效）。默认档位为 `balanced`，随时可用 `gdd profile <balanced|power|fast>` 切换：

| 档位 | 默认并发 | `quick` | `deep` | `brainstorm`（默认单路；`parallel: true` 展开） | `review`（默认单路；`parallel: true` 展开） | `build`（Task 模式，无 `level`） |
|---|---|---|---|---|---|---|
| **`balanced`**（默认） | `2` | `Hydrogen` · `medium` | `Neon` · `high` | `Neon` · `high`（展开 3 路 `Neon`） | `Carbon` · `high`（展开 2 路 `Carbon` + `Neon`） | `Carbon`（自动入槽） |
| **`power`** | `6` | `Carbon` · `medium` | `Neon` · `high` | `Carbon` · `high`（展开 3 路 `Carbon` + `Neon` + `Carbon`） | `Carbon` · `high`（展开 2 路 `Carbon` + `Neon`） | `Carbon`（自动入槽） |
| **`fast`** | `2` | `Hydrogen` · `low` | `Hydrogen` · `medium` | `Hydrogen` · `medium`（展开 2 路 `Hydrogen`） | `Carbon` · `medium`（展开 2 路 `Carbon` + `Neon`） | `Hydrogen`（自动入槽） |

- **`@g` 快捷语法**：消息前加 `@g` 自动按意图路由；需要指定模型与思考深度时写 `@g[carbon high] <内容>` 或 `@g[neon high] review staged <内容>`。未写方括号时，服务端会自动拦截非用户本人发起的降档请求。
- **主动外包提醒**：未写 `@g` 时的重活提醒与第 5 步中段提醒默认在 `power` 档开启；`balanced` 与 `fast` 档可在 `config.json` 中设置 `"proactive_hook": true` 开启。
- **Ask 与 Task 模式边界**：Ask 模式同时选择模型与思考深度（`auto` 无深度）；Task 模式与隔离槽位只选模型，自动跳过 `level`。模型支持 `fast` / `deep` / `code` 别名（对应 `Hydrogen` / `Neon` / `Carbon`）。

### 检查更新与一键升级

后台不做 24 小时自动联网轮询。运行 `gdd update --check` 可立即按需联网核查官方清单 `plugin.json`；空闲无在途任务时直接运行 `gdd update` 即可自动升级。若本地仍保留干净的官方 `main` 源码目录（或曾用 `gdd update --set-source <dir>` 登记过），会直接拉取快进并执行 `./install.sh --upgrade`；若原源码目录已被移动或删除，则自动在私有临时目录浅克隆官方 `main` 分支完成升级并清理临时文件。

## 安全与隔离边界

- **审批默认静默挂起，退槽先停生成防串写**：`Gemini.app` 弹出常规工具调用或文件写入确认时，任务默认在后台静默挂起（返回 `needs_approval` 并自动续租槽位，不把窗口拽回主屏抢焦点），仅浏览器外跳或 OAuth 登录授权弹窗才召回主屏；只有你拍板后才会按完整按钮文字精确点击，绝不会把「允许」误点成「始终允许」。取消任务或回收超时孤儿槽位前会先点击停止按钮 `stop_button`；若无法确认已停妥，槽位自动进入隔离状态 `quarantined`（每 180 秒后台重试确认、上限 10 分钟），防止排队新任务撞上仍在写盘的残留会话。
- **源仓库零污染**：代码修改一律在 `~/gemini-slots/slot-1..6` 的独立克隆分支 `gemini/slot-*` 内运行，不触碰当前工作区与主分支。
- **密钥拦截与脱敏**：拒绝传入 `.ssh`、`.aws`、`.kube`、`.gcloud`、私钥文件与真实 `.env*`（仅允许 `.env.example` / `.env.sample` / `.env.template`），并对导出补丁与 `0600` 本地日志自动执行敏感凭据脱敏（替换为 `[REDACTED]`）。
- **防软链越界与危险路径拦截**：基于 `lstat` 校验拦截符号链接逃逸、槽位重叠、系统目录、`LaunchAgents`、Shell 启动配置以及 `Gemini.app` 默认沙盒可读的 7 个工具链目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`）。
- **固定校验集合**：校验参数 `verify` 仅接受 `none` / `auto` / `build` / `test` / `html_check`，不接受任何自定义 Shell 命令。宿主机编译与测试（`build` / `test`）仅限 `slot_mode: "git"`，执行前自动剥离密钥环境变量并校验构建清单未被篡改（面对不可信第三方仓库时建议先审阅补丁再跑测试）。开启独立盲审 `review_gate: true` 时先保存快照释放槽位，再异步发起独立盲审（默认 `Neon`，冷却期自动切 `Carbon`），单号写入 `blind_review.review_run_id`。
- **最小环境变量面**：守护进程启动仅透传基础系统变量与 4 个定位变量（`GDD_STATE_DIR`、`GDD_SLOTS_ROOT`、`GDD_CLIENT_KIND`、`GDD_SESSION_ID`）；宿主会话标识 `CODEX_*` / `ANTIGRAVITY_*` 仅在薄客户端本地解析为请求身份，不注入常驻守护进程环境。

## 停机与卸载

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
"$GDD" stage off && "$GDD" daemon stop
rm -rf "$HOME/Applications/gdd.app" "$HOME/.gemini/config/plugins/gemini-desktop-dispatch" "$HOME/.codex/skills/gemini-desktop-dispatch"
# 可选：同时彻底删除本地账本、配置文件、快照与 6 个槽位目录
rm -rf "$HOME/.gemini/antigravity/plugin_data/gemini-desktop-dispatch" "$HOME/gemini-slots"
```

## 可选配套小工具

- **[gemini-usage-menubar](https://github.com/Esmeralda-11/gemini-usage-menubar)**：独立轻量的 macOS 菜单栏浮层，按需查看当前账号的 Gemini 网页用量与每周额度，支持自定义刷新间隔、60 秒防连点冷却与多账号切换。

## 致谢与许可证

`gdd` 的 macOS 无障碍驱动与思考深度路由受 **[WahkoJu](https://github.com/WahkoJu)**（MIT License）开源项目的启发，特此致谢。

基于 [MIT](./LICENSE) 许可证开源。
