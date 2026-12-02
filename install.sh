#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="${HOME}/.gemini/config/plugins/gemini-desktop-dispatch"
DRY_RUN=0

if [[ "${1:-}" == "--check" ]]; then
  DRY_RUN=1
fi

echo "========================================================"
echo "  桌面 Gemini 并行派单插件 (gemini-desktop-dispatch v1.4.0)"
echo "========================================================"

# 1. OS check (install.sh is for macOS; Windows uses install-windows.bat)
OS_NAME="$(uname -s 2>/dev/null || echo Unknown)"
if [[ "${OS_NAME}" != "Darwin" ]]; then
  echo ""
  echo "ℹ️  当前脚本 install.sh 专用于 macOS（检测到当前系统为 ${OS_NAME}）。"
  echo "   若你在 Windows 10/11 上安装，请直接双击运行同目录下的 install-windows.bat，或克隆后执行 agy plugin install。"
  exit 1
fi

# 2. Check node & python3
if ! command -v node >/dev/null 2>&1; then
  echo "❌ 未检测到 Node.js，请先安装 Node.js (建议 v18 及以上)。"
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "❌ 未检测到 python3，请先运行 xcode-select --install 或安装 Python 3。"
  exit 1
fi

# 3. Check Gemini.app
if [[ ! -d "/Applications/Gemini.app" && ! -d "${HOME}/Applications/Gemini.app" ]]; then
  echo "⚠️  未在 /Applications 检测到谷歌官方桌面端 Gemini.app。"
  echo "   请先前往 https://gemini.google/desktop 下载安装并登录账号后再试。"
  exit 1
fi

# 4. Check agent-desktop
export PATH="${HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"
if ! command -v agent-desktop >/dev/null 2>&1; then
  echo "⚠️  未检测到桌面无障碍工具 agent-desktop。"
  echo "   请先在终端执行以下命令安装，并在『系统设置 → 隐私与安全性 → 辅助功能』开启权限："
  echo ""
  echo "     npm install -g agent-desktop"
  echo ""
  exit 1
fi

AD_VER_RAW="$(agent-desktop --version 2>&1 || true)"
AD_VER_LINE="${AD_VER_RAW%%$'\n'*}"

echo "✓ 环境检查通过："
echo "  - node:          $(command -v node) ($(node --version))"
echo "  - python3:       $(command -v python3) ($(python3 --version 2>&1))"
echo "  - agent-desktop: $(command -v agent-desktop) (${AD_VER_LINE:-unknown})"
if xcode-select -p >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
  echo "  - git:           $(command -v git) ($(git --version 2>&1))"
else
  echo "  - git:           未检测到可用 git / Xcode CLT（普通目录打包可用，但 .gitignore 与 git_diff 需先运行 xcode-select --install）"
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "✓ 预检模式 (--check) 完成，未写入目标目录。"
  exit 0
fi

# 5. Copy plugin files cleanly into ~/.gemini/config/plugins/gemini-desktop-dispatch
mkdir -p "${HOME}/.gemini/config/plugins"
RESOLVED_TARGET="${TARGET_DIR}"
if [[ -e "${TARGET_DIR}" ]]; then
  RESOLVED_TARGET="$(cd -P "${TARGET_DIR}" && pwd)"
fi

if [[ "${SCRIPT_DIR}" != "${RESOLVED_TARGET}" ]]; then
  STAGE_DIR="$(mktemp -d "${HOME}/.gemini/config/plugins/.gemini-desktop-dispatch.stage.XXXXXX")"
  trap 'rm -rf "${STAGE_DIR}"' EXIT
  cp -R "${SCRIPT_DIR}/assets" "${STAGE_DIR}/"
  cp -R "${SCRIPT_DIR}/rules" "${STAGE_DIR}/"
  cp -R "${SCRIPT_DIR}/scripts" "${STAGE_DIR}/"
  cp -R "${SCRIPT_DIR}/skills" "${STAGE_DIR}/"
  cp "${SCRIPT_DIR}/plugin.json" "${SCRIPT_DIR}/mcp_config.json" "${SCRIPT_DIR}/README.md" "${STAGE_DIR}/"
  if [[ -f "${SCRIPT_DIR}/LICENSE" ]]; then
    cp "${SCRIPT_DIR}/LICENSE" "${STAGE_DIR}/"
  fi
  rm -rf "${STAGE_DIR}/scripts/__pycache__"
  find "${STAGE_DIR}" \( -name '*.pyc' -o -name '.DS_Store' \) -delete 2>/dev/null || true

  rm -rf "${TARGET_DIR}"
  mv "${STAGE_DIR}" "${TARGET_DIR}"
  trap - EXIT
fi

chmod +x \
  "${TARGET_DIR}/scripts/dispatcher.py" \
  "${TARGET_DIR}/scripts/slot_manager.py" \
  "${TARGET_DIR}/scripts/factory_scheduler.py" \
  "${TARGET_DIR}/scripts/api_pool.py" \
  "${TARGET_DIR}/scripts/dashboard_renderer.py" \
  "${TARGET_DIR}/scripts/mcp-server.mjs"
echo "✓ 插件已安装至: ${TARGET_DIR}"
echo "  - 含桌面端沙盒技能包与配置指南: ${TARGET_DIR}/assets/gemini-app-skills/"

# 6. Run live doctor check
echo ""
echo "正在执行桌面端 Gemini.app 无感连通自检..."
if python3 "${TARGET_DIR}/scripts/dispatcher.py" doctor; then
  echo ""
  echo "🎉 安装与连通自检全部通过！打开 Antigravity 新建对话即可自动生效。"
else
  echo ""
  echo "⚠️  插件文件已装好，但自检未通过。"
  echo "   请检查：① Gemini.app 是否已登录；②『系统设置 → 隐私与安全性 → 辅助功能』是否已勾选终端与 Antigravity。"
  exit 1
fi
