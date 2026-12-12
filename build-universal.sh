#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST_DIR="${SCRIPT_DIR}/dist"
VERSION="${GDD_VERSION:-}"
DRY_RUN=0
HOST_ONLY=0

if [[ -z "${VERSION}" && -f "${SCRIPT_DIR}/plugin.json" ]]; then
  VERSION="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${SCRIPT_DIR}/plugin.json" | head -n 1)"
fi
VERSION="${VERSION:-5.4.0}"

for arg in "$@"; do
  case "${arg}" in
    --check)
      DRY_RUN=1
      ;;
    --host-only)
      HOST_ONLY=1
      ;;
    -h|--help)
      cat <<'EOF'
Usage: ./build-universal.sh [--check] [--host-only]

Build a macOS Release archive and SHA-256 checksum for gemini-desktop-dispatch (gdd).
Note: Universal Binary (arm64 + x86_64) compilation applies ONLY to the gdd CLI/daemon
binary itself so Rosetta 2 (x86_64) host clients on Apple Silicon Macs can invoke
`gdd mcp` / `gdd hook` seamlessly. The controlled desktop app `Gemini.app` requires
Apple Silicon (`arm64`) + `macOS 15+` (Intel Macs and macOS 14 are NOT supported).
Falls back cleanly to a host-arch build with lipo diagnostics if cross-arch SDK is unavailable.

Options:
  --check      Validate toolchain and print planned outputs without building.
  --host-only  Skip cross-arch build and package only the current host architecture.
  -h, --help   Show this help message.
EOF
      exit 0
      ;;
    *)
      echo "❌ Unknown argument: ${arg} (use --check, --host-only, or --help)" >&2
      exit 1
      ;;
  esac
done

echo "========================================================"
echo "  gdd Release Packager (v${VERSION} · Apple Silicon macOS 15+)"
echo "  Note: Universal gdd binary is for Rosetta 2 hosts on Apple Silicon only;"
echo "        target Gemini.app requires Apple Silicon arm64 + macOS 15+ (no Intel Mac)."
echo "========================================================"

OS_NAME="$(uname -s 2>/dev/null || echo Unknown)"
if [[ "${OS_NAME}" != "Darwin" ]]; then
  echo "❌ build-universal.sh requires macOS (detected: ${OS_NAME})." >&2
  exit 1
fi

HOST_ARCH="$(uname -m 2>/dev/null || echo arm64)"

if ! command -v swift >/dev/null 2>&1; then
  echo "❌ Swift toolchain not found. Run: xcode-select --install" >&2
  exit 1
fi

LIPO_BIN=""
if command -v xcrun >/dev/null 2>&1 && xcrun --find lipo >/dev/null 2>&1; then
  LIPO_BIN="$(xcrun --find lipo)"
elif [[ -x "/usr/bin/lipo" ]]; then
  LIPO_BIN="/usr/bin/lipo"
elif command -v lipo >/dev/null 2>&1; then
  LIPO_BIN="$(command -v lipo)"
else
  echo "❌ lipo not found. Run: xcode-select --install" >&2
  exit 1
fi

if ! command -v shasum >/dev/null 2>&1; then
  echo "❌ shasum not found." >&2
  exit 1
fi

if ! command -v tar >/dev/null 2>&1; then
  echo "❌ tar not found." >&2
  exit 1
fi

SWIFT_VER="$(swift --version 2>&1 | head -n 1)"
SDK_PATH="$(xcrun --show-sdk-path 2>/dev/null || echo unknown)"
PLANNED_TAG="universal"
if [[ "${HOST_ONLY}" -eq 1 ]]; then
  PLANNED_TAG="${HOST_ARCH}"
fi
PLANNED_ARCHIVE="${DIST_DIR}/gdd-v${VERSION}-macos-${PLANNED_TAG}.tar.gz"

echo "✓ Toolchain check passed:"
echo "  - version:  v${VERSION}"
echo "  - host:     ${OS_NAME} (${HOST_ARCH})"
echo "  - swift:    ${SWIFT_VER}"
echo "  - lipo:     ${LIPO_BIN}"
echo "  - sdk:      ${SDK_PATH}"
echo "  - output:   ${PLANNED_ARCHIVE}"
echo "  - checksum: ${PLANNED_ARCHIVE}.sha256"

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "✓ Dry-run (--check) succeeded. Planned build command:"
  if [[ "${HOST_ONLY}" -eq 1 ]]; then
    echo "  swift build -c release"
  else
    echo "  swift build -c release --arch arm64 --arch x86_64"
    echo "  (automatic fallback to host-arch 'swift build -c release' + lipo diagnostics if cross-arch SDK is unavailable)"
  fi
  exit 0
fi

resolve_bin() {
  local mode="$1"
  local bin_dir=""
  if [[ "${mode}" == "universal" ]]; then
    bin_dir="$(cd "${SCRIPT_DIR}" && swift build -c release --arch arm64 --arch x86_64 --show-bin-path 2>/dev/null | tail -n 1 || true)"
    for candidate in \
      "${bin_dir}/gdd" \
      "${SCRIPT_DIR}/.build/apple/Products/Release/gdd" \
      "${SCRIPT_DIR}/.build/out/Products/Release/gdd"; do
      if [[ -n "${candidate}" && -x "${candidate}" ]]; then
        echo "${candidate}"
        return 0
      fi
    done
  else
    bin_dir="$(cd "${SCRIPT_DIR}" && swift build -c release --show-bin-path 2>/dev/null | tail -n 1 || true)"
    for candidate in \
      "${bin_dir}/gdd" \
      "${SCRIPT_DIR}/.build/release/gdd" \
      "${SCRIPT_DIR}/.build/out/Products/Release/gdd"; do
      if [[ -n "${candidate}" && -x "${candidate}" ]]; then
        echo "${candidate}"
        return 0
      fi
    done
  fi
  return 1
}

BUILD_BIN=""
ARCH_TAG="universal"

if [[ "${HOST_ONLY}" -eq 0 ]]; then
  echo ""
  echo "Building macOS Universal Binary (arm64 + x86_64)..."
  if (cd "${SCRIPT_DIR}" && swift build -c release --arch arm64 --arch x86_64); then
    BUILD_BIN="$(resolve_bin universal || true)"
  else
    echo ""
    echo "⚠️  Universal build (arm64 + x86_64) failed on this host SDK."
    echo "   Diagnostic: SDK=${SDK_PATH}, host=${HOST_ARCH}. Falling back to host-architecture release build..."
  fi
fi

if [[ -n "${BUILD_BIN}" ]]; then
  LIPO_INFO="$("${LIPO_BIN}" -info "${BUILD_BIN}" 2>&1 || true)"
  if [[ "${LIPO_INFO}" == *"arm64"* && "${LIPO_INFO}" == *"x86_64"* ]]; then
    ARCH_TAG="universal"
    echo "✓ Verified Universal Binary: ${LIPO_INFO}"
  else
    echo "⚠️  Built binary is not dual-arch (${LIPO_INFO}); labeling archive with detected host arch '${HOST_ARCH}'."
    ARCH_TAG="${HOST_ARCH}"
  fi
else
  echo ""
  echo "Building host-architecture release binary (${HOST_ARCH})..."
  (cd "${SCRIPT_DIR}" && swift build -c release)
  BUILD_BIN="$(resolve_bin host || true)"
  if [[ -z "${BUILD_BIN}" ]]; then
    echo "❌ Release build completed but gdd binary was not found." >&2
    exit 1
  fi
  ARCH_TAG="${HOST_ARCH}"
  LIPO_INFO="$("${LIPO_BIN}" -info "${BUILD_BIN}" 2>&1 || true)"
  echo "✓ Built single-arch binary (${LIPO_INFO})"
fi

BUNDLE_NAME="gdd-v${VERSION}-macos-${ARCH_TAG}"
ARCHIVE_NAME="${BUNDLE_NAME}.tar.gz"
ARCHIVE_PATH="${DIST_DIR}/${ARCHIVE_NAME}"
CHECKSUM_PATH="${ARCHIVE_PATH}.sha256"

STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/gdd-release.XXXXXX")"
trap 'rm -rf "${STAGE_ROOT}"' EXIT

BUNDLE_DIR="${STAGE_ROOT}/${BUNDLE_NAME}"
mkdir -p "${BUNDLE_DIR}/bin"
cp "${BUILD_BIN}" "${BUNDLE_DIR}/bin/gdd"
chmod +x "${BUNDLE_DIR}/bin/gdd"

cp "${SCRIPT_DIR}/plugin.json" "${SCRIPT_DIR}/mcp_config.json" "${SCRIPT_DIR}/hooks.json" "${SCRIPT_DIR}/README.md" "${BUNDLE_DIR}/"
if [[ -f "${SCRIPT_DIR}/README.zh-CN.md" ]]; then
  cp "${SCRIPT_DIR}/README.zh-CN.md" "${BUNDLE_DIR}/README.zh-CN.md"
fi
if [[ -f "${SCRIPT_DIR}/LICENSE" ]]; then
  cp "${SCRIPT_DIR}/LICENSE" "${BUNDLE_DIR}/"
fi
cp "${SCRIPT_DIR}/install.sh" "${SCRIPT_DIR}/install-mac.command" "${BUNDLE_DIR}/"
chmod +x "${BUNDLE_DIR}/install.sh" "${BUNDLE_DIR}/install-mac.command"
cp -R "${SCRIPT_DIR}/rules" "${BUNDLE_DIR}/"
cp -R "${SCRIPT_DIR}/skills" "${BUNDLE_DIR}/"
cp -R "${SCRIPT_DIR}/assets" "${BUNDLE_DIR}/"
if [[ -d "${SCRIPT_DIR}/.agents" ]]; then
  cp -R "${SCRIPT_DIR}/.agents" "${BUNDLE_DIR}/"
fi

find "${BUNDLE_DIR}" -name '.DS_Store' -delete 2>/dev/null || true

mkdir -p "${DIST_DIR}"
COPYFILE_DISABLE=1 tar -czf "${ARCHIVE_PATH}" -C "${STAGE_ROOT}" "${BUNDLE_NAME}"
(cd "${DIST_DIR}" && shasum -a 256 "${ARCHIVE_NAME}" > "${ARCHIVE_NAME}.sha256")

BIN_BYTES="$(stat -f%z "${BUNDLE_DIR}/bin/gdd" 2>/dev/null || wc -c < "${BUNDLE_DIR}/bin/gdd")"
ARCHIVE_BYTES="$(stat -f%z "${ARCHIVE_PATH}" 2>/dev/null || wc -c < "${ARCHIVE_PATH}")"

echo ""
echo "🎉 Release artifacts ready:"
echo "  - binary:   ${BUILD_BIN} (${BIN_BYTES} bytes)"
echo "  - lipo:     ${LIPO_INFO}"
echo "  - archive:  ${ARCHIVE_PATH} (${ARCHIVE_BYTES} bytes)"
echo "  - sha256:   $(cat "${CHECKSUM_PATH}")"
