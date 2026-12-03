#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
bash ./install.sh
echo ""
read -r -p "安装流程已结束，按回车键关闭此窗口..." _
