#Requires -Version 5.1
<#
.SYNOPSIS
    补传脚本 —— 把机房没送出去的数据，回宿舍再推一次

.DESCRIPTION
    读取采集目录里的 UPLOAD-PENDING.json（或直接指定目录），重新尝试上传全部文件。
    上传成功后可选删掉本地副本。

.PARAMETER Dir
    采集包目录，例如 E:\schoolwjs-data\data_2026-12-11_1430

.PARAMETER ConfigPath
    配置文件路径，默认与脚本同目录的 config.json

.PARAMETER DeleteAfter
    全部送达后删除本地采集目录（默认保留）

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File upload-only.ps1 -Dir E:\schoolwjs-data\data_2026-12-11_1430
#>
[CmdletBinding()]
param(
    [string]$Dir,
    [string]$ConfigPath,
    [switch]$DeleteAfter,
    [switch]$NoPrompt
)

$ErrorActionPreference = 'Continue'
$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Definition
$LibDir = Join-Path $ScriptRoot 'lib'

. (Join-Path $LibDir 'Common.ps1')
. (Join-Path $LibDir 'Upload.ps1')

Set-LogFile -Path (Join-Path $env:TEMP ('upload-only_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss')))

Write-Log '=== 补传模式 ===' -Level STEP

# ---------------------------------------------------------------- 定位目录

if (-not $Dir) {
    $candidates = @()
    foreach ($root in @('E:\schoolwjs-data','D:\schoolwjs-data','C:\schoolwjs-data')) {
        if (Test-Path -LiteralPath $root) {
            $candidates += Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
                           Where-Object { $_.Name -like 'data_*' }
        }
    }
    if ($candidates.Count -eq 0) {
        Write-Log '没找到采集目录，请用 -Dir 指定' -Level ERROR
        if (-not $NoPrompt) { Read-Host '按回车退出' | Out-Null }
        exit 1
    }
    $Dir = ($candidates | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName
    Write-Log ('自动选中最近的采集目录: {0}' -f $Dir) -Level OK
}

if (-not (Test-Path -LiteralPath $Dir)) {
    Write-Log ('目录不存在: {0}' -f $Dir) -Level ERROR
    if (-not $NoPrompt) { Read-Host '按回车退出' | Out-Null }
    exit 1
}

# ---------------------------------------------------------------- 读待传信息

$pendingPath = Join-Path $Dir 'UPLOAD-PENDING.json'
$machine = $env:COMPUTERNAME
$session = Split-Path -Leaf $Dir
$remotePrefix = 'data/' + (Get-Date -Format 'yyyy-MM-dd')

if (Test-Path -LiteralPath $pendingPath) {
    try {
        $p = Get-Content -LiteralPath $pendingPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($p.machine) { $machine = $p.machine }
        if ($p.session) { $session = $p.session }
        if ($p.remotePrefix) { $remotePrefix = $p.remotePrefix }
        Write-Log ('读取待传清单：{0} 采集成功 / {1} 已送达' -f $p.collectedOk, $p.uploadedOk) -Level OK
    }
    catch {
        Write-Log '待传清单解析失败，按目录全量重推' -Level WARN
    }
}

# ---------------------------------------------------------------- 上传

if (-not $ConfigPath) { $ConfigPath = Join-Path $ScriptRoot 'config.json' }
$cfg = Get-Config -Path $ConfigPath
if (-not $cfg) {
    Write-Log ('找不到配置: {0}' -f $ConfigPath) -Level ERROR
    if (-not $NoPrompt) { Read-Host '按回车退出' | Out-Null }
    exit 1
}

$uploader = Initialize-Uploader -Config $cfg
if (-not $uploader) {
    Write-Log '所有后端都不可达，检查网络或 token' -Level ERROR
    if (-not $NoPrompt) { Read-Host '按回车退出' | Out-Null }
    exit 1
}

$files = Get-ChildItem -LiteralPath $Dir -Recurse -File -Force |
         Where-Object { $_.FullName -notlike '*\_logs\*' -and $_.Name -ne 'UPLOAD-PENDING.json' -and $_.Name -ne 'state.json' }

Write-Log ('待推 {0} 个文件' -f $files.Count) -Level STEP

$ok = 0; $bad = 0
foreach ($f in $files) {
    $rel = $f.FullName.Substring($Dir.Length).TrimStart('\') -replace '\\','/'
    $target = ('{0}/{1}' -f $remotePrefix, $rel)
    $r = Push-SingleFile -Uploader $uploader -LocalFile $f.FullName -RemotePath $target -Machine $machine -Session $session
    if ($r) { $ok++ } else { $bad++ }
}

Write-Log ("补传结束：成功 {0} / 失败 {1}" -f $ok, $bad) -Level OK

if ($bad -eq 0) {
    Write-Log '全部送达。' -Level OK
    try {
        $p2 = [ordered]@{
            machine = $machine; session = $session; completedAt = (Get-Date).ToString('s')
            uploadedOk = $files.Count; uploadedSuccessfully = $true
        }
        Export-JsonFile -Object $p2 -Path (Join-Path $Dir 'UPLOAD-DONE.json')
    }
    catch { }

    if ($DeleteAfter) {
        try {
            Remove-Item -LiteralPath $Dir -Recurse -Force
            Write-Log '本地副本已删除' -Level OK
        }
        catch {
            Write-Log ('删除失败: ' + $_.Exception.Message) -Level WARN
        }
    }
}

if (-not $NoPrompt) { Read-Host '按回车退出' | Out-Null }