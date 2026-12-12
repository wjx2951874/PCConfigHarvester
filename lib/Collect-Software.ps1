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

# 9. program-files-tree.csv —— Program Files 两级目录画像
function Get-ProgramFilesTreeRows {
    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
    $rows = New-Object System.Collections.ArrayList
    foreach ($root in $roots) {
        $dirs = @()
        try { $dirs = Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue } catch { }
        foreach ($d in $dirs) {
            $files = 0
            $bytes = [int64]0
            try {
                $m = Get-ChildItem -LiteralPath $d.FullName -Recurse -File -Force -ErrorAction SilentlyContinue |
                     Measure-Object -Property Length -Sum
                $files = $m.Count
                if ($m.Sum) { $bytes = [int64]$m.Sum }
            }
            catch { }
            [void]$rows.Add([PSCustomObject]@{
                Root        = $root
                Name        = $d.Name
                Files       = $files
                SizeMB      = [math]::Round($bytes / 1MB, 2)
                LastWrite   = $d.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
            })
        }
    }
    return $rows
}

# 10. appdata-folders.csv —— Local / Roaming 一级目录
function Get-AppDataFolderRows {
    $rows = New-Object System.Collections.ArrayList
    $bases = @(
        @{ Scope = 'Roaming'; Path = $env:APPDATA },
        @{ Scope = 'Local';   Path = $env:LOCALAPPDATA },
        @{ Scope = 'LocalLow';Path = (Join-Path $env:USERPROFILE 'AppData\LocalLow') }
    )
    foreach ($b in $bases) {
        if (-not $b.Path -or -not (Test-Path -LiteralPath $b.Path)) { continue }
        $dirs = @()
        try { $dirs = Get-ChildItem -LiteralPath $b.Path -Directory -Force -ErrorAction SilentlyContinue } catch { }
        foreach ($d in $dirs) {
            $files = 0
            $bytes = [int64]0
            try {
                $m = Get-ChildItem -LiteralPath $d.FullName -Recurse -File -Force -ErrorAction SilentlyContinue |
                     Measure-Object -Property Length -Sum
                $files = $m.Count
                if ($m.Sum) { $bytes = [int64]$m.Sum }
            }
            catch { }
            [void]$rows.Add([PSCustomObject]@{
                Scope     = $b.Scope
                Name      = $d.Name
                Files     = $files
                SizeMB    = [math]::Round($bytes / 1MB, 2)
                LastWrite = $d.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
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