# Payload.ps1 —— 软件载荷层
# 目标：把装在这台机器上的软件本体（安装目录）打包带走，而不只是记一行「装了什么」。
#
# 设计取舍：
#   1. 一个软件打一个 zip，而不是全部塞一个。断点续采的粒度就是「软件」——
#      传完的下次不再传，只有正在传的那个会重来。
#   2. 有总预算（默认 300MB）和单包上限（默认 200MB）。机房机器上 Visual Studio
#      这种目录动辄几 GB，无限制会把 30 分钟窗口吃光。
#   3. 打包用 .NET 的 ZipFile，不用 Compress-Archive（后者对几万文件极慢）。
#   4. 排除系统目录：Windows、WindowsApps、Common Files、DriverStore 这些不是「软件」。

function Get-UninstallEntries {
    $rows = New-Object System.Collections.ArrayList
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($k in $keys) {
        $items = @()
        try { $items = Get-ItemProperty -Path $k -ErrorAction SilentlyContinue } catch { continue }
        foreach ($i in $items) {
            if (-not $i.InstallLocation) { continue }
            $loc = ([string]$i.InstallLocation).Trim().Trim('"').TrimEnd('\')
            if ([string]::IsNullOrWhiteSpace($loc)) { continue }
            [void]$rows.Add([PSCustomObject]@{
                Name            = [string]$i.DisplayName
                Version         = [string]$i.DisplayVersion
                Publisher       = [string]$i.Publisher
                Location        = $loc
                EstimatedSizeKB = $i.EstimatedSize
            })
        }
    }
    return $rows
}

function Test-PayloadLocationAllowed {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if ($Path.Length -lt 9) { return $false }
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    # 只收目录，不收单个 exe
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    }
    catch { return $false }

    $blocked = @(
        "$env:SystemRoot",
        "$env:SystemRoot\System32",
        "$env:SystemRoot\SysWOW64",
        "$env:SystemRoot\WinSxS",
        "$env:SystemRoot\DriverStore",
        "$env:SystemRoot\Installer",
        "$env:ProgramFiles\WindowsApps",
        "$env:ProgramFiles\Common Files",
        "${env:ProgramFiles(x86)}\Common Files",
        "$env:ProgramData\Package Cache"
    )
    $p = $Path.TrimEnd('\').ToLower()
    foreach ($b in $blocked) {
        if ([string]::IsNullOrWhiteSpace($b)) { continue }
        $bb = $b.TrimEnd('\').ToLower()
        if ($p -eq $bb -or $p.StartsWith($bb + '\')) { return $false }
    }
    # 顶层 Program Files 本身不算某个软件
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        if ($p -eq $root.TrimEnd('\').ToLower()) { return $false }
    }
    return $true
}

function Get-SafeZipName {
    param([string]$Name, [string]$Version, [int]$Index)
    $base = if ([string]::IsNullOrWhiteSpace($Name)) { 'unknown' } else { $Name }
    if (-not [string]::IsNullOrWhiteSpace($Version)) { $base = $base + '_' + $Version }
    # 不能只靠 GetInvalidFileNameChars：它在 Linux 上不把 ':' 当非法字符，
    # 而这些包最终要在 Windows 上解开，必须用固定的跨平台黑名单。
    $bad = @('"', '<', '>', '|', ':', '*', '?', '\\', '/') + [System.IO.Path]::GetInvalidFileNameChars()
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $base.ToCharArray()) {
        if ($bad -contains $ch) { [void]$sb.Append('_') }
        elseif ([int]$ch -lt 32) { [void]$sb.Append('_') }
        else { [void]$sb.Append($ch) }
    }
    $s = $sb.ToString().Trim()
    if ($s.Length -gt 60) { $s = $s.Substring(0, 60) }
    return ('{0:D3}_{1}.zip' -f $Index, $s)
}

function Get-SoftwarePayload {
    param(
        [string]$SessionDir,
        [int]$BudgetMB = 300,
        [int]$MaxPerPackageMB = 200
    )
    $result = New-Object System.Collections.ArrayList
    if ($BudgetMB -le 0) { return $result }

    $payloadDir = Join-Path $SessionDir 'payload'
    try { Initialize-Directory -Path $payloadDir | Out-Null } catch { }

    # 增量：上一次已经打好的包直接复用，不重复压缩（被打断后再跑很快）
    $existing = @()
    try { $existing = @(Get-ChildItem -LiteralPath $payloadDir -Filter '*.zip' -File -ErrorAction SilentlyContinue) } catch { }
    if ($existing.Count -gt 0) {
        Write-Log ("软件载荷：复用上次已打包的 {0} 个文件" -f $existing.Count)
        foreach ($e in $existing) { [void]$result.Add($e.FullName) }
        return $result
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue

    $entries = @()
    try { $entries = @(Get-UninstallEntries) } catch {
        Add-HarvestError -Stage 'software-payload' -Message ('读取卸载信息失败: ' + $_.Exception.Message)
        return $result
    }

    # 去重 + 过滤
    $seen = @{}
    $cands = New-Object System.Collections.ArrayList
    foreach ($e in $entries) {
        if (-not (Test-PayloadLocationAllowed -Path $e.Location)) { continue }
        $key = $e.Location.ToLower()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$cands.Add($e)
    }

    # 体积靠估算值先粗排，避免对大目录做全量遍历
    $cands = @($cands | Sort-Object { if ($_.EstimatedSizeKB) { [int]$_.EstimatedSizeKB } else { 0 } } -Descending)

    $budgetBytes = [int64]$BudgetMB * 1MB
    $perPkgBytes = [int64]$MaxPerPackageMB * 1MB
    $used = [int64]0
    $index = 0

    foreach ($c in $cands) {
        if ($used -ge $budgetBytes) {
            Write-Log ("软件载荷：已达到 {0} MB 预算，后续不再打包" -f $BudgetMB) -Level WARN
            break
        }
        $size = [int64]0
        try { $size = [int64](Get-DirSizeBytes -Path $c.Location) } catch { continue }
        if ($size -le 0) { continue }
        if ($size -gt $perPkgBytes) {
            Write-Log ("    跳过 {0}：{1} 超过单包上限 {2} MB" -f $c.Name, (Format-Bytes $size), $MaxPerPackageMB)
            continue
        }
        if (($used + $size) -gt $budgetBytes) {
            Write-Log ("    跳过 {0}：{1} 会超出总预算" -f $c.Name, (Format-Bytes $size))
            continue
        }

        $index++
        $zipName = Get-SafeZipName -Name $c.Name -Version $c.Version -Index $index
        $zipPath = Join-Path $payloadDir $zipName
        try {
            [System.IO.Compression.ZipFile]::CreateFromDirectory(
                $c.Location, $zipPath,
                [System.IO.Compression.CompressionLevel]::Fastest, $false)
            $zipSize = (Get-Item -LiteralPath $zipPath).Length
            $used += $size
            [void]$result.Add($zipPath)
            Write-Log ("    打包 {0}  原始 {1} → zip {2}" -f $c.Name, (Format-Bytes $size), (Format-Bytes $zipSize))
        }
        catch {
            Add-HarvestError -Stage 'software-payload' -Message ('打包失败 ' + $c.Name + ': ' + $_.Exception.Message)
            try { if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force } } catch { }
        }
    }

    Write-Log ("软件载荷：共 {0} 个包，原始合计 {1}" -f $result.Count, (Format-Bytes $used))
    return $result
}