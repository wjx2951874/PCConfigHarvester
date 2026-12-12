@echo off
setlocal
cd /d "%~dp0"
title 安装 schoolwjs 到开始菜单

echo ========================================
echo   把采集器装进开始菜单
echo   装好后广播中可按 Win 搜索 schoolwjs 启动
echo ========================================
echo.

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-shortcut.ps1"

echo.
pause