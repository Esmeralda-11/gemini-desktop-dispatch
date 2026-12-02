---
name: gemini-desktop-dispatch
description: 主动或按需将 1～4 个多方案发散、长文起草、代码审查、多维调研、独立第二视角复核或本地目录/代码库分析任务后台无感委派给本机桌面端 Gemini（支持 macOS Gemini.app 与 Windows 11 Gemini.exe；macOS 支持对话/任务模式切换、Hydrogen/Neon/Carbon 模型指定、任务模式已授权文件夹自动挂载、步骤摘要分离与权限审批识别，双平台均支持动态侧边栏切片、context_files 直塞、repo_dir/repo_globs/git_diff 项目代码库与变更自动打包、output_file 落盘、单笔临时对话与 conv_id 原地追问）。
---

# 桌面 Gemini 并行派单（`gemini-desktop-dispatch` v1.3.2）

将 `Antigravity` 主控与本机官方桌面端应用 `Gemini`（`macOS` 版 `Gemini.app` 与 `Windows 11` 版 `Gemini.exe`，消费者对话池独立额度）无感打通：全程不抢占鼠标与窗口焦点、不污染系统剪贴板、等待期间消耗 `0` 个主控模型令牌。

## 核心能力与平台范围

1. **对话 / 任务双模式切换（`mode`，任务模式仅 `macOS`）**：
   - `ask`（对话模式，双平台支持，`macOS` 无 `folder` 时默认）：支持 1～4 路云端并发与单笔临时对话阅后即焚。
   - `task`（仅 `macOS` 任务模式，传入 `folder` 时自动启用）：支持本地目录读写分析、执行步骤摘要自动拆入 `task_steps`、弹出本地权限审批时立即返回 `status: "needs_approval"` 不静默超时。
   - `current`：保持桌面端当前模式不变（`Windows` 默认）。
2. **按任务自动切换模型（`model`，仅 `macOS` 自动切换）**：
   - 支持 `auto`（仅对话模式）、`hydrogen`（日常帮助 `4 Hydrogen`）、`neon`（更深入的分析 `4 Neon`）、`carbon`（代码和复杂工作 `4 Carbon`）或长度 ≥ 2 的名称子串；已处于目标模型时零点击秒跳过，点击后自动校验切换结果。
   - 在 `Windows 11` 上传入 `model` 参数会沿用桌面端当前模型并在结果 `warnings` 中明确提示。
3. **`macOS` 任务模式无感挂载已授权文件夹（`folder`）**：
   - 传入已授权本地目录路径或名称（如 `~/Documents/MyProject` 或 `Documents`），后台无感从文件夹菜单点选挂载；强制单批 1 任务防并发写冲突；路径与短名称均执行系统目录/用户主目录/凭据目录安全红线校验；未授权目录不强弹系统弹窗，直接列出已授权清单提示手动授权一次。
4. **双平台项目目录与 Git 变更自动打包直塞（`repo_dir` / `repo_globs` / `git_diff`，`Windows` 与 `macOS` 通用）**：
   - 传入本地项目或 Git 仓库绝对路径 `repo_dir`（可搭配文件过滤规则数组 `repo_globs` 与差异开关 `git_diff: true | "working" | "staged" | "HEAD~2..HEAD"`），本机脚本自动遵守 `.gitignore`、跳过依赖/构建产物/二进制与敏感凭据文件，按 12 万字预算自动打包目录树、变更差异与关键源码直塞提示词（支持 1～4 路并发与原地追问）。
   - 特别适合 `Windows 11` 无任务模式时的整库审查、架构分析与补丁起草，返回结果后交由 `Antigravity` 主控落盘改写并验证。
5. **动态顶部切片 ＋ 文件直塞落盘 ＋ 原地追问（双平台）**：
   - 传入本地参考文件绝对路径数组 `context_files: ["/abs/path/file"]` 由本地 Python 直接读盘拼接（限制单文件 2MB、拦截二进制与 `.ssh`/`.env`/`.git/config`/私钥/凭据文件，自动防围栏穿透）；传入落盘绝对路径 `output_file: "/abs/path/out.md"` 直接落盘（禁止覆盖 shell 配置或系统启动项）；保留历史或任务模式任务支持 `gemini_desktop_followup` 原地追问；长耗时未收齐返回 `job_id` 时调用 `gemini_desktop_wait` 续等。

## MCP 工具速查

- 批量派单工具 `gemini_desktop_batch({ tasks: [{ title, prompt, mode?, model?, folder?, repo_dir?, repo_globs?, git_diff?, context_files?, output_file?, return_full_text?, keep_history? }], mode?, model?, folder?, repo_dir?, repo_globs?, git_diff?, keep_history?, wait_seconds? })`
- 原地追问工具 `gemini_desktop_followup({ conv_id, prompt, model?, repo_dir?, repo_globs?, git_diff?, context_files?, output_file?, return_full_text?, wait_seconds? })`
- 续等收齐工具 `gemini_desktop_wait({ job_id, wait_seconds? })`
- 环境自检工具 `gemini_desktop_doctor({ list_folders? })`

## 命令行调用（旧会话或脚本兜底）

```bash
# 1. macOS 自检（查看当前模式、模型、已挂载目录，以及可选列出已授权文件夹清单）
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" doctor --list-folders

# 2. macOS 对话模式指定 Carbon 模型做代码审查（临时对话阅后即焚）
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" run \
  --mode=ask --model=carbon \
  --tasks-json '[{"title":"代码盲审","prompt":"请审查该脚本的边界条件与并发安全","context_files":["/path/to/app.py"]}]'

# 3. macOS 任务模式自动切 Carbon 并挂载已授权本地文件夹
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" run \
  --mode=task --model=carbon --folder="$HOME/Documents/MyProject" \
  --tasks-json '[{"title":"目录盘点","prompt":"只读盘点当前文件夹结构并输出说明"}]'

# 4. macOS 原地二轮追问（可按需切模型；超长 JSON 可改用 --tasks-stdin 从标准输入传入）
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" run \
  --model=neon --tasks-json '[{"conv_id":"sidebar.conversation.c_xxx","prompt":"把第二点压缩到50字以内"}]'

# 5. macOS（Bash）打包本地项目目录与 Git 变更做代码审查
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" run \
  --mode=ask --model=carbon \
  --repo-dir="/path/to/repo" --repo-glob="src/**/*.py" --repo-glob="scripts/**/*.mjs" --git-diff=working \
  --tasks-json '[{"title":"变更审查","prompt":"结合当前 Git 变更与项目源码，审查边界条件与潜在回归风险"}]'
```

```powershell
# 6. Windows 11（PowerShell）打包本地项目目录与 Git 变更做代码审查（推荐 --tasks-stdin 规避引号转义）
'[{"title":"变更审查","prompt":"结合当前 Git 变更与项目源码，审查边界条件与潜在回归风险"}]' | `
  python "$env:USERPROFILE\.gemini\config\plugins\gemini-desktop-dispatch\scripts\dispatcher.py" run `
  --tasks-stdin --repo-dir="C:\Users\you\Projects\repo" --repo-glob="src/**/*.py" --git-diff=working
```
