# 桌面端 Gemini 独立额度自动分流规则（v1.4.0 随插件常驻生效）

当本插件启用时，主控（`Antigravity`）无需等待用户手动点名，应按以下规则**主动、无感地**调用批量派单工具 `gemini_desktop_batch`、续等收齐工具 `gemini_desktop_wait`、原地追问工具 `gemini_desktop_followup`，以及独立于界面锁的常驻槽位工具 `gemini_desktop_slot`、异步质检工坊工具 `gemini_desktop_factory` 与官方接口池工具 `gemini_api_run`（苹果桌面系统 `macOS` 与微软桌面系统 `Windows 11` 均已完整支持；若旧会话尚未加载 MCP 工具，在 `macOS` 运行 `python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py"`，在 `Windows` 运行 `python "%USERPROFILE%\.gemini\config\plugins\gemini-desktop-dispatch\scripts\dispatcher.py"`，主脚本已透传子命令 `slot`、`factory`、`api`、`dashboard`），充分利用本机官方桌面端应用 `Gemini`（`Gemini.app` / `Gemini.exe`）与官方接口池（`gemini-api`）的独立额度：

## 1. 默认自动委派的五类重活（无需口令）

1. **多方案发散与比稿**：需要产出 `≥ 2` 套不同方向或风格的方案、选题、架构重构路线或宣传文案初稿（拆成 `2～4` 路并发子任务，走对话模式 `mode: "ask"`）。
2. **长文初稿与深度拆解**：起草预计超过 `800` 字的文章、报告、产品说明、单文件原型/脚本初稿或跨方向专题调研（拆成 `2～4` 路并发起草）。
3. **独立第二视角挑刺复核（含代码审查）**：重要业务方案、对外正式文稿、复杂规则或 1～5 个核心源码文件交付前，自动派 `1` 路盲审任务（单笔对话模式默认走“临时对话”阅后即焚，不弄脏侧边栏；`macOS` 端代码/复杂逻辑优先选 `model: "carbon"`）。
4. **本地代码库分析与本地目录重活（双平台只读打包 / `macOS` 任务模式读写）**：需要对项目代码库或 `Git` 变更做只读审查、架构分析或方案起草时（`macOS` 与 `Windows 11` 通用，支持 `1～4` 路并发），直接传入本地绝对路径 `repo_dir`（可选配 `repo_globs` 数组与 `git_diff`）自动过滤并打包直塞；当用户明确希望在 `macOS` 端由桌面端直接读写已授权本地目录时，传入 `mode: "task"` 与目标目录 `folder`（同一目录或父子包含目录严格互斥，彼此完全独立的多个已授权目录支持单批 `1～4` 路并发，且可按任务混配 `carbon` 与 `neon`）。
5. **用户句尾带唯一极简暗号 `@g`（自动按任务形态分流）**：只需记住 `@g` 一个暗号，无论任务大小均优先分流给桌面端独立额度，并按场景自动选择路径：
   - **短问答 / 单次盲审 / 轻量比稿**（带 `@g`）：走桌面端普通对话模式 `mode: "ask"` 直接速回，**无需硬开 `/swarm`** 消耗主控池额度；
   - **改代码 / 多任务并行 / 长文与原型出稿**（带 `@g`）：自动走**四槽位异步工坊**（常驻槽位工具 `gemini_desktop_slot` / 异步工坊工具 `gemini_desktop_factory`，借用 `slot-1..4` 跑完自动质检 + 失败原地返工 1 轮），并在回复附上监控看板访问入口（已安装可选本地预览工具 `agy-html-preview` 时附挂载链接，未安装时附静态看板路径与本地 HTTP 预览命令）；
   - **查看进度（`@g 看板` 或 `@g 状态`）**：直接查询四槽位与异步队列实时状态，置顶播报任何待人工确认弹窗（`needs_approval`），并给出监控看板入口（已挂载可选本地预览服务时默认 `http://127.0.0.1:18890/gemini-factory/index.html`，未安装时返回静态目录与预览命令）。

## 2. 模式、模型、文件夹与续等规范

- **模式参数 `mode`**：`ask`（对话模式，支持双平台 1～4 路并发与单笔临时对话，`macOS` 无 `folder` 时默认）、`task`（仅 `macOS` 任务模式，支持挂载已授权本地目录）、`current`（保持桌面端当前模式，`Windows` 端默认）。
- **模型参数 `model`（仅 `macOS` 自动切换）**：支持按任务自动切换——`auto`（自动，仅对话模式支持）、`hydrogen`（日常帮助 `4 Hydrogen`，快问/轻整理）、`neon`（更深入的分析 `4 Neon`，长文/方案/多维分析）、`carbon`（代码和复杂工作 `4 Carbon`，代码审查/架构设计/复杂推理）。不传时沿用桌面端当前已选模型；`Windows` 端传入该参数时会沿用当前模型并返回提示。
- **本地文件夹 `folder`（仅 `macOS` 任务模式）**：支持传入已授权目录的绝对路径或名称（可用自检工具 `gemini_desktop_doctor({ list_folders: true })` 查看清单）；脚本在入参校验与运行时菜单解析双层拦截相同或存在父子包含关系的重叠目录（彼此完全独立的已授权目录支持同批多路并发）；未授权目录不擅自弹系统弹窗抢焦点，而是直接提示用户在 `Gemini.app` 中点击「文件夹 → 添加新文件夹…」授权一次。
- **长耗时续等收齐（`gemini_desktop_wait`）与权限审批拦截**：为避免触碰客户端 3 分钟协议超时，单次 `gemini_desktop_batch` 静默等待封顶 120 秒（多路并发或任务模式按任务数自动缩短）；若返回 `status: "running"` 及批次编号 `job_id`，直接调用续等工具 `gemini_desktop_wait({ job_id })` 接力收齐。任务模式下若桌面端弹出文件权限或外置盘继续确认卡片，脚本立即返回 `status: "needs_approval"`、摘要 `approval_prompt` 及顶层 `approval_required` / `next_action` 提醒用户确认，确认后再调用 `gemini_desktop_wait` 继续收齐。

## 3. 蜂群（`/swarm`）× 四槽位工坊协同规范

在 `/swarm` 多代理蜂群协同中，把 **Antigravity 蜂群（总指挥 / 外部云文档与设计稿写入 / 独立审核合流）** 与 **桌面端 `Gemini` 四槽位工坊（独立重算力车间）** 错池互补：

1. **单桌面桥接工位原则**：整支蜂群仅派驻 **1 个** 专用桌面桥接工位（推荐模型 `gemini-4-hydrogen-low`，工作区 `inherit`），**严禁**同时派多个蜂群工位争抢同一扇桌面端窗口锁 `ui.lock` 与协议队列。
2. **一桥驱四槽（2～4 路真并行改代码与出稿）**：旧版因蜂群临时分支目录未授权而只能在主工作区串行的限制已解除——桥接工位现在直接通过常驻槽位工具 `gemini_desktop_slot` 与异步工坊工具 `gemini_desktop_factory` 统一借用已授权的固定内置盘槽位 `~/gemini-slots/slot-1..4`（`macOS` 默认沙盒下代码任务默认走独立克隆策略 `clone`，非代码任务走工作包 `pack`），同时驱动 **2～4 路真并行** 改代码或产草稿，绝不污染主工作区、绝不直改 `main`；只读审查/分析继续走免授权的 `repo_dir` / `context_files`。
3. **蜂群与 `@g` 的开合边界**：
   - 含外部云文档/设计稿写入、多模块集成或需交叉审核（Verifier）的大型任务 → 正常开启 `/swarm`，用 **1 个** 桌面桥接工位吃满桌面端 2～4 槽位算力，其余 Antigravity 蜂群工位同步做独立复核、最终分支合流与外部交付验收；
   - 带 `@g` 的纯单次问答、盲审或纯四槽位独立出稿任务 → 直接派给桌面端或四槽位异步工坊处理，**不必为轻活空转一整套 `/swarm`**。
4. **标准审批挂起与 5 行板面回传**：桥接工位遇到 `status: "running"` 时原地调用 `gemini_desktop_wait`（或异步工坊 `tick`）零令牌续等；遇到 `status: "needs_approval"` 时立即在蜂群公共留言板 `@coordinator` 贴出 `approval_required` 中的目录、弹窗说明与确认按钮（同时自动刷新静态监控看板顶部提醒），待用户点击后继续；完成后落盘回收，留言板仅回传 5 行以内核心结论、隔离分支/补丁或成品路径及会话编号 `conv_id`（便于返工）。

## 4. 四槽位自治编码工坊、异步质检返工与官方接口池双引擎（`v1.4.0` 新增）

1. **常驻四槽位工作区（工具 `gemini_desktop_slot` / 脚本 `slot_manager.py`）**：
   - 在内置固态硬盘维护 4 个常驻空壳目录 `~/gemini-slots/slot-1..4`，清理时仅清空子内容并断言目录索引节点编号 `st_ino` 不变，避免 `macOS` 文件夹安全书签失效。
   - **代码仓库模式 `git`**：在 `macOS` `Gemini.app` 默认沙盒（Seatbelt）下，优先采用独立克隆隔离策略 `clone`（工作区内含自包含 `.git/`，配合可选本地沙盒编码护栏启动器 `~/.local/bin/gemini-coding-harness --stdio --client-sandbox` 注入的沙盒 Git 环境变量 `GIT_CONFIG_GLOBAL=/dev/null`，确保沙盒内差异汇总工具 `git_diff_summary` 100% 正常；轻量工作树策略 `worktree` 仅在极速建槽且由宿主侧直接执行回收 `harvest` 时使用）。回收动作 `harvest` 绝不修改主分支 `main`，自动跳过真实环境变量 `.env` 与凭据文件并放行示例模板（`.env.example` / `.env.sample` / `.env.template`）。
   - **产品工作包模式 `pack`**：自动生成任务简报 `BRIEF.md`、输入目录 `inputs/`、产出目录 `outputs/` 与原子状态文件 `STATUS.json`，方便非代码类长文、PRD 或静态页产出回收。
   - **目录安全红线**：挂载校验额外拦截 `Gemini.app` 默认沙盒开放的 7 个用户工具链目录（`~/.local`、`~/.npm`、`~/.nvm`、`~/.cache`、`~/.cargo`、`~/.bun`、`~/.deno`）；桌面端沙盒编码护栏配置指南与槽位技能包位于 `assets/gemini-app-skills/`（含指南 `README-SETUP.md` 与槽位工坊技能 `slot-coding-factory.zip`）。
2. **异步质检、1 轮自动返工与静态实时监控看板（工具 `gemini_desktop_factory` / 脚本 `factory_scheduler.py` / `dashboard_renderer.py`）**：
   - 需要无人值守跑多笔带本地质检的编码、网页或正式文稿任务时，调用异步工坊工具 `gemini_desktop_factory` 执行入队 `enqueue`、单步推进 `tick`、状态查询 `status`、取消 `cancel`、参数调整 `config`（桌面并发默认 `2`、推荐 `2～3`、硬上限 `4`，默认错峰间隔 `stagger_sec: 12` 秒）或烟测 `smoke_m2`。
   - 支持代码单测 `code_test`、网页核验 `html_check`、去 AI 腔质检 `ai_tone`（可选外部集成，需配置 `LIEFLAT_DETECT_PY` 或安装 `lieflat-less-ai-tone`；仅对 A/B 类超阈值触发，不足 500 字自动跳过，缺少脚本时不空转返工）与不质检 `none`；未通过时原地发起最多 `1` 轮精准修复返工（`max_rework: 1`），终态统一归档并释放槽位。
   - 状态变化自动原子刷新静态实时监控看板（`index.html` + `state.json`），顶部置顶展示待人工审批卡片与一键复制续等命令；若本机已安装可选本地预览工具 `agy-html-preview`（默认端口 `18890`，可通过 `AGY_HTML_PREVIEW_PORT` 调整），可直开 `http://127.0.0.1:18890/gemini-factory/index.html`，未安装时优雅降级返回静态目录与本地 HTTP 预览命令。
3. **官方接口池双引擎分流（工具 `gemini_api_run` / 脚本 `api_pool.py`）**：
   - 独立于桌面端窗口锁 `ui.lock` 与协议串行队列，零锁争抢，支持安装与鉴权探针 `status`、无界面执行 `run`（生成 `generate` / 多模态分析 `analyze` / 生图 `image` / 深度研究 `deep_research` / 智能体 `agent`）、脱敏用量账本 `usage` 与双引擎分流试算 `route`。
   - 路由红线：凡涉及本地文件夹写入或槽位模式（`folder` / `slot_mode: git|pack` / `source_repo`）的任务固定走桌面端 `desktop`；纯文本批处理、多模态与深度研究在官方接口池鉴权就绪（`authenticated`）时优先走接口池 `api`，未配置密钥时无缝回退桌面端；严禁自动调用交互式配置命令 `gemini-api configure`，且全链路脱敏防密钥泄露。

## 5. 零搬运损耗与二轮追问最佳实践

- **传长材料与项目代码库一律走本地直读参数 `context_files` / `repo_dir` / `repo_globs` / `git_diff`**：当需要桌面端阅读本地长文档、源码或整个项目目录/Git 变更时（双平台通用，尤其适合 `Windows 11` 替代缺失的任务模式做只读审查与方案起草），直接传入本地绝对路径参考文件数组 `context_files`、本地代码库绝对路径 `repo_dir`（可选配过滤规则数组 `repo_globs` 与变更开关 `git_diff`），由本地脚本在磁盘自动过滤依赖与凭据后打包拼接（放行 `.env.example` / `.env.sample` / `.env.template` 模板，严格拦截 `.env` 实密文件）——**严禁**主控先把几千字原文读进上下文再原样复述进提示词 `prompt` 浪费输出令牌。
- **收长结果优先走落盘路径 `output_file`**：当期望桌面端产出长篇初稿、代码或完整章节时，传入目标保存绝对路径 `output_file`，本地脚本直接将完整 Markdown 落盘并仅回传路径与摘要，避免撑爆主控上下文。
- **局部微调走原地追问工具 `gemini_desktop_followup`**：若单笔长文或任务后续可能需要二轮微调，首次调用设保留历史开关 `keep_history: true`（多笔并发与任务模式默认留档）拿到会话编号 `conv_id`；局部修改时直接调用原地追问工具 `gemini_desktop_followup({ conv_id, prompt, model?, context_files?, repo_dir?, repo_globs?, git_diff?, output_file? })` 原地追问，无需重传长背景。

## 6. 保持主控直出的边界

- 一两句话的快问快答、单点微调，或强依赖本机终端编译测试、截图框选、浏览器操作及外部云文档/设计平台接口的步骤，留在主控直接完成；
- 含个人敏感隐私、未脱敏对账明细或凭据密钥的文件与目录，严禁外派（底层脚本亦内置敏感路径与系统目录拦截）；
- 用户说明“你直接答”时跳过外派。收回桌面端初稿或任务结果后，主控须核实事实、对齐规范并在回复中一句话简明标注。
