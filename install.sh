#!/usr/bin/env bash
set -euo pipefail

VERSION="5.8.1"
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="${HOME}/.gemini/config/plugins/gemini-desktop-dispatch"
DRY_RUN=0
PREBUILT_ONLY=0
UPGRADE_MODE=0

for arg in "$@"; do
  case "${arg}" in
    --check)
      DRY_RUN=1
      ;;
    --prebuilt)
      PREBUILT_ONLY=1
      ;;
    --upgrade)
      UPGRADE_MODE=1
      ;;
    -h|--help)
      echo "Usage: ./install.sh [--check] [--prebuilt] [--upgrade]"
      echo "  --check     Validate prerequisites without building or deploying."
      echo "  --prebuilt  Install bundled ./bin/gdd directly without invoking swift build."
      echo "  --upgrade   Upgrade mode: complete daemon rollover even if ad-hoc TCC resets ax_trusted."
      exit 0
      ;;
    *)
      echo "❌ 未知参数: ${arg}（仅支持 --check / --prebuilt / --upgrade / --help）" >&2
      exit 1
      ;;
  esac
done

echo "========================================================"
echo "  桌面 Gemini 并行派单插件 (gemini-desktop-dispatch v${VERSION})"
echo "  Apple Silicon macOS 15+ 高性能轻量原生插件 (./bin/gdd)"
echo "========================================================"

# 1. OS, macOS 15+, and native Apple Silicon arm64 check
OS_NAME="$(uname -s 2>/dev/null || echo Unknown)"
if [[ "${OS_NAME}" != "Darwin" ]]; then
  echo ""
  echo "❌ gemini-desktop-dispatch v${VERSION} 仅支持 macOS 15+（Apple Silicon arm64，官方 Gemini.app 系统要求），检测到当前系统为 ${OS_NAME}。" >&2
  exit 1
fi

MACOS_VER="$(sw_vers -productVersion 2>/dev/null || echo 0.0)"
MACOS_MAJOR="${MACOS_VER%%.*}"
if [[ ! "${MACOS_MAJOR}" =~ ^[0-9]+$ ]] || [[ "${MACOS_MAJOR}" -lt 15 ]]; then
  echo ""
  echo "❌ gemini-desktop-dispatch v${VERSION} 要求 macOS 15+（官方 Gemini.app 最低系统版本为 15.0），检测到当前系统为 macOS ${MACOS_VER}。" >&2
  exit 1
fi

HOST_ARCH="$(uname -m 2>/dev/null || echo unknown)"
if [[ "${HOST_ARCH}" != "arm64" ]]; then
  ARM64_CAP="$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)"
  echo ""
  if [[ "${ARM64_CAP}" == "1" ]]; then
    echo "❌ 检测到当前终端运行在 Apple Silicon 的 Rosetta 2 (${HOST_ARCH}) 转译模式下，直接安装会编译出错误的 x86_64 守护进程。" >&2
    echo "   请切回原生 arm64 终端，或执行原生架构命令：arch -arm64 ./install.sh" >&2
  else
    echo "❌ gemini-desktop-dispatch v${VERSION} 不支持 Intel (${HOST_ARCH}) 机型：官方桌面端 Gemini.app 为纯 Apple Silicon (arm64) 应用（要求 macOS 15+）。" >&2
  fi
  exit 1
fi

# 2. Auto-detect prebuilt release archive vs source checkout
USE_PREBUILT=0
if [[ "${PREBUILT_ONLY}" -eq 1 ]]; then
  if [[ ! -x "${SCRIPT_DIR}/bin/gdd" ]]; then
    echo "❌ 指定了 --prebuilt，但未找到可执行文件：${SCRIPT_DIR}/bin/gdd" >&2
    exit 1
  fi
  USE_PREBUILT=1
elif [[ ! -f "${SCRIPT_DIR}/Package.swift" && -x "${SCRIPT_DIR}/bin/gdd" ]]; then
  USE_PREBUILT=1
fi

if [[ "${USE_PREBUILT}" -eq 0 ]]; then
  if ! command -v swift >/dev/null 2>&1; then
    echo "❌ 未检测到 Swift 工具链，且当前目录不含预编译 ./bin/gdd。请先运行：xcode-select --install" >&2
    exit 1
  fi
  SWIFT_VER="$(swift --version 2>&1 | head -n 1)"
  echo "✓ 环境检查通过（源码编译模式）："
  echo "  - os:     ${OS_NAME} ${MACOS_VER} (${HOST_ARCH})"
  echo "  - swift:  $(command -v swift) (${SWIFT_VER})"
  echo "  - target: ${TARGET_DIR}"
else
  echo "✓ 环境检查通过（预编译直装模式，免 Xcode/Swift 编译）："
  echo "  - os:     ${OS_NAME} ${MACOS_VER} (${HOST_ARCH})"
  echo "  - binary: ${SCRIPT_DIR}/bin/gdd"
  echo "  - target: ${TARGET_DIR}"
fi

if command -v git >/dev/null 2>&1; then
  echo "  - git:    $(command -v git) ($(git --version 2>&1 | head -n 1))"
else
  echo "  - git:    未检测到 git（普通对话可用；代码库 6 槽位隔离需 xcode-select --install）"
fi

if [[ ! -d "/Applications/Gemini.app" && ! -d "${HOME}/Applications/Gemini.app" ]]; then
  echo "  - warn:   未在 /Applications 或 ~/Applications 检测到 Gemini.app（请前往 https://gemini.google/desktop 安装并登录）"
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "✓ 预检模式 (--check) 完成，未编译或写入目标目录。"
  exit 0
fi

# 3. Build or reuse prebuilt single binary
if [[ "${USE_PREBUILT}" -eq 0 ]]; then
  echo ""
  echo "正在编译高性能 macOS 原生核心 (swift build -c release)..."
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
    echo "❌ 编译完成但未找到可执行产物 gdd（已检查 ${BIN_DIR:-.build/release}）" >&2
    exit 1
  fi

  mkdir -p "${SCRIPT_DIR}/bin"
  rm -f "${SCRIPT_DIR}/bin/gdd"
  cp "${BUILD_BIN}" "${SCRIPT_DIR}/bin/gdd"
  chmod 0755 "${SCRIPT_DIR}/bin/gdd"
  echo "✓ 已生成原生单二进制: ${SCRIPT_DIR}/bin/gdd"
else
  echo ""
  echo "✓ 直接复用发布包内预编译单二进制: ${SCRIPT_DIR}/bin/gdd"
fi

# Strip macOS quarantine attribute if present (downloaded release archives)
if command -v xattr >/dev/null 2>&1; then
  xattr -d com.apple.quarantine "${SCRIPT_DIR}/bin/gdd" 2>/dev/null || true
fi

# 4. Capture pre-upgrade resident daemon & virtual stage state BEFORE replacing CANONICAL_APP or running Step 5 self-tests
mkdir -p "${HOME}/.gemini/config/plugins"
RESOLVED_TARGET="${TARGET_DIR}"
if [[ -e "${TARGET_DIR}" ]]; then
  RESOLVED_TARGET="$(cd -P "${TARGET_DIR}" && pwd)"
fi

USER_APPS_DIR="${HOME}/Applications"
CANONICAL_APP="${USER_APPS_DIR}/gdd.app"
CANONICAL_BIN="${CANONICAL_APP}/Contents/MacOS/gdd"

PROBE_BIN="${SCRIPT_DIR}/bin/gdd"
if [[ -x "${CANONICAL_BIN}" ]]; then
  PROBE_BIN="${CANONICAL_BIN}"
fi
DAEMON_STATUS_JSON="$("${PROBE_BIN}" daemon status --json 2>/dev/null || true)"
UNIFIED_DAEMON_RUNNING="false"
OLD_DAEMON_PID=""
if [[ -n "${DAEMON_STATUS_JSON}" ]]; then
  if [[ -x "/usr/bin/plutil" ]]; then
    UNIFIED_DAEMON_RUNNING="$(printf '%s' "${DAEMON_STATUS_JSON}" | /usr/bin/plutil -extract ok raw - 2>/dev/null || echo "false")"
    OLD_DAEMON_PID="$(printf '%s' "${DAEMON_STATUS_JSON}" | /usr/bin/plutil -extract pid raw - 2>/dev/null || echo "")"
  fi
  if [[ "${UNIFIED_DAEMON_RUNNING}" != "true" && "${UNIFIED_DAEMON_RUNNING}" != "1" ]]; then
    if printf '%s' "${DAEMON_STATUS_JSON}" | grep -Eq '"ok"[[:space:]]*:[[:space:]]*true'; then
      UNIFIED_DAEMON_RUNNING="true"
    fi
  fi
fi

STAGE_MODE_ACTIVE=""
STAGE_PREF_BACKEND=""
STAGE_WAS_ENABLED="false"
if [[ "${UNIFIED_DAEMON_RUNNING}" == "true" || "${UNIFIED_DAEMON_RUNNING}" == "1" ]]; then
  STAGE_STATUS_JSON="$("${PROBE_BIN}" stage status --json 2>/dev/null || true)"
  if [[ -n "${STAGE_STATUS_JSON}" ]] && [[ -x "/usr/bin/plutil" ]]; then
    STAGE_MODE_ACTIVE="$(printf '%s' "${STAGE_STATUS_JSON}" \
      | /usr/bin/plutil -extract status.activeMode raw - 2>/dev/null || echo "")"
    STAGE_PREF_BACKEND="$(printf '%s' "${STAGE_STATUS_JSON}" \
      | /usr/bin/plutil -extract status.stagePrefs.backend raw - 2>/dev/null || echo "")"
  fi
  if [[ -n "${STAGE_PREF_BACKEND}" && "${STAGE_PREF_BACKEND}" != "none" ]]; then
    STAGE_WAS_ENABLED="true"
  elif [[ "${STAGE_MODE_ACTIVE}" == "virtual_stage" || "${STAGE_MODE_ACTIVE}" == "headless_dormant" ]]; then
    STAGE_WAS_ENABLED="true"
  fi
fi

# Package ONE canonical signed LSUIElement app bundle at ~/Applications/gdd.app
# so LaunchAgent, MCP, and CLI all share a single binary (zero duplicate copies).
# With a local Apple Development certificate, macOS TCC trust stays bound across rebuilds;
# ad-hoc signatures (--sign -) change CDHash on rebuild and may require toggling TCC once.
mkdir -p "${USER_APPS_DIR}"
APP_STAGE="${USER_APPS_DIR}/.gdd.app.stage.$$"
APP_PREV="${USER_APPS_DIR}/.gdd.app.prev.$$"
rm -rf "${APP_STAGE}" "${APP_PREV}"
cleanup_canonical_app() {
  rm -rf "${APP_STAGE}"
  if [[ ( -e "${APP_PREV}" || -L "${APP_PREV}" ) && ! -e "${CANONICAL_APP}" && ! -L "${CANONICAL_APP}" ]]; then
    mv "${APP_PREV}" "${CANONICAL_APP}" 2>/dev/null || true
  fi
}
trap cleanup_canonical_app EXIT

mkdir -p "${APP_STAGE}/Contents/MacOS"
cp "${SCRIPT_DIR}/bin/gdd" "${APP_STAGE}/Contents/MacOS/gdd"
chmod 0755 "${APP_STAGE}/Contents/MacOS/gdd"
cat > "${APP_STAGE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>gdd</string>
  <key>CFBundleExecutable</key>
  <string>gdd</string>
  <key>CFBundleIdentifier</key>
  <string>com.gdd.cli</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>gdd</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
EOF
if command -v xattr >/dev/null 2>&1; then
  xattr -dr com.apple.quarantine "${APP_STAGE}" 2>/dev/null || true
fi
SIGN_ID="${GDD_CODESIGN_IDENTITY:-}"
if [[ -z "${SIGN_ID}" ]] && command -v security >/dev/null 2>&1; then
  CODESIGN_IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  SIGN_ID="$(printf '%s\n' "${CODESIGN_IDENTITIES}" | { grep -i "Apple Development:.*$(whoami)" || true; } | head -n 1 | awk '{print $2}')"
  if [[ -z "${SIGN_ID}" ]]; then
    SIGN_ID="$(printf '%s\n' "${CODESIGN_IDENTITIES}" | { grep -i "Apple Development:" || true; } | head -n 1 | awk '{print $2}')"
  fi
fi
SIGNED_WITH_DEV_CERT=0
if [[ -n "${SIGN_ID}" ]] && command -v codesign >/dev/null 2>&1; then
  if codesign --force --sign "${SIGN_ID}" "${APP_STAGE}" >/dev/null 2>&1; then
    SIGNED_WITH_DEV_CERT=1
    echo "✓ 已使用本机开发者证书稳定签名 gdd.app (identifier=com.gdd.cli)，后续重编免重授权限"
  else
    codesign --force --sign - "${APP_STAGE}" >/dev/null 2>&1 || true
  fi
elif command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - "${APP_STAGE}" >/dev/null 2>&1 || true
fi
if [[ "${SIGNED_WITH_DEV_CERT}" -eq 0 ]]; then
  echo "ℹ️  未检测到本机 Apple Development 证书，已使用临时签名 (codesign --sign -) 打包 ~/Applications/gdd.app。"
  echo "   提示：临时签名升级重编后二进制哈希会变化；若升级后 gdd doctor 显示 ax_trusted: false，请在『系统设置 → 隐私与安全性 → 辅助功能』中将 ~/Applications/gdd.app 先移除再重新添加（或关闭开关再重开）。"
fi
if [[ -e "${CANONICAL_APP}" || -L "${CANONICAL_APP}" ]]; then
  mv "${CANONICAL_APP}" "${APP_PREV}"
fi
mv "${APP_STAGE}" "${CANONICAL_APP}"
rm -rf "${APP_PREV}"
trap - EXIT

if [[ "${SCRIPT_DIR}" != "${RESOLVED_TARGET}" ]]; then
  STAGE_DIR="$(mktemp -d "${HOME}/.gemini/config/plugins/.gemini-desktop-dispatch.stage.XXXXXX")"
  BACKUP_DIR=""
  cleanup_deploy() {
    rm -rf "${STAGE_DIR}"
    if [[ -n "${BACKUP_DIR}" && -d "${BACKUP_DIR}" && ! -e "${TARGET_DIR}" ]]; then
      mv "${BACKUP_DIR}" "${TARGET_DIR}" 2>/dev/null || true
    fi
  }
  trap cleanup_deploy EXIT

  mkdir -p "${STAGE_DIR}/bin"
  ln -s "${CANONICAL_BIN}" "${STAGE_DIR}/bin/gdd"
  cp -R "${SCRIPT_DIR}/assets" "${STAGE_DIR}/"
  cp -R "${SCRIPT_DIR}/rules" "${STAGE_DIR}/"
  cp -R "${SCRIPT_DIR}/skills" "${STAGE_DIR}/"
  if [[ -d "${SCRIPT_DIR}/.agents" ]]; then
    cp -R "${SCRIPT_DIR}/.agents" "${STAGE_DIR}/"
  fi
  cp "${SCRIPT_DIR}/plugin.json" "${SCRIPT_DIR}/mcp_config.json" "${SCRIPT_DIR}/README.md" "${STAGE_DIR}/"
  if [[ -f "${SCRIPT_DIR}/README.zh-CN.md" ]]; then
    cp "${SCRIPT_DIR}/README.zh-CN.md" "${STAGE_DIR}/README.zh-CN.md"
  fi
  if [[ -f "${SCRIPT_DIR}/hooks.json" ]]; then
    cp "${SCRIPT_DIR}/hooks.json" "${STAGE_DIR}/hooks.json"
  fi
  if [[ -f "${SCRIPT_DIR}/LICENSE" ]]; then
    cp "${SCRIPT_DIR}/LICENSE" "${STAGE_DIR}/"
  fi

  find "${STAGE_DIR}" -name '.DS_Store' -delete 2>/dev/null || true
  if command -v xattr >/dev/null 2>&1; then
    xattr -dr com.apple.quarantine "${STAGE_DIR}" 2>/dev/null || true
  fi

  if [[ -e "${TARGET_DIR}" ]]; then
    BACKUP_DIR="${HOME}/.gemini/config/plugins/.gemini-desktop-dispatch.prev.$$"
    rm -rf "${BACKUP_DIR}"
    mv "${TARGET_DIR}" "${BACKUP_DIR}"
  fi
  mv "${STAGE_DIR}" "${TARGET_DIR}"
  if [[ -n "${BACKUP_DIR}" && -d "${BACKUP_DIR}" ]]; then
    rm -rf "${BACKUP_DIR}"
  fi
  BACKUP_DIR=""
  trap - EXIT
else
  mkdir -p "${TARGET_DIR}/bin"
  rm -f "${TARGET_DIR}/bin/gdd"
  ln -s "${CANONICAL_BIN}" "${TARGET_DIR}/bin/gdd"
fi

chmod 0755 "${CANONICAL_BIN}"

echo "✓ 插件已安装至: ${TARGET_DIR}"
echo "  - 唯一原生应用包: ${CANONICAL_APP}"
echo "  - 命令入口软链:   ${TARGET_DIR}/bin/gdd -> ${CANONICAL_BIN}"
echo "  - 生命周期钩子:   ${TARGET_DIR}/hooks.json"
echo "  - 沙盒技能与指南: ${TARGET_DIR}/assets/gemini-app-skills/"

# 4b. Auto-sync Codex skill symlink if ~/.codex exists (never deletes non-symlink user directories)
CODEX_HOME="${HOME}/.codex"
CODEX_SKILL_SRC="${TARGET_DIR}/skills/gemini-desktop-dispatch"
CODEX_SKILL_LINK="${CODEX_HOME}/skills/gemini-desktop-dispatch"
CODEX_SYNC_SUMMARY="未检测到 ${CODEX_HOME}（仅部署 Antigravity 端）"

if [[ -d "${CODEX_HOME}" ]]; then
  mkdir -p "${CODEX_HOME}/skills"
  if [[ -L "${CODEX_SKILL_LINK}" ]]; then
    rm -f "${CODEX_SKILL_LINK}"
    ln -s "${CODEX_SKILL_SRC}" "${CODEX_SKILL_LINK}"
    CODEX_SYNC_SUMMARY="已刷新软链 ${CODEX_SKILL_LINK} -> ${CODEX_SKILL_SRC}"
    echo "✓ Codex 技能软链已刷新: ${CODEX_SKILL_LINK} -> ${CODEX_SKILL_SRC}"
  elif [[ ! -e "${CODEX_SKILL_LINK}" ]]; then
    ln -s "${CODEX_SKILL_SRC}" "${CODEX_SKILL_LINK}"
    CODEX_SYNC_SUMMARY="已创建软链 ${CODEX_SKILL_LINK} -> ${CODEX_SKILL_SRC}"
    echo "✓ Codex 技能软链已创建: ${CODEX_SKILL_LINK} -> ${CODEX_SKILL_SRC}"
  else
    CODEX_SYNC_SUMMARY="已跳过（${CODEX_SKILL_LINK} 为用户自建非软链目录/文件，绝不覆盖）"
    echo "⚠️  检测到 ${CODEX_SKILL_LINK} 已存在且非软链，为保护用户自建目录已跳过覆盖。"
  fi
fi

echo ""
echo "双端同步摘要 (Antigravity + Codex)："
echo "  - Antigravity 插件端: ${TARGET_DIR} (已同步二进制 + hooks.json + SKILL.md)"
echo "  - Codex 技能端:       ${CODEX_SYNC_SUMMARY}"

# 5. Run self-test + non-interactive setup wizard
echo ""
echo "正在执行原生自检与环境初始化 (gdd doctor --self-test & gdd setup --non-interactive)..."
"${TARGET_DIR}/bin/gdd" doctor --self-test || true
echo ""
SETUP_OUT=""
if SETUP_OUT="$("${TARGET_DIR}/bin/gdd" setup --non-interactive 2>&1)"; then
  printf '%s\n' "${SETUP_OUT}"
  echo ""
  echo "🎉 v${VERSION} 安装与基础连通自检全部通过！"
  if printf '%s\n' "${SETUP_OUT}" | grep -Eq '0/6 authorized'; then
    echo "⚠️  当前已授权槽位为 0/6：首次执行槽位任务前，请打开 Gemini.app 切到『任务（Task）』模式，点击输入框下方『文件夹 → 添加新文件夹』逐个添加 ~/gemini-slots/slot-1 至 slot-6。"
  fi
else
  printf '%s\n' "${SETUP_OUT}"
  echo ""
  echo "⚠️  gdd setup --non-interactive 提示未完全就绪，回退执行 gdd doctor 诊断..."
  if "${TARGET_DIR}/bin/gdd" doctor; then
    echo ""
    echo "✓ 桌面端已安装且辅助功能权限已就绪（当前 Gemini.app 未在后台运行，首次派单将自动拉起；请确认已在 Gemini.app 任务模式授权 ~/gemini-slots/slot-1..6）。"
  else
    DOCTOR_JSON="$("${TARGET_DIR}/bin/gdd" doctor --json 2>/dev/null || true)"
    DOC_APP_OK="false"
    DOC_AX_OK="true"
    if [[ -n "${DOCTOR_JSON}" && -x "/usr/bin/plutil" ]]; then
      DOC_APP_OK="$(printf '%s' "${DOCTOR_JSON}" \
        | /usr/bin/plutil -extract app_installed raw - 2>/dev/null || echo "false")"
      DOC_AX_OK="$(printf '%s' "${DOCTOR_JSON}" \
        | /usr/bin/plutil -extract ax_trusted raw - 2>/dev/null || echo "true")"
    else
      if printf '%s' "${DOCTOR_JSON}" | grep -Eq '"app_installed"[[:space:]]*:[[:space:]]*true'; then
        DOC_APP_OK="true"
      fi
      if printf '%s' "${DOCTOR_JSON}" | grep -Eq '"ax_trusted"[[:space:]]*:[[:space:]]*false'; then
        DOC_AX_OK="false"
      fi
    fi
    UPGRADE_APP_READY=0
    if [[ "${DOC_APP_OK}" == "true" || "${DOC_APP_OK}" == "1" ]]; then
      if [[ "${DOC_AX_OK}" == "false" || "${DOC_AX_OK}" == "0" ]]; then
        UPGRADE_APP_READY=1
      fi
    fi
    if [[ "${UPGRADE_MODE}" -eq 1 && "${UPGRADE_APP_READY}" -eq 1 ]]; then
      echo ""
      UPG_MSG="应用已更新完成，如遇临时签名变化请在系统设置中重新勾选 gdd 辅助功能权限"
      echo "⚠️  ${UPG_MSG}"
    else
      echo ""
      echo "⚠️  插件已安装完成，但桌面端连通或系统权限自检未通过。"
      echo "   请检查：① Gemini.app 是否已安装并登录；"
      AX_TIP_A="②『系统设置 → 隐私与安全性 → 辅助功能』首要必授常驻应用"
      AX_TIP_B="~/Applications/gdd.app（点 + 号按 Cmd+Shift+G 添加并开启；"
      AX_TIP_C="若曾用临时签名升级重编，请先移除再重加或关开一次开关刷新 TCC）；"
      echo "          ${AX_TIP_A} ${AX_TIP_B}${AX_TIP_C}"
      IM_TIP_A="③ macOS 26 / 27 下若虚拟舞台光标空气墙降级为 nsevent_fallback，"
      IM_TIP_B="请同步在『隐私与安全性 → 输入监控』中勾选 ~/Applications/gdd.app。"
      echo "          ${IM_TIP_A}${IM_TIP_B}"
      echo "   修复后可运行：\"${TARGET_DIR}/bin/gdd\" setup"
      exit 1
    fi
  fi
fi

# 6. Coordinate resident unified `gdd daemon` (`gdd.sock`) rollover (zero Python dependency)
CURRENT_UID="$(id -u)"

LOADED_DAEMON_LABEL=""
for plist_candidate in "${HOME}/Library/LaunchAgents/"*gdd*daemon*.plist; do
  [[ -f "${plist_candidate}" ]] || continue
  CANDIDATE_LABEL="$(/usr/bin/plutil -extract Label raw "${plist_candidate}" 2>/dev/null || true)"
  if [[ -n "${CANDIDATE_LABEL}" ]]; then
    if [[ -z "${LOADED_DAEMON_LABEL}" ]] && launchctl print "gui/${CURRENT_UID}/${CANDIDATE_LABEL}" >/dev/null 2>&1; then
      LOADED_DAEMON_LABEL="${CANDIDATE_LABEL}"
    fi
  fi
done

DEFERRED_IN_FLIGHT_UPGRADE="false"
if [[ "${UNIFIED_DAEMON_RUNNING}" == "true" || "${UNIFIED_DAEMON_RUNNING}" == "1" ]]; then
  echo ""
  SUMMARY_JSON="$("${TARGET_DIR}/bin/gdd" inspect summary --json 2>/dev/null || true)"
  COUNT_RUNNING="$(printf '%s' "${SUMMARY_JSON}" | /usr/bin/plutil -extract counts.running raw - 2>/dev/null || echo "unknown")"
  COUNT_APPROVAL="$(printf '%s' "${SUMMARY_JSON}" | /usr/bin/plutil -extract counts.needs_approval raw - 2>/dev/null || echo "unknown")"
  COUNT_QUEUED="$(printf '%s' "${SUMMARY_JSON}" | /usr/bin/plutil -extract counts.queued raw - 2>/dev/null || echo "unknown")"

  if [[ -n "${LOADED_DAEMON_LABEL}" ]]; then
    ROLLED_OVER="false"
    NEW_PID=""
    for attempt in 0 1 2 3 4 5 6 7 8 9 10 11 12; do
      if [[ "${attempt}" -gt 0 ]]; then
        sleep 0.5
      fi
      NEW_DAEMON_JSON="$("${TARGET_DIR}/bin/gdd" daemon status --json 2>/dev/null || true)"
      NEW_PID="$(printf '%s' "${NEW_DAEMON_JSON}" | /usr/bin/plutil -extract pid raw - 2>/dev/null || echo "")"
      if [[ -n "${NEW_PID}" && -n "${OLD_DAEMON_PID}" && "${NEW_PID}" != "${OLD_DAEMON_PID}" ]]; then
        ROLLED_OVER="true"
        break
      fi
    done
    if [[ "${ROLLED_OVER}" == "true" ]]; then
      echo "✓ 常驻单引擎 gdd daemon 已通过 drainingForUpgrade 自动排空并由 LaunchAgent (${LOADED_DAEMON_LABEL}) 拉起新版进程 (PID=${NEW_PID})。"
    elif [[ "${COUNT_RUNNING}" == "0" && "${COUNT_APPROVAL}" == "0" && "${COUNT_QUEUED}" == "0" ]]; then
      "${TARGET_DIR}/bin/gdd" daemon stop >/dev/null 2>&1 || true
      launchctl kickstart -k "gui/${CURRENT_UID}/${LOADED_DAEMON_LABEL}" >/dev/null 2>&1 \
        || launchctl kickstart "gui/${CURRENT_UID}/${LOADED_DAEMON_LABEL}" >/dev/null 2>&1 \
        || true
      echo "✓ 检测到系统空闲，已通过 LaunchAgent (${LOADED_DAEMON_LABEL}) 平滑重启单引擎 gdd daemon。"
    else
      DEFERRED_IN_FLIGHT_UPGRADE="true"
      echo "ℹ️  单引擎 gdd daemon 正在运行在途任务 (running=${COUNT_RUNNING}, needs_approval=${COUNT_APPROVAL}, queued=${COUNT_QUEUED})，将由内置 5 秒升级监视器在排空原子操作后无感交接。"
    fi
  else
    CUR_DAEMON_JSON="$("${TARGET_DIR}/bin/gdd" daemon status --json 2>/dev/null || true)"
    CUR_PID="$(printf '%s' "${CUR_DAEMON_JSON}" | /usr/bin/plutil -extract pid raw - 2>/dev/null || echo "")"
    if [[ -n "${CUR_PID}" && -n "${OLD_DAEMON_PID}" && "${CUR_PID}" != "${OLD_DAEMON_PID}" ]]; then
      echo "✓ 旧版按需守护进程已自动排空退场，新版单引擎 gdd.app (PID=${CUR_PID}) 已就绪。"
    elif [[ "${COUNT_RUNNING}" == "0" && "${COUNT_APPROVAL}" == "0" && "${COUNT_QUEUED}" == "0" ]]; then
      "${TARGET_DIR}/bin/gdd" daemon stop >/dev/null 2>&1 || true
      echo "✓ 检测到系统空闲，已优雅停机旧版按需守护进程；下次请求将自动按需拉起新版 gdd.app。"
    else
      DEFERRED_IN_FLIGHT_UPGRADE="true"
      echo "ℹ️  按需单引擎 gdd daemon 正在处理在途任务 (running=${COUNT_RUNNING}, needs_approval=${COUNT_APPROVAL}, queued=${COUNT_QUEUED})，内置 5 秒升级监视器将在原子操作排空后自动退场并由客户端无感重连拉起新版。"
    fi
  fi
fi

if [[ "${STAGE_WAS_ENABLED}" == "true" && "${DEFERRED_IN_FLIGHT_UPGRADE}" != "true" ]]; then
  POST_STAGE_JSON="$("${TARGET_DIR}/bin/gdd" stage on --json 2>/dev/null || true)"
  POST_STAGE_OK="false"
  POST_STAGE_MODE=""
  POST_STAGE_HEADLESS=""
  POST_STAGE_DEGRADED=""
  if [[ -n "${POST_STAGE_JSON}" && -x "/usr/bin/plutil" ]]; then
    POST_STAGE_OK="$(printf '%s' "${POST_STAGE_JSON}" \
      | /usr/bin/plutil -extract ok raw - 2>/dev/null || echo "false")"
    POST_STAGE_MODE="$(printf '%s' "${POST_STAGE_JSON}" \
      | /usr/bin/plutil -extract status.activeMode raw - 2>/dev/null || echo "")"
    POST_STAGE_HEADLESS="$(printf '%s' "${POST_STAGE_JSON}" \
      | /usr/bin/plutil -extract status.isHeadless raw - 2>/dev/null || echo "")"
    POST_STAGE_DEGRADED="$(printf '%s' "${POST_STAGE_JSON}" \
      | /usr/bin/plutil -extract status.degradedReason raw - 2>/dev/null || echo "")"
  fi
  if [[ "${POST_STAGE_MODE}" == "virtual_stage" ]]; then
    echo "✓ 已由新版单引擎 gdd daemon 自动恢复并接管虚拟舞台服务 (virtual_stage)。"
  elif [[ "${POST_STAGE_MODE}" == "headless_dormant" ]] \
    || [[ "${POST_STAGE_DEGRADED}" == "headless_dormant" ]] \
    || [[ ( "${POST_STAGE_OK}" == "true" || "${POST_STAGE_OK}" == "1" ) \
      && ( "${POST_STAGE_HEADLESS}" == "true" || "${POST_STAGE_HEADLESS}" == "1" ) ]]; then
    echo "✓ 已由新版单引擎 gdd daemon 恢复虚拟舞台偏好（当前处于无头静默 0 屏待机，将按需挂载画布）。"
  elif [[ "${POST_STAGE_OK}" == "true" || "${POST_STAGE_OK}" == "1" ]]; then
    echo "✓ 已由新版单引擎 gdd daemon 同步虚拟舞台偏好 (mode=${POST_STAGE_MODE:-keep_behind})。"
  else
    echo "⚠️  新版 gdd daemon 暂未激活虚拟舞台（若刚用临时签名升级，重授辅助功能权限后将自动生效）。"
  fi
fi

if [[ "${UPGRADE_MODE}" -eq 0 && -e "${SCRIPT_DIR}/.git" && ! -L "${SCRIPT_DIR}/.git" ]]; then
  "${TARGET_DIR}/bin/gdd" update --set-source "${SCRIPT_DIR}" --if-unset >/dev/null 2>&1 || true
fi

echo ""
echo "下一步建议："
echo "  - 重启 Antigravity（Cmd+Q 后重新打开）以加载新版二进制与 hooks.json 生命周期钩子"
echo "  - 交互向导（辅助功能 / 6 槽位核对 / 选档）：       \"${TARGET_DIR}/bin/gdd\" setup"
echo "  - 随时切换零代码路由档位（power / balanced / fast）：\"${TARGET_DIR}/bin/gdd\" profile power"
echo "  - SQLite WAL 总览状态检查（~10 ms）：              \"${TARGET_DIR}/bin/gdd\" inspect summary"
