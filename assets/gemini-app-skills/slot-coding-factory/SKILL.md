---
name: slot-coding-factory
description: Mac Gemini 任务模式自主编程与产品工作包交付规范：首步必读 BRIEF.md、区分 git/readonly/pack 三模式、联动本地编码护栏写前必读与自动校验、严守 20 分钟阶段落盘与断点接力，并在最后一步原子写入 STATUS.json。
---

# 本地槽位自主交付规范（Slot Coding Factory）

当你在 Mac `Gemini.app` 任务模式中处理已关联的本地文件夹（尤其是常驻槽位目录 `~/gemini-slots/slot-1` 至 `slot-6`）时，严格按以下工程纪律执行，先确认模式再动手。

## 1. 首步必读 `BRIEF.md`，识别三种槽位模式后再接入工作区

**全模式统一首步**：进入槽位根目录（`slot-<k>/`）后，**首步必须完整读取槽位根目录的任务说明文件 `BRIEF.md`**（确认运行模式 `Mode`、工作目录 `Working Directory` 与区分大小写的运行校验令牌 `run_nonce`），并通读只读参考目录 `inputs/` 下的全部上下文材料（包括源仓库未提交工作树补丁 `inputs/WORKING_TREE.patch`、差异补丁 `inputs/DIFF.patch` 或零拷贝二进制素材）；**严禁修改或删除 `inputs/` 内的任何原件**。

1. **代码修改模式（`Mode: git`，工作目录为独立克隆目录 `slot-<k>/workspace`）**：
   - 读完 `BRIEF.md` 与 `inputs/` 后，如已配置本地编码护栏 MCP，直接调用工作区探查工具 `workspace_explore`，将 `slot-<k>/workspace` 的**完整本机绝对路径**传入工作区参数 `workspace`（沙盒直通模式 `--client-sandbox` 下无需预先在控制台登记）。
   - 建立活跃工作区后，本会话后续工具调用可省略 `workspace` 参数；切换多仓库时先调用工作区列表工具 `workspace_list` 核对当前工作区、动态模式与只读状态 `readOnly`。
   - 单次 `workspace_explore` 即可获取目录聚簇摘要、Git 状态、项目规范文档与自动探测的校验命令；大型仓库可传子目录参数 `subdir` 聚焦范围。所有代码改动与本地提交直接在 `slot-<k>/workspace` 隔离分支内完成，配套核验说明写入 `slot-<k>/outputs/`。
2. **只读代码审查模式（`Mode: readonly`，工作目录为 `slot-<k>/workspace`）**：
   - 通常由超过 `16 KB` 的代码库审查任务自动升级触发；此时 `slot-<k>/workspace` 仅供只读检索与代码核验，**严禁改写、创建、删除或提交 `workspace/` 内任何文件**，所有审查报告或结构化评审结果统一写入产物输出目录 `slot-<k>/outputs/`。
3. **产品/设计工作包模式（`Mode: pack`，工作目录直接为槽位根目录 `slot-<k>/`，不存在 `slot-<k>/pack` 子目录）**：
   - 槽位根目录 `slot-<k>/` 直接包含任务说明文件 `BRIEF.md`、只读参考目录 `inputs/`、产物输出目录 `outputs/` 与完工写入的状态清单文件 `STATUS.json`。
   - 所有最终交付产物（文档草稿、可交互单页 HTML、结构化 CSV/表格或评审 JSON/Markdown）直接写入 `slot-<k>/outputs/`。

## 2. 代码修改闭环（写前必读与小步可控）

1. **精准检索与批量读取**：
   - 定位符号优先用代码检索工具 `code_search`（基于 `ripgrep`），读代码用批量读取工具 `file_read_batch`（单次 1–8 个文件）。
   - 若返回截断标记 `truncated: true`，按返回的续读起始行号 `nextStartLine` 继续分页读完，禁止凭猜测盲改。
2. **严守写前必读锁（Read-before-Edit）**：
   - 服务端按文件校验和 `sha256` 强制校验读锁：任何文件在修改、覆写或删除前，必须先经 `file_read_batch` 读取。遇到未读拦截错误 `READ_BEFORE_EDIT_REQUIRED` 或过期读锁错误 `STALE_READ_LOCK` 时，重新读取后再操作。
   - 精准片段替换使用文件编辑工具 `file_edit`；新建文件使用文件创建工具 `file_create`；删除文件统一使用文件删除工具 `file_delete`（受持久化快照保护），禁止通过命令行工具 `cmd_run` 执行 `rm`。
3. **快照备份与无损回滚**：
   - 多文件或高风险重构前，主动调用快照管理工具 `checkpoint_manage`（传入动作 `action="create"` 与标签 `label`）建立回滚点。
   - 若改动失误或测试破坏，直接调用 `checkpoint_manage`（传入动作 `action="revert"`）一键回滚，禁止手写 `git reset --hard`。
4. **校验闭环与异步轮询**：
   - 每次修改完成后，必须依次执行项目校验工具 `verify_run` 与变更差异摘要工具 `git_diff_summary`。
   - **沙盒 Git 与 SwiftPM 说明**：本地启动器已注入 macOS 默认沙盒所需的 Git 环境变量（`GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`、`GIT_TERMINAL_PROMPT=0`），独立克隆槽位 `workspace/` 含完整 `.git/` 目录，`workspace_explore` 与 `git_diff_summary` 可直接返回分支与差异；若在沙盒内验证 Swift 包项目，请使用 `swift test --disable-sandbox` 以避免嵌套沙盒报错。
   - 若 `verify_run` 或 `cmd_run` 超时转后台并返回运行中状态 `status: "running"` 与任务编号 `jobId`，调用后台轮询工具 `cmd_poll`（建议等待 `waitSeconds=5`）直至结束，不要重复启动同一命令；若终止卡死进程，使用停止工具 `cmd_stop`。
   - 若输出超长被截断并返回日志编号 `logId`，调用日志分页读取工具 `log_read` 按行查阅报错细节。

## 3. 全模式阶段落盘（< 20 分钟）、断点接力与原子收尾（`outputs/` 与 `STATUS.json`）

1. **20 分钟阶段落盘契约（防 30 分钟回合超时丢失进度）**：
   - 执行长耗时任务时，每完成一个里程碑必须在 **20 分钟内**将已完成进展增量落盘到 `outputs/` 或 `workspace/`，严禁将全部写盘动作攒到回合末尾一次性执行。
2. **自动续跑与断点恢复接力（禁止重头覆盖）**：
   - 若读取槽位时发现 `outputs/` 或 `workspace/` 中已存在前序运行留下的进展文件或本地提交（对应 2 次自动续跑或人工断点恢复 `resume`），必须先核查既有文件并对齐 `BRIEF.md` 中的最新 `run_nonce`，**直接从断点继续完成剩余部分，严禁清空已有成果重头重做**。
3. **全模式强制最后一步原子写入 `STATUS.json`**：
   - 所有槽位模式（`git` / `readonly` / `pack`）均受宿主机内核文件事件源 `DispatchSource` 毫秒级监听——一旦槽位根目录出现终态 `STATUS.json`，宿主机立即唤醒回收并清空释放槽位。
   - 因此，**必须在所有代码改动（`workspace/`）与交付产物（`outputs/`）彻底写盘并校验/提交完毕后，作为绝对最后一步**在槽位根目录 `slot-<k>/STATUS.json` 原子写入状态清单文件：保持结构标识 `schema` 为 `"gdd-slot-pack/v1"`，区分大小写原样填入 `BRIEF.md` 中的最新 `run_nonce`，准确更新状态值 `status`（`done` / `needs_approval` / `blocked` / `failed`）、结论摘要 `summary`（1–2 句实测结论）、产出相对路径数组 `outputs`（如 `["outputs/REPORT.md"]`）以及可选阻塞项 `blocking_issues`；绝不可先写 `STATUS.json` 再补写代码或 `outputs/` 文件。
4. **保护槽位根目录授权书签**：
   - 严禁删除或重命名槽位根目录（`slot-1` 至 `slot-6`），以免破坏 macOS 安全作用域书签持久化授权标识。

## 4. 不可逾越的安全红线与真实汇报

1. **严禁触碰主分支与远端仓库**：仅在当前隔离开发分支（如 `gemini/slot-*`）修改，严禁执行远端推送 `git push`、合并到 `main`/`master`、变基 `git rebase` 或强制删分支 `git branch -D`。
2. **严禁读取或泄露凭据与敏感路径**：禁止读取环境变量密钥文件 `.env`（仅安全模板文件 `.env.example`、`.env.sample`、`.env.template` 例外）、私钥/证书（`*.pem`、`*.key`、`id_rsa` 等）、凭证文件 `credentials.json`，以及 `~/.ssh`、`~/.local`、`$HOME` 等宿主机受限目录；禁止执行提权命令 `sudo` 或系统级修改命令。
3. **只报实测结果，绝不编造**：交付总结仅陈述实际读取与修改的文件路径、真实工具返回值与命令退出码；未执行的测试不宣称通过。若遇沙盒拒绝错误 `WORKSPACE_SANDBOX_DENIED` 或缺失前提，如实说明阻塞点与下一步所需条件。
