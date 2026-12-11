# Mac `Gemini.app` 本地沙盒编码护栏与槽位技能配置指南

本目录提供一套专为 Apple Silicon `macOS 15+` 桌面端 `Gemini.app` 准备的本地配置资产，用于配合常驻槽位工厂（`~/gemini-slots/slot-1` 至 `slot-6`）执行多轮自主编程、只读全仓盲审与产品工作包交付。

> **安全说明**：`Gemini.app` 的已授权文件夹、自定义本地 MCP 连接与全局技能分别由 `macOS` 系统安全书签、运行中数据库与账号托管。本工具链**严禁**私自改写 `Gemini.app` 的内部配置文件（`plist`）或核心数据库（`SQLite`），以下 3 项一次性界面配置只需在 `Gemini.app` 内点击完成，后续永久复用。

---

## 第一步：安装并添加本地受控编码护栏（可选自定义本地 MCP）

推荐使用开源 MIT 协议的本地编码护栏 **`gemini-coding-harness`**（项目地址：`https://github.com/tihonovaaybeniz-code/gemini-coding-harness`）配合默认沙盒执行代码探查、写前必读锁、快照回滚与自动化校验。

### 1. 安装准备（满足 `macOS` 默认沙盒要求）
1. 按上游仓库说明安装启动器到 `~/.local/bin/gemini-coding-harness`（确保安装为真实文件，不要软链到受沙盒限制的用户私有目录）。
2. 确保启动器调用的 `node` 为真实且默认沙盒可访问的路径（如通过 `which -a node` 核对系统或包管理器安装的真实可执行文件，避免使用指向受沙盒限制用户目录的 `node` 软链）。
3. 建议在启动器中注入默认沙盒 Git 环境变量（`GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`、`GIT_TERMINAL_PROMPT=0`），避开 `macOS` 默认沙盒拒绝读取宿主机 `~/.gitconfig` 导致的 `Operation not permitted`（退出码 `128`）。
4. 在终端执行以下命令，打印展开后的完整绝对路径命令行（`Gemini.app` 界面不会自动展开 `~` 或 `$HOME`）：

```bash
echo "$HOME/.local/bin/gemini-coding-harness --stdio --client-sandbox"
```

### 2. 在 `Gemini.app` 中登记本地 MCP
1. 打开 `macOS` `Gemini.app`，进入左侧栏 **自定义 → 关联应用 → 添加自定义关联应用**，选择 **本地 MCP**。
   - 若当前登录账号未显示“添加自定义关联应用”入口，请确认该账号的自定义本地 MCP 功能开关已开放。
2. **服务器名称**填入：

```text
Gemini Coding Harness
```

3. **命令**填入上一步终端输出并展开后的完整绝对路径命令行（形如 `<你的用户主目录>/.local/bin/gemini-coding-harness --stdio --client-sandbox`）。
4. **沙盒设置**选择：**默认（Default）**。
   - `macOS` 内核沙盒（Seatbelt）仅放行你在任务输入框当前选中的文件夹与 7 个工具链目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`——系统沙盒允许从中启动 `~/.local/bin/` 下的本地 MCP 可执行文件，而编码护栏服务端在模型工具读写层同步拦截对 `/`、`$HOME`、`~/.ssh`、`~/.local` 等目录的数据访问），两层边界交集**严格等于你选中的单个项目或槽位目录**。
5. 点击保存，确认状态显示已连接且识别出工具列表（如 14 个受控编码工具）。

---

## 第二步：导入槽位工坊全局技能（`技能` 面板）

本目录已按 `macOS` `Gemini.app` 技能校验规范（文件夹名与元信息名称字段 `name` 严格一致的短横线小写格式 `kebab-case`、根目录含 `SKILL.md` 与合法前置元信息块 `---`）预打包即传压缩包：

| 技能文件夹 / 压缩包 | 技能标识（`name`） | 核心职责 |
|---|---|---|
| `slot-coding-factory/` 与 `slot-coding-factory.zip` | `slot-coding-factory` | 首步必读槽位根目录 `BRIEF.md` 与 `inputs/` 并区分 `git` / `readonly` / `pack` 三种模式、联动编码护栏写前必读锁与快照回滚、严守 20 分钟阶段落盘与断点接力、禁碰主分支与凭据，并在全部产物（`workspace/` 与 `outputs/`）写盘完成后作为最后一步按精确 `run_nonce` 原子写入槽位根目录 `STATUS.json` |

**导入方式（任选其一）**：
- **方式 A（推荐，压缩包一键上传）**：打开 `Gemini.app` 顶部 **技能** 面板，上传本目录下的 `slot-coding-factory.zip`。
- **方式 B（手动新建粘贴）**：在 **技能** 面板点击新建，复制 `slot-coding-factory/SKILL.md` 中的名称、描述与正文指令保存即可。

> 如需追加个人或团队写作/视觉规范，可在本地单独维护并在 **技能** 面板自行上传，勿把含私有业务信息的文件提交到公开仓库。

---

## 第三步：一次性授权 6 个常驻槽位目录

在 `Gemini.app` **任务** 模式的文件夹选择器中，将以下 6 个位于内置固态硬盘（APFS）的独立叶子目录逐一添加为已授权文件夹（每个只选一次，长期生效；若暂仅授权 `slot-1` 至 `slot-4`，引擎会自动平稳调度已授权槽位，补齐 `slot-5`、`slot-6` 后即刻解锁 6 路并发）：

- `~/gemini-slots/slot-1`
- `~/gemini-slots/slot-2`
- `~/gemini-slots/slot-3`
- `~/gemini-slots/slot-4`
- `~/gemini-slots/slot-5`
- `~/gemini-slots/slot-6`

> 提示：即便当前账号曾授权过主目录 `~` 或父目录 `~/gemini-slots`，仍须在 `Gemini.app` 中**分别选中上述独立子槽位目录**（驱动按精确路径校验书签），确保多任务并发时各槽位完全互斥且沙盒权限收敛到单个槽位。

### 代码槽位隔离说明

`gdd` 的代码槽位统一采用自包含的独立本地克隆（`git clone --local --no-hardlinks`），工作区位于槽位内的 `workspace/` 目录，含完整 `.git/` 仓库与独立分支 `gemini/slot-<n>-<id>`。配合上述沙盒 Git 环境变量，沙盒内 `workspace_explore`、`git_diff_summary` 与宿主侧回收（自动拉回分支并生成 `changes.patch`）均可正常工作，且绝不触碰源仓库 `main`/`master`。

---

## 第四步：1 分钟端到端连通验收（可选）

完成前三步后，在 `Gemini.app` **任务** 模式下选中 `~/gemini-slots/slot-1`，粘贴发送以下只读自检提示词，验证编码护栏工具与槽位工坊技能是否生效：

```text
请使用本地 MCP「Gemini Coding Harness」对当前选中的文件夹执行只读连通自检，不要修改任何文件：
1. 调用工作区列表工具 workspace_list 与工作区探查工具 workspace_explore（传入当前选中文件夹的完整绝对路径）；
2. 汇报当前动态工作区模式、已识别到的工作区别名与仓库状态；
3. 按槽位工坊规范，以清晰简明的中文输出结果摘要。
```
