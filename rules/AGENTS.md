# 桌面端 Gemini 自动派单入口（gdd v3.0）

当 macOS 启用 `gdd` v3.0（纯 Swift 6 单二进制 `./bin/gdd`）时，将重思考、多方案并发、盲审与隔离编码无感分流至本机 `Gemini.app` 与 `gemini-api`（等待消耗 0 主控令牌）：

- **触发时机**：用户发 `@g` / `@g2`，或遇多方案发散、深度长文、代码/文档盲审、多模块并行改代码时自动触发；纯查状态直接调 `inspect`（1–3ms），无需起子代理。
- **委托执行**：首次派单经 `define_subagent` 创建无写权限 MCP-only 子代理 `gemini-dispatcher`（`EnableMCPTools: true`, `EnableWriteTools: false`, `EnableSubagentTools: false`），以 **`Model: "flash"`** 唤起；同会话后续经 `send_message` 复用。
- **按需路由**：`gemini-dispatcher` 按需读取本插件 `skills/gemini-desktop-dispatch/SKILL.md`，调用 3 项统一工具（`dispatch` / `continue` / `inspect`）完成语义意图路由、异构多视角并发、续等与追问。
- **模式边界**：Ask 模式可选模型与思考深度（`low`/`medium`/`high`，`auto` 无深度）；Task 模式或写代码槽位仅选模型、绝不传 `level`。
- **隔离编码**：改代码与多任务工作包走 `slot-1..4` 隔离分支（默认 `clone`）与异步质检，绝不触碰主分支；`/swarm` 蜂群内仅由单个低耗工位独占桌面派单。
- **审批硬停**：遇 `needs_approval` 严禁自动同意，必须暂停并将提示与选项转交用户拍板后再续行。
- **安全红线**：严禁外发凭据、私钥、真实 `.env`（仅放行 `.env.example/.sample/.template`）及未脱敏个人隐私；长上下文走 `files`/`repo`/`diff`，长输出走 `output_file`。
- **核验收口**：收回结果须先在本地核查事实或运行测试再交付，清晰区分 Gemini 产出与本地验证结论，并保留状态尾注。
