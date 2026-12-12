# 把采集器注册成开始菜单里的一个应用。
# 广播期间 Win+R 不可用，只能靠 开始菜单 选中启动，所以必须走这一步。
# 写当前用户的开始菜单不需要管理员权限。
#
# 注意：C 盘每次开机还原，这个快捷方式会丢，开机后重跑一次即可。

$ErrorActionPreference = 'Stop'

$here = $PSScriptRoot

$lnkName = 'schoolwjs'
$target  = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$ps1     = Join-Path $here 'collect.ps1'

if (-not (Test-Path -LiteralPath $ps1)) {
    Write-Host "[错误] 找不到 collect.ps1，请确认本脚本和采集器在同一个目录。" -ForegroundColor Red
    exit 1
}

# 两种入口：静默版（广播中用）和正常版（机房外看进度用）
$entries = @(
    @{
        Name = $lnkName
        Args = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode full -Upload' -f $ps1
        Desc = 'schoolwjs 机房环境采集（全量，打开即采，可断点续采）'
    },
    @{
        Name = "$lnkName-fast"
        Args = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode fast -Upload' -f $ps1
        Desc = 'schoolwjs 机房环境采集（快速档，只采核心项）'
    }
)

$shell = New-Object -ComObject WScript.Shell
$menuDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'

if (-not (Test-Path -LiteralPath $menuDir)) {
    New-Item -ItemType Directory -Path $menuDir -Force | Out-Null
}

foreach ($e in $entries) {
    $lnkPath = Join-Path $menuDir ($e.Name + '.lnk')
    $lnk = $shell.CreateShortcut($lnkPath)
    $lnk.TargetPath       = $target
    $lnk.Arguments        = $e.Args
    $lnk.WorkingDirectory = $here
    $lnk.WindowStyle      = 7          # 7 = 最小化，配合 -WindowStyle Hidden 双重收口
    $lnk.Description      = $e.Desc
    $lnk.Save()
    Write-Host ("[完成] " + $lnkPath) -ForegroundColor Green
}

Write-Host ''
Write-Host '安装完成。启动方法：' -ForegroundColor Cyan
Write-Host '  按 Win 键  ->  直接敲 schoolwjs  ->  回车'
Write-Host ''
Write-Host '打开后立即开始采集并上传，不需要再点任何东西。' -ForegroundColor Gray
Write-Host '中途被关掉的话，下次打开会自动接着上次的进度继续。' -ForegroundColor Gray
Write-Host ''
Write-Host '注意：C 盘开机还原后快捷方式会丢失，上机后重跑一次本脚本即可（双击即可，不需要管理员）。'