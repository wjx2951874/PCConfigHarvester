#Requires -Version 5.1
<#
    Collect-Files.ps1 —— 第六类：文件系统 / 事件日志 / 管控软件文件树（3 个文件）
    这一层最慢，放在 fast 模式的末尾按预算裁剪。
#>

# 30. user-and-edrive-files.csv
function Get-UserAndDriveFileRows {
    param(
        [int]$MaxFiles = 5000,
        [string[]]$ExtraDrives = @('E:\')
    )
    $targets = New-Object System.Collections.ArrayList
    [void]$targets.Add(@{ Label = 'Desktop';   Path = [Environment]::GetFolderPath('Desktop') })
    [void]$targets.Add(@{ Label = 'Documents'; Path = [Environment]::GetFolderPath('MyDocuments') })
    [void]$targets.Add(@{ Label = 'Downloads'; Path = (Join-Path $env:USERPROFILE 'Downloads') })
    foreach ($d in $ExtraDrives) {
        if (Test-Path -LiteralPath $d) { [void]$targets.Add(@{ Label = $d.TrimEnd('\'); Path = $d }) }
    }

    $rows = New-Object System.Collections.ArrayList
    $truncated = $false
    foreach ($t in $targets) {
        if (-not $t.Path -or -not (Test-Path -LiteralPath $t.Path)) { continue }
        $files = @()
        try {
            $files = Get-ChildItem -LiteralPath $t.Path -Recurse -File -Force -ErrorAction SilentlyContinue
        }
        catch { continue }
        foreach ($f in $files) {
            if ($rows.Count -ge $MaxFiles) { $truncated = $true; break }
            [void]$rows.Add([PSCustomObject]@{
                Area     = $t.Label
                Path     = $f.FullName
                SizeBytes= $f.Length
                LastWrite= $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
            })
        }
        if ($truncated) { break }
    }
    return [PSCustomObject]@{ Rows = $rows; Truncated = $truncated }
}

# 31. events-error-24h.csv
function Get-EventErrorRows {
    param([int]$MaxEvents = 300, [int]$HoursBack = 24, [int]$MessageLimit = 240)
    $rows = New-Object System.Collections.ArrayList
    $start = (Get-Date).AddHours(-$HoursBack)
    try {
        $events = Get-WinEvent -FilterHashtable @{
            LogName   = @('System','Application')
            Level     = 2   # Error
            StartTime = $start
        } -MaxEvents $MaxEvents -ErrorAction Stop
    }
    catch {
        return $rows
    }
    foreach ($e in $events) {
        $msg = ''
        try {
            $msg = $e.Message
            if ($msg -and $msg.Length -gt $MessageLimit) { $msg = $msg.Substring(0, $MessageLimit) }
            if ($msg) { $msg = $msg -replace '\r?\n', ' ' }
        }
        catch { }
        [void]$rows.Add([PSCustomObject]@{
            TimeCreated = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
            LogName     = $e.LogName
            ProviderName= $e.ProviderName
            Id          = $e.Id
            LevelDisplayName = $e.LevelDisplayName
            Message     = $msg
        })
    }
    return $rows
}

# 32. control-software-files.csv —— 管控软件与关键组件文件树（不含内容）
function Get-ControlSoftwareFileRows {
    param([int]$MaxFiles = 5000)

    $groups = @(
        @{ Group = 'Seewo';    Roots = @(
            (Join-Path $env:ProgramFiles 'Seewo'),
            (Join-Path ${env:ProgramFiles(x86)} 'Seewo'),
            (Join-Path $env:ProgramData 'Seewo'),
            (Join-Path $env:LOCALAPPDATA 'Seewo')
        )},
        @{ Group = 'Mythware'; Roots = @(
            (Join-Path ${env:ProgramFiles(x86)} 'Mythware'),
            (Join-Path $env:ProgramFiles 'Mythware'),
            (Join-Path $env:ProgramData 'Mythware')
        )},
        @{ Group = 'TightVNC'; Roots = @(
            (Join-Path $env:ProgramFiles 'TightVNC'),
            (Join-Path ${env:ProgramFiles(x86)} 'TightVNC')
        )},
        @{ Group = 'Tailscale';Roots = @(
            (Join-Path $env:ProgramFiles 'Tailscale'),
            (Join-Path $env:ProgramData 'Tailscale')
        )},
        @{ Group = 'Easi';     Roots = @(
            (Join-Path $env:ProgramFiles 'EasiAgent'),
            (Join-Path ${env:ProgramFiles(x86)} 'EasiAgent'),
            (Join-Path $env:ProgramData 'EasiUpdate3'),
            (Join-Path $env:ProgramData 'EasiAgent')
        )},
        @{ Group = 'OpenSSH';  Roots = @(
            (Join-Path $env:ProgramFiles 'OpenSSH'),
            (Join-Path $env:ProgramData 'ssh')
        )}
    )

    $rows = New-Object System.Collections.ArrayList
    $hitRoots = New-Object System.Collections.ArrayList
    foreach ($g in $groups) {
        foreach ($r in $g.Roots) {
            if (-not $r) { continue }
            if (-not (Test-Path -LiteralPath $r)) { continue }
            [void]$hitRoots.Add([PSCustomObject]@{ Group = $g.Group; Root = $r })
            $files = @()
            try {
                $files = Get-ChildItem -LiteralPath $r -Recurse -File -Force -ErrorAction SilentlyContinue
            }
            catch { continue }
            foreach ($f in $files) {
                if ($rows.Count -ge $MaxFiles) { break }
                [void]$rows.Add([PSCustomObject]@{
                    Group                    = $g.Group
                    Root                     = $r
                    RelativePath             = $f.FullName.Substring($r.Length).TrimStart('\')
                    SizeBytes                = $f.Length
                    LastWrite                = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
                })
            }
        }
    }
    return [PSCustomObject]@{ Rows = $rows; HitRoots = $hitRoots }
}