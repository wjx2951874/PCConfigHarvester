#Requires -Version 5.1
<#
    Collect-Software.ps1 —— 第二类：软件（5 个文件）
#>

# 8. installed-programs.csv —— 三处 Uninstall 注册表
function Get-InstalledProgramRows {
    $locations = @(
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Hive = 'HKLM'; Arch = '64' },
        @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Hive = 'HKLM'; Arch = '32' },
        @{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Hive = 'HKCU'; Arch = '64' }
    )
    $rows = New-Object System.Collections.ArrayList
    foreach ($loc in $locations) {
        if (-not (Test-RegKey $loc.Path)) { continue }
        $keys = @()
        try { $keys = Get-ChildItem -LiteralPath $loc.Path -ErrorAction Stop } catch { continue }
        foreach ($k in $keys) {
            $p = $null
            try { $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction Stop } catch { continue }
            if ([string]::IsNullOrWhiteSpace($p.DisplayName)) { continue }

            $installDate = ''
            if ($p.InstallDate -and "$($p.InstallDate)".Length -eq 8) {
                $d = "$($p.InstallDate)"
                $installDate = '{0}-{1}-{2}' -f $d.Substring(0,4), $d.Substring(4,2), $d.Substring(6,2)
            }

            [void]$rows.Add([PSCustomObject]@{
                Name            = $p.DisplayName
                Version         = $p.DisplayVersion
                Publisher       = $p.Publisher
                InstallDate     = $installDate
                InstallLocation = $p.InstallLocation
                UninstallString = $p.UninstallString
                QuietUninstallString = $p.QuietUninstallString
                EstimatedSizeKB = $p.EstimatedSize
                RegistryKey     = $k.PSChildName
                Hive            = $loc.Hive
                Arch            = $loc.Arch
            })
        }
    }
    return ($rows | Sort-Object Name)
}

# 目录统计内核：.NET 枚举 + 时间预算
#
# 为什么不用 Get-ChildItem -Recurse | Measure-Object：
# 实测在 Windows Server 上，Program Files 单项冷缓存耗时 227 秒，把整轮采集
# 从设计目标 45 秒拖到 245 秒。原因是 Get-ChildItem 每个对象都要完整构造
# FileSystemInfo 并走管道，十万级文件时开销爆炸。
#
# 改用 DirectoryInfo.EnumerateFiles 直接拿 FileInfo，长度来自目录枚举本身
# 返回的元数据，无需额外 stat。外加 Deadline：到点即停并标记 Truncated，
# 保证这一项永远不会成为整轮采集的瓶颈。
#
# 已知取舍：权限不足的子目录会因异常被整体跳过（.NET 枚举不像
# Get-ChildItem -ErrorAction SilentlyContinue 那样逐项容错）。以管理员运行时
# 影响很小，Truncated 字段会暴露「没数完」这一事实。
function Get-TreeStats {
    param(
        [Parameter(Mandatory)][string]$Path,
        [datetime]$Deadline = [datetime]::MaxValue,
        [int]$MaxFiles = 0
    )
    $files = 0
    $bytes = [int64]0
    $truncated = $false
    $ops = 0
    $stack = New-Object System.Collections.Stack
    $stack.Push($Path)

    while ($stack.Count -gt 0) {
        if ([datetime]::UtcNow -gt $Deadline) { $truncated = $true; break }
        $cur = [string]$stack.Pop()

        try {
            $di = [System.IO.DirectoryInfo]::new($cur)
            foreach ($fi in $di.EnumerateFiles()) {
                try {
                    $files += 1
                    $bytes += $fi.Length
                } catch { }
                $ops += 1
                if ($MaxFiles -gt 0 -and $files -ge $MaxFiles) { $truncated = $true; break }
                if ($ops -ge 2000) {
                    $ops = 0
                    if ([datetime]::UtcNow -gt $Deadline) { $truncated = $true; break }
                }
            }
        } catch { }
        if ($truncated) { break }

        try {
            $di = [System.IO.DirectoryInfo]::new($cur)
            foreach ($sd in $di.EnumerateDirectories()) {
                $stack.Push($sd.FullName)
            }
        } catch { }
    }

    return [PSCustomObject]@{
        Files     = $files
        Bytes     = $bytes
        Truncated = $truncated
    }
}

# 9. program-files-tree.csv —— Program Files 两级目录画像
function Get-ProgramFilesTreeRows {
    param([int]$BudgetSeconds = 15)

    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
    $rows = New-Object System.Collections.ArrayList
    $deadline = [datetime]::UtcNow.AddSeconds($BudgetSeconds)

    foreach ($root in $roots) {
        $dirs = @()
        try { $dirs = Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue } catch { }
        $idx = 0
        foreach ($d in $dirs) {
            $idx++
            $now = [datetime]::UtcNow
            if ($now -gt $deadline) {
                [void]$rows.Add([PSCustomObject]@{
                    Root      = $root
                    Name      = $d.Name
                    Files     = ''
                    SizeMB    = ''
                    LastWrite = $d.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                    Truncated = 'skipped'
                })
                continue
            }
            # 按剩余目录数公平切分剩余预算，避免单个超大目录吃光全部配额，
            # 导致后面的目录连名字都统计不到（实测 Amazon 一个目录 22963 文件）
            $remainDirs = [math]::Max(1, $dirs.Count - $idx + 1)
            $share = ($deadline - $now).TotalSeconds / $remainDirs
            if ($share -lt 0.3) { $share = 0.3 }
            $dirDeadline = $now.AddSeconds($share)
            if ($dirDeadline -gt $deadline) { $dirDeadline = $deadline }
            $st = Get-TreeStats -Path $d.FullName -Deadline $dirDeadline -MaxFiles 50000
            [void]$rows.Add([PSCustomObject]@{
                Root      = $root
                Name      = $d.Name
                Files     = $st.Files
                SizeMB    = [math]::Round($st.Bytes / 1MB, 2)
                LastWrite = $d.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                Truncated = $(if ($st.Truncated) { 'yes' } else { '' })
            })
        }
    }
    return $rows
}

# 10. appdata-folders.csv —— Local / Roaming 一级目录
function Get-AppDataFolderRows {
    param([int]$BudgetSeconds = 10)

    $rows = New-Object System.Collections.ArrayList
    $deadline = [datetime]::UtcNow.AddSeconds($BudgetSeconds)
    $bases = @(
        @{ Scope = 'Roaming'; Path = $env:APPDATA },
        @{ Scope = 'Local';   Path = $env:LOCALAPPDATA },
        @{ Scope = 'LocalLow';Path = (Join-Path $env:USERPROFILE 'AppData\LocalLow') }
    )
    foreach ($b in $bases) {
        if (-not $b.Path -or -not (Test-Path -LiteralPath $b.Path)) { continue }
        $dirs = @()
        try { $dirs = Get-ChildItem -LiteralPath $b.Path -Directory -Force -ErrorAction SilentlyContinue } catch { }
        $idx = 0
        foreach ($d in $dirs) {
            $idx++
            $now = [datetime]::UtcNow
            if ($now -gt $deadline) {
                [void]$rows.Add([PSCustomObject]@{
                    Scope     = $b.Scope
                    Name      = $d.Name
                    Files     = ''
                    SizeMB    = ''
                    LastWrite = $d.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                    Truncated = 'skipped'
                })
                continue
            }
            $remainDirs = [math]::Max(1, $dirs.Count - $idx + 1)
            $share = ($deadline - $now).TotalSeconds / $remainDirs
            if ($share -lt 0.3) { $share = 0.3 }
            $dirDeadline = $now.AddSeconds($share)
            if ($dirDeadline -gt $deadline) { $dirDeadline = $deadline }
            $st = Get-TreeStats -Path $d.FullName -Deadline $dirDeadline -MaxFiles 50000
            [void]$rows.Add([PSCustomObject]@{
                Scope     = $b.Scope
                Name      = $d.Name
                Files     = $st.Files
                SizeMB    = [math]::Round($st.Bytes / 1MB, 2)
                LastWrite = $d.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                Truncated = $(if ($st.Truncated) { 'yes' } else { '' })
            })
        }
    }
    return $rows
}

# 11. drivers.csv —— driverquery 原始口径
function Get-DriverRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $raw = & driverquery.exe /fo csv /v 2>&1
        if ($raw -and $raw.Count -gt 1) {
            for ($i = 1; $i -lt $raw.Count; $i++) {
                $line = $raw[$i]
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                # 解析 CSV 行
                $fields = @()
                $cur = New-Object System.Text.StringBuilder
                $inQ = $false
                foreach ($ch in $line.ToCharArray()) {
                    if ($ch -eq '"') { $inQ = -not $inQ; continue }
                    if ($ch -eq ',' -and -not $inQ) { $fields += $cur.ToString(); $cur.Clear() | Out-Null; continue }
                    [void]$cur.Append($ch)
                }
                $fields += $cur.ToString()
                $f0=''; $f1=''; $f2=''; $f5=''; $f9=''
                if ($fields.Count -gt 0) { $f0 = $fields[0] }
                if ($fields.Count -gt 1) { $f1 = $fields[1] }
                if ($fields.Count -gt 2) { $f2 = $fields[2] }
                if ($fields.Count -gt 5) { $f5 = $fields[5] }
                if ($fields.Count -gt 9) { $f9 = $fields[9] }
                [void]$rows.Add([PSCustomObject]@{
                    ModuleName  = $f0
                    DisplayName = $f1
                    DriverType  = $f2
                    LinkDate    = $f5
                    Path        = $f9
                    Raw         = $line
                })
            }
        }
    }
    catch {
        [void]$rows.Add([PSCustomObject]@{ ModuleName='[driverquery 失败]'; DisplayName=$_.Exception.Message; DriverType=''; LinkDate=''; Path=''; Raw='' })
    }
    return $rows
}

# 12. restore-software-hits.csv —— 卸载表里的还原/影子类软件关键词扫描
function Get-RestoreSoftwareHits {
    $keywords = @(
        '还原','冰点','影子','Deep Freeze','DeepFreeze','Reborn','Rollback','RollBack',
        'Shadow Defender','ShadowDefender','Faronic','awake','保护卡','还原卡',
        'EDU','校园','机房','Clean Slate','Drive Vaccine','Time Freeze','Toolwiz'
    )
    $hits = New-Object System.Collections.ArrayList
    $programs = @()
    try { $programs = Get-InstalledProgramRows } catch { }
    foreach ($p in $programs) {
        $hay = "{0} {1} {2}" -f $p.Name, $p.Publisher, $p.InstallLocation
        foreach ($kw in $keywords) {
            if ($hay -like "*$kw*") {
                [void]$hits.Add([PSCustomObject]@{
                    MatchedKeyword = $kw
                    Name           = $p.Name
                    Version        = $p.Version
                    Publisher      = $p.Publisher
                    InstallLocation= $p.InstallLocation
                })
                break
            }
        }
    }
    return $hits
}