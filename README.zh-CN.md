# Gemini Desktop Dispatch（`gdd` v5.5.0）

[English](./README.md) | **简体中文**

**把 Mac 上装好的官方 `Gemini.app` 变成 AI 编程助手的后台并发引擎。**

在 Antigravity、Codex、Claude Desktop 或 Cursor 里干活时，把长文深析、多视角比稿、全仓代码盲审、隔离改代码和批量生图直接交给本机 `Gemini.app` 在后台并行跑完——**不花额外 API 费用，也不抢你的窗口和鼠标**。

https://github.com/user-attachments/assets/857d1c37-d3e8-4cef-916b-aa62a6c27c33

```text
Antigravity / Codex / Claude Desktop / Cursor
   │  MCP 工具 (dispatch / continue / inspect)  +  轻量钩子 (~7–14 ms)
   ▼
gdd（约 7 MB 原生常驻程序 · 毫秒级响应 · 本地 SQLite 队列 · 零 Python/Node 依赖）
   ├─ 深度问答 / 追问 ──▶ Gemini.app 持久化会话（独立编号防串台，完工自动消未读蓝点）
   ├─ 批量桌面生图 ────▶ 原生「生成图片」并发池（最多 6 路并发 / 12 路自动排队 + 高清原图保存）
   └─ 隔离改代码 / 盲审 ▶ ~/gemini-slots/slot-1..6（独立 Git 分支或零拷贝工作包）
                          ├─ 满槽自动按先后顺序排队补位
                          ├─ 中途中断自动保留进度续跑（最多 2 次）+ 秒级快照兜底
                          └─ 可选本地构建测试校验与异步独立盲审
```

---

## 为什么好用（快、稳、不打扰）

- **轻量、启动快、开销极低**：编译后仅约 **7 MB** 单个 macOS 原生程序，无 Python / Node 等外部运行时；钩子触发约 **7–14 ms**，后台长驻几乎不占 CPU 与内存。
- **真正后台静默，不抢焦点**：自动在屏幕边角建一块隐形虚拟副屏停放 `Gemini.app`，配低延迟光标空气墙护住系统触发角——你在主屏正常工作，它在后台并发执行；点击程序坞里的 Gemini 图标随时秒回主屏（无虚拟屏环境平滑退化为后台防抢焦模式 `keep_behind`）。
- **最多 6 路并行，12 路自动排队**：支持同时跑 6 个隔离工作槽位，或 6 路并发桌面生图；单批最多塞进 12 个任务，超过空闲容量自动排队，谁先跑完立刻补位。
- **批量桌面生图 + 看图问答 + 视觉评审闭环**：纯本机驱动桌面端原生「生成图片」（零云端 API 依赖），支持 10 种常用画幅与最多 6 张参考图（单张 `≤20MB`），剪贴板安全守护后保存短边 `≥1024px` 原图（无损 `.png`/`.tiff` 或 `0.92` 高质量 `.jpg`/`.jpeg`）与 `manifest.json`；普通问答也能直接贴参考图追问，还能把生图零拷贝送进任务槽做对比打分。
- **不怕中途断线，自动保底续跑**：槽位任务内置 20 分钟阶段落盘约定；遇偶发中断不清空成果，先通过 APFS 秒级写时复制（`clonefile`）存下快照，再自动续跑最多 2 次（原对话接力或新窗挂接同一槽位）；遇限流自动冷却 15 分钟不死磕；极端情况也能用 `continue({ action: "resume", job_id })` 一键恢复。
- **全自动无感打扫，绝不碰个人聊天**：所有托管任务均记录在本地 `0600` 权限 SQLite 账本中；闲置后自动消未读蓝点（键鼠空闲 ≥10 秒），按白名单低速清理过期托管对话（普通任务/问答 ≥30 分钟、生图 ≥24 小时且永远保留最近 15 条；键鼠完全空闲 ≥5 分钟、每轮最多删 1 条且冷却 60 秒）与超期磁盘大快照（保留轻量化 `outputs/` 与 `changes.patch`，总容量 ≤4 GB）。随时也可运行 `gdd gc --dry-run` 预览。
- **多客户端共享状态与零遥测新版本提醒**：Antigravity、Codex、Claude Desktop、Cursor 共享同一常驻后台、热加载 `config.json` 与队列；守护后台每 12 小时零遥测静默检测新版本（缓存于既有 SQLite `kv_meta`，零拖慢 ~7 ms 钩子），有更新时按 24 小时防刷屏节流在钩子、MCP `inspect`/`dispatch` 与 CLI 提示，随时可用 `gdd update --check` 查看或 `gdd update --apply` 安全升级。

---

## 快速开始（Apple Silicon · macOS 15+）

### 准备条件

1. **Apple Silicon Mac（M1 及以上）+ macOS 15+（Sequoia 及以上）**：官方桌面端 `Gemini.app` 仅提供 `arm64` 版本且要求 macOS 15.0+，不支持 Intel Mac 和 macOS 14。
2. 已安装并登录官方桌面端 **[Gemini.app](https://gemini.google/desktop)**。
3. 如从源码编译，需已安装 Xcode 命令行工具（运行 `xcode-select --install` 即可；使用预编译发布包则免编译）。
4. **授予系统隐私权限（关键步骤）**：
   - 运行下方 `./install.sh` 后，会在 `~/Applications/` 生成唯一常驻应用 **`gdd.app`**（所有桌面读取与虚拟舞台都由它执行，不继承终端权限）。
   - 打开 **系统设置 → 隐私与安全性 → 辅助功能**，点击左下角 **`+`** 号，按 `Cmd + Shift + G` 输入 `~/Applications/gdd.app` 添加并打开开关（后台静默运行不会自动弹窗；终端与宿主客户端可一并勾选作离线诊断兜底）。
   - **系统版本与升级贴士**：macOS 15 勾选「辅助功能」即可；macOS 26 / 27 下若 `gdd stage doctor` 提示光标空气墙降级为 `nsevent_fallback`，请在「隐私与安全性 → 输入监控」（或新系统的输入/设备控制与数据访问分类）中同步勾选 `~/Applications/gdd.app`（授权后免重启自动热恢复）。若本机无 `Apple Development` 证书，重编升级后临时签名哈希会变动，如遇 `ax_trusted: false`，在「辅助功能」里移除并重加一次 `~/Applications/gdd.app` 即可。

### 1. 安装

```bash
git clone https://github.com/Esmeralda-11/gemini-desktop-dispatch.git
cd gemini-desktop-dispatch

./install.sh --check   # 先做环境预检，不写入任何文件
./install.sh           # 编译安装至 ~/.gemini/config/plugins/gemini-desktop-dispatch，并自动同步 Codex 技能软链
```

也可以直接在访达（Finder）里双击 **`install-mac.command`** 安装（无论成功或报错都会停留显示日志，按回车后关闭）。  
如需自行打包发布归档（含 `.sha256`），运行 `./build-universal.sh`（说明：双架构通用包仅用于让 Apple Silicon Mac 上的 Rosetta 2 宿主顺利拉起 `gdd`，目标应用 `Gemini.app` 仍仅支持 Apple Silicon + macOS 15+）。

### 2. 首次必做：授权 6 个常驻工作槽

`gdd setup` 会在磁盘创建 `~/gemini-slots/slot-1` 至 `slot-6`，但系统不允许程序代点文件夹授权书签。首次跑代码或工作包任务前：

1. 打开 `Gemini.app`，切到 **任务（Task）** 模式。
2. 点击输入框下方 **文件夹 → 添加新文件夹**，把 `~/gemini-slots/slot-1` 到 `slot-6` **逐个选中添加一次**（每个子目录只点一次、以后永久复用；只选父目录 `~/gemini-slots` 无效）。
3. 回到终端执行下方 `setup` 确认显示 `6/6 authorized`：

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"

"$GDD" setup            # 检查权限、初始化 6 个槽位并核对授权状态
"$GDD" profile          # 查看当前档位（默认 balanced）
"$GDD" profile power    # 切换至高并发档 power（6 并发）/ balanced / fast
"$GDD" stage doctor     # 检查虚拟副屏、四角留白与光标空气墙状态
"$GDD" stage edge left  # 切换虚拟副屏停靠边（auto / right / left / top / corner）
"$GDD" stage wall on    # 开关光标空气墙（支持 gdd stage hotkey ctrl+opt|opt|none 和 gdd stage on|off）
"$GDD" inspect summary  # 查看档位、6 槽位占用、排队队列与限流冷却
"$GDD" update --check   # 联网检查新版本（空闲时可运行 gdd update --apply 安全拉取并升级）
"$GDD" gc --dry-run     # 预览可清理的过期托管对话与磁盘快照（零修改）
```

> 想在 `Gemini.app` 里配合本地编码护栏与槽位交付技能，请参阅 [assets/gemini-app-skills/README-SETUP.md](./assets/gemini-app-skills/README-SETUP.md)。老用户如已授权 `slot-1..4` 升级后可直接用，补授权 `slot-5`、`slot-6` 即可解锁完整 6 并发。

---

## 接入你的 AI 客户端

安装完成后，主命令软链位于 `~/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd`（指向唯一应用包 `~/Applications/gdd.app/Contents/MacOS/gdd`）。

> **接入前看这两句少踩坑**：
> 1. 仓库根目录的 `mcp_config.json` 和 `hooks.json` 仅供 **Antigravity** 插件加载器读取；接入 Codex / Claude Desktop / Cursor 时请使用下方配置，并把 `/Users/<you>` 换成你**展开后的完整绝对路径**（**不要简写成 `~` 或 `$HOME`**，否则客户端直接启动进程会报找不到文件）。
> 2. 不要删除 `~/Applications/gdd.app`，否则所有客户端软链都会失效。

### Antigravity

`./install.sh` 已自动部署全部插件文件、规则与钩子，重启 Antigravity 即可直接使用。

### Codex CLI / App（`~/.codex/config.toml` + 可选 `~/.codex/hooks.json`）

如果本机存在 `~/.codex`，安装脚本已自动同步 `~/.codex/skills/gemini-desktop-dispatch` 软链。在 `~/.codex/config.toml` 中接入 MCP 服务并仅放宽 `gdd` 的单次工具超时：

```toml
[mcp_servers.gdd]
command = "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
args = ["mcp"]
startup_timeout_sec = 30
tool_timeout_sec = 1800
```

可选：在 `~/.codex/hooks.json` 挂载轻量生命周期钩子（约 7 ms），防止多路并发只回一路时就提前收尾：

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

> 提示：Claude Desktop 默认工具调用超时约 60 秒；派发隔离槽位或多路并发/生图任务时建议传 `"detach": true`，再用 `continue({ "action": "wait", "job_ids": [...] })` 分步收取结果。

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

> 提示：Cursor 默认工具调用超时同样约 60 秒，跑长任务或批量生图建议传 `"detach": true` 并配合 `continue(action: "wait")` 收取。

---

## MCP 工具与路由档位

### 3 个核心工具

| 工具 | 常用参数 | 做什么用 |
|---|---|---|
| **`dispatch`** | `prompt` \| `tasks` (`1..12`), `intent`, `parallel`, `mode`, `model`, `level`, `slot_mode`, `source_repo`, `repo`, `files`, `diff`, `folder`（日常留空）, `command` (`image`), `aspect_ratio`, `input_files`, `verify`, `review_gate`, `detach`, `output_file`, `output_dir`, `session_id`, `wait_seconds` | 派发本机桌面任务：支持问答、批量生图（10 种画幅 + 最多 6 张参考图）、6 槽隔离开发/盲审、满槽排队、分级默认等待（`100s` / `600s` / `1800s`）、2 次自动续跑、闭集校验与可选独立盲审 |
| **`continue`** | `action` (`wait`\|`reply`\|`approve`\|`tick`\|`harvest`\|`cancel`\|`resume`), `job_id`, `job_ids`, `wait_mode` (`all`\|`any`), `conversation_id`, `prompt`, `files`, `input_files`, `aspect_ratio`, `repo`, `diff`, `approve_button`, `output_file`, `wait_seconds`（另兼容 `detach` / `no_wait`） | 等待结果（推进队列）、原对话追问/补文件/贴图改画幅、人工审批放行、断点快照恢复 `resume`、手动回收或取消 |
| **`inspect`** | `scope` (`summary`\|`doctor`\|`slots`\|`profile`), `include_models`, `list_folders`, `set_profile`, `slot_action`, `slot` (`slot-1..slot-6` 或 `lease_id`) | 查账本与排队队列（自动归档超 1 小时失联问答单）、读授权目录、管理槽位租约或切换路由档位 |

**3 条高频实用习惯**：
- **日常留空 `folder`**：对本地代码或文档派单时传 `slot_mode: "git" | "pack"` + `source_repo`/`repo`/`files` 走已授权的 6 个常驻槽位，避免原业务目录未单独授权而报错。
- **全仓大体积盲审显式传 `slot_mode`**：未传 `slot_mode` 时，仅在当前有空闲槽位时才会超 `16 KB` 自动升级入槽；显式传 `slot_mode: "pack"`（或 `"git"`）可确保满槽时也能进入零截断队列，不退回 `90,000` 字符截断问答。
- **代码槽位交接合入**：`slot_mode: "git"` 会克隆源仓库最新已提交 `HEAD`（已追踪未提交改动自动带入 `inputs/WORKING_TREE.patch`，未追踪新文件请先提交或用 `files` 传入）；完工后在源仓库运行 `git merge <branch>` 或 `git apply --3way <harvest.patch_path>` 即可把改动合入工作区。

### 路由档位与快捷暗号

配置文件位于 `~/.gemini/antigravity/plugin_data/gemini-desktop-dispatch/config.json`（可用 `GDD_STATE_DIR` 覆盖，修改即热生效），默认 `balanced`，可通过 `gdd profile <balanced|power|fast>` 一键切换：

| 档位 | 默认并发 | `quick` | `deep` | `brainstorm` | `review` | `build`（Task 模式，不传 `level`） |
|---|---|---|---|---|---|---|
| **`balanced`**（默认） | `2` | `Hydrogen` · `medium` | `Neon` · `high` | 3 路 `Neon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（自动入槽） |
| **`power`** | `6` | `Carbon` · `medium` | `Neon` · `high` | 3 路 `Carbon` + `Neon` + `Carbon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（自动入槽） |
| **`fast`** | `2` | `Hydrogen` · `low` | `Hydrogen` · `medium` | 2 路 `Hydrogen` · `medium` | 1 路 `Carbon` · `medium` | `Hydrogen`（自动入槽） |

- **快捷暗号 `@g`**：在对话里加 `@g` 即可自动路由；需要手动锁模型或思考深度时写 `@g[carbon high] <内容>` 或 `@g[neon high] review staged <内容>`。未写方括号时，服务端会自动拦截非人工发起的降档。
- **主动提醒开关**：无 `@g` 时的自动重活外包提醒和第 5 步中段提醒默认仅在 `power` 档开启；`balanced` / `fast` 档可在 `config.json` 里设置 `"proactive_hook": true` 单独打开。
- **Ask vs Task 区别**：Ask 模式同时选模型和思考深度（`auto` 无深度）；Task 模式与隔离槽位只选模型，自动跳过 `level`。`Hydrogen` / `Neon` / `Carbon` 也支持 `fast` / `deep` / `code` 别名。

---

## 安全与隔离边界

- **绝不替你自动点审批**：`Gemini.app` 弹出工具或写入授权提示时立即硬停，把弹窗正文和按钮交给你确认后，才按完整按钮名精确点击（绝不把「允许」误点成「始终允许」）。
- **源仓库只读隔离**：代码槽位一律独立 `git clone` 到 `~/gemini-slots/slot-1..6` 的隔离分支干活，绝不直接改你当前工作区或主分支。
- **凭据拦截与自动脱敏**：拦截 `.ssh`、`.aws`、`.kube`、`.gcloud`、私钥与真实 `.env*`（仅放行 `.env.example` / `.env.sample` / `.env.template`）；补丁和 `0600` 本地状态日志自动将疑似密钥替换为 `[REDACTED]`。
- **防软链与危险目录写入**：基于 `lstat` 拒绝符号链接越界、系统目录、`LaunchAgents`、Shell 启动文件以及 `Gemini.app` 沙盒默认放行的 7 个工具链目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`）。
- **闭集校验边界**：`verify` 仅接受 `none` / `auto` / `build` / `test` / `html_check`，拒绝任意命令注入；其中宿主机编译与测试（`build` / `test`）仅限 `slot_mode: "git"` 执行（运行前自动剥离密钥环境变量并检查构建清单是否被改；不可信第三方仓库仍建议先审补丁再跑测试）。开启 `review_gate: true` 时先用快照释槽补位，再异步派发独立盲审（默认 `Neon`，限流冷却期自动切 `Carbon`），结果里返回 `blind_review.review_run_id`。
- **环境变量精简**：守护进程仅接收 4 个 `GDD_*` 定位变量（`GDD_STATE_DIR`、`GDD_SLOTS_ROOT`、`GDD_CLIENT_KIND`、`GDD_SESSION_ID`，另自动识别 `CODEX_*` / `ANTIGRAVITY_*` 会话标识），避免敏感环境变量泄露进子进程。

---

## 停机与卸载

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
"$GDD" stage off && "$GDD" daemon stop
rm -rf "$HOME/Applications/gdd.app" "$HOME/.gemini/config/plugins/gemini-desktop-dispatch" "$HOME/.codex/skills/gemini-desktop-dispatch"
# 如需彻底删除本地账本配置与 6 个常驻槽位目录（谨慎执行）：
rm -rf "$HOME/.gemini/antigravity/plugin_data/gemini-desktop-dispatch" "$HOME/gemini-slots"
```

---

## 可选配套工具

高频并发派单时，如果想顺手在 macOS 菜单栏随时查看当前账号的 Gemini 网页用量与每周额度，可搭配独立小工具：

- **[gemini-usage-menubar](https://github.com/Esmeralda-11/gemini-usage-menubar)**：轻量化 macOS 菜单栏浮层，按需读取官方用量页，支持自定义刷新间隔、60 秒防误触冷却与多账号切换（完全可选、独立安装，不影响 `gdd` 零外部依赖特性）。

---

## 致谢与许可证

`gdd` 的 macOS 无障碍驱动与思考深度路由思路受 **[WahkoJu](https://github.com/WahkoJu)**（MIT License）开源探索的启发，特此致谢。

基于 [MIT](./LICENSE) 许可证开源。
