#requires -version 5.1
<#
断点续采端到端实测。

模拟机房里的真实中断：老师点「关闭所有程序」，紫域教师端对本机所有进程
逐个 TerminateProcess，采集器会死在任意一行上，包括正在写 state.json 的瞬间。

三个阶段：
  1. 起一次采集，采到若干项后强杀
  2. 再起一次，必须复用原会话目录、跳过已完成项、接着往下采
  3. 把 state.json 写成半截，必须仍能按会话目录里的文件恢复进度

任何一项不过就 exit 1。
#>
$ErrorActionPreference = 'Stop'

$here     = Split-Path -Parent $MyInvocation.MyCommand.Path
$toolRoot = Split-Path -Parent $here
$collect  = Join-Path $toolRoot 'collect.ps1'
$psExe    = (Get-Process -Id $PID).Path

$script:fail = 0
function Assert($name, $cond, $detail) {
    if ($cond) {
        Write-Host "  [PASS] $name" -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] $name -- $detail" -ForegroundColor Red
        $script:fail++
    }
}

function Get-SessionDirs($root) {
    @(Get-ChildItem -LiteralPath $root -Directory -Filter 'data_*' -ErrorAction SilentlyContinue)
}

function Read-State($dir) {
    $sp = Join-Path $dir 'state.json'
    if (-not (Test-Path -LiteralPath $sp)) { return $null }
    try { return (Get-Content -LiteralPath $sp -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { return $null }
}

function Read-Log($dir) {
    $lp = Join-Path $dir '_logs\harvest.log'
    if (-not (Test-Path -LiteralPath $lp)) { return '' }
    return (Get-Content -LiteralPath $lp -Raw -Encoding UTF8)
}

# ================================================================ 阶段 1
Write-Host ''
Write-Host '=== 阶段 1：启动采集，采到一半强杀 ===' -ForegroundColor Cyan

$root1 = Join-Path ([System.IO.Path]::GetTempPath()) ('rsm1_' + [Guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $root1 -Force | Out-Null

$proc = Start-Process -FilePath $psExe -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $collect,
    '-Mode', 'fast', '-OutDir', $root1
) -PassThru -WindowStyle Hidden

$deadline   = (Get-Date).AddSeconds(180)
$doneBefore = 0
$firstDir   = $null
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 300
    $ds = Get-SessionDirs $root1
    if ($ds.Count -eq 0) { continue }
    $firstDir = $ds[0]
    $st = Read-State $firstDir.FullName
    if (-not $st) { continue }
    $doneBefore = @($st.done).Count
    if ($doneBefore -ge 6) { break }
}
Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2

Assert '强杀前已有进度落盘' ($doneBefore -ge 6) ("done=" + $doneBefore)
Assert '会话目录已建立' ($null -ne $firstDir) '没有找到 data_* 目录'
if ($null -eq $firstDir) { Write-Host '无法继续测试' -ForegroundColor Red; exit 1 }

$fileCount = @(Get-ChildItem -LiteralPath $firstDir.FullName -File).Count
Write-Host ("  快照：已完成 {0} 项，会话目录内 {1} 个文件" -f $doneBefore, $fileCount)

# ================================================================ 阶段 2
Write-Host ''
Write-Host '=== 阶段 2：再次启动，应当自动接上 ===' -ForegroundColor Cyan

$sw  = [Diagnostics.Stopwatch]::StartNew()
$out = & $psExe -NoProfile -ExecutionPolicy Bypass -File $collect -Mode fast -OutDir $root1 2>&1
$sw.Stop()
$out | Out-Host

$ds2 = Get-SessionDirs $root1
Assert '没有新建第二个会话目录' ($ds2.Count -eq 1) ("目录数=" + $ds2.Count)

$st2       = Read-State $firstDir.FullName
$doneAfter = if ($st2) { @($st2.done).Count } else { 0 }
Assert '进度在原有基础上继续增长' ($doneAfter -gt $doneBefore) ("前=" + $doneBefore + " 后=" + $doneAfter)
Assert '本次已采完' ($st2 -and $st2.status -in @('collected', 'complete')) ("status=" + $st2.status)

$log2 = Read-Log $firstDir.FullName
Assert '日志记录了续采动作' ($log2 -match '断点续采') '日志中没有「断点续采」'
Write-Host ("  第二次耗时 {0:N1} 秒，最终完成 {1} 项" -f $sw.Elapsed.TotalSeconds, $doneAfter)

# ================================================================ 阶段 3
Write-Host ''
Write-Host '=== 阶段 3：state.json 被写坏，按文件恢复 ===' -ForegroundColor Cyan

$root2 = Join-Path ([System.IO.Path]::GetTempPath()) ('rsm2_' + [Guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $root2 -Force | Out-Null
$fake = Join-Path $root2 ('data_' + (Get-Date).AddHours(-1).ToString('yyyy-MM-dd_HHmm'))
New-Item -ItemType Directory -Path $fake -Force | Out-Null

# 伪造三项已采完的产出（非空即视为采过）
Set-Content -LiteralPath (Join-Path $fake 'system-info.txt') -Value 'collected-before-crash' -Encoding UTF8
Set-Content -LiteralPath (Join-Path $fake 'hotfixes.csv')    -Value "HotFixId`r`nKB0000001`r`n" -Encoding UTF8
Set-Content -LiteralPath (Join-Path $fake 'local-users.csv') -Value "Name`r`nstudent`r`n" -Encoding UTF8

# 半截 JSON：模拟进程死在写入中间
[System.IO.File]::WriteAllText(
    (Join-Path $fake 'state.json'),
    '{"done":["system-info","hotfi',
    (New-Object System.Text.UTF8Encoding($false))
)

$out3 = & $psExe -NoProfile -ExecutionPolicy Bypass -File $collect -Mode fast -OutDir $root2 2>&1
$out3 | Out-Host

$ds3 = Get-SessionDirs $root2
Assert '损坏的会话被复用而不是新建' ($ds3.Count -eq 1) ("目录数=" + $ds3.Count)

$log3 = Read-Log $fake
Assert '日志记录了按文件恢复' ($log3 -match '按文件系统补回') '日志中没有「按文件系统补回」'

$st3  = Read-State $fake
$done3 = if ($st3) { @($st3.done).Count } else { 0 }
Assert '恢复后跑到了完整进度' ($done3 -ge 30) ("done=" + $done3)

# ================================================================ 收尾
Write-Host ''
foreach ($d in @($root1, $root2)) {
    Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:fail -gt 0) {
    Write-Host ("断点续采测试失败 {0} 项" -f $script:fail) -ForegroundColor Red
    exit 1
}
Write-Host '断点续采测试 全部通过' -ForegroundColor Green
exit 0