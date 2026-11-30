@echo off
chcp 65001 >nul
set PYTHONUTF8=1
set PYTHONIOENCODING=utf-8
cd /d "%~dp0"

echo ========================================================
echo   桌面 Gemini 并行派单插件 - Windows 一键安装器 (v1.1)
echo ========================================================
echo.

where node >nul 2>nul
if %errorlevel% neq 0 (
    echo [错误] 未检测到 Node.js，请先安装 Node.js ^(建议 v18 及以上^)。
    pause
    exit /b 1
)

where python >nul 2>nul
if %errorlevel% neq 0 (
    echo [错误] 未检测到 Python 3，请先从 python.org 安装 Python 3 并勾选 Add to PATH。
    pause
    exit /b 1
)

where agent-desktop >nul 2>nul
if %errorlevel% neq 0 (
    echo [提示] 未检测到桌面无障碍工具 agent-desktop，请先在终端运行：
    echo.
    echo     npm install -g agent-desktop
    echo.
    pause
    exit /b 1
)

set "TARGET_DIR=%USERPROFILE%\.gemini\config\plugins\gemini-desktop-dispatch"
echo 正在安装插件至: "%TARGET_DIR%"
if exist "%TARGET_DIR%" rmdir /s /q "%TARGET_DIR%"
mkdir "%TARGET_DIR%"

xcopy /e /i /y "assets" "%TARGET_DIR%\assets" >nul
xcopy /e /i /y "rules" "%TARGET_DIR%\rules" >nul
xcopy /e /i /y "scripts" "%TARGET_DIR%\scripts" >nul
xcopy /e /i /y "skills" "%TARGET_DIR%\skills" >nul
copy /y "plugin.json" "%TARGET_DIR%\" >nul
copy /y "mcp_config.json" "%TARGET_DIR%\" >nul
copy /y "README.md" "%TARGET_DIR%\" >nul

echo [完成] 插件文件已部署。
echo.
echo 正在执行桌面端 Gemini 连通自检（首次连接 Electron 渲染器约需 10~20 秒，请保持 Gemini 窗口已登录且未被全屏遮盖）...
python "%TARGET_DIR%\scripts\dispatcher.py" doctor
if %errorlevel% equ 0 (
    echo.
    echo [通过] 安装与连通自检全部通过！打开 Antigravity 新建对话即可自动生效。
) else (
    echo.
    echo [提醒] 插件已装好，但当前未通过自检。请确认已打开官方桌面版 Gemini 并登录账号后再试。
)
echo.
pause
