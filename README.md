# 桌面 Gemini 并行派单插件（`gemini-desktop-dispatch` v1.4.0）

让开发客户端 `Antigravity` 自动在后台无感调用本机官方桌面端应用 `Gemini`（苹果桌面版 `macOS` `Gemini.app` 与微软桌面版 `Windows 11` `Gemini.exe`）及官方接口池命令行工具 `gemini-api`，把独立的消费者对话池与接口池额度充分利用起来——**全程不抢鼠标、不污染剪贴板，等待生成期间消耗 `0` 个主控模型令牌**。

> [!IMPORTANT]
> **双平台支持矩阵（实机核验）：**
> - **`macOS` 端（建议 `macOS 15+`，全功能支持）**：支持**「对话 / 任务」双模式自动切换**、**自动/轻量/深度/代码模型（`auto` / `Hydrogen` / `Neon` / `Carbon`）按任务自动切换**、**任务模式无感挂载已授权本地文件夹**（同目录与父子重叠目录严格互斥，彼此独立的多个已授权目录支持同批并发）、**常驻四槽位自治编码工坊（`~/gemini-slots/slot-1..4`）与双引擎异步质检调度器（`factory_scheduler.py`）**、**内置 `macOS` 默认沙盒（Seatbelt）编码护栏指南与槽位工坊技能包（`assets/gemini-app-skills/`）**、**离线静态实时状态监控看板（`dashboard_renderer.py`，可选挂载本机预览服务）**、**`/swarm` 蜂群单工位轻量桥接模式**、**本地项目目录与 `Git` 变更自动打包直塞（项目目录参数 `repo_dir` / 过滤规则数组 `repo_globs` / 差异开关 `git_diff`）**、步骤摘要分离与权限审批提示提取、动态侧边栏 `O(1)` 切片、单笔临时对话阅后即焚、原地多轮追问及零焦点抢占 1～4 路并发。
> - **`Windows 11` 端（`x64` / `ARM64`）**：针对官方桌面框架 `Electron` 客户端完成界面自动化语义适配（`UIA` / `UIAutomationClient`）——自动恢复最小化窗口、强制 `UTF-8` 输入输出、支持超长提示词文件直写（绕过 `Windows` 32KB 命令行长度上限）、**支持本地项目目录与 `Git` 变更自动打包直塞（项目目录参数 `repo_dir` / 过滤规则数组 `repo_globs` / 差异开关 `git_diff`）**（补齐无任务模式下的整库审查与方案起草能力，且支持 1～4 路并发）、按真实会话链接地址 `https://gemini.google.com/app/<hex>` 精确定位与切换会话、直接从控件树还原标题/行内代码/列表/表格与多行代码块，支持临时对话与原地追问。（注：原生任务模式、模型自动切换与本地目录挂载参数 `folder` 仅支持 `macOS` 端；在 `Windows` 端请求模型切换会保留当前模型并返回提示，需要关联项目代码库请直接使用项目目录参数 `repo_dir` / 过滤规则数组 `repo_globs` 与差异开关 `git_diff`。）

---

## 一、核心能力（装好后无需手动加口令）

1. **按任务轻重自动无感分流（覆盖文案、代码库与本地目录）**：内置常驻分流规则文件 `rules/AGENTS.md`。遇到**多方案发散比稿（`≥ 2` 套）、超 `800` 字长文与专题拆解、代码库审查与重要文稿定稿前独立盲审**，主控会自动派给本机桌面端 `Gemini` 执行；遇到短活想强行用桌面额度，在句尾随手敲个暗号 `@g` 即可。
2. **模式、模型与本地文件夹全自动调度（`macOS` 专享增强）**：
   - 模式参数 `mode`：对话模式 `ask`（1～4 路并发）/ 任务模式 `task`（仅 `macOS`，支持本地目录读写）/ 保持当前模式 `current`。
   - 模型参数 `model`（仅 `macOS` 自动切换）：自动模式 `auto`（仅对话模式）/ 日常帮助模型 `hydrogen` / 深度分析模型 `neon` / 代码与复杂工作模型 `carbon`。
   - 挂载文件夹参数 `folder`（仅 `macOS` 任务模式）：无感挂载 `Gemini.app` 已授权的本地文件夹（可用自检命令 `doctor --list-folders` 查看清单），双层校验拦截相同或父子包含的重叠目录、允许彼此完全独立的多个已授权目录同批并发，并内置系统根目录、凭据目录及 7 个沙盒工具链缓存目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`）红线拦截。
   - **蜂群（`/swarm`）桌面桥接工位**：在多代理蜂群中可派驻 1 个低耗模型工位（如轻量模型 `Gemini 4 Hydrogen Low`）独占驱动桌面端代码模型 `Carbon` / 深度模型 `Neon` 任务模式，遇到审批卡片自动回传审批提示摘要 `approval_prompt` 与后续指引 `next_action` 供协同接力。
3. **双平台代码库与 `Git` 变更自动打包直塞（项目目录参数 `repo_dir` / 过滤规则数组 `repo_globs` / 差异开关 `git_diff`）＋ 并发审查**：`macOS` 与 `Windows 11` 通用。传入本地项目或 `Git` 仓库路径 `repo_dir`（可搭配过滤规则数组 `repo_globs` 精选源码路径、差异开关 `git_diff` 提取工作区/暂存区或指定提交范围差异），脚本在本地自动遵守忽略规则 `.gitignore`、跳过依赖/构建产物/二进制与敏感凭据后，按预算打包目录树、变更差异与关键源码直塞提示词；支持 `1～4` 路并发拆审（如安全、边界、架构与文档多视角同时审查），在 `Windows 11` 无任务模式下同样可直接完成整库分析与补丁起草。敏感路径规则已精确豁免环境变量示例模板（`.env.example`、`.env.sample`、`.env.template`），同时严格拦截真实环境变量文件（`.env`、`.env.*`、`.env/`）与符号链接越界。
4. **单窗多流云端真并行 ＋ 长文件零搬运直塞与直接落盘**：对话模式支持单个后台窗口同时挂起最多 `4` 条云端并发会话；通过本地参考文件数组 `context_files` 与落盘路径 `output_file` 直接读盘拼接源码/文档并落盘保存长文（内置凭据目录 `.ssh`、真实环境变量 `.env`、私钥、系统启动项等安全红线拦截与二进制文件过滤）。
5. **单笔“临时对话”阅后即焚 ＋ 原地二轮追问**：单笔对话任务默认开启“临时对话”，跑完自动清空界面、侧边栏零垃圾残留；多笔并发、开启保留历史开关 `keep_history` 或任务模式留档时支持调用原地追问工具 `gemini_desktop_followup` 继续微调。
6. **常驻四槽位自治编码工坊（`M1`：`slot_manager.py` 与槽位工具 `gemini_desktop_slot`）**：
   - 在内置固态硬盘维护 4 个常驻空壳槽位目录 `~/gemini-slots/slot-1..4`（在桌面端 `Gemini.app` 一次性授权后永久复用，清理时只删子内容并断言目录索引节点编号 `st_ino` 不变，避免 macOS 书签失效）。
   - 支持**代码仓库模式 `git`**（提供独立克隆策略 `clone` 与轻量工作树策略 `worktree`，隔离分支命名 `gdd/slot-<k>-<lease_id>` 绝不触碰主分支 `main`，回收动作 `harvest` 自动过滤敏感文件并生成补丁文件 `changes.patch`）与**产品工作包模式 `pack`**（自动构建任务简报 `BRIEF.md`、输入目录 `inputs/`、产出目录 `outputs/` 与状态文件 `STATUS.json`）。
7. **`macOS` 默认沙盒（Seatbelt）编码护栏指南与槽位技能包（`M2`：`assets/gemini-app-skills/`）**：
   - 可选搭配 MIT 协议本地受控编码护栏 `gemini-coding-harness`（命令行 `~/.local/bin/gemini-coding-harness --stdio --client-sandbox`，建议注入沙盒 Git 默认环境变量 `GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`、`GIT_TERMINAL_PROMPT=0`），开箱兼容 `Gemini.app` 默认沙盒。
   - 插件随附桌面端配置资产目录 `assets/gemini-app-skills/`，内含便携安装指南 `README-SETUP.md` 及即传压缩包：槽位编码工坊技能包 `slot-coding-factory.zip`。
   - **默认沙盒推荐隔离策略 `clone`**：实机沙盒验证确认，轻量工作树 `worktree` 的外部 `.git` 指针会被 `Gemini.app` 默认沙盒拦截导致差异汇总工具 `git_diff_summary` 返回假干净；因此工坊默认采用自包含独立克隆策略 `clone`，确保沙盒内分支状态与行级差异 100% 正常，同时仍支持显式指定 `worktree` 用于极速建槽与宿主侧回收。
8. **异步质检/1 轮自动返工调度器、静态实时监控看板与官方接口池双引擎（`M3`：`factory_scheduler.py` / `dashboard_renderer.py` / `api_pool.py`）**：
   - **异步工坊调度器（工具 `gemini_desktop_factory` / 脚本 `factory_scheduler.py`）**：支持入队 `enqueue`、单步受限推进 `tick`、后台守护 `daemon`（可选防休眠参数 `--prevent-sleep`）、状态查询 `status`、取消 `cancel`、并发与错峰参数 `config`（默认并发 `2`、推荐 `2～3`、硬上限 `4`，默认错峰间隔 `stagger_sec: 12` 秒）与闭环烟测 `smoke_m2`。内置三类本地质检门禁——代码单测 `code_test`、网页核验 `html_check`、去 AI 腔检测 `ai_tone`（可选外部集成：需本机已安装 `lieflat-less-ai-tone` 检测脚本或配置环境变量 `LIEFLAT_DETECT_PY`；仅对 A/B 类命中触发，不足 500 字自动跳过，未安装检测脚本时直接跳过自动返工避免空转）——未通过时自动发起最多 `1` 轮精准返工（`max_rework: 1`），结束后归档并释放槽位。
   - **静态实时状态监控看板（脚本 `dashboard_renderer.py`）**：零外部 CDN 依赖，渲染草木绿极简暗亮双模静态监控页（`index.html` + `state.json`，每 3 秒无刷新轮询），实时展示待人工确认告警横幅、四槽位占用计时、双引擎负载以及异步质检返工队列。若本机已安装可选本地预览工具 `agy-html-preview`（默认端口 `18890`，可通过环境变量 `AGY_HTML_PREVIEW_PORT` 覆盖），可自动挂载至 `http://127.0.0.1:18890/gemini-factory/index.html`；未安装时优雅降级生成静态文件并提示本地 HTTP 预览命令。
   - **官方接口池双引擎分流（工具 `gemini_api_run` / 脚本 `api_pool.py`）**：对接本机官方命令行工具 `gemini-api`，提供鉴权探针 `status`、无界面任务直跑 `run`（生成 `generate` / 多模态分析 `analyze` / 生图 `image` / 深度研究 `deep_research` / 智能体 `agent`）、近 7 天脱敏用量账本 `usage` 及双引擎路由试算 `route`。所有本地写盘/槽位任务固定走桌面端 `desktop`；纯文本批处理、多模态与深度研究在接口鉴权就绪时自动走官方接口池 `api`（零桌面界面锁争抢），未配置接口密钥时无缝回退桌面端。
   - **统一命令行透传入口**：主调度脚本 `scripts/dispatcher.py` 支持直接调用 `slot`、`factory`、`api`、`dashboard` 子命令（如 `python3 scripts/dispatcher.py factory status`）。

---

## 二、安装前准备

### `macOS` 环境准备
1. 已安装并登录开发客户端 `Antigravity`，且系统具备 `Python 3.9+` 与 `Node.js >= 18`。
2. 已安装并登录谷歌官方桌面端 `Gemini.app`（下载地址：`https://gemini.google/desktop`）。
3. 安装桌面无障碍命令行工具 `agent-desktop` 并在 **系统设置 → 隐私与安全性 → 辅助功能** 中勾选终端与 `Antigravity`：
   ```bash
   npm install -g agent-desktop
   ```

### `Windows 11` 环境准备
1. 已安装并登录开发客户端 `Antigravity`，且已从 `python.org` 安装 `Python 3.10+`（勾选加入 `PATH`，避免使用微软商店空壳 `WindowsApps\python.exe`）与 `Node.js >= 18`。
2. 已安装并登录谷歌官方桌面端 `Gemini`（下载地址：`https://gemini.google/desktop`）。
   - 注意：`Windows` 下 `Electron` 窗口若被其他**全屏窗口 100% 完全遮盖**会暂停无障碍树刷新；日常半屏、普通窗口叠放或最小化（插件会自动恢复）均可正常驱动。
3. 在终端安装桌面无障碍工具（`Windows` 无需额外弹窗授权）：
   ```powershell
   npm install -g agent-desktop
   ```

---

## 三、安装方法（任选其一）

### 方式 A：克隆后使用 `Antigravity` 官方命令行安装（`macOS` / `Windows` 通用）
```bash
git clone https://github.com/Esmeralda-11/gemini-desktop-dispatch.git
agy plugin install ./gemini-desktop-dispatch
```

### 方式 B：克隆或解压后一键脚本安装（含自动连通自检）
- **`macOS`**：在访达中双击 **`install-mac.command`**（或在终端执行 `bash ./install.sh`）。
- **`Windows`**：在资源管理器中双击 **`install-windows.bat`**。

安装脚本会自动部署插件文件至 `~/.gemini/config/plugins/gemini-desktop-dispatch` 并执行桌面端 `Gemini` 连通自检。

---

## 四、排障与脱敏结构采集工具（`probe-ui`）

若未来谷歌桌面客户端改版需要排查控件层级，可随时运行内置的全自动隐私脱敏采集器（在 `Windows` 可直接双击 **`probe-windows.bat`**，或在终端运行 `python3 scripts/dispatcher.py probe-ui`）：脚本会自动将所有非标准系统控件文本（含聊天标题、正文与个人文件夹名称）脱敏为 `<redacted_len:N>`，仅导出纯净控件结构至 `gemini-ui-probe.json`。

---

## 五、安全使用须知

- **只派低频大活，切勿挂机狂刷**：单批已封顶 `4` 路，适合每天十来次长文、比稿或盲审；切勿循环跑几百条表格批处理，以免触发谷歌异常速率冷却。
- **后台派单期间暂勿手点同一个 `Gemini` 窗口**：你在其他任何软件里工作都不受影响，但派单那几十秒内请勿同时切去 `Gemini` 窗口手动打字。
- **未脱敏个人隐私表格请勿外派**：谷歌官方对临时对话仍保留 72 小时安全审计缓存，含真实姓名、手机号、身份证号的未脱敏明细请留在本地处理。
