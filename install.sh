#!/usr/bin/env bash
set -euo pipefail

VERSION="4.1.0"
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="${HOME}/.gemini/config/plugins/gemini-desktop-dispatch"
DRY_RUN=0
PREBUILT_ONLY=0

for arg in "$@"; do
  case "${arg}" in
    --check)
      DRY_RUN=1
      ;;
    --prebuilt)
      PREBUILT_ONLY=1
      ;;
    -h|--help)
      echo "Usage: ./install.sh [--check] [--prebuilt]"
      echo "  --check     Validate prerequisites without building or deploying."
      echo "  --prebuilt  Install bundled ./bin/gdd directly without invoking swift build."
      exit 0
      ;;
    *)
      echo "❌ 未知参数: ${arg}（仅支持 --check / --prebuilt / --help）" >&2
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
HOST_ARCH="$(uname -m 2>/dev/null || echo unknown)"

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
  echo "  - os:     ${OS_NAME} (${HOST_ARCH})"
  echo "  - swift:  $(command -v swift) (${SWIFT_VER})"
  echo "  - target: ${TARGET_DIR}"
else
  echo "✓ 环境检查通过（预编译直装模式，免 Xcode/Swift 编译）："
  echo "  - os:     ${OS_NAME} (${HOST_ARCH})"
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
    echo "❌ 编译完成但未找到可执行产物 gdd（已检查 ${BIN_DIR:-.build/release}）" >&2
    exit 1
  fi

  mkdir -p "${SCRIPT_DIR}/bin"
  cp "${BUILD_BIN}" "${SCRIPT_DIR}/bin/gdd"
  chmod +x "${SCRIPT_DIR}/bin/gdd"
  echo "✓ 已生成原生单二进制: ${SCRIPT_DIR}/bin/gdd"
else
  echo ""
  echo "✓ 直接复用发布包内预编译单二进制: ${SCRIPT_DIR}/bin/gdd"
fi

# Strip macOS quarantine attribute if present (downloaded release archives)
if command -v xattr >/dev/null 2>&1; then
  xattr -d com.apple.quarantine "${SCRIPT_DIR}/bin/gdd" 2>/dev/null || true
fi

# 4. Stage and deploy pure-Swift plugin bundle with backup-swap rollback
mkdir -p "${HOME}/.gemini/config/plugins"
RESOLVED_TARGET="${TARGET_DIR}"
if [[ -e "${TARGET_DIR}" ]]; then
  RESOLVED_TARGET="$(cd -P "${TARGET_DIR}" && pwd)"
fi

# Package ONE canonical signed LSUIElement app bundle at ~/Applications/gdd.app
# so LaunchAgent, MCP, and CLI all share a single binary (zero duplicate copies) and
# macOS TCC Accessibility trust stays permanently bound to `com.gdd.cli` across rebuilds.
USER_APPS_DIR="${HOME}/Applications"
CANONICAL_APP="${USER_APPS_DIR}/gdd.app"
CANONICAL_BIN="${CANONICAL_APP}/Contents/MacOS/gdd"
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
chmod +x "${APP_STAGE}/Contents/MacOS/gdd"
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
  <string>14.0</string>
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
if [[ -n "${SIGN_ID}" ]] && command -v codesign >/dev/null 2>&1; then
  if codesign --force --sign "${SIGN_ID}" "${APP_STAGE}" >/dev/null 2>&1; then
    echo "✓ 已使用本机开发者证书稳定签名 gdd.app (identifier=com.gdd.cli)，后续重编免重授权限"
  else
    codesign --force --sign - "${APP_STAGE}" >/dev/null 2>&1 || true
  fi
elif command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - "${APP_STAGE}" >/dev/null 2>&1 || true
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
  cp "${SCRIPT_DIR}/plugin.json" "${SCRIPT_DIR}/mcp_config.json" "${SCRIPT_DIR}/README.md" "${STAGE_DIR}/"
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
fi

chmod +x "${CANONICAL_BIN}"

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
if "${TARGET_DIR}/bin/gdd" setup --non-interactive; then
  echo ""
  echo "🎉 v${VERSION} 安装与初始化自检全部通过！"
else
  echo ""
  echo "⚠️  gdd setup --non-interactive 提示未完全就绪，回退执行 gdd doctor 诊断..."
  if "${TARGET_DIR}/bin/gdd" doctor; then
    echo ""
    echo "✓ 桌面端基础连通正常（已授权槽位可立即可用；补授权 slot-5 / slot-6 即可解锁 6 槽并发）。"
  else
    echo ""
    echo "⚠️  插件已安装完成，但桌面端连通自检提示异常。"
    echo "   请检查：① Gemini.app 是否已登录；②『系统设置 → 隐私与安全性 → 辅助功能』是否已勾选终端与 Antigravity。"
    echo "   修复后可运行：\"${TARGET_DIR}/bin/gdd\" setup"
    exit 1
  fi
fi

# 6. Coordinate resident unified `gdd daemon` (`gdd.sock`) and legacy virtual stage daemon (`stage.sock`) transitions (zero Python dependency)
CURRENT_UID="$(id -u)"
DAEMON_STATUS_JSON="$("${TARGET_DIR}/bin/gdd" daemon status --json 2>/dev/null || true)"
UNIFIED_DAEMON_RUNNING="false"
UNIFIED_DAEMON_PID=""
if [[ -n "${DAEMON_STATUS_JSON}" ]]; then
  if [[ -x "/usr/bin/plutil" ]]; then
    UNIFIED_DAEMON_RUNNING="$(printf '%s' "${DAEMON_STATUS_JSON}" | /usr/bin/plutil -extract ok raw - 2>/dev/null || echo "false")"
    UNIFIED_DAEMON_PID="$(printf '%s' "${DAEMON_STATUS_JSON}" | /usr/bin/plutil -extract pid raw - 2>/dev/null || echo "")"
  fi
  if [[ "${UNIFIED_DAEMON_RUNNING}" != "true" && "${UNIFIED_DAEMON_RUNNING}" != "1" ]]; then
    if printf '%s' "${DAEMON_STATUS_JSON}" | grep -Eq '"ok"[[:space:]]*:[[:space:]]*true'; then
      UNIFIED_DAEMON_RUNNING="true"
    fi
  fi
fi

STAGE_STATUS_JSON="$("${TARGET_DIR}/bin/gdd" stage status --json 2>/dev/null || true)"
STAGE_DAEMON_RUNNING="false"
STAGE_MODE_ACTIVE=""
if [[ -n "${STAGE_STATUS_JSON}" ]]; then
  if [[ -x "/usr/bin/plutil" ]]; then
    STAGE_DAEMON_RUNNING="$(printf '%s' "${STAGE_STATUS_JSON}" | /usr/bin/plutil -extract status.daemonRunning raw - 2>/dev/null || echo "false")"
    STAGE_MODE_ACTIVE="$(printf '%s' "${STAGE_STATUS_JSON}" | /usr/bin/plutil -extract status.activeMode raw - 2>/dev/null || echo "")"
  fi
  if [[ "${STAGE_DAEMON_RUNNING}" != "true" && "${STAGE_DAEMON_RUNNING}" != "1" ]]; then
    if printf '%s' "${STAGE_STATUS_JSON}" | grep -Eq '"daemonRunning"[[:space:]]*:[[:space:]]*true'; then
      STAGE_DAEMON_RUNNING="true"
    fi
  fi
fi

LOADED_DAEMON_LABEL=""
for plist_candidate in "${HOME}/Library/LaunchAgents/"*gdd*daemon*.plist; do
  [[ -f "${plist_candidate}" ]] || continue
  CANDIDATE_LABEL="$(/usr/bin/plutil -extract Label raw "${plist_candidate}" 2>/dev/null || true)"
  if [[ -n "${CANDIDATE_LABEL}" ]] && launchctl print "gui/${CURRENT_UID}/${CANDIDATE_LABEL}" >/dev/null 2>&1; then
    LOADED_DAEMON_LABEL="${CANDIDATE_LABEL}"
    break
  fi
done

LOADED_LEGACY_STAGE_LABEL=""
LOADED_LEGACY_STAGE_PLIST=""
for plist_candidate in \
  "${HOME}/Library/LaunchAgents/"*gdd-virtual-stage*.plist \
  "${HOME}/Library/LaunchAgents/"*gdd*stage*.plist; do
  [[ -f "${plist_candidate}" ]] || continue
  CANDIDATE_LABEL="$(/usr/bin/plutil -extract Label raw "${plist_candidate}" 2>/dev/null || true)"
  if [[ -n "${CANDIDATE_LABEL}" ]] && [[ "${CANDIDATE_LABEL}" != "${LOADED_DAEMON_LABEL}" ]] && launchctl print "gui/${CURRENT_UID}/${CANDIDATE_LABEL}" >/dev/null 2>&1; then
    LOADED_LEGACY_STAGE_LABEL="${CANDIDATE_LABEL}"
    LOADED_LEGACY_STAGE_PLIST="${plist_candidate}"
    break
  fi
done

# When unified `gdd daemon` is active or managed by LaunchAgent, retire any loaded legacy `*gdd-virtual-stage*.plist`
# so two LaunchAgents never compete over virtual displays and locks.
if [[ ( "${UNIFIED_DAEMON_RUNNING}" == "true" || "${UNIFIED_DAEMON_RUNNING}" == "1" || -n "${LOADED_DAEMON_LABEL}" ) && -n "${LOADED_LEGACY_STAGE_LABEL}" ]]; then
  launchctl bootout "gui/${CURRENT_UID}" "${LOADED_LEGACY_STAGE_PLIST}" >/dev/null 2>&1 \
    || launchctl bootout "gui/${CURRENT_UID}/${LOADED_LEGACY_STAGE_LABEL}" >/dev/null 2>&1 \
    || true
  echo "✓ 已平滑下线旧版虚拟舞台 LaunchAgent (${LOADED_LEGACY_STAGE_LABEL})，统一由单引擎 gdd daemon 接管。"
  LOADED_LEGACY_STAGE_LABEL=""
fi

if [[ "${UNIFIED_DAEMON_RUNNING}" == "true" || "${UNIFIED_DAEMON_RUNNING}" == "1" || "${STAGE_DAEMON_RUNNING}" == "true" || "${STAGE_DAEMON_RUNNING}" == "1" ]]; then
  echo ""
  SUMMARY_JSON="$("${TARGET_DIR}/bin/gdd" inspect summary --json 2>/dev/null || true)"
  COUNT_RUNNING="$(printf '%s' "${SUMMARY_JSON}" | /usr/bin/plutil -extract counts.running raw - 2>/dev/null || echo "unknown")"
  COUNT_APPROVAL="$(printf '%s' "${SUMMARY_JSON}" | /usr/bin/plutil -extract counts.needs_approval raw - 2>/dev/null || echo "unknown")"
  COUNT_QUEUED="$(printf '%s' "${SUMMARY_JSON}" | /usr/bin/plutil -extract counts.queued raw - 2>/dev/null || echo "unknown")"

  if [[ "${UNIFIED_DAEMON_RUNNING}" == "true" || "${UNIFIED_DAEMON_RUNNING}" == "1" ]]; then
    if [[ -n "${LOADED_DAEMON_LABEL}" ]]; then
      # Unified daemon has a built-in 5s `DaemonUpgradeWatcher` (`drainingForUpgrade`) that drains atomic writes
      # and exits cleanly for `launchd KeepAlive` respawn; wait briefly for natural drain rollover instead of
      # double-restarting via immediate `kickstart -k`.
      ROLLED_OVER="false"
      for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
        sleep 0.5
        NEW_DAEMON_JSON="$("${TARGET_DIR}/bin/gdd" daemon status --json 2>/dev/null || true)"
        NEW_PID="$(printf '%s' "${NEW_DAEMON_JSON}" | /usr/bin/plutil -extract pid raw - 2>/dev/null || echo "")"
        if [[ -n "${NEW_PID}" && "${NEW_PID}" != "${UNIFIED_DAEMON_PID}" ]]; then
          ROLLED_OVER="true"
          break
        fi
      done
      if [[ "${ROLLED_OVER}" == "true" ]]; then
        echo "✓ 常驻单引擎 gdd daemon 已通过 drainingForUpgrade 自动排空并由 LaunchAgent (${LOADED_DAEMON_LABEL}) 拉起新版进程 (PID=${NEW_PID})。"
      elif [[ "${COUNT_RUNNING}" == "0" && "${COUNT_APPROVAL}" == "0" && "${COUNT_QUEUED}" == "0" ]]; then
        "${TARGET_DIR}/bin/gdd" daemon stop >/dev/null 2>&1 || true
        launchctl kickstart "gui/${CURRENT_UID}/${LOADED_DAEMON_LABEL}" >/dev/null 2>&1 || true
        echo "✓ 检测到系统空闲，已通过 LaunchAgent (${LOADED_DAEMON_LABEL}) 平滑重启单引擎 gdd daemon。"
      else
        echo "ℹ️  单引擎 gdd daemon 正在运行在途任务 (running=${COUNT_RUNNING}, needs_approval=${COUNT_APPROVAL}, queued=${COUNT_QUEUED})，将由内置 5 秒升级监视器在排空原子操作后无感交接。"
      fi
    else
      # Unmanaged on-demand `gdd daemon`: let `DaemonUpgradeWatcher` drain cleanly, or stop when idle so next thin-client call auto-bootstraps the new bundle.
      if [[ "${COUNT_RUNNING}" == "0" && "${COUNT_APPROVAL}" == "0" && "${COUNT_QUEUED}" == "0" ]]; then
        "${TARGET_DIR}/bin/gdd" daemon stop >/dev/null 2>&1 || true
        if [[ "${STAGE_MODE_ACTIVE}" == "virtual_stage" ]]; then
          "${TARGET_DIR}/bin/gdd" daemon start --ensure-stage >/dev/null 2>&1 || true
          echo "✓ 检测到系统空闲，已完成常驻单引擎 gdd daemon 及虚拟舞台平滑重启（新版 gdd.app 已生效）。"
        else
          echo "✓ 检测到系统空闲，已优雅停机旧版按需守护进程；下次请求将自动按需拉起新版 gdd.app。"
        fi
      else
        echo "ℹ️  按需单引擎 gdd daemon 正在处理在途任务 (running=${COUNT_RUNNING}, needs_approval=${COUNT_APPROVAL}, queued=${COUNT_QUEUED})，内置 5 秒升级监视器将在原子操作排空后自动退场并由客户端无感重连拉起新版。"
      fi
    fi
  elif [[ "${COUNT_RUNNING}" == "0" && "${COUNT_APPROVAL}" == "0" && "${COUNT_QUEUED}" == "0" ]]; then
    if [[ -n "${LOADED_LEGACY_STAGE_LABEL}" ]]; then
      "${TARGET_DIR}/bin/gdd" stage off >/dev/null 2>&1 || true
      if launchctl kickstart "gui/${CURRENT_UID}/${LOADED_LEGACY_STAGE_LABEL}" >/dev/null 2>&1; then
        echo "✓ 检测到系统空闲，已通过 LaunchAgent (${LOADED_LEGACY_STAGE_LABEL}) 平滑重启常驻虚拟舞台守护进程（新版 gdd.app 已生效）。"
      else
        sleep 0.3
        RECHECK_JSON="$("${TARGET_DIR}/bin/gdd" stage status --json 2>/dev/null || true)"
        RECHECK_RUNNING="$(printf '%s' "${RECHECK_JSON}" | /usr/bin/plutil -extract status.daemonRunning raw - 2>/dev/null || echo "false")"
        if [[ "${RECHECK_RUNNING}" == "true" || "${RECHECK_RUNNING}" == "1" ]]; then
          echo "✓ 检测到系统空闲，常驻虚拟舞台守护进程已由 LaunchAgent (${LOADED_LEGACY_STAGE_LABEL}) 平滑重启并加载新版 gdd.app。"
        else
          echo "⚠️  LaunchAgent (${LOADED_LEGACY_STAGE_LABEL}) 重启后尚未就绪，可按需执行：launchctl kickstart gui/${CURRENT_UID}/${LOADED_LEGACY_STAGE_LABEL}"
        fi
      fi
    else
      if "${TARGET_DIR}/bin/gdd" stage off >/dev/null 2>&1 && "${TARGET_DIR}/bin/gdd" stage on >/dev/null 2>&1; then
        echo "✓ 检测到系统空闲，已完成常驻虚拟舞台后台守护进程平滑重启（新版 gdd.app 已生效）。"
      else
        echo "⚠️  常驻虚拟舞台后台守护进程平滑重启未完成，可手动执行：\"${TARGET_DIR}/bin/gdd\" stage on"
      fi
    fi
  else
    echo "ℹ️  检测到当前仍有活跃或排队任务 (running=${COUNT_RUNNING}, needs_approval=${COUNT_APPROVAL}, queued=${COUNT_QUEUED})，已跳过重启常驻虚拟舞台守护进程；请待空闲后再重启。"
  fi
fi

echo ""
echo "下一步建议："
echo "  - 重启 Antigravity（Cmd+Q 后重新打开）以加载新版二进制与 hooks.json 生命周期钩子"
echo "  - 交互向导（辅助功能 / 6 槽位核对 / 选档）：       \"${TARGET_DIR}/bin/gdd\" setup"
echo "  - 随时切换零代码路由档位（power / balanced / fast）：\"${TARGET_DIR}/bin/gdd\" profile power"
echo "  - SQLite WAL 总览状态检查（~10 ms）：              \"${TARGET_DIR}/bin/gdd\" inspect summary"
