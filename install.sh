#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="${HOME}/.gemini/config/plugins/gemini-desktop-dispatch"
DRY_RUN=0

if [[ "${1:-}" == "--check" ]]; then
  DRY_RUN=1
fi

echo "========================================================"
echo "  Gemini Desktop Dispatch (gemini-desktop-dispatch v2.0.0)"
echo "========================================================"

# 1. OS check (Mac-only)
OS_NAME="$(uname -s 2>/dev/null || echo Unknown)"
if [[ "${OS_NAME}" != "Darwin" ]]; then
  echo "Error: gemini-desktop-dispatch v2.0.0 is macOS-only (detected: ${OS_NAME})."
  exit 1
fi

# 2. Swift toolchain check
if ! command -v swift >/dev/null 2>&1; then
  echo "Error: Swift toolchain not found. Install Xcode Command Line Tools first:"
  echo "  xcode-select --install"
  exit 1
fi

SWIFT_VER="$(swift --version 2>&1 | head -n 1)"
echo "Environment check passed:"
echo "  - os:    ${OS_NAME}"
echo "  - swift: $(command -v swift) (${SWIFT_VER})"

if [[ ! -d "/Applications/Gemini.app" && ! -d "${HOME}/Applications/Gemini.app" ]]; then
  echo "  - warn:  Gemini.app not found in /Applications or ~/Applications (install from https://gemini.google/desktop)"
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "Dry-run (--check) complete; no files built or written."
  exit 0
fi

# 3. Build release binary and stage ./bin/gdd inside the repo
echo ""
echo "Building gdd (release)..."
(cd "${SCRIPT_DIR}" && swift build -c release)

BUILD_BIN="${SCRIPT_DIR}/.build/release/gdd"
if [[ ! -x "${BUILD_BIN}" ]]; then
  echo "Error: expected release binary not found at ${BUILD_BIN}"
  exit 1
fi

mkdir -p "${SCRIPT_DIR}/bin"
cp "${BUILD_BIN}" "${SCRIPT_DIR}/bin/gdd"
chmod +x "${SCRIPT_DIR}/bin/gdd"
echo "Built ${SCRIPT_DIR}/bin/gdd"

# 4. Deploy plugin files to ~/.gemini/config/plugins/gemini-desktop-dispatch
mkdir -p "${HOME}/.gemini/config/plugins"
RESOLVED_TARGET="${TARGET_DIR}"
if [[ -e "${TARGET_DIR}" ]]; then
  RESOLVED_TARGET="$(cd -P "${TARGET_DIR}" && pwd)"
fi

if [[ "${SCRIPT_DIR}" != "${RESOLVED_TARGET}" ]]; then
  STAGE_DIR="$(mktemp -d "${HOME}/.gemini/config/plugins/.gemini-desktop-dispatch.stage.XXXXXX")"
  trap 'rm -rf "${STAGE_DIR}"' EXIT

  mkdir -p "${STAGE_DIR}/bin" "${STAGE_DIR}/assets"
  cp "${SCRIPT_DIR}/bin/gdd" "${STAGE_DIR}/bin/gdd"
  cp "${SCRIPT_DIR}/plugin.json" "${SCRIPT_DIR}/mcp_config.json" "${SCRIPT_DIR}/README.md" "${STAGE_DIR}/"
  if [[ -f "${SCRIPT_DIR}/LICENSE" ]]; then
    cp "${SCRIPT_DIR}/LICENSE" "${STAGE_DIR}/"
  fi
  if [[ -f "${SCRIPT_DIR}/assets/logo.svg" ]]; then
    cp "${SCRIPT_DIR}/assets/logo.svg" "${STAGE_DIR}/assets/logo.svg"
  fi
  cp -R "${SCRIPT_DIR}/rules" "${STAGE_DIR}/"
  cp -R "${SCRIPT_DIR}/skills" "${STAGE_DIR}/"
  find "${STAGE_DIR}" -name '.DS_Store' -delete 2>/dev/null || true

  rm -rf "${TARGET_DIR}"
  mv "${STAGE_DIR}" "${TARGET_DIR}"
  trap - EXIT
fi

chmod +x "${TARGET_DIR}/bin/gdd"
echo "Installed plugin to ${TARGET_DIR}"

# 5. Verify live Gemini.app connectivity
echo ""
echo "Running gdd doctor..."
if "${TARGET_DIR}/bin/gdd" doctor; then
  echo ""
  echo "Install and doctor check passed. Restart or open a new Antigravity chat to use @g2."
else
  echo ""
  echo "Plugin installed, but gdd doctor reported an issue."
  echo "Check that Gemini.app is signed in and Accessibility permission is enabled for Terminal and Antigravity."
  exit 1
fi
