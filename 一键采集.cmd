@echo off
setlocal
cd /d "%~dp0"
title schoolwjs 环境采集

net session >nul 2>&1
if errorlevel 1 (
    echo 正在请求管理员权限，若弹出 UAC 请按 Alt+Y 确认...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
    exit /b
)

set ARGS=%*
if "%ARGS%"=="" set ARGS=-Mode fast -Upload

echo ========================================
echo   schoolwjs 环境采集
echo   快速档，通常 40-90 秒
echo   采完自动上传，无需任何操作
echo ========================================
echo.

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0collect.ps1" %ARGS%
exit /b