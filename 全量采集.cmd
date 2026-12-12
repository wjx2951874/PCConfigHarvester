@echo off
setlocal
cd /d "%~dp0"
title schoolwjs 环境采集 - 全量

net session >nul 2>&1
if errorlevel 1 (
    echo 正在请求管理员权限，若弹出 UAC 请按 Alt+Y 确认...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
    exit /b
)

echo ========================================
echo   schoolwjs 环境采集 - 全量档
echo   含文件树、管控软件清单，3-8 分钟
echo   中途被关掉也不会白跑，重跑会续上
echo ========================================
echo.

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0collect.ps1" -Mode full -Upload -Resume
exit /b