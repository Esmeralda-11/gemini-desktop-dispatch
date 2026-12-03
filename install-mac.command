#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
bash ./install.sh
echo ""
read -r -p "Press Enter to close this window..." _
