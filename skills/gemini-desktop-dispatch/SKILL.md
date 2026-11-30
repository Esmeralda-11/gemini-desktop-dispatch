---
name: gemini-desktop-dispatch
description: 主动或按需将 1～4 个多方案发散、长文起草、多维调研或独立第二视角复核子任务后台无感并发委派给本机桌面端 Gemini（支持 macOS Gemini.app 与 Windows 11 Gemini.exe；v1.1 支持侧边栏定长切片极速扫描、context_files 本地文件直塞、output_file 直接落盘、单笔临时对话阅后即焚与 conv_id 原地二轮追问）。
---

# 桌面 Gemini 并行派单（`gemini-desktop-dispatch` v1.1）

将 `Antigravity` 主控与本机官方桌面端应用 `Gemini`（`macOS` 版 `Gemini.app` 与 `Windows 11` 版 `Gemini.exe`，消费者对话池独立额度）无感打通：全程不抢占鼠标与窗口焦点、不污染系统剪贴板、等待期间消耗 `0` 个主控模型令牌。

## v1.1 四大核心能力

1. **顶部定长切片扫描（常数耗时）**：无论侧边栏积累 50 条还是 500 条历史记录，仅按需展开顶部最新几条会话行，规避全量扫描卡顿。
2. **本地参考文件直塞与长文直接写盘（`context_files` + `output_file`）**：
   - 传入 `context_files: ["/abs/path/doc.md"]`，由本地 Python 直接读盘拼入提示词（内置 `.ssh`/`.env`/`secret`/`token` 红线拦截），主控无需复述长文档。
   - 传入 `output_file: "/abs/path/out.md"`，生成的完整 Markdown 直接写盘，默认仅回传路径、字数与首尾预览（如需同时在返回值中拿到全文可加 `return_full_text: true`）。
3. **单笔默认“临时对话”阅后即焚**：单笔任务（如盲审挑错或 `@g` 提问）自动点击顶栏 `tempChat_button` 走临时对话，跑完自动清空界面、侧边栏零残留；若后续需追问，传 `keep_history: true` 即可保留并返回 `conv_id`（`2～4` 路并发任务自动保留以支持切换读取）。
4. **原地二轮追问（`gemini_desktop_followup`）**：传入前序返回的 `conv_id`（形如 `sidebar.conversation.c_xxx`）与修改指令，自动切回该会话追加提问并精确提取最新一轮回复（`rows[last_user_idx + 1]`）。

## MCP 工具速查

- `gemini_desktop_batch({ tasks: [{ title, prompt, context_files?, output_file?, return_full_text?, keep_history? }], keep_history?, wait_seconds? })`
- `gemini_desktop_followup({ conv_id, prompt, context_files?, output_file?, return_full_text?, wait_seconds? })`
- `gemini_desktop_wait({ job_id, wait_seconds? })`
- `gemini_desktop_doctor({})`

## 命令行调用（旧会话兜底）

```bash
# 1. 自检（含顶部切片耗时测量）
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" doctor

# 2. 单笔文件直塞 + 结果落盘 + 临时对话阅后即焚
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" run \
  --tasks-json '[{"title":"盲审","prompt":"请挑出这份材料的3个逻辑漏洞","context_files":["/abs/in.md"],"output_file":"/abs/out.md"}]'

# 3. 保留历史并做原地二轮追问
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" run \
  --keep-history --tasks-json '[{"title":"初稿","prompt":"..."}]'
python3 "$HOME/.gemini/config/plugins/gemini-desktop-dispatch/scripts/dispatcher.py" run \
  --tasks-json '[{"conv_id":"sidebar.conversation.c_xxx","prompt":"把第二点压缩到50字以内"}]'
```
