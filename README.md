# 桌面 Gemini 并行派单插件（`gemini-desktop-dispatch` v1.3.1）

让开发客户端 `Antigravity` 自动在后台无感调用本机官方桌面端应用 `Gemini`（`macOS` 版 `Gemini.app` 与 `Windows 11` 版 `Gemini.exe`），把独立的消费者对话池额度充分利用起来——**全程不抢鼠标、不污染剪贴板，等待生成期间消耗 `0` 个主控模型令牌**。

> [!IMPORTANT]
> **双平台支持矩阵（实机核验）：**
> - **`macOS` 端（建议 `macOS 15+`，全功能支持）**：支持**「对话 / 任务」双模式自动切换**、**`auto / Hydrogen / Neon / Carbon` 模型按任务自动切换**、**任务模式无感挂载已授权本地文件夹**（单任务防写冲突）、**本地项目目录与 `Git` 变更自动打包直塞（`repo_dir` / `repo_globs` / `git_diff`）**、步骤摘要分离与权限审批识别、动态侧边栏 `O(1)` 切片、单笔临时对话阅后即焚、原地多轮追问及零焦点抢占 1～4 路并发。
> - **`Windows 11` 端（`x64` / `ARM64`）**：针对官方 `Electron` 客户端完成 `UIA`（`UIAutomationClient`）语义适配——自动恢复最小化窗口、强制 `UTF-8` 输入输出、支持超长提示词文件直写（绕过 `Windows` 32KB 命令行长度上限）、**支持本地项目目录与 `Git` 变更自动打包直塞（`repo_dir` / `repo_globs` / `git_diff`）**（补齐无任务模式下的整库审查与方案起草能力，且支持 1～4 路并发）、按真实会话链接地址 `https://gemini.google.com/app/<hex>` 精确定位与切换会话、直接从控件树还原标题/行内代码/列表/表格与多行代码块，支持临时对话与原地追问。（注：原生任务模式、模型自动切换与本地目录挂载 `folder` 仅支持 `macOS` 端；在 `Windows` 端请求模型切换会保留当前模型并返回提示，需要关联项目代码库请直接使用 `repo_dir` / `repo_globs` 与 `git_diff`。）

---

## 一、核心能力（装好后无需手动加口令）

1. **按任务轻重自动无感分流（覆盖文案、代码库与本地目录）**：内置常驻分流规则文件 `rules/AGENTS.md`。遇到**多方案发散比稿（`≥ 2` 套）、超 `800` 字长文与专题拆解、代码库审查与重要文稿定稿前独立盲审**，主控会自动派给本机桌面端 `Gemini` 执行；遇到短活想强行用桌面额度，在句尾随手敲个暗号 `@g` 即可。
2. **模式、模型与本地文件夹全自动调度（`macOS` 专享增强）**：
   - `mode`：`ask`（对话模式，1～4 路并发）/ `task`（仅 `macOS` 任务模式，支持本地目录读写）/ `current`（保持当前）。
   - `model`（仅 `macOS` 自动切换）：`auto`（仅对话模式）/ `hydrogen`（日常帮助）/ `neon`（更深入的分析）/ `carbon`（代码和复杂工作）。
   - `folder`（仅 `macOS` 任务模式）：无感挂载 `Gemini.app` 已授权的本地文件夹（可用 `doctor --list-folders` 查看清单），单批锁定 1 任务防止文件写冲突，内置系统根目录与凭据目录红线拦截。
3. **双平台代码库与 `Git` 变更自动打包直塞（`repo_dir` / `repo_globs` / `git_diff`）＋ 并发审查**：`macOS` 与 `Windows 11` 通用。传入本地项目或 `Git` 仓库路径 `repo_dir`（可搭配 `repo_globs` 按通配符精选源码路径、`git_diff` 提取工作区/暂存区或指定提交范围差异），脚本在本地自动遵守 `.gitignore`、跳过依赖/构建产物/二进制与敏感凭据后，按预算打包目录树、变更差异与关键源码直塞提示词；支持 `1～4` 路并发拆审（如安全、边界、架构与文档多视角同时审查），在 `Windows 11` 无任务模式下同样可直接完成整库分析与补丁起草。
4. **单窗多流云端真并行 ＋ 长文件零搬运直塞与直接落盘**：对话模式支持单个后台窗口同时挂起最多 `4` 条云端并发会话；通过本地参考文件数组 `context_files` 与落盘路径 `output_file` 直接读盘拼接源码/文档并落盘保存长文（内置 `.ssh`、`.env`、私钥、系统启动项等安全红线拦截与二进制文件过滤）。
5. **单笔“临时对话”阅后即焚 ＋ 原地二轮追问**：单笔对话任务默认开启“临时对话”，跑完自动清空界面、侧边栏零垃圾残留；多笔并发、开启 `keep_history` 或任务模式留档时支持调用原地追问工具 `gemini_desktop_followup` 继续微调。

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
