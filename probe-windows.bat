@echo off
setlocal EnableExtensions
chcp 65001 >nul
set PYTHONUTF8=1
set PYTHONIOENCODING=utf-8
cd /d "%~dp0"
echo ============================================================
echo   Gemini Desktop Dispatch - Windows 控件结构脱敏采集器 (v1.3.1)
echo ============================================================
echo.
echo 说明：本插件已完整支持 Windows 11，此脚本仅用于客户端改版后的控件结构排障。
echo 采集前请确认以下 3 件事：
echo   1. 已打开官方 Windows 版 Gemini 桌面客户端并登录；
echo   2. 请让 Gemini 窗口保持可见（切勿被全屏窗口完全盖住）；
echo   3. 已安装 Python 3 与 agent-desktop（npm install -g agent-desktop）。
echo.
python --version >nul 2>nul
if errorlevel 1 (
    echo [错误] 未检测到可用的 Python 3，请从 python.org 安装 Python 3.10+ 并勾选 Add to PATH。
    pause
    exit /b 1
)
where agent-desktop >nul 2>nul
if errorlevel 1 (
    echo [错误] 未检测到 agent-desktop，请先运行: npm install -g agent-desktop
    pause
    exit /b 1
)
echo 正在采集脱敏窗口结构（首次连接 Electron 渲染器约需等待 15~25 秒，非标准文本均自动脱敏）...
python scripts\dispatcher.py probe-ui --output gemini-ui-probe.json
set "PROBE_RC=%errorlevel%"
echo.
if exist gemini-ui-probe.json (
    echo [完成] 已在当前文件夹生成脱敏快照文件: gemini-ui-probe.json
) else (
    echo [失败] 未生成快照文件，请检查上方错误提示。
)
echo.
pause
exit /b %PROBE_RC%
