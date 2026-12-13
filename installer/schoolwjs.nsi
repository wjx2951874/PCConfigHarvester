; schoolwjs 环境采集 - Windows 安装包
; 设计约束（来自实际机房环境）：
;   1. 广播期间 Win+R 不可用，只能靠开始菜单启动，所以必须注册成正规应用
;   2. 广播期间点不了任何界面，所以安装过程不能弹 UAC、不能有需要点击的向导页
;   3. C 盘每次开机还原，所以程序装 E 盘，只有快捷方式落在 C 盘
;   4. 装完必须立刻开跑，不能等用户再点一次

Unicode true
SetCompressor /SOLID lzma
SetCompressorDictSize 32

!include "MUI2.nsh"

!define APPNAME     "schoolwjs 环境采集"
!define APPVER      "1.0.0"
!define PUBLISHER   "wjx2951874"
!define REGKEY      "Software\Microsoft\Windows\CurrentVersion\Uninstall\schoolwjs"

Name "${APPNAME}"
OutFile "schoolwjs-setup.exe"

; user 级别：绝不弹 UAC。广播中没人能点"是"，弹了就是死锁。
RequestExecutionLevel user

ShowInstDetails hide
ShowUninstDetails hide

VIProductVersion "1.0.0.0"
VIAddVersionKey "ProductName"     "${APPNAME}"
VIAddVersionKey "FileVersion"     "${APPVER}"
VIAddVersionKey "ProductVersion"  "${APPVER}"
VIAddVersionKey "LegalCopyright"  "${PUBLISHER}"
VIAddVersionKey "FileDescription" "${APPNAME} 安装程序"

; 只有进度页，没有欢迎页/目录选择页/完成页，全程不需要点任何按钮
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"

Function .onInit
    ; 优先装 E 盘：C 盘开机还原会把程序一起抹掉
    IfFileExists "E:\*.*" 0 +2
        StrCpy $INSTDIR "E:\schoolwjs"
FunctionEnd

Section "Main" SEC01
    SetShellVarContext current
    SetOverwrite try

    SetOutPath "$INSTDIR"
    File "..\collect.ps1"
    File "..\upload-only.ps1"
    File "..\install-shortcut.ps1"
    File "..\README.md"

    ; config.json 不覆盖：用户可能已经填过仓库名或 token，
    ; 每次开机重装都冲掉的话等于天天白配。
    SetOverwrite off
    File "..\config.json"
    SetOverwrite try

    SetOutPath "$INSTDIR\lib"
    File "..\lib\Common.ps1"
    File "..\lib\Collect-System.ps1"
    File "..\lib\Collect-Software.ps1"
    File "..\lib\Collect-Runtime.ps1"
    File "..\lib\Collect-Network.ps1"
    File "..\lib\Collect-Tailscale.ps1"
    File "..\lib\Collect-Files.ps1"
    File "..\lib\Collect-Config.ps1"
    File "..\lib\Collect-NetworkDeep.ps1"
    File "..\lib\Collect-ControlDeep.ps1"
    File "..\lib\Collect-SystemDeep.ps1"
    File "..\lib\Collect-NetworkMore.ps1"
    File "..\lib\Collect-Payload.ps1"
    File "..\lib\Collect-Admin.ps1"
    File "..\lib\Collect-Extra.ps1"
    File "..\lib\Upload.ps1"

    ; ---- 开始菜单入口 ----
    ; 用户级开始菜单（%APPDATA%\...\Start Menu\Programs），不需要管理员权限，
    ; 且在"所有应用"和搜索里都能找到，这是广播中唯一可靠的启动通道。
    SetShellVarContext current
    CreateDirectory "$SMPROGRAMS"
    CreateShortCut "$SMPROGRAMS\schoolwjs.lnk" \
        "$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" \
        '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "$INSTDIR\collect.ps1" -Mode full -Upload' \
        "$INSTDIR\collect.ps1" 0 SW_SHOWMINIMIZED \
        "" "" ""

    ; 桌面也放一个，机房外顺手
    CreateShortCut "$DESKTOP\schoolwjs.lnk" \
        "$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" \
        '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "$INSTDIR\collect.ps1" -Mode full -Upload' \
        "$INSTDIR\collect.ps1" 0 SW_SHOWMINIMIZED \
        "" "" ""

    ; ---- 卸载信息 ----
    WriteUninstaller "$INSTDIR\uninstall.exe"
    WriteRegStr HKCU "${REGKEY}" "DisplayName"     "${APPNAME}"
    WriteRegStr HKCU "${REGKEY}" "DisplayVersion"  "${APPVER}"
    WriteRegStr HKCU "${REGKEY}" "Publisher"       "${PUBLISHER}"
    WriteRegStr HKCU "${REGKEY}" "InstallLocation" "$INSTDIR"
    WriteRegStr HKCU "${REGKEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
    WriteRegDWORD HKCU "${REGKEY}" "NoModify" 1
    WriteRegDWORD HKCU "${REGKEY}" "NoRepair" 1
SectionEnd

Section "Uninstall"
    SetShellVarContext current
    Delete "$SMPROGRAMS\schoolwjs.lnk"
    Delete "$DESKTOP\schoolwjs.lnk"
    RMDir /r "$INSTDIR"
    DeleteRegKey HKCU "${REGKEY}"
SectionEnd

Function .onInstSuccess
    ; 装完立刻开跑。用户要求"打开之后必须自动开始，绝对不能让我点一下再开始"。
    ; 这里用 nsExec 的异步形式，不阻塞安装程序退出。
    Exec '"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "$INSTDIR\collect.ps1" -Mode full -Upload'
FunctionEnd