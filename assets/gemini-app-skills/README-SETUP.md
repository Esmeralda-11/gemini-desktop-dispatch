# Mac `Gemini.app` 本地编码护栏与槽位技能配置指南

本目录提供一套配合 `Gemini.app`（Apple Silicon `macOS 15+`）与常驻槽位（`~/gemini-slots/slot-1` 至 `slot-6`）使用的本地配置资产，支持多轮自主编码、只读全仓盲审与工作包交付。

> **安全边界**：`Gemini.app` 的授权文件夹、自定义本地 MCP 与技能均由 macOS 系统安全书签及应用自身托管。`gdd` 绝不私自修改 `Gemini.app` 的内部配置文件（`plist`）或核心数据库（`SQLite`）。以下 3 项配置只需在 `Gemini.app` 界面点选一次，后续长期复用。

## 第一步：安装并添加本地编码护栏（可选本地 MCP）

推荐搭配 MIT 开源工具 **`gemini-coding-harness`**（`https://github.com/tihonovaaybeniz-code/gemini-coding-harness`），在默认沙盒内提供代码检索、写前必读锁、快照回滚与自动化校验。

### 1. 本地安装准备

1. 按上游说明将启动器安装到 `~/.local/bin/gemini-coding-harness`（请保存为真实文件，不要软链到受沙盒限制的用户私有目录）。
2. 确认启动器调用的 `node` 为默认沙盒可访问的真实可执行文件（可用 `which -a node` 核对，避免指向受沙盒限制目录的软链）。
3. 建议在启动器内注入沙盒 Git 环境变量（`GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`、`GIT_TERMINAL_PROMPT=0`），避免默认沙盒拒绝读取宿主机 `~/.gitconfig` 导致 Git 报 `Operation not permitted`（退出码 `128`）。
4. 在终端运行以下命令，打印展开后的完整绝对路径（`Gemini.app` 配置框不会展开 `~` 或 `$HOME`）：

```bash
echo "$HOME/.local/bin/gemini-coding-harness --stdio --client-sandbox"
```

### 2. 在 `Gemini.app` 中登记本地 MCP

1. 打开 `Gemini.app`，依次点击左侧栏 **自定义 → 关联应用 → 添加自定义关联应用**，选择 **本地 MCP**（若未显示该入口，请确认当前账号已开放本地 MCP 功能）。
2. **服务器名称**填入：

```text
Gemini Coding Harness
```

3. **命令**粘贴上一步终端输出的完整绝对路径命令行（形如 `/Users/<你的用户名>/.local/bin/gemini-coding-harness --stdio --client-sandbox`）。
4. **沙盒设置**保持 **默认（Default）**。
   - macOS 内核沙盒（Seatbelt）仅放行当前任务选中的文件夹与 7 个工具链目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`），以便启动 `~/.local/bin/` 下的本地 MCP 程序。
   - 同时，编码护栏服务端在工具读写层拦截对 `/`、`$HOME`、`~/.ssh`、`~/.local` 等目录的数据访问。两层边界叠加后，可读写范围**严格收敛在你选中的单个项目或槽位目录**。
5. 点击保存，确认连接状态正常并识别出编码工具列表。

## 第二步：导入槽位交付技能（`技能` 面板）

本目录已按 `Gemini.app` 技能规范（文件夹名与元信息字段 `name` 一致，采用 `kebab-case` 小写短横线命名，根目录含 `SKILL.md`）打包好即传压缩包：

| 文件夹 / 压缩包 | 技能名称（`name`） | 用途说明 |
|---|---|---|
| `slot-coding-factory/`、`slot-coding-factory.zip` | `slot-coding-factory` | 首步读取 `BRIEF.md` 与 `inputs/` 并区分 `git` / `readonly` / `pack` 三种模式；配合写前必读锁、本地命令免联网审批（`RequiresNetworkAccess: false`）、快照回滚与 20 分钟阶段落盘；支持自动续跑断点接力；所有产物写完后最后一步按 `run_nonce` 原子写入 `STATUS.json` |

**导入方式（二选一）**：
- **方式 A（推荐）**：打开 `Gemini.app` 顶部 **技能** 面板，直接上传本目录下的 `slot-coding-factory.zip`。
- **方式 B（手动新建）**：在 **技能** 面板点击新建，粘贴 `slot-coding-factory/SKILL.md` 的名称、描述与正文保存。

> 如需补充个人或团队内部写作与视觉规范，请在本地单独维护并自行上传，不要将含私有业务信息的文件提交到公开仓库。

## 第三步：一次性授权 6 个常驻槽位目录

在 `Gemini.app` **任务（Task）** 模式的文件夹选择器中，将以下 6 个独立子目录逐个添加为已授权文件夹（每个只点一次，永久生效）：

- `~/gemini-slots/slot-1`
- `~/gemini-slots/slot-2`
- `~/gemini-slots/slot-3`
- `~/gemini-slots/slot-4`
- `~/gemini-slots/slot-5`
- `~/gemini-slots/slot-6`

> **说明**：即使曾授权过主目录 `~` 或父目录 `~/gemini-slots`，也必须在 `Gemini.app` 中**逐个选中上述 6 个子目录**（`gdd` 按子目录精确核对安全书签，确保多槽并发互不干扰）。若后台 `gdd` 已将 `Gemini.app` 停靠在虚拟副屏，直接点击程序坞中的 `Gemini` 图标（或运行 `gdd stage recall`）即可一键召回主屏完成授权。若暂仅授权 `slot-1` 至 `slot-4`，`gdd` 会自动只调度已授权槽位；补齐 `slot-5`、`slot-6` 后即刻解锁 6 路并发。在网易 UU 远程等远程桌面环境下使用本套配置无需手动关闭虚拟舞台，`gdd v5.8+` 已自动适配按需无头画布与对角零回弹停靠。

### 代码槽位隔离机制

`gdd` 的代码槽位统一采用独立本地克隆（`git clone --local --no-hardlinks`）。工作区位于槽位内的 `workspace/`，自带完整 `.git/` 目录与隔离分支 `gemini/slot-<n>-<id>`。配合上述沙盒 Git 环境变量，沙盒内代码核验与宿主机回收（自动拉回分支并导出 `changes.patch`）均可顺畅运行，绝不触碰源仓库 `main`/`master`。

## 第四步：1 分钟连通自检（可选）

完成以上配置后，在 `Gemini.app` **任务** 模式选中 `~/gemini-slots/slot-1`，发送以下只读自检提示词，确认编码护栏与槽位技能均已就绪：

```text
请使用本地 MCP「Gemini Coding Harness」对当前选中的文件夹执行只读连通自检，不要修改任何文件：
1. 调用工作区列表工具 workspace_list 与工作区探查工具 workspace_explore（传入当前选中文件夹的完整绝对路径）；
2. 汇报当前动态工作区模式、已识别到的工作区别名与仓库状态；
3. 按槽位工坊规范，以清晰简明的中文输出结果摘要。
```
