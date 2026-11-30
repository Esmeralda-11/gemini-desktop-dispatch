@echo off
chcp 65001 >nul
set PYTHONUTF8=1
set PYTHONIOENCODING=utf-8
cd /d "%~dp0"
echo ============================================================
echo   Gemini Desktop Dispatch - Windows 控件结构脱敏采集器
echo ============================================================
echo.
echo 采集前请确认以下 3 件事：
echo   1. 已打开官方 Windows 版 Gemini 桌面客户端并登录；
echo   2. 请让 Gemini 窗口保持可见（切勿最小化，也不要被全屏窗口完全盖住）；
echo   3. 已安装 agent-desktop（若未安装请先运行: npm install -g agent-desktop）。
echo.
where python >nul 2>nul
if %errorlevel% neq 0 (
    echo [错误] 未检测到 Python，请先从 python.org 或应用商店安装 Python 3。
    pause
    exit /b 1
)
echo 正在采集脱敏窗口结构（首次连接 Electron 渲染器约需等待 15~25 秒，所有聊天正文自动脱敏）...
python scripts\dispatcher.py probe-ui --output gemini-ui-probe.json
echo.
if exist gemini-ui-probe.json (
    echo [完成] 已在当前文件夹生成脱敏快照文件: gemini-ui-probe.json
    echo 请将该文件发回给维护者即可完成 Windows 正式适配！
) else (
    echo [失败] 未生成快照文件，请检查上方错误提示。
)
echo.
pause
