---
name: slot-coding-factory
description: Mac Gemini 任务模式槽位交付规范：首步读取 BRIEF.md 区分 git/readonly/pack 三种模式，遵守写前必读、20 分钟阶段落盘与断点接力，全部产物写完后原子写入 STATUS.json。
---

# 本地槽位自主交付规范（Slot Coding Factory）

在 Mac `Gemini.app` 任务模式处理已关联的本地槽位文件夹（`~/gemini-slots/slot-1` 至 `slot-6`）时，严格按以下工程流程执行。

## 1. 首步必读 `BRIEF.md`，确认模式后再动手

进入槽位根目录（`slot-<k>/`）后，**第一步必须完整读取任务说明文件 `BRIEF.md`**（核对运行模式 `Mode`、工作目录 `Working Directory` 与区分大小写的运行校验令牌 `run_nonce`），并通读只读参考目录 `inputs/` 下的全部上下文（如未提交补丁 `inputs/WORKING_TREE.patch`、差异补丁 `inputs/DIFF.patch` 或零拷贝附件）。**严禁修改或删除 `inputs/` 内的任何原件**。

1. **代码修改模式（`Mode: git`，工作目录为 `slot-<k>/workspace`）**：
   - 若当前会话已挂载本地编码护栏 MCP，首步调用工作区探查工具 `workspace_explore`，传入 `slot-<k>/workspace` 的**完整绝对路径**（`--client-sandbox` 模式下无需预先登记；切换多仓库时先用 `workspace_list` 核对当前工作区与只读状态 `readOnly`，大型仓库可传子目录参数 `subdir`）；若未挂载该扩展 MCP，直接使用当前关联文件夹内置文件与终端工具（`client:*`）遵循同等写前必读与校验纪律。
   - 所有代码改动与本地 Git 提交直接在 `slot-<k>/workspace` 隔离分支内完成，配套总结报告写入 `slot-<k>/outputs/`。
2. **只读审查模式（`Mode: readonly`，工作目录为 `slot-<k>/workspace`）**：
   - 通常由超过 `16 KB` 的代码审查自动升级触发。`slot-<k>/workspace` 仅供只读检索与核对，**严禁新建、修改、删除或提交 `workspace/` 内任何文件**；所有审查报告统一写入 `slot-<k>/outputs/`。
3. **工作包模式（`Mode: pack`，工作目录直接为槽位根目录 `slot-<k>/`）**：
   - 槽位根目录 `slot-<k>/` 直接包含 `BRIEF.md`、`inputs/`、`outputs/` 与完工写入的 `STATUS.json`（不存在 `slot-<k>/pack` 子目录）。
   - 所有最终交付物（Markdown 文稿、可交互单页 HTML、结构化表格或评审 JSON）直接写入 `slot-<k>/outputs/`。

## 2. 代码修改与校验闭环

1. **精准检索与完整读取**：
   - 优先使用代码检索工具（`code_search` / `grep_search`）定位符号，批量读取目标文件（`file_read_batch` / `view_file`）。
   - 若读取结果被分页截断（如 `truncated: true`），按续读行号继续读完，禁止凭猜测盲改。
2. **严守写前必读（Read-before-Edit）**：
   - 任何文件在修改、覆写或删除前必须先读取核实（编码护栏 MCP 按文件 `sha256` 强制校验读锁，遇 `READ_BEFORE_EDIT_REQUIRED` 或 `STALE_READ_LOCK` 时先重读再编辑）。
   - 使用编码护栏 MCP 时，片段修改用 `file_edit`、新建用 `file_create`、删除用 `file_delete`（禁止通过 `cmd_run` 执行 `rm`）；高风险多文件重构前用 `checkpoint_manage`（`action="create"`）建立快照，失误时用 `action="revert"` 回滚，禁止执行 `git reset --hard`。
3. **实测校验与沙盒环境变量**：
   - 修改完成后运行项目构建/单测与 `git diff` 核验（编码护栏 MCP 依次调用 `verify_run` 与 `git_diff_summary`；若后台任务返回 `status: "running"` 与 `jobId`，用 `cmd_poll` 轮询直至完成，超长日志用 `log_read` 分页查看）。
   - **沙盒 Git、SwiftPM 与免联网审批要点**：在 macOS 默认沙盒内运行 Git 命令时，若宿主未预注入环境变量，可附加 `GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1` 避开 `~/.gitconfig` 读取限制；验证 SwiftPM 项目时使用 `swift test --disable-sandbox` 避免嵌套沙盒报错。使用内置终端工具在已授权槽位内执行纯本地构建、测试、格式化、Git 或文件探查命令时，务必将联网参数 `RequiresNetworkAccess` 保持为 `false`（免弹窗自动放行），仅在确需访问外网时才设为 `true`。

## 3. 20 分钟阶段落盘、断点接力与 `STATUS.json` 原子收尾

1. **20 分钟阶段落盘（防 30 分钟回合超时丢进度）**：
   - 长耗时任务每完成一个阶段，必须在 **20 分钟内**将已完成进展写入 `outputs/` 或 `workspace/`，严禁把所有写盘操作留到回合末尾。
2. **断点接力（禁止清空前序成果）**：
   - 若进入槽位时发现 `outputs/` 或 `workspace/` 已存在前序进展文件或本地提交（来自自动续跑或人工断点恢复 `resume`），先读取核对现有成果并对齐 `BRIEF.md` 中的最新 `run_nonce`，**直接从断点继续补完剩余工作，严禁推倒重做**。
3. **最后一步原子写入 `STATUS.json`**：
   - 宿主机通过内核事件源 `DispatchSource` 实时监听槽位根目录——一旦出现终态 `STATUS.json`，宿主机立即唤醒回收并清空释放槽位。
   - 因此，**必须在所有 `workspace/` 代码改动（含测试与提交）及 `outputs/` 交付文件全部落盘完成后，作为绝对最后一步**写入 `slot-<k>/STATUS.json`：保持 `schema` 为 `"gdd-slot-pack/v1"`，区分大小写原样填入 `BRIEF.md` 中的 `run_nonce`，填写 `status`（`done` / `needs_approval` / `blocked` / `failed`）、`summary`（1–2 句实测结论）、`outputs`（产出相对路径数组，如 `["outputs/REPORT.md"]`）及可选 `blocking_issues`。绝不可先写 `STATUS.json` 再补写其他文件。
4. **保护槽位根目录书签**：
   - 严禁删除或重命名槽位根目录（`slot-1` 至 `slot-6`），以免破坏 macOS 安全作用域书签。

## 4. 安全红线与如实汇报

1. **严禁触碰主分支与远端仓库**：仅在当前隔离分支（`gemini/slot-*`）内操作，严禁执行 `git push`、合并到 `main`/`master`、`git rebase` 或 `git branch -D`。
2. **严禁读取或外泄敏感凭据**：禁止读取真实 `.env`（仅 `.env.example` / `.env.sample` / `.env.template` 例外）、私钥证书（`*.pem`、`*.key`、`id_rsa`）、`credentials.json`，以及 `~/.ssh`、`~/.local`、`$HOME` 等受限目录；禁止执行 `sudo` 或系统级修改命令。
3. **只报实测结果**：仅汇报实际读取与修改的文件、真实命令退出码与测试结果；未执行的测试绝不宣称通过。遇到沙盒限制或缺失前提时，如实说明阻塞点与下一步所需条件。
