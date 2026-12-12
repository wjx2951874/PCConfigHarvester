#Requires -Version 5.1
<#
.SYNOPSIS
    schoolwjs 一键采集器 —— 对齐 DATA-DICTIONARY.md 的 32 文件口径

.DESCRIPTION
    在学校机房电脑上一次跑完环境画像采集，自动打包并尝试上传。
    设计前提：C 盘每次开机从镜像重建，所以输出默认落在 E 盘；数据必须当场送出。

.PARAMETER Mode
    fast  轻量档，递归项按小预算裁剪，通常 40~90 秒
    full  全量档，递归项放开预算，通常 3~8 分钟

.PARAMETER OutDir
    输出根目录。不指定时自动选择：E:\ > C:\ > %TEMP%

.PARAMETER Upload
    采集完成后尝试上传

.PARAMETER Resume
    自动续采：在输出根目录里找最近一个未完成、且未超过续采窗口的会话，接着跑。
    不带本参数时，只要发现这样的会话也会自动续（安装包走的就是这条路）。
    想强制开新会话，用 -Fresh。

.PARAMETER ResumeWindowHours
    续采窗口，单位小时，默认 24。超过这个时间的未完成会话不再复用。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File collect.ps1 -Mode fast -Upload
#>
[CmdletBinding()]
param(
    [ValidateSet('fast','full')][string]$Mode = 'fast',
    [string]$OutDir,
    [switch]$Upload,
    [switch]$Resume,
    [switch]$Fresh,
    [int]$ResumeWindowHours = 24,
    [switch]$KeepWindow,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

# ---------------------------------------------------------------- 单实例
# 安装包每次装完都会触发一次启动。如果上一个采集还没跑完又起来一个，
# 两个进程会同时读写同一个 state.json，进度就乱了。后到的直接让路。
$script:Mutex = $null
try {
    $script:Mutex = New-Object System.Threading.Mutex($false, 'Local\schoolwjs_harvester_v1')
    if (-not $script:Mutex.WaitOne(0)) { exit 0 }
}
catch {
    # 拿不到互斥量不致命，宁可跑起来也不要不跑
}

# ---------------------------------------------------------------- 定位自身

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Definition
$LibDir = Join-Path $ScriptRoot 'lib'

# 供 Upload.ps1 定位 token.txt。装在 E 盘时这里就是持久目录，
# C 盘还原不会影响它，所以 token 放这里可以跨开机复用。
$script:HarvesterRoot = $ScriptRoot

. (Join-Path $LibDir 'Common.ps1')
. (Join-Path $LibDir 'Collect-System.ps1')
. (Join-Path $LibDir 'Collect-Software.ps1')
. (Join-Path $LibDir 'Collect-Runtime.ps1')
. (Join-Path $LibDir 'Collect-Network.ps1')
. (Join-Path $LibDir 'Collect-Tailscale.ps1')
. (Join-Path $LibDir 'Collect-Files.ps1')
. (Join-Path $LibDir 'Collect-Config.ps1')
. (Join-Path $LibDir 'Upload.ps1')

# ---------------------------------------------------------------- 输出目录

function Resolve-OutputRoot {
    param([string]$Requested)
    if ($Requested) { return $Requested }
    foreach ($drive in @('E:\','D:\','F:\')) {
        if (Test-Path -LiteralPath $drive) { return (Join-Path $drive 'schoolwjs-data') }
    }
    if (Test-Path -LiteralPath 'C:\') { return 'C:\schoolwjs-data' }
    return (Join-Path $env:TEMP 'schoolwjs-data')
}

$stamp = Get-Date -Format 'yyyy-MM-dd_HHmm'
$root = Resolve-OutputRoot -Requested $OutDir

# ---------------------------------------------------------------- 自动续采
# 上次很可能没采完就被老师「关闭所有程序」掐掉了。那种情况下不能再另起一个
# 新目录，否则前一次的进度和已上传清单就废了。这里先找有没有可接的会话。
$resumeDir = $null
$resumeState = $null

if (-not $Fresh) {
    $cands = @()
    if (Test-Path -LiteralPath $root) {
        $cands = @(Get-ChildItem -LiteralPath $root -Directory -Filter 'data_*' -ErrorAction SilentlyContinue |
                   Sort-Object LastWriteTime -Descending)
    }

    foreach ($c in $cands) {
        $sp = Join-Path $c.FullName 'state.json'
        if (-not (Test-Path -LiteralPath $sp)) { continue }
        try {
            $s = Get-Content -LiteralPath $sp -Raw -Encoding UTF8 | ConvertFrom-Json
        }
        catch { continue }

        # 已经彻底跑完（采完且全部送达）的会话不再复用
        if ($s.status -eq 'complete') { continue }

        # 太久以前的也不接，避免把上周的残留当成本次任务
        $ageHours = ((Get-Date) - $c.LastWriteTime).TotalHours
        if ($ageHours -gt $ResumeWindowHours) { continue }

        $resumeDir = $c.FullName
        $resumeState = $s
        break
    }
}

if ($resumeDir) {
    $sessionDir = $resumeDir
    # 目录名形如 data_2026-12-11_2142，把 stamp 还原出来，保证上传路径前后一致
    $dirLeaf = [System.IO.Path]::GetFileName($resumeDir)
    if ($dirLeaf -like 'data_*') { $stamp = $dirLeaf.Substring(5) }
}
else {
    # 显式传了 -Resume 却找不到可续会话，说明上次已经彻底跑完或者超出窗口。
    # 这时候不该悄悄新开一个会话冒充"续上了"，直接明说。
    if ($Resume) {
        $logHint = '没有找到可续的会话：可能已全部完成，或超出续采窗口，或指定了 -Fresh'
        if (Test-Path -LiteralPath $root) {
            $logHint = $logHint + ('（输出根目录：' + $root + '）')
        }
        Write-Log $logHint -Level WARN
        exit 2
    }
    $sessionDir = Join-Path $root ('data_' + $stamp)
}

$identity = Get-ComputerIdentity
$statePath = Join-Path $sessionDir 'state.json'
$logPath = Join-Path $sessionDir '_logs\harvest.log'

Initialize-Directory -Path $sessionDir | Out-Null
Initialize-Directory -Path (Join-Path $sessionDir '_logs') | Out-Null
Set-LogFile -Path $logPath

$script:MaxFiles = if ($Mode -eq 'full') { 8000 } else { 1200 }

# 目录统计的时间预算（秒）。真机实测 program-files-tree 在冷缓存下
# 单靠遍历就要 227 秒，必须设上限，否则整轮采集会被单项拖垮。
$script:TreeBudgetSeconds = if ($Mode -eq 'full') { 40 } else { 15 }

# 配置内容层单次最多收多少个配置文件。600 个按平均 20KB 算约 12MB 原始体积，
# 压完 2-4MB。再多就会把 full 档拖到十几分钟，广播窗口扛不住。
$script:MaxConfigFiles = 600

Write-Log '========================================' -Level STEP
Write-Log ("schoolwjs 采集器启动  模式={0}" -f $Mode) -Level STEP
Write-Log ("主机={0}  用户={1}" -f $identity.computer, $identity.user)
Write-Log ("输出={0}" -f $sessionDir)
Write-Log ("管理员={0}  PS版本={1}" -f (Test-IsAdmin), $PSVersionTable.PSVersion)
Write-Log '========================================' -Level STEP

if (-not (Test-IsAdmin)) {
    Write-Log '未以管理员运行：部分项（防火墙、进程命令行、驱动）会缺失。' -Level WARN
}

# ---------------------------------------------------------------- 断点状态

# status 取值：
#   running   采集中
#   collected 采集完成，但仍有个别文件没送达
#   complete  采集完成且全部送达，下次不会再接这个会话
$state = @{
    done         = @()
    failed       = @()
    uploaded     = @()
    status       = 'running'
    startedAt    = (Get-Date).ToString('s')
    remotePrefix = ''
}

if ($resumeState) {
    $state.done         = @($resumeState.done)
    $state.failed       = @($resumeState.failed)
    $state.uploaded     = @($resumeState.uploaded)
    $state.startedAt    = if ($resumeState.startedAt) { $resumeState.startedAt } else { $state.startedAt }
    $state.remotePrefix = if ($resumeState.remotePrefix) { $resumeState.remotePrefix } else { '' }
    $state.status       = 'running'

    Write-Log ("断点续采：接上 {0}，已完成 {1} 项、已送达 {2} 项" -f `
        [System.IO.Path]::GetFileName($sessionDir), $state.done.Count, $state.uploaded.Count) -Level OK
}

function Save-State {
    try {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $json = $state | ConvertTo-Json -Depth 6
        [System.IO.File]::WriteAllText($statePath, $json, $utf8NoBom)
    }
    catch { }
}

# ---------------------------------------------------------------- 任务表

# Type: text | csv | json
# 顺序按「轻量→重量」排，保证被中途关掉时已经拿到最值钱的部分
$items = @(
    @{ Id='system-info';          File='system-info.txt';            Cat='系统/硬件/账户'; Type='text'; Action={ Get-SystemInfoText } },
    @{ Id='local-users';          File='local-users.csv';            Cat='系统/硬件/账户'; Type='csv';  Action={ Get-LocalUserRows } },
    @{ Id='admin-members';        File='admin-members.csv';          Cat='系统/硬件/账户'; Type='csv';  Action={ Get-AdminMemberRows } },
    @{ Id='hotfixes';            File='hotfixes.csv';               Cat='系统/硬件/账户'; Type='csv';  Action={ Get-HotfixRows } },
    @{ Id='pagefile';            File='pagefile.csv';               Cat='系统/硬件/账户'; Type='csv';  Action={ Get-PagefileRows } },
    @{ Id='power-scheme';        File='power-scheme.txt';           Cat='系统/硬件/账户'; Type='text'; Action={ Get-PowerSchemeText } },
    @{ Id='env-vars';            File='env-vars.csv';               Cat='系统/硬件/账户'; Type='csv';  Action={ Get-EnvVarRows } },

    @{ Id='installed-programs';  File='installed-programs.csv';     Cat='软件';          Type='csv';  Action={ Get-InstalledProgramRows } },
    @{ Id='restore-software-hits';File='restore-software-hits.csv'; Cat='软件';          Type='csv';  Headers=@('MatchedKeyword','Name','Version','Publisher','InstallLocation'); Action={ Get-RestoreSoftwareHits } },
    @{ Id='drivers';             File='drivers.csv';                Cat='软件';          Type='csv';  Action={ Get-DriverRows } },

    @{ Id='services';            File='services.csv';               Cat='服务/任务/进程/自启'; Type='csv'; Action={ Get-ServiceRows } },
    @{ Id='processes';           File='processes.csv';              Cat='服务/任务/进程/自启'; Type='csv'; Action={ Get-ProcessRows } },
    @{ Id='startup-registry';    File='startup-registry.csv';       Cat='服务/任务/进程/自启'; Type='csv'; Action={ Get-StartupRegistryRows } },
    @{ Id='startup-folders';     File='startup-folders.csv';        Cat='服务/任务/进程/自启'; Type='csv'; Action={ Get-StartupFolderRows } },
    @{ Id='scheduled-tasks';     File='scheduled-tasks.csv';        Cat='服务/任务/进程/自启'; Type='csv'; Action={ Get-ScheduledTaskRows } },

    @{ Id='ipconfig-all';        File='ipconfig-all.txt';           Cat='网络/端口/防火墙'; Type='text'; Action={ Get-IpconfigText } },
    @{ Id='route-print';         File='route-print.txt';            Cat='网络/端口/防火墙'; Type='text'; Action={ Get-RouteText } },
    @{ Id='arp-table';           File='arp-table.txt';              Cat='网络/端口/防火墙'; Type='text'; Action={ Get-ArpText } },
    @{ Id='netstat-all';         File='netstat-all.txt';            Cat='网络/端口/防火墙'; Type='text'; Action={ Get-NetstatText } },
    @{ Id='hosts';               File='hosts.txt';                  Cat='网络/端口/防火墙'; Type='text'; Action={ Get-HostsText } },
    @{ Id='firewall-profiles';   File='firewall-profiles.csv';      Cat='网络/端口/防火墙'; Type='csv';  Action={ Get-FirewallProfileRows } },
    @{ Id='smb-shares';          File='smb-shares.csv';             Cat='网络/端口/防火墙'; Type='csv';  Action={ Get-SmbShareRows } },
    @{ Id='firewall-rules';      File='firewall-rules.csv';         Cat='网络/端口/防火墙'; Type='csv';  Action={ Get-FirewallRuleRows } },

    @{ Id='tailscale-status';    File='tailscale-status.txt';       Cat='Tailscale';     Type='text'; Action={ Get-TailscaleStatusText } },
    @{ Id='tailscale-status-json';File='tailscale-status.json';     Cat='Tailscale';     Type='text'; Action={ Get-TailscaleStatusJson } },
    @{ Id='tailscale-netcheck';  File='tailscale-netcheck.txt';     Cat='Tailscale';     Type='text'; Action={ Get-TailscaleNetcheckText } },
    @{ Id='tailscale-files';     File='tailscale-files.csv';        Cat='Tailscale';     Type='csv';  Headers=@('Root','RelativePath','SizeBytes','LastWrite'); Action={ Get-TailscaleFileRows } },

    @{ Id='events-error-24h';    File='events-error-24h.csv';       Cat='文件系统/事件/管控文件树'; Type='csv'; Action={ Get-EventErrorRows -MaxEvents 300 } },

    # 以下三项递归开销大，放最后
    @{ Id='appdata-folders';     File='appdata-folders.csv';        Cat='软件';          Type='csv';  Action={ Get-AppDataFolderRows -BudgetSeconds ([int]($script:TreeBudgetSeconds / 2)) } },
    @{ Id='program-files-tree';  File='program-files-tree.csv';     Cat='软件';          Type='csv';  Action={ Get-ProgramFilesTreeRows -BudgetSeconds $script:TreeBudgetSeconds } },
    @{ Id='control-software-files';File='control-software-files.csv';Cat='文件系统/事件/管控文件树'; Type='csv'; Action={ (Get-ControlSoftwareFileRows -MaxFiles $script:MaxFiles).Rows } },
    @{ Id='user-and-edrive-files';File='user-and-edrive-files.csv'; Cat='文件系统/事件/管控文件树'; Type='csv'; Action={ (Get-UserAndDriveFileRows -MaxFiles $script:MaxFiles).Rows } }
)

# ---------------------------------------------------------------- 配置内容层
# 只有 full 档才跑。fast 档的意义是「快到杀不住」，塞进这一层就失去意义了。
# 顺序刻意排在最后：万一被掐，画像层的 32 个文件已经全部送走了。
if ($Mode -eq 'full') {
    $items += @(
        @{ Id='registry-hkcu-software'; File='registry-hkcu-software.csv'; Cat='配置内容'; Type='csv';
           Action={ Get-RegistryConfigRows -Hive HKCU -RootPath 'Software' -MaxDepth 3 -MaxRows 8000 } },

        @{ Id='registry-hklm-software'; File='registry-hklm-software.csv'; Cat='配置内容'; Type='csv';
           Action={ Get-RegistryConfigRows -Hive HKLM -RootPath 'SOFTWARE' -MaxDepth 3 -MaxRows 8000 } },

        @{ Id='config-files-index'; File='config-files-index.csv'; Cat='配置内容'; Type='csv';
           Action={ Get-ConfigBundle -MaxFiles $script:MaxConfigFiles -DestDir $sessionDir } },

        @{ Id='config-files-zip'; File='config-files.zip'; Cat='配置内容'; Type='filepath';
           Action={ Compress-ConfigBundle -SessionDir $sessionDir } }
    )
}

# ---------------------------------------------------------------- 执行

# 上传后端只探测一次，之后每采完一个文件立刻推进去。
# 目的：老师中途按「关闭所有程序」时，已采的部分已经在服务器上了。
$uploader = $null
$remotePrefix = ''
$cfg = $null
if ($Upload) {
    if (-not $ConfigPath) { $ConfigPath = Join-Path $ScriptRoot 'config.json' }
    $cfg = Get-Config -Path $ConfigPath
    if ($cfg) {
        # 续采必须沿用上次的远端路径，否则同一台机器的同一批次会散成两个目录
        if ($state.remotePrefix) {
            $remotePrefix = $state.remotePrefix
            Write-Log ("沿用上传路径 {0}" -f $remotePrefix)
        }
        else {
            $remotePrefix = ('data/{0}/{1}' -f (Get-Date -Format 'yyyy-MM-dd'), $stamp)
            $state.remotePrefix = $remotePrefix
            Save-State
        }

        $uploader = Initialize-Uploader -Config $cfg
        if (-not $uploader) {
            Write-Log '所有上传后端均不可达，转为纯本地模式（回宿舍再补传）' -Level WARN
        }
    }
    else {
        Write-Log ("未找到配置 {0}，转为纯本地模式" -f $ConfigPath) -Level WARN
    }
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$written = New-Object System.Collections.ArrayList
$pushedCount = 0

# 续采开场：把上次「已经采到、但还没来得及送达」的文件先补推一遍。
# 这些是上一次被杀时最值钱的残留，优先抢救。
if ($uploader -and $state.done.Count -gt 0) {
    $uploadedSet = @($state.uploaded)
    $backfill = 0

    foreach ($doneId in $state.done) {
        $item = $items | Where-Object { $_.Id -eq $doneId } | Select-Object -First 1
        if (-not $item) { continue }
        if ($uploadedSet -contains $item.File) { continue }

        $p = Join-Path $sessionDir $item.File
        if (-not (Test-Path -LiteralPath $p)) { continue }

        $ok = Push-SingleFile -Uploader $uploader -LocalFile $p `
                -RemotePath ('{0}/{1}' -f $remotePrefix, $item.File) `
                -Machine $identity.computer -Session $stamp
        if ($ok) {
            $state.uploaded = @($state.uploaded) + $item.File
            Save-State
            $pushedCount++
            $backfill++
        }
    }

    if ($backfill -gt 0) {
        Write-Log ("补传上次遗留 {0} 个文件" -f $backfill) -Level OK
    }
}

foreach ($it in $items) {
    $target = Join-Path $sessionDir $it.File

    if ($state.done -contains $it.Id -and (Test-Path -LiteralPath $target)) {
        Write-Log ("跳过（已完成）{0}" -f $it.File)
        [void]$written.Add([PSCustomObject]@{ Id=$it.Id; File=$it.File; Cat=$it.Cat; Status='skipped' })
        continue
    }

    Write-Log ("[{0}/{1}] {2}" -f ($written.Count + 1), $items.Count, $it.File) -Level STEP

    $data = $null
    try {
        $data = & $it.Action
    }
    catch {
        Add-HarvestError -Stage $it.Id -Message $_.Exception.Message
        $state.failed = @($state.failed) + $it.Id
        Save-State
        [void]$written.Add([PSCustomObject]@{ Id=$it.Id; File=$it.File; Cat=$it.Cat; Status='failed' })
        continue
    }

    try {
        switch ($it.Type) {
            'text' { Write-TextFile -Path $target -Content ([string]$data) }
            'csv'  {
                if ($null -eq $data -or @($data).Count -eq 0) {
                    # 无数据也要留表头，否则下游拿到 0 字节文件无法判断字段口径
                    $hdr = ''
                    if ($it.ContainsKey('Headers') -and $it.Headers) {
                        $hdr = (($it.Headers | ForEach-Object { '"' + $_ + '"' }) -join ',') + "`r`n"
                    }
                    Write-TextFile -Path $target -Content $hdr
                    if ($hdr) {
                        Write-Log ("    {0} 无数据（已写表头占位）" -f $it.File) -Level WARN
                    }
                    else {
                        Write-Log ("    {0} 无数据（已写空文件占位）" -f $it.File) -Level WARN
                    }
                }
                else {
                    Export-CsvFile -Data $data -Path $target
                }
            }
            'json' { Export-JsonFile -Object $data -Path $target }
            'filepath' {
                # Action 已经在 sessionDir 里生成好文件，这里只做存在性校验。
                # 返回空说明没东西可压（比如一个配置文件都没找到），不算失败。
                $p = [string]$data
                if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path -LiteralPath $p)) {
                    $target = Join-Path $sessionDir $it.File
                    Write-TextFile -Path $target -Content ''
                    Write-Log ("    {0} 未生成（无匹配内容）" -f $it.File) -Level WARN
                }
                else {
                    $target = $p
                }
            }
        }
        $state.done = @($state.done) + $it.Id
        Save-State

        # 采完一项立刻送走：即使下一秒被老师杀掉，这一项也已到服务器
        if ($uploader) {
            $ok = Push-SingleFile -Uploader $uploader -LocalFile $target `
                    -RemotePath ('{0}/{1}' -f $remotePrefix, $it.File) `
                    -Machine $identity.computer -Session $stamp
            if ($ok) {
                $pushedCount++
                if (@($state.uploaded) -notcontains $it.File) {
                    $state.uploaded = @($state.uploaded) + $it.File
                    Save-State
                }
                Write-Log ('    ↑ 已送达 {0}' -f $it.File) -Level OK
            }
        }

        [void]$written.Add([PSCustomObject]@{ Id=$it.Id; File=$it.File; Cat=$it.Cat; Status='ok' })
    }
    catch {
        Add-HarvestError -Stage $it.Id -Message $_.Exception.Message
        [void]$written.Add([PSCustomObject]@{ Id=$it.Id; File=$it.File; Cat=$it.Cat; Status='failed' })
    }
}

$sw.Stop()
$elapsed = [int]$sw.Elapsed.TotalSeconds

# ---------------------------------------------------------------- MANIFEST

function New-Manifest {
    param([string]$Dir, $Written, [string]$Mode, [int]$Elapsed, [string]$Stamp)

    $sb = New-Object System.Text.StringBuilder
    $files = Get-ChildItem -LiteralPath $Dir -File -Force | Sort-Object Name
    $totalBytes = ($files | Measure-Object -Property Length -Sum).Sum
    if (-not $totalBytes) { $totalBytes = 0 }

    # 机型信息取不到不能影响清单生成，整句兜底
    $modelText = ''
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        if ($cs -and $cs.Model) { $modelText = $cs.Model }
    } catch { $modelText = '' }

    [void]$sb.AppendLine(('# 原始数据清单 · {0}' -f $Stamp))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(('> 采集主机：{0}（{1}）' -f $env:COMPUTERNAME, $modelText))
    [void]$sb.AppendLine(('> 采集时间：{0}，模式 {1}，耗时 {2} 秒' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Mode, $Elapsed))
    [void]$sb.AppendLine(('> 文件数：{0}，合计 {1}' -f $files.Count, (Format-Bytes ([int64]$totalBytes))))
    [void]$sb.AppendLine('> 字段口径见 `DATA-DICTIONARY.md`。')
    [void]$sb.AppendLine('')

    $groups = $Written | Group-Object Cat
    foreach ($g in $groups) {
        [void]$sb.AppendLine(('## {0}（{1}）' -f $g.Name, $g.Count))
        $i = 1
        foreach ($w in $g.Group) {
            $f = Join-Path $Dir $w.File
            $size = 0
            $lines = ''
            if (Test-Path -LiteralPath $f) {
                $size = (Get-Item -LiteralPath $f).Length
                if ($w.File -like '*.csv') {
                    $n = (Get-Content -LiteralPath $f -ErrorAction SilentlyContinue).Count
                    if ($n -gt 1) { $lines = ('，{0} 条' -f ($n - 1)) }
                }
            }
            $mark = ''
            if ($w.Status -ne 'ok') { $mark = ('  [{0}]' -f $w.Status) }
            [void]$sb.AppendLine(('{0}. {1} —— {2}{3}{4}' -f $i, $w.File, (Format-Bytes ([int64]$size)), $lines, $mark))
            $i++
        }
        [void]$sb.AppendLine('')
    }

    if ($script:HarvestErrors.Count -gt 0) {
        [void]$sb.AppendLine('## 采集失败项')
        foreach ($e in $script:HarvestErrors) {
            [void]$sb.AppendLine(('- {0}：{1}' -f $e.stage, $e.message))
        }
        [void]$sb.AppendLine('')
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $Dir 'MANIFEST.md'), $sb.ToString(), $utf8NoBom)
}

New-Manifest -Dir $sessionDir -Written $written -Mode $Mode -Elapsed $elapsed -Stamp $stamp

$okCount = @($written | Where-Object { $_.Status -eq 'ok' }).Count
$failCount = @($written | Where-Object { $_.Status -eq 'failed' }).Count
$skipCount = @($written | Where-Object { $_.Status -eq 'skipped' }).Count
$pkgSize = (Get-ChildItem -LiteralPath $sessionDir -Recurse -File -Force | Measure-Object -Property Length -Sum).Sum

Write-Log '----------------------------------------' -Level STEP
Write-Log ("采集完成：成功 {0} / 失败 {1} / 跳过 {2}，耗时 {3}s，共 {4}" -f $okCount, $failCount, $skipCount, $elapsed, (Format-Bytes ([int64]$pkgSize))) -Level OK
Write-Log ("输出目录：{0}" -f $sessionDir) -Level OK

# ---------------------------------------------------------------- 打包

$zipPath = $sessionDir.TrimEnd([char]'\') + '.zip'
try {
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    [System.IO.Compression.ZipFile]::CreateFromDirectory($sessionDir, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    $zipSize = (Get-Item -LiteralPath $zipPath).Length
    Write-Log ("已打包：{0}（{1}）" -f $zipPath, (Format-Bytes $zipSize)) -Level OK
}
catch {
    Add-HarvestWarning -Stage 'zip' -Message ('打包失败: ' + $_.Exception.Message)
}

# ---------------------------------------------------------------- 上传结果汇总

if ($Upload) {
    if ($uploader) {
        Write-Log ('即时上传：{0}/{1} 个文件已送达（后端 {2}）' -f $pushedCount, $okCount, $uploader.backend) -Level OK
    }
    else {
        Write-Log '本地模式：全部数据留在本机，需回宿舍补传' -Level WARN
    }

    $needRetry = ($pushedCount -lt $okCount) -or (-not $uploader)
    if ($needRetry) {
        $backendName = $null
        if ($uploader) { $backendName = $uploader.backend }
        $pending = [ordered]@{
            machine      = $identity.computer
            session      = $stamp
            createdAt    = (Get-Date).ToString('s')
            packageDir   = $sessionDir
            zipPath      = $zipPath
            collectedOk  = $okCount
            uploadedOk   = $pushedCount
            backend      = $backendName
            remotePrefix = $remotePrefix
            hint         = '回宿舍后执行 upload-only.ps1 -Dir <packageDir> 补传未送达文件'
        }
        Export-JsonFile -Object $pending -Path (Join-Path $sessionDir 'UPLOAD-PENDING.json')
        Write-Log ('已写待补传清单：{0}' -f (Join-Path $sessionDir 'UPLOAD-PENDING.json')) -Level WARN
    }
}

# ---------------------------------------------------------------- 收尾

# 定状态。这决定下次启动会不会把这个会话捡起来接着跑：
#   还在缺东西 -> collected，下次自动补；全都齐了 -> complete，下次开新会话
$allDelivered = $false
if ($Upload -and $uploader -and $okCount -gt 0) {
    $delivered = @($state.uploaded).Count
    $allDelivered = ($delivered -ge $okCount)
}

if (-not $Upload) {
    # 纯本地模式永远算没跑完，等回宿舍补传
    $state.status = 'collected'
    Save-State
}
elseif ($allDelivered) {
    $state.status = 'complete'
    Save-State
}
else {
    $state.status = 'collected'
    Save-State
}

Write-Log ("会话状态：{0}" -f $state.status)

Write-Log '========================================' -Level STEP
Write-Log '全部结束。' -Level STEP

# 广播期间窗口不可见、鼠标被拦截，任何等待都没有意义，默认立刻退出。
# 想留窗口看结果（机房外场景）再加 -KeepWindow。
if ($KeepWindow) {
    Write-Log '窗口保留 30 秒，可查看上面的汇总。'
    Start-Sleep -Seconds 30
}