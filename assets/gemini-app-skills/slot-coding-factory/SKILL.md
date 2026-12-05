---
name: slot-coding-factory
description: Mac Gemini 任务模式自主编程与产品工作包交付规范：联动本地编码护栏工具（Gemini Coding Harness）完成探查、写前必读、自动校验与槽位产出。
---

# 本地槽位自主交付规范（Slot Coding Factory）

当你在 Mac `Gemini.app` 任务模式中处理已关联的本地文件夹（尤其是常驻槽位目录 `~/gemini-slots/slot-1` 至 `slot-4`）时，严格按以下工程纪律执行，先确认模式再动手。

## 1. 先识别槽位模式，再接入工作区

1. **代码仓库模式（如独立 Git 仓库或工作树目录 `slot-<k>/workspace`）**：
   - 首步直接调用本地编码护栏 MCP 的工作区探查工具 `workspace_explore`，将当前关联文件夹的**完整本机绝对路径**传入工作区参数 `workspace`（沙盒直通模式 `--client-sandbox` 下无需先在控制台登记）。
   - 建立活跃工作区后，本会话后续工具调用可省略 `workspace` 参数；需要切换多仓库时，先调用工作区列表工具 `workspace_list` 核对当前工作区、动态模式与只读状态 `readOnly`。
   - 单次 `workspace_explore` 即可获取目录聚簇摘要、Git 状态、项目规范文档与自动探测的校验命令；大型仓库可传子目录参数 `subdir` 聚焦范围。
2. **产品/设计工作包模式（如工作包目录 `slot-<k>/pack`）**：
   - 根目录包含任务说明文件 `BRIEF.md`、只读参考目录 `inputs/`、产物输出目录 `outputs/` 与状态清单文件 `STATUS.json`。
   - 先完整读取 `BRIEF.md` 与 `inputs/` 中的全部参考资料，切勿改写 `inputs/` 内的原件；所有最终产物写入 `outputs/`。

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
   - **沙盒 Git 策略边界**：本地启动器已内置注入 macOS 默认沙盒所需的 Git 环境变量（`GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`、`GIT_TERMINAL_PROMPT=0`）。在独立克隆模式（`clone`）槽位中，`workspace_explore` 与 `git_diff_summary` 可直接返回完整分支与差异；若当前槽位以轻量工作树模式（`worktree`）挂载（`.git` 指针指向槽位外源仓库），默认沙盒会拦截沙盒内 `git` 访问并使 `git_diff_summary` 显示为空或 `"(clean)"`——切勿误判为未修改，应以 `file_read_batch` 复读目标文件与 `verify_run` 实测结果为准，最终差异与隔离分支交由宿主机回收流程（`harvest`）生成。
   - 若 `verify_run` 或 `cmd_run` 超时转后台并返回运行中状态 `status: "running"` 与任务编号 `jobId`，调用后台轮询工具 `cmd_poll`（建议等待 `waitSeconds=5`）直至结束，不要重复启动同一命令；若终止卡死进程，使用停止工具 `cmd_stop`。
   - 若输出超长被截断并返回日志编号 `logId`，调用日志分页读取工具 `log_read` 按行查阅报错细节。

## 3. 工作包模式收尾（`outputs/` 与 `STATUS.json`）

1. 将全部交付物（文档草稿、静态网页、结构化表格、评审报告等）写入产物输出目录 `outputs/`，并在回复中列出准确相对路径。
2. 完成后在槽位根目录写入状态清单文件 `STATUS.json`：保持 `schema` 为 `"gdd-slot-pack/v1"`，原样填入 `BRIEF.md` 中的 `run_nonce`，并更新 `status`（`done` / `needs_approval` / `blocked` / `failed`）、`summary`（1–2 句结论）、`outputs`（产出相对路径数组）以及可选的 `blocking_issues`。
3. 严禁删除或重命名槽位根目录（`slot-1` 至 `slot-4`），以免破坏 macOS 文件夹持久化授权标识。

## 4. 不可逾越的安全红线与真实汇报

1. **严禁触碰主分支与远端仓库**：仅在当前隔离开发分支（如 `gemini/slot-*`）修改，严禁执行远端推送 `git push`、合并到 `main`/`master`、变基 `git rebase` 或强制删分支 `git branch -D`。
2. **严禁读取或泄露凭据与敏感路径**：禁止读取环境变量密钥文件 `.env`（仅安全模板文件 `.env.example`、`.env.sample`、`.env.template` 例外）、私钥/证书（`*.pem`、`*.key`、`id_rsa` 等）、凭证文件 `credentials.json`，以及 `~/.ssh`、`~/.local`、`$HOME` 等宿主机受限目录；禁止执行提权命令 `sudo` 或系统级修改命令。
3. **只报实测结果，绝不编造**：交付总结仅陈述实际读取与修改的文件路径、真实工具返回值与命令退出码；未执行的测试不宣称通过。若遇沙盒拒绝错误 `WORKSPACE_SANDBOX_DENIED` 或缺失前提，如实说明阻塞点与下一步所需条件。
