#!/usr/bin/env bash
set -euo pipefail

VERSION="3.0.0"
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="${HOME}/.gemini/config/plugins/gemini-desktop-dispatch"
DRY_RUN=0

for arg in "$@"; do
  case "${arg}" in
    --check)
      DRY_RUN=1
      ;;
    -h|--help)
      echo "Usage: ./install.sh [--check]"
      echo "  --check   Validate macOS & Swift 6 prerequisites without building or deploying."
      exit 0
      ;;
    *)
      echo "❌ 未知参数: ${arg}（仅支持 --check / --help）" >&2
      exit 1
      ;;
  esac
done

echo "========================================================"
echo "  桌面 Gemini 并行派单插件 (gemini-desktop-dispatch v${VERSION})"
echo "  Pure macOS Swift 6 Single-Binary Plugin (./bin/gdd)"
echo "========================================================"

# 1. OS check (macOS only)
OS_NAME="$(uname -s 2>/dev/null || echo Unknown)"
if [[ "${OS_NAME}" != "Darwin" ]]; then
  echo ""
  echo "❌ gemini-desktop-dispatch v${VERSION} 仅支持 macOS 14+（Gemini.app），检测到当前系统为 ${OS_NAME}。"
  exit 1
fi

# 2. Swift toolchain check ONLY (zero Python / Node / external runtime dependency)
if ! command -v swift >/dev/null 2>&1; then
  echo "❌ 未检测到 Swift 工具链，请先安装 Xcode Command Line Tools："
  echo "   xcode-select --install"
  exit 1
fi

SWIFT_VER="$(swift --version 2>&1 | head -n 1)"
HOST_ARCH="$(uname -m 2>/dev/null || echo unknown)"

echo "✓ 环境检查通过："
echo "  - os:     ${OS_NAME} (${HOST_ARCH})"
echo "  - swift:  $(command -v swift) (${SWIFT_VER})"
echo "  - target: ${TARGET_DIR}"

if command -v git >/dev/null 2>&1; then
  echo "  - git:    $(command -v git) ($(git --version 2>&1 | head -n 1))"
else
  echo "  - git:    未检测到 git（普通对话可用；代码库打包与四槽位 git 模式需先运行 xcode-select --install）"
fi

if [[ ! -d "/Applications/Gemini.app" && ! -d "${HOME}/Applications/Gemini.app" ]]; then
  echo "  - warn:   未在 /Applications 或 ~/Applications 检测到 Gemini.app（请前往 https://gemini.google/desktop 安装并登录）"
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "✓ 预检模式 (--check) 完成，未编译或写入目标目录。"
  exit 0
fi

# 3. Build pure Swift 6 release binary & stage ./bin/gdd inside the repo
echo ""
echo "正在编译纯原生 Swift 6 单二进制核心 (swift build -c release)..."
(cd "${SCRIPT_DIR}" && swift build -c release)

BUILD_BIN=""
BIN_DIR="$(cd "${SCRIPT_DIR}" && swift build -c release --show-bin-path 2>/dev/null | tail -n 1 || true)"
for candidate in \
  "${BIN_DIR}/gdd" \
  "${SCRIPT_DIR}/.build/release/gdd" \
  "${SCRIPT_DIR}/.build/out/Products/Release/gdd"; do
  if [[ -n "${candidate}" && -x "${candidate}" ]]; then
    BUILD_BIN="${candidate}"
    break
  fi
done

if [[ -z "${BUILD_BIN}" ]]; then
  echo "❌ 编译完成但未找到可执行产物 gdd（已检查 ${BIN_DIR:-.build/release}）"
  exit 1
fi

mkdir -p "${SCRIPT_DIR}/bin"
cp "${BUILD_BIN}" "${SCRIPT_DIR}/bin/gdd"
chmod +x "${SCRIPT_DIR}/bin/gdd"
echo "✓ 已生成原生单二进制: ${SCRIPT_DIR}/bin/gdd"

# 4. Atomically stage and deploy pure-Swift plugin bundle (zero scripts/ or external runtimes)
mkdir -p "${HOME}/.gemini/config/plugins"
RESOLVED_TARGET="${TARGET_DIR}"
if [[ -e "${TARGET_DIR}" ]]; then
  RESOLVED_TARGET="$(cd -P "${TARGET_DIR}" && pwd)"
fi

if [[ "${SCRIPT_DIR}" != "${RESOLVED_TARGET}" ]]; then
  STAGE_DIR="$(mktemp -d "${HOME}/.gemini/config/plugins/.gemini-desktop-dispatch.stage.XXXXXX")"
  trap 'rm -rf "${STAGE_DIR}"' EXIT

  mkdir -p "${STAGE_DIR}/bin"
  cp "${SCRIPT_DIR}/bin/gdd" "${STAGE_DIR}/bin/gdd"

  cp -R "${SCRIPT_DIR}/assets" "${STAGE_DIR}/"
  cp -R "${SCRIPT_DIR}/rules" "${STAGE_DIR}/"
  cp -R "${SCRIPT_DIR}/skills" "${STAGE_DIR}/"
  cp "${SCRIPT_DIR}/plugin.json" "${SCRIPT_DIR}/mcp_config.json" "${SCRIPT_DIR}/README.md" "${STAGE_DIR}/"
  if [[ -f "${SCRIPT_DIR}/LICENSE" ]]; then
    cp "${SCRIPT_DIR}/LICENSE" "${STAGE_DIR}/"
  fi

  find "${STAGE_DIR}" -name '.DS_Store' -delete 2>/dev/null || true

  rm -rf "${TARGET_DIR}"
  mv "${STAGE_DIR}" "${TARGET_DIR}"
  trap - EXIT
fi

chmod +x "${TARGET_DIR}/bin/gdd"

echo "✓ 插件已安装至: ${TARGET_DIR}"
echo "  - 纯原生单二进制: ${TARGET_DIR}/bin/gdd"
echo "  - 沙盒技能与指南: ${TARGET_DIR}/assets/gemini-app-skills/"

# 5. Run 30-second non-interactive setup wizard (falling back gracefully to doctor --list-folders)
echo ""
echo "正在执行原生环境初始化自检 (gdd setup --non-interactive)..."
if "${TARGET_DIR}/bin/gdd" setup --non-interactive; then
  echo ""
  echo "🎉 v${VERSION} 安装与初始化自检全部通过！"
else
  echo ""
  echo "⚠️  gdd setup --non-interactive 提示未完全就绪，回退执行 gdd doctor --list-folders 诊断..."
  if "${TARGET_DIR}/bin/gdd" doctor --list-folders; then
    echo ""
    echo "✓ 桌面端基础连通正常（部分可选槽位可能尚未授权）。"
  else
    echo ""
    echo "⚠️  插件已安装完成，但桌面端连通自检提示异常。"
    echo "   请检查：① Gemini.app 是否已登录；②『系统设置 → 隐私与安全性 → 辅助功能』是否已勾选终端与 Antigravity。"
    echo "   修复后可运行：\"${TARGET_DIR}/bin/gdd\" setup"
    exit 1
  fi
fi

echo ""
echo "下一步建议："
echo "  - 30 秒交互向导（辅助功能 / 4 槽位核对 / 选档）：\"${TARGET_DIR}/bin/gdd\" setup"
echo "  - 随时切换零代码路由档位（默认 balanced）：        \"${TARGET_DIR}/bin/gdd\" profile balanced|power|fast"
echo "  - 1–3 ms 极速总览状态检查：                       \"${TARGET_DIR}/bin/gdd\" inspect summary"
echo "  - 打开 Antigravity 新建对话，直接输入 @g 开始派单。"
