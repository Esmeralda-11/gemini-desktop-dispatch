# 桌面派单插件 Gemini Desktop Dispatch（主程序 `gdd` v5.4.0）

桌面派单主程序 `gdd` 是一个面向 **Apple Silicon `macOS 15+`** 的纯原生 Swift 6 单引擎常驻守护进程与模型上下文协议（MCP）插件（可执行文件 `./bin/gdd`，宿主应用包 `~/Applications/gdd.app`，版本 `v5.4.0`），用于将 Antigravity、Codex、Claude Desktop、Cursor 等宿主客户端的重活任务，直接派发给本机桌面端应用 `Gemini.app` 并发与自动排队执行。

零 Python、零 Node、零云端付费 API 依赖。通过单实例常驻引擎命令 `gdd daemon`（运行于后台辅助进程激活策略 `.accessory`，绑定私有 `0600` 权限本地套接字 `gdd.sock`）、3 个紧凑派单工具（派发工具 `dispatch` / 续等与审批工具 `continue` / 状态检查工具 `inspect`）、顶层虚拟舞台快捷命令 `gdd stage`、全链路统一的普通持久化侧边栏会话（问答与任务模式均绑定原生会话唯一编号 `c_...` 严格防串台，完工后按 5 护栏自动消未读小蓝点）、跨客户端共享的本地关系型账本（SQLite WAL 账本）与先进先出（FIFO）自动排队队列、原生生命周期钩子配置文件 `hooks.json`、全机型自适应避角虚拟舞台与会话层光标空气墙（虚拟舞台管理器 `VirtualStageManager` + 光标空气墙控制器 `CursorWallController` + 批量焦点守卫 `FocusGuard`）、6 个隔离工作槽位（槽位根目录 `~/gemini-slots/slot-1..6`，动态识别已授权槽位）以及 2 次分层自动续跑 + 原生苹果文件系统（APFS）`clonefile` 半成品快照保底，无感地在后台完成长文本分析、多视角比稿、全仓盲审与隔离代码改造。

```text
Antigravity / Codex / Claude Desktop / Cursor
   │  MCP (dispatch / continue / inspect)  +  hooks.json (~7–14 ms)
   ▼
./bin/gdd  (Apple Silicon macOS 15+ Swift 6 常驻守护进程 gdd.app · SQLite3 WAL 跨端共享账本 + FIFO 自动排队)
   ├─ 轻量问答 / 追问 ──▶ Gemini.app Ask 持久化会话（侧边栏 c_... 防串台，模型 + 思考深度，完工 5 护栏自动消未读蓝点）
   ├─ 并发桌面生图 / 追改 ──▶ Gemini.app Ask 原生生图池（1..12 路统一 FIFO 队列 / 6 路并发 + ClipboardGuard 剪贴板守护 + 高清原图/manifest.json）
   ├─ 隔离编码 / 视觉评审 ─▶ ~/gemini-slots/slot-1..6（git / 二进制 pack 零拷贝文件总线 + as_name 别名 + DispatchSource 唤醒）
   │                      ├─ 满槽自动入队（单批最多 12 路任务，释槽按 FIFO 自动补位点火）
   │                      ├─ 2 次分层自动续跑（原对话续跑 / 新窗接力）+ 原生 APFS clonefile 半成品快照保底 + continue(resume)
   │                      └─ 可选宿主机闭集校验（VerifyGate）与异步独立盲审
```

---

## 设计要点

- **并发桌面对话生图池、看图问答 + 二进制文件总线（v5.4.0）**：`dispatch({ command: "image", ... })` 纯本机直接驱动桌面端 Ask 模式原生「生成图片」并发出图（零云端付费 API 依赖或回退分支；单批支持 `1..12` 路统一 FIFO 队列，最多 6 路同时生成、超出自动入账本 `.queued` 队列补位），支持 10 种标准画幅比例 `aspect_ratio`（`1:1` / `16:9` / `9:16` / `21:9` / `4:3` / `3:4` / `3:2` / `2:3` / `4:5` / `5:4`）与最多 6 张（单张 `≤20MB`）参考图 `input_files`，通过原子剪贴板守护 `ClipboardGuard`（锁外键鼠空闲等待与超大/延迟剪贴板项安全避让）保存短边 `≥1024px` 原图（无损 `.png`/`.tiff` 或 `0.92` 高质量 `.jpg`/`.jpeg`）并写出批量清单 `manifest.json`；普通文字 Ask 亦支持直接传本地图片 `input_files`，以及在原对话通过 `continue({ action: "reply", input_files, aspect_ratio })` 贴参考图追问或生图切换画幅；`slot_mode: "pack"` 原生支持通过 APFS 写时复制将图片等二进制素材按稳定别名 `as_name` 零拷贝送入 `inputs/`，实现“多路生图 → 任务模式对比评分/下一步规划 → 原对话精修”完整闭环。
- **6 物理槽位 + 动态授权过滤 + SQLite WAL 满槽自动排队**：物理槽位默认升级至 `slot-1..6`（`power` 档默认并发 `6`，单次 `tasks` / `@g compare` 上限 `12`）。引擎自动按 `Gemini.app` 书签过滤已授权槽位——若尚未补授权 `slot-5`/`slot-6`，平稳调度 `slot-1..4` 绝不报错，补授权后立即解锁 6 槽并发。所需槽位或生图并发超过当前空闲容量时，超出任务以 `status: "queued"` 原子写入 SQLite WAL（多路问答/生图开启 `detach: true` 时预写入队列并亚秒级返回全部 `job_ids`），任一并发槽释放时按 FIFO 自动弹出顶上。
- **统一持久化侧边栏会话 + 全自动无感回收 + 单一热加载配置 `config.json`**：Ask 与 Task 全链路走普通持久化会话并绑定侧边栏唯一编号 `c_...`，钩子与运行态统一以单一 `0600` 权限 SQLite WAL 为真相源。① **单一配置文件 `config.json`**：将路由档位、主动钩子开关、虚拟舞台偏好、侧边栏回收参数与磁盘快照回收参数统一收敛到 `<stateDir>/config.json`（默认路径为 `~/.gemini/antigravity/plugin_data/gemini-desktop-dispatch/config.json`，按文件修改时间热加载生效），`GDD_*` 运行时配置环境变量收敛为 4 个引导定位变量（`GDD_STATE_DIR`、`GDD_SLOTS_ROOT`、`GDD_CLIENT_KIND`、`GDD_SESSION_ID`，另自动识别宿主注入的 `CODEX_*` / `ANTIGRAVITY_*` 会话标识变量），并在 `gdd doctor` 中回显生效配置快照与来源。② **磁盘快照自动回收**（纯文件、零界面、每 10 分钟）：永久保留轻量化报告 `outputs/` 与 `changes.patch` 及运行中/待审批任务，自动淘汰超期已完结全量副本（≥24h）、失败断点快照（≥72h）并维持总容量 ≤4 GB。③ **侧栏对话全自动低速流控**：严格基于账本 `c_...` 白名单绝不触碰个人对话；消蓝点要求全局键鼠空闲 ≥10 秒；过期删单（普通任务/问答 ≥30m、生图 ≥24h 且永保最新 15 条）要求键鼠完全空闲 ≥5 分钟、每轮最多 1 条且强制冷却 60 秒，用户点击程序坞或移动键鼠毫秒级中止放锁且切走后延迟至下次派单再停泊；亦可随时运行应急命令 `gdd gc [--dry-run] [--older-than <dur>] [--include-images] [--limit N] [--json]`。
- **全机型自适应避角虚拟舞台与会话层零黏滞光标空气墙**：所有客户端共用单实例常驻守护进程 `gdd daemon`（采用无程序坞图标且稳定接收系统事件的辅助进程策略 `.accessory`）。虚拟舞台管理器 `VirtualStageManager` 按宿主屏高度（从 `≥1100pt` 至 `720pt` 共 6 档自适应高度平滑降级）以 `1x` 非高分屏低显存模式生成 `16px` 对齐虚拟副屏，自动避开程序坞方向与多物理屏内部拼接边，在挂载边上下各留纯物理硬角墙保住系统触发角；专用高优交互线程 `.userInteractive` 上的光标空气墙控制器 `CursorWallController`（基于会话层事件拦截器 `CGEventTap`）仅拦截 4 类鼠标移动与拖拽事件，按单轴贴缝顺滑钳制并内置 `8ms` / `≥2pt` 跃迁节流防高回报率鼠标触发系统熔断，支持穿透热键（默认组合键 `ctrl+opt`）、自动化事件魔数 `gddAutomationEventMagic` 放行、超时自愈、10 秒超 5 次熔断保护以及辅助功能/输入监控权限恢复后自动从 `nsevent_fallback` 热升级回 `cgeventtap`；所有舞台偏好统一持久化于 `<stateDir>/config.json`（执行关闭命令 `gdd stage off` 后重启亦不自动复活），无虚拟舞台环境平滑退化为底层常驻策略 `keep_behind`。
- **中途停止预防 + 2 次分层自动续跑 + 原生 APFS `clonefile` 半成品快照保底**：
  - **预防**：`BRIEF.md` 内置 20 分钟阶段落盘契约；`inspect summary` 与 `continue(tick)` 自动巡检并归档超过 1 小时失联的非槽位 `Ask` 僵尸单。
  - **分层自动续跑（最多 2 次）**：槽位遇非限流中断（`TurnState.failed` / `conversationNotFound` / `emptyResponse`）时保留原槽位文件不清空，先通过原生 APFS `clonefile` 写时复制系统调用（`CLONE_NOFOLLOW`，不跟随符号链接）留存 `partial-attempt-<n>` 快照并轮换 `run_nonce`，优先在原对话断点续跑，若原对话丢失则新开挂接同一槽位目录的 Task 对话接力；遇限流/额度告警则写入档位冷却表 `tier_cooldowns`（冷却 15 分钟）并保存快照后立即释槽，不死磕重试；遇 `needs_approval` 严守人工审批硬停红线，绝不自动点击、绝不释槽。
  - **一键人工恢复**：2 次自动续跑仍未完成时，保存最终 `partial-final` 快照并在输出 JSON 暴露 `partial_snapshot_path`，随时可调用 `continue({ action: "resume", job_id })` 恢复进新空闲槽位（满槽自动入队）继续完成。
- **Antigravity + Codex 双端自动同步**：所有运行记录、排队队列、槽位租约与审批状态统一落盘在 `0600` 权限的 `SQLite3 WAL` 数据库（`gdd.sqlite3`）；`./install.sh` 部署完成后自动检测 `~/.codex` 并创建或刷新 `~/.codex/skills/gemini-desktop-dispatch` 技能软链（若为用户自建非软链目录则安全跳过）。
- **两段式精准触发与退场**：`PreInvocation` 钩子仅在首步与第 5 步介入，动态提示空闲/总槽位数与排队数量，日常中间步骤零数据库快返；确认收口时静默退场。其中无 `@g` 前缀的首步重活主动提醒与第 5 步中段介入默认在高并发档 `power` 开启；默认均衡档 `balanced` 与快速档 `fast` 仅响应显式 `@g`、已激活粘性会话及后台待审批/待验收通知（可在 `<stateDir>/config.json` 设 `"proactive_hook": true` 独立开启）。
- **闭集校验与可选独立盲审**：`verify` 仅接受 5 项闭集枚举（`none` / `auto` / `build` / `test` / `html_check`），拒绝任意外部命令注入，且宿主机编译与测试（`build` / `test`）严格仅限代码克隆槽位 `slot_mode: "git"` 执行；开启 `review_gate: true` 时先用 APFS 快照释放原槽位（立即触发队列补位），再异步派发独立 `Neon` 盲审任务（若 `Neon` 处于限流冷却期则自动由 `Carbon` 接替），并在返回结果的 `blind_review.review_run_id` 字段给出盲审单号。

---

## 快速开始（macOS 15+ · Apple Silicon）

### 前置条件

1. **macOS 15+（Sequoia 及以上，仅限 Apple Silicon `arm64` Mac）**——官方桌面端 `Gemini.app` 为纯 `arm64` 单架构应用且要求 `macOS 15.0+`，不支持 Intel `x86_64` 机型与 macOS 14。
2. **Swift 6 工具链**（未安装时运行 `xcode-select --install`；预编译发布包可免编译直装）。
3. 已安装并登录官方桌面端 **`Gemini.app`**（`https://gemini.google/desktop`）。
4. **系统隐私权限（首要授权常驻应用 `~/Applications/gdd.app`）**：
   - 运行下方 `./install.sh` 生成唯一宿主包 `~/Applications/gdd.app`（显示名称 `gdd`）后，打开 **系统设置 → 隐私与安全性 → 辅助功能**，点击左下角 `+` 号，按快捷键 `Cmd + Shift + G` 输入 `~/Applications/gdd.app` 添加并开启开关（守护进程静默运行不会自动弹窗；终端与宿主客户端可一并勾选作离线只读诊断兜底）。
   - **跨代系统与升级贴士**：`macOS 15` 授予「辅助功能」即可；`macOS 26 / 27` 下若 `gdd stage doctor` 显示光标空气墙降级为 `nsevent_fallback`，请同步在「隐私与安全性 → 输入监控」（或新系统对应的输入/设备控制与数据访问分类）中勾选 `~/Applications/gdd.app`（授权后免重启自动热升级回 `cgeventtap`）。若本机无 `Apple Development` 证书，每次重编升级后临时签名哈希会改变，如遇 `ax_trusted: false`，在「辅助功能」中移除并重新添加一次 `~/Applications/gdd.app`（或关闭开关再重开）即可刷新。

### 安装与初始化

```bash
git clone https://github.com/Esmeralda-11/gemini-desktop-dispatch.git
cd gemini-desktop-dispatch

./install.sh --check   # 仅检查环境与工具链，不写入
./install.sh           # Release 编译部署至 ~/.gemini/config/plugins/gemini-desktop-dispatch，并自动同步 ~/.codex/skills 软链
```

也可以在访达（Finder）中双击 **`install-mac.command`** 完成安装（无论成功或报错都会停留展示日志，按回车后关闭）；打包发布归档（含 `.sha256`）请运行 `./build-universal.sh`（注：仅 `gdd` 薄客户端/守护进程自身构建通用二进制以兼容 Apple Silicon 上的 Rosetta 2 `x86_64` 宿主调用，受控端 `Gemini.app` 要求 Apple Silicon `arm64` + `macOS 15+`、不支持 Intel Mac）。

**首次必做（在 `Gemini.app` 任务模式授权 6 个常驻槽位）**：`gdd setup` 仅在磁盘创建目录，无法代点系统安全书签。首次执行代码或工作包派单前，请打开 `Gemini.app` 切到 **任务（Task）** 模式，点击输入框下方 **文件夹 → 添加新文件夹**，将 `~/gemini-slots/slot-1` 至 `slot-6` **逐个独立选中添加一次**（每个子目录只点一次、永久复用；仅选父目录 `~/gemini-slots` 无效），再运行下方 `"$GDD" setup` 确认显示 `6/6 authorized`。

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"

"$GDD" setup            # 交互向导：辅助功能检查、初始化 slot-1..6 并核对 6/6 已授权槽位
"$GDD" profile          # 查看当前路由档位（默认均衡档 balanced）
"$GDD" profile power    # 切换至高并发档 power（6 并发）/ 均衡档 balanced / 快速档 fast
"$GDD" stage doctor     # 查看虚拟舞台坐标、四角物理硬墙留白、程序坞方向、触发角与光标空气墙诊断
"$GDD" stage edge left  # 持久化切换挂载边（自动 auto / 右侧 right / 左侧 left / 顶边 top / 对角 corner）并原地平移
"$GDD" stage wall on    # 持久化开关光标空气墙（支持穿透热键命令 gdd stage hotkey ctrl+opt|opt|none，以及开关命令 gdd stage on|off）
"$GDD" inspect summary  # 查看配置档、6 槽位、档位冷却 tier_cooldowns、排队列表 queued_tasks、运行中与待审批状态
"$GDD" gc --dry-run     # 零界面预览过期托管侧边栏会话回收清单（默认保护生图 24h+最近 15 条与全部个人对话）
```

> 若要在 `Gemini.app` 内使用本地编码护栏与槽位交付技能，请参阅 [assets/gemini-app-skills/README-SETUP.md](./assets/gemini-app-skills/README-SETUP.md)。已授权 `slot-1..4` 的老用户升级后可立即可用，在 `Gemini.app` Task 模式补授权 `slot-5` 与 `slot-6` 即可解锁完整 6 槽并发。

---

## MCP 工具一览

| 工具 | 常用参数 | 用途 |
|---|---|---|
| **`dispatch`** | `prompt` \| `tasks` (`1..12`), `intent`, `parallel`, `mode`, `model`, `level`, `slot_mode`, `source_repo`, `repo`, `files`, `diff`, `folder`（日常留空）, `command` (`image`), `aspect_ratio`, `input_files`, `verify`, `review_gate`, `detach`, `output_file`, `output_dir`, `session_id`, `wait_seconds` | 统一本机桌面派单：6 槽并发 + 满槽自动入队、防擅自降档、空闲槽位下 `>16 KB` 自动入槽、分级默认等待（`100s` / `600s` / `1800s`）、2 次自动续跑、闭集校验与可选独立盲审 |
| **`continue`** | `action` (`wait`\|`reply`\|`approve`\|`tick`\|`harvest`\|`cancel`\|`resume`), `job_id`, `job_ids`, `wait_mode` (`all`\|`any`), `conversation_id`, `prompt`, `files`, `input_files`, `aspect_ratio`, `repo`, `diff`, `approve_button`, `output_file`, `wait_seconds`（另兼容 `detach` / `no_wait`） | 单路或批量事件驱动续等（自动推进 FIFO 队列）、断点半成品恢复 `resume`、原对话补充文件/贴参考图追问与生图切换画幅、精确匹配按钮的人工审批、回收或取消 |
| **`inspect`** | `scope` (`summary`\|`doctor`\|`slots`\|`profile`), `include_models`, `list_folders`, `set_profile`, `slot_action`, `slot` (`slot-1..slot-6` 或 `lease_id`) | 查询 SQLite 账本与排队队列（自动回收僵尸 Ask 单）、零界面读取已授权目录、管理 6 槽位/租约与切换档位 |

> **参数使用提示**：
> - **日常留空 `folder`**：对本地仓库或文件派单时改传 `slot_mode: "git" | "pack"` 搭配 `source_repo` / `repo` / `files` 走已授权的隔离槽位池，避免因未在 `Gemini.app` 逐个授权业务原目录而报 `FOLDER_NOT_AUTHORIZED`。
> - **全仓盲审显式传 `slot_mode`**：未显式指定 `slot_mode` 时，超 `16 KB` 自动入槽与 `intent: "review"` 多槽展开仅在当前有空闲槽位时生效；为防止满槽瞬间退化为 `90,000` 字符截断的普通问答，大体积盲审请显式传 `slot_mode: "pack"`（或 `"git"`）进入零截断槽位队列排队。
> - **代码槽位 `slot_mode: "git"` 交接**：槽位克隆源仓库已提交 `HEAD`（已追踪未提交改动自动导出为 `inputs/WORKING_TREE.patch`，未追踪新文件请先提交或经 `files` 传入）；完工回收后在源仓库执行 `git merge <branch>` 或 `git apply --3way <harvest.patch_path>` 即可合入当前工作区。

---

## 路由档位与 Ask / Task 边界

配置真相源：`<stateDir>/config.json`（默认路径为 `~/.gemini/antigravity/plugin_data/gemini-desktop-dispatch/config.json`，可通过 `GDD_STATE_DIR` 覆盖；按修改时间热加载生效，默认 `balanced`，可通过 `gdd profile <balanced|power|fast>` 修改）。

| 配置档 | 默认并发 | `quick` | `deep` | `brainstorm` | `review` | `build`（Task 模式，不传 `level`） |
|---|---|---|---|---|---|---|
| **`balanced`** | `2` | `Hydrogen` · `medium` | `Neon` · `high` | 3 路 `Neon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（自动入槽） |
| **`power`** | `6` | `Carbon` · `medium` | `Neon` · `high` | 3 路 `Carbon` + `Neon` + `Carbon` · `high` | 2 路 `Carbon` + `Neon` · `high` | `Carbon`（自动入槽） |
| **`fast`** | `2` | `Hydrogen` · `low` | `Hydrogen` · `medium` | 2 路 `Hydrogen` · `medium` | 1 路 `Carbon` · `medium` | `Hydrogen`（自动入槽） |

- **模型名称说明**：`Hydrogen`（轻量日常）、`Neon`（深度分析）、`Carbon`（代码与复杂任务）对应桌面端 `Gemini.app` 模型选择器中的各档模型，也支持传 `fast` / `deep` / `code` 别名。
- **Ask vs Task 边界**：Ask 模式同时选择模型与思考深度（`auto` 档无深度）；Task 模式与隔离槽位只选模型，永远跳过 `level`。所有档位下的 `build` 意图在未强制指定 `mode: "ask"` 或 `slot_mode: "none"` 时均自动入槽隔离执行。
- **手动覆盖语法**：自然语言加 `@g` 即可自动路由；需要显式锁定模型或深度时，可用 `@g[carbon high] <内容>` 或 `@g[neon high] review staged <内容>`。未写方括号时，服务端拒绝非人工发起的降档请求。

---

## 客户端接入配置

运行 `./install.sh` 后，命令入口位于 `~/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd`（指向唯一宿主应用包 `~/Applications/gdd.app/Contents/MacOS/gdd` 的符号链接；下列配置请将 `/Users/<you>` 替换为你的实际主目录路径）：

> **接入防坑必读**：
> 1. 仓库根目录的 `mcp_config.json`（相对路径 `./bin/gdd`）与 `hooks.json`（`Antigravity` 插件专属顶层键 `gemini-desktop-dispatch-lifecycle`）仅供 `Antigravity` 插件加载器按插件根目录解析；其他客户端请按下方片段填写**展开后的完整绝对路径**，**切勿简写为 `~` 或 `$HOME`**（宿主直接派生进程不经 Shell 展开，会报 `ENOENT`）。
> 2. 切勿删除 `~/Applications/gdd.app`，否则所有客户端软链与守护进程均会断连。

### Antigravity

`./install.sh` 已自动部署完整插件目录（含 `plugin.json`、`mcp_config.json`、`hooks.json`、`rules/AGENTS.md` 与按需 `SKILL.md`），重启 Antigravity 即可生效。

### Codex CLI / App（`~/.codex/config.toml` + `~/.codex/hooks.json` + 自动同步 `SKILL.md`）

若本机存在 `~/.codex` 目录，`./install.sh` 会自动创建或刷新 `~/.codex/skills/gemini-desktop-dispatch` 软链指向插件技能目录；在 `~/.codex/config.toml` 中配置 MCP 服务并单独放宽 `gdd` 的 `tool_timeout_sec`（不影响其他 MCP），即可支持单条 MCP 调用零轮询等齐多路并发任务：

```toml
[mcp_servers.gdd]
command = "/Users/<you>/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
args = ["mcp"]
startup_timeout_sec = 30
tool_timeout_sec = 1800
```

可选：在 `~/.codex/hooks.json` 中接入原生 `UserPromptSubmit` 与 `Stop` 钩子（`gdd hook codex-prompt` / `gdd hook codex-stop`，约 `7 ms`），精准绑定会话并防止多路并发只回一路就提前结束会话：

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

> 注：受限于 `Claude Desktop` 默认约 `60` 秒的工具调用超时，派发隔离槽位或多路并发/生图任务时请传 `"detach": true`，再通过 `continue({ "action": "wait", "job_ids": [...] })` 分步收取结果。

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

> 注：受限于 `Cursor` 默认约 `60` 秒的工具调用超时，派发隔离槽位或多路并发/生图任务时请传 `"detach": true`，再通过 `continue({ "action": "wait", "job_ids": [...] })` 分步收取结果。

---

## 安全与沙盒边界

- **严禁自动审批**：遇到 `Gemini.app` 工具/写入授权提示时立即暂停并置顶暴露弹窗正文与按钮，必须人工确认后才按完整按钮名精确点击（绝不把 `"允许"` 误点为 `"始终允许"`）。
- **路径、软链与 Seatbelt 校验**：基于 `lstat` 拒绝符号链接越界、并发目录重叠、系统目录、`LaunchAgents`、Shell 启动文件，以及 `Gemini.app` 沙盒默认放行的 7 个工具链目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`）。
- **凭据隔离与脱敏**：拦截 `.ssh`、`.aws`、`.kube`、`.gcloud`、私钥与真实 `.env*` 文件（仅放行 `.env.example` / `.env.sample` / `.env.template`）；出站补丁与本地 `0600` 状态日志自动脱敏密钥为 `[REDACTED]`。
- **宿主机校验边界说明**：闭集验证拒绝自定义命令与可执行路径，执行前会剥离宿主机密钥环境变量并检查构建/依赖清单是否被篡改；注意 `build` / `test` 仅限 `slot_mode: "git"` 且仍在宿主机用户态运行（非系统沙盒），若处理完全不可信的第三方仓库，建议先人工审阅补丁后再执行宿主机测试。
- **主分支只读隔离与合入闭环**：代码槽位通过独立 `git clone` 源仓库已提交 `HEAD` 在 `~/gemini-slots/slot-1..6` 的 `gemini/slot-<n>-<slug>` 分支工作（未追踪新文件不会自动入槽，需先提交或经 `files` 传入），绝不直接改动源仓库当前工作区或主分支；完工回收后可在源仓库按需执行 `git merge <branch>` 或 `git apply --3way <harvest.patch_path>` 合入改动。
- **批量焦点守卫与底层常驻策略（`FocusGuard` / `withBatchFocusScope`）**：多路派单共用单次焦点守卫作用域，无虚拟舞台时自动采用 `keep_behind` 底层常驻策略（不反复 `hide()` / `unhide()`），仅在检测到 `Gemini.app` 抢占系统前台应用焦点时无感切回原前台应用窗口（若派单前原本处于隐藏态则恢复隐藏）。

---

## 停机与卸载

```bash
GDD="$HOME/.gemini/config/plugins/gemini-desktop-dispatch/bin/gdd"
"$GDD" stage off && "$GDD" daemon stop
rm -rf "$HOME/Applications/gdd.app" "$HOME/.gemini/config/plugins/gemini-desktop-dispatch" "$HOME/.codex/skills/gemini-desktop-dispatch"
# 如需彻底清理本地 SQLite 账本配置与 6 个常驻槽位目录（谨慎执行）：
rm -rf "$HOME/.gemini/antigravity/plugin_data/gemini-desktop-dispatch" "$HOME/gemini-slots"
```

---

## 可选配套小工具

如果你在多槽位高频派单的同时，想随时查看当前账号的 Gemini 网页额度（当前用量与每周限额），可按需配合独立的 macOS 菜单栏小工具：

- **[gemini-usage-menubar](https://github.com/Esmeralda-11/gemini-usage-menubar)**：原生 SwiftUI 菜单栏毛玻璃浮层，通过只读 Chrome 扩展与本地原生消息桥按需读取官方用量页；支持自定义自动刷新间隔、60 秒手动冷却与多账号切换，不在后台高频轮询。该工具独立维护与安装，完全可选，不影响 `gdd` 本身零外部运行时依赖的特性。

---

## 致谢

`gdd` 的原生 Swift 6 `AXUIElement` 无障碍驱动思路与 Thinking Level 路由机制，深受 **[WahkoJu](https://github.com/WahkoJu)**（MIT License）相关开源探索的启发，特此致谢。

## 许可证

[MIT](./LICENSE)
