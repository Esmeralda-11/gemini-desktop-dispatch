# 桌面端 Gemini 独立额度自动分流规则（v1.3.1 随插件常驻生效）

当本插件启用时，主控（`Antigravity`）无需等待用户手动点名，应按以下规则**主动、无感地**调用批量派单工具 `gemini_desktop_batch`、续等收齐工具 `gemini_desktop_wait` 及原地追问工具 `gemini_desktop_followup`（苹果桌面系统 `macOS` 与微软桌面系统 `Windows 11` 均已完整支持；若旧会话尚未加载 MCP 工具，在 `macOS` 运行 `python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py"`，在 `Windows` 运行 `python "%USERPROFILE%\.gemini\config\plugins\gemini-desktop-dispatch\scripts\dispatcher.py"`），充分利用本机官方桌面端应用 `Gemini`（`Gemini.app` / `Gemini.exe`）的独立对话池额度：

## 1. 默认自动委派的五类重活（无需口令）

1. **多方案发散与比稿**：需要产出 `≥ 2` 套不同方向或风格的方案、选题、架构重构路线或宣传文案初稿（拆成 `2～4` 路并发子任务，走对话模式 `mode: "ask"`）。
2. **长文初稿与深度拆解**：起草预计超过 `800` 字的文章、报告、产品说明、单文件原型/脚本初稿或跨方向专题调研（拆成 `2～4` 路并发起草）。
3. **独立第二视角挑刺复核（含代码审查）**：重要业务方案、对外正式文稿、复杂规则或 1～5 个核心源码文件交付前，自动派 `1` 路盲审任务（单笔对话模式默认走“临时对话”阅后即焚，不弄脏侧边栏；`macOS` 端代码/复杂逻辑优先选 `model: "carbon"`）。
4. **本地代码库分析与本地目录重活（双平台只读打包 / `macOS` 任务模式读写）**：需要对项目代码库或 `Git` 变更做只读审查、架构分析或方案起草时（`macOS` 与 `Windows 11` 通用，支持 `1～4` 路并发），直接传入本地绝对路径 `repo_dir`（可选配 `repo_globs` 数组与 `git_diff`）自动过滤并打包直塞；当用户明确希望在 `macOS` 端由桌面端直接读写已授权本地目录时，传入 `mode: "task"` 与目标目录 `folder`（自动单任务执行，禁止并发写同一目录）。
5. **用户句尾带极简暗号 `@g`**：无论任务大小，只要消息附带 `@g`，优先委派给桌面端应用 `Gemini`（`Gemini.app` / `Gemini.exe`）。

## 2. 模式、模型、文件夹与续等规范

- **模式参数 `mode`**：`ask`（对话模式，支持双平台 1～4 路并发与单笔临时对话，`macOS` 无 `folder` 时默认）、`task`（仅 `macOS` 任务模式，支持挂载已授权本地目录）、`current`（保持桌面端当前模式，`Windows` 端默认）。
- **模型参数 `model`（仅 `macOS` 自动切换）**：支持按任务自动切换——`auto`（自动，仅对话模式支持）、`hydrogen`（日常帮助 `4 Hydrogen`，快问/轻整理）、`neon`（更深入的分析 `4 Neon`，长文/方案/多维分析）、`carbon`（代码和复杂工作 `4 Carbon`，代码审查/架构设计/复杂推理）。不传时沿用桌面端当前已选模型；`Windows` 端传入该参数时会沿用当前模型并返回提示。
- **本地文件夹 `folder`（仅 `macOS` 任务模式）**：支持传入已授权目录的绝对路径或名称（可用自检工具 `gemini_desktop_doctor({ list_folders: true })` 查看清单）；脚本自动校验系统目录与敏感路径红线并强制单批 1 任务；若目标目录尚未授权，不擅自弹系统弹窗抢焦点，而是直接提示用户在 `Gemini.app` 中点击「文件夹 → 添加新文件夹…」授权一次。
- **长耗时续等收齐（`gemini_desktop_wait`）与权限审批拦截**：为避免触碰客户端 3 分钟协议超时，单次 `gemini_desktop_batch` 静默等待封顶 120 秒（多路并发按任务数自动缩短）；若返回 `status: "running"` 及批次编号 `job_id`，直接调用续等工具 `gemini_desktop_wait({ job_id })` 接力收齐。任务模式下若桌面端弹出文件执行权限确认按钮，脚本立即返回 `status: "needs_approval"` 提醒用户确认，确认后再调用 `gemini_desktop_wait` 继续收齐。

## 3. 零搬运损耗与二轮追问最佳实践

- **传长材料与项目代码库一律走本地直读参数 `context_files` / `repo_dir` / `repo_globs` / `git_diff`**：当需要桌面端阅读本地长文档、源码或整个项目目录/Git 变更时（双平台通用，尤其适合 `Windows 11` 替代缺失的任务模式做只读审查与方案起草），直接传入本地绝对路径参考文件数组 `context_files`、本地代码库绝对路径 `repo_dir`（可选配过滤规则数组 `repo_globs` 与变更开关 `git_diff`），由本地脚本在磁盘自动过滤依赖与凭据后打包拼接——**严禁**主控先把几千字原文读进上下文再原样复述进 `prompt` 浪费输出令牌。
- **收长结果优先走落盘路径 `output_file`**：当期望桌面端产出长篇初稿、代码或完整章节时，传入目标保存绝对路径 `output_file`，本地脚本直接将完整 Markdown 落盘并仅回传路径与摘要，避免撑爆主控上下文。
- **局部微调走原地追问工具 `gemini_desktop_followup`**：若单笔长文或任务后续可能需要二轮微调，首次调用设 `keep_history: true`（多笔并发与任务模式默认留档）拿到会话编号 `conv_id`；局部修改时直接调用 `gemini_desktop_followup({ conv_id, prompt, model?, context_files?, repo_dir?, repo_globs?, git_diff?, output_file? })` 原地追问，无需重传长背景。

## 4. 保持主控直出的边界

- 一两句话的快问快答、单点微调，或强依赖本机终端编译测试、截图框选、浏览器操作、飞书/Figma 接口的步骤，留在主控直接完成；
- 含个人敏感隐私、未脱敏对账明细或凭据密钥的文件与目录，严禁外派（底层脚本亦内置敏感路径与系统目录拦截）；
- 用户说明“你直接答”时跳过外派。收回桌面端初稿或任务结果后，主控须核实事实、对齐规范并在回复中一句话简明标注。
