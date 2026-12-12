@echo off
setlocal
cd /d "%~dp0"

rem 广播期间专用：全程无窗口、无弹窗、无任何等待。
rem 进度与结果写在 _logs\harvest.log 和各自 data_* 目录里。
rem
rem 这里刻意不做 RunAs 提权。广播中 UAC 弹窗无人可点，会直接卡死，
rem 宁可降权跑完、把需要管理员的项记进 MANIFEST 的失败清单。
rem 需要完整权限时请用内置 Administrator 账户登录（该校账户默认不弹 UAC）。

set ARGS=%*
if "%ARGS%"=="" set ARGS=-Mode fast -Upload

powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0collect.ps1" %ARGS%
exit /b
