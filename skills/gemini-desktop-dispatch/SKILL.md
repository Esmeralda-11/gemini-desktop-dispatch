---
name: gemini-desktop-dispatch
description: 主动或按需将 1～4 个多方案发散、长文起草、代码审查、多维调研、独立第二视角复核、常驻四槽位自治编码与异步本地质检返工任务，或官方接口池多模态与批处理任务后台无感委派给本机桌面端 Gemini（支持 macOS Gemini.app 与 Windows 11 Gemini.exe）及官方接口池 gemini-api（含四槽位工作区 slot-1..4、独立克隆 clone / 工作树 worktree 与产品工作包 pack、macOS 默认沙盒编码护栏指南与槽位技能包 assets/gemini-app-skills/、异步质检与 1 轮自动返工调度器 factory_scheduler、静态实时监控看板（可选挂载本机预览服务）、对话/任务模式与 Hydrogen/Neon/Carbon 模型切换、已授权文件夹自动挂载，以及双平台 context_files / repo_dir / repo_globs / git_diff 打包直塞与 output_file 落盘）。
---

# 桌面 Gemini 并行派单（`gemini-desktop-dispatch` v1.4.0）

将主控客户端 `Antigravity` 与本机官方桌面端应用 `Gemini`（苹果版 `macOS` `Gemini.app` 与微软版 `Windows 11` `Gemini.exe`，消费者对话池独立额度）及官方接口池 `gemini-api` 无感打通：全程不抢占鼠标与窗口焦点、不污染系统剪贴板、等待期间消耗 `0` 个主控模型令牌。

## 核心能力与平台范围

1. **对话 / 任务双模式切换（`mode`，任务模式仅 `macOS`）**：
   - `ask`（对话模式，双平台支持，`macOS` 无 `folder` 时默认）：支持 1～4 路云端并发与单笔临时对话阅后即焚。
   - `task`（仅 `macOS` 任务模式，传入 `folder` 时自动启用）：支持本地目录读写分析、执行步骤摘要自动拆入 `task_steps`、弹出本地权限审批时立即返回 `status: "needs_approval"` 不静默超时。
   - `current`：保持桌面端当前模式不变（`Windows` 默认）。
2. **按任务自动切换模型（`model`，仅 `macOS` 自动切换）**：
   - 支持 `auto`（仅对话模式）、`hydrogen`（日常帮助 `4 Hydrogen`）、`neon`（更深入的分析 `4 Neon`）、`carbon`（代码和复杂工作 `4 Carbon`）或长度 ≥ 2 的名称子串；已处于目标模型时零点击秒跳过，点击后自动校验切换结果。
   - 在 `Windows 11` 上传入 `model` 参数会沿用桌面端当前模型并在结果 `warnings` 中明确提示。
3. **`macOS` 任务模式无感挂载已授权文件夹（`folder`，支持互不重叠目录并发）**：
   - 传入已授权本地目录路径或名称（如 `~/Documents/MyProject` 或 `Documents`），后台无感从文件夹菜单点选挂载；同一目录或存在父子包含关系的重叠目录在校验与运行时菜单解析双层严格拦截防写冲突，彼此完全独立的多个已授权目录支持单批 1～4 路并发（可按任务混配 `carbon` 与 `neon`）；未授权目录不强弹系统弹窗，直接列出已授权清单提示手动授权一次。
   - 弹窗审批识别支持带快捷键后缀按钮（如「允许 / 继续，键盘快捷键为 Command Return」）并自动提取卡片提示摘要 `approval_prompt` 与顶层 `approval_required` / `next_action`。
4. **蜂群（`/swarm`）× 四槽位工坊轻量桥接与唯一暗号 `@g`**：
   - 用户只需记住唯一暗号 `@g`：短问答/盲审直接走 `ask`（不空转 `/swarm`），改代码/多任务/长文出稿自动进四槽位工坊并附监控看板链接或静态路径，`@g 看板` / `@g 状态` 直接播报 4 槽位进度与待确认弹窗。
   - 在 `/swarm` 中通过 **1 个** 低消耗桥接工位（推荐 `gemini-4-hydrogen-low`，工作区 `inherit`）独占驱动桌面端 `Gemini.app` 与 `~/gemini-slots/slot-1..4` 四槽位工坊（支持 2～4 路真并行 `clone` 独立分支改代码或 `pack` 出稿），避免多工位互抢窗口锁 `ui.lock`；遇到 `needs_approval` 立刻在蜂群板 `@coordinator` 报停并刷新看板，完成后仅回传 5 行摘要、分支/产物路径与 `conv_id` 交由蜂群审核工位合流。
5. **双平台项目目录与 Git 变更自动打包直塞（`repo_dir` / `repo_globs` / `git_diff`，`Windows` 与 `macOS` 通用）**：
   - 传入本地项目或 Git 仓库绝对路径 `repo_dir`（可搭配文件过滤规则数组 `repo_globs` 与差异开关 `git_diff: true | "working" | "staged" | "HEAD~2..HEAD"`），本机脚本自动遵守 `.gitignore`、跳过依赖/构建产物/二进制与敏感凭据文件，按 12 万字预算自动打包目录树、变更差异与关键源码直塞提示词（支持 1～4 路并发与原地追问）。
   - 特别适合 `Windows 11` 无任务模式时的整库审查、架构分析与补丁起草，返回结果后交由 `Antigravity` 主控落盘改写并验证。
6. **动态顶部切片 ＋ 文件直塞落盘 ＋ 原地追问（双平台）**：
   - 传入本地参考文件绝对路径数组 `context_files: ["/abs/path/file"]` 由本地 Python 直接读盘拼接（限制单文件 2MB、拦截二进制与 `.ssh`/`.env`/`.git/config`/私钥/凭据文件并精确豁免环境变量模板 `.env.example` / `.env.sample` / `.env.template`，自动防围栏穿透）；传入落盘绝对路径 `output_file: "/abs/path/out.md"` 直接落盘（禁止覆盖 shell 配置或系统启动项）；保留历史或任务模式任务支持原地追问工具 `gemini_desktop_followup` 继续微调；长耗时未收齐返回批次编号 `job_id` 时调用续等工具 `gemini_desktop_wait` 接力收齐。
7. **常驻四槽位自治编码工坊与沙盒技能包（`M1` + `M2`：`slot_manager.py` & `assets/gemini-app-skills/`）**：
   - 在内置固态硬盘维护 4 个常驻空壳槽位 `~/gemini-slots/slot-1..4`（目录索引节点编号 `st_ino` 保持不变，一次授权永久复用），支持代码模式 `git`（`macOS` 默认沙盒推荐独立克隆策略 `clone`，使沙盒内差异汇总工具 `git_diff_summary` 100% 正常；轻量工作树策略 `worktree` 仅用于极速建槽与宿主侧回收，均绝不碰主分支 `main`）与产品工作包模式 `pack`（`BRIEF.md` / `inputs/` / `outputs/` / `STATUS.json`），并新增拦截 7 个沙盒工具链目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`）。
   - 随插件附带桌面端沙盒编码护栏指南与槽位工坊即传技能压缩包（目录 `assets/gemini-app-skills/`：安装指南 `README-SETUP.md` 与槽位编码工坊技能 `slot-coding-factory.zip`），可搭配可选本地沙盒启动器 `~/.local/bin/gemini-coding-harness --stdio --client-sandbox`（注入沙盒 Git 默认环境变量 `GIT_CONFIG_GLOBAL=/dev/null`）开箱运行。
8. **异步质检与 1 轮自动返工工坊、静态实时监控看板与官方接口池双引擎（`M3`：`factory_scheduler.py` / `dashboard_renderer.py` / `api_pool.py`）**：
   - 异步工坊调度器 `factory_scheduler.py` 支持入队 `enqueue`、单步推进 `tick`、守护循环 `daemon`、取消 `cancel`、并发与错峰参数 `config`（默认并发 `2`、推荐 `2～3`、硬上限 `4`，默认错峰间隔 `stagger_sec: 12`）与烟测 `smoke_m2`，集成代码测试 `code_test`、网页核验 `html_check`、去 AI 腔检测 `ai_tone`（可选外部集成，依赖本机检测脚本或 `LIEFLAT_DETECT_PY`，缺失时跳过自动返工）本地门禁及最多 `1` 轮自动返工（`max_rework: 1`）。
   - 静态监控看板 `dashboard_renderer.py` 渲染零外部 CDN 的草木绿极简暗亮双模静态页（`index.html` + `state.json`，3 秒轮询）；若本机已安装可选预览工具 `agy-html-preview`（默认端口 `18890`，可用 `AGY_HTML_PREVIEW_PORT` 覆盖）可挂载至 `http://127.0.0.1:18890/gemini-factory/index.html`，未安装时优雅降级返回静态文件与本地 HTTP 预览命令。
   - 官方接口池路由与执行器 `api_pool.py` 绕开桌面界面锁，本地写盘固定走桌面端 `desktop`，纯文本批处理/多模态/深度研究在鉴权就绪时自动走官方接口池 `api`、未鉴权时无缝回退桌面端，并写入严格脱敏的用量账本 `usage.jsonl`。

## MCP 工具速查（共 7 项）

- 批量派单工具 `gemini_desktop_batch({ tasks: [{ title, prompt, mode?, model?, folder?, repo_dir?, repo_globs?, git_diff?, context_files?, output_file?, return_full_text?, keep_history? }], mode?, model?, folder?, repo_dir?, repo_globs?, git_diff?, keep_history?, wait_seconds? })`
- 原地追问工具 `gemini_desktop_followup({ conv_id, prompt, model?, repo_dir?, repo_globs?, git_diff?, context_files?, output_file?, return_full_text?, wait_seconds? })`
- 续等收齐工具 `gemini_desktop_wait({ job_id, wait_seconds? })`
- 环境自检工具 `gemini_desktop_doctor({ list_folders? })`
- 常驻槽位管理工具 `gemini_desktop_slot({ action: "init" | "status" | "acquire" | "bind" | "harvest" | "release", slot?, mode?, git_strategy?, source_repo?, brief?, input_files?, export_dir?, ... })`（独立于桌面界面锁）
- 异步工坊调度工具 `gemini_desktop_factory({ action: "enqueue" | "tick" | "status" | "cancel" | "config" | "dashboard" | "smoke_m2", tasks?, max_wait_sec?, task_id?, concurrency?, stagger_sec?, mount?, dry_run?, ... })`（独立于桌面界面锁）
- 官方接口池执行工具 `gemini_api_run({ action: "status" | "run" | "usage" | "route", prompt?, model?, command?, input_files?, output_file?, dry_run?, days?, engine?, kind?, free_slots?, ... })`（独立于桌面界面锁）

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

# 6. 统一入口管理常驻四槽位、异步工坊、官方接口池与静态实时监控看板
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" slot status
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" factory status
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" api status
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" dashboard mount
```

```powershell
# 6. Windows 11（PowerShell）打包本地项目目录与 Git 变更做代码审查（推荐 --tasks-stdin 规避引号转义）
'[{"title":"变更审查","prompt":"结合当前 Git 变更与项目源码，审查边界条件与潜在回归风险"}]' | `
  python "$env:USERPROFILE\.gemini\config\plugins\gemini-desktop-dispatch\scripts\dispatcher.py" run `
  --tasks-stdin --repo-dir="C:\Users\you\Projects\repo" --repo-glob="src/**/*.py" --git-diff=working
```
