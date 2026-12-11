#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
EXIT_CODE=0
bash ./install.sh || EXIT_CODE=$?
echo ""
read -r -p "安装流程已结束（退出码 ${EXIT_CODE}），按回车键关闭此窗口..." _
exit "${EXIT_CODE}"
