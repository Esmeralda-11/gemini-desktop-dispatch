@echo off
setlocal EnableExtensions
chcp 65001 >nul
set PYTHONUTF8=1
set PYTHONIOENCODING=utf-8
cd /d "%~dp0"

echo ========================================================
echo   桌面 Gemini 并行派单插件 - Windows 一键安装器 (v1.4.0)
echo ========================================================
echo.

where node >nul 2>nul
if errorlevel 1 (
    echo [错误] 未检测到 Node.js，请先安装 Node.js ^(建议 v18 及以上^)。
    pause
    exit /b 1
)

python --version >nul 2>nul
if errorlevel 1 (
    echo [错误] 未检测到可用的 Python 3，请从 python.org 安装 Python 3.10+ 并勾选 Add to PATH。
    echo        注意：请勿仅依赖 Windows 应用商店空壳 python.exe。
    pause
    exit /b 1
)

where agent-desktop >nul 2>nul
if errorlevel 1 (
    echo [提示] 未检测到桌面无障碍工具 agent-desktop，请先在终端运行：
    echo.
    echo     npm install -g agent-desktop
    echo.
    pause
    exit /b 1
)

where git >nul 2>nul
if errorlevel 1 (
    echo [提示] 未检测到 git 命令：普通本地目录打包仍可用，但含 .git 目录将降级普通遍历（.gitignore 不生效）且 git_diff 不可用，建议安装 Git for Windows。
)

set "SRC_DIR=%~dp0"
if "%SRC_DIR:~-1%"=="\" set "SRC_DIR=%SRC_DIR:~0,-1%"
set "PLUGINS_DIR=%USERPROFILE%\.gemini\config\plugins"
set "TARGET_DIR=%PLUGINS_DIR%\gemini-desktop-dispatch"
set "STAMP=%RANDOM%_%RANDOM%"
set "STAGE_DIR=%PLUGINS_DIR%\.gemini-desktop-dispatch.stage.%STAMP%"
set "BACKUP_DIR=%PLUGINS_DIR%\.gemini-desktop-dispatch.backup.%STAMP%"

if /i "%SRC_DIR%"=="%TARGET_DIR%" (
    echo [提示] 当前脚本位于插件安装目录本身，跳过文件覆盖复制。
    goto :after_copy
)

echo 正在安装插件至: "%TARGET_DIR%"
if not exist "%PLUGINS_DIR%" (
    mkdir "%PLUGINS_DIR%" || (echo [错误] 创建插件父目录失败。 & pause & exit /b 1)
)
if exist "%STAGE_DIR%" rmdir /s /q "%STAGE_DIR%" >nul 2>nul
mkdir "%STAGE_DIR%" || (echo [错误] 创建临时暂存目录失败。 & pause & exit /b 1)

xcopy /e /i /y "assets" "%STAGE_DIR%\assets" >nul || goto :stage_fail
xcopy /e /i /y "rules" "%STAGE_DIR%\rules" >nul || goto :stage_fail
xcopy /e /i /y "scripts" "%STAGE_DIR%\scripts" >nul || goto :stage_fail
xcopy /e /i /y "skills" "%STAGE_DIR%\skills" >nul || goto :stage_fail
if exist "%STAGE_DIR%\scripts\__pycache__" rmdir /s /q "%STAGE_DIR%\scripts\__pycache__" >nul 2>nul
del /s /q /f /a "%STAGE_DIR%\*.pyc" >nul 2>nul
del /s /q /f /a "%STAGE_DIR%\.DS_Store" >nul 2>nul
copy /y "plugin.json" "%STAGE_DIR%\" >nul || goto :stage_fail
copy /y "mcp_config.json" "%STAGE_DIR%\" >nul || goto :stage_fail
copy /y "README.md" "%STAGE_DIR%\" >nul || goto :stage_fail
if exist "LICENSE" (
    copy /y "LICENSE" "%STAGE_DIR%\" >nul || goto :stage_fail
)

set "HAS_BACKUP=0"
if exist "%TARGET_DIR%" (
    if exist "%BACKUP_DIR%" rmdir /s /q "%BACKUP_DIR%" >nul 2>nul
    move "%TARGET_DIR%" "%BACKUP_DIR%" >nul
    if errorlevel 1 (
        echo [错误] 无法暂移旧目录 "%TARGET_DIR%"，原有安装已保持完好。请先关闭占用文件的 Antigravity 进程后重试。
        if exist "%STAGE_DIR%" rmdir /s /q "%STAGE_DIR%" >nul 2>nul
        pause
        exit /b 1
    )
    set "HAS_BACKUP=1"
)

move "%STAGE_DIR%" "%TARGET_DIR%" >nul
if errorlevel 1 (
    echo [错误] 切换到目标目录 "%TARGET_DIR%" 失败，正在自动回滚原有安装...
    if "%HAS_BACKUP%"=="1" (
        if exist "%BACKUP_DIR%" move "%BACKUP_DIR%" "%TARGET_DIR%" >nul
    )
    if exist "%STAGE_DIR%" rmdir /s /q "%STAGE_DIR%" >nul 2>nul
    pause
    exit /b 1
)

if "%HAS_BACKUP%"=="1" (
    if exist "%BACKUP_DIR%" rmdir /s /q "%BACKUP_DIR%" >nul 2>nul
)
goto :after_copy

:stage_fail
echo [错误] 复制插件文件到暂存目录失败，原有安装未被修改。
if exist "%STAGE_DIR%" rmdir /s /q "%STAGE_DIR%" >nul 2>nul
pause
exit /b 1

:after_copy
echo [完成] 插件文件已部署。
echo.
echo 正在执行桌面端 Gemini 连通自检（首次连接 Electron 渲染器约需 10~20 秒，请保持 Gemini 窗口已登录且未被全屏遮盖）...
python "%TARGET_DIR%\scripts\dispatcher.py" doctor
set "DOC_RC=%errorlevel%"
if "%DOC_RC%"=="0" (
    echo.
    echo [通过] 安装与连通自检全部通过！打开 Antigravity 新建对话即可自动生效。
) else (
    echo.
    echo [提醒] 插件已装好，但当前未通过自检。请确认已打开官方桌面版 Gemini 并登录账号后再试。
)
echo.
pause
exit /b %DOC_RC%
