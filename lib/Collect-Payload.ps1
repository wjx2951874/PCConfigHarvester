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

# 管控/教学软件：用户最关心，预算再紧也优先打包
$script:PayloadPriorityKeywords = @(
    'Mythware', '极域', 'TopDomain', 'StudentMain', 'STUDSRV', 'MasterHelper',
    'Seewo', '希沃', 'Easi', 'guesttool',
    'TightVNC', 'tvnserver', 'NetSupport', 'Veyon', 'iTALC', 'LanStar', 'Netop',
    'Radmin', 'TeamViewer', 'AnyDesk', 'Sunlogin', 'ToDesk', '向日葵',
    'DeepFreeze', 'Shadow', '冰点', 'Ruijie', '锐捷', 'H3C', 'Sangfor', '深信服'
)

function Test-PayloadPriority {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    foreach ($k in $script:PayloadPriorityKeywords) {
        if ($Text -like ('*' + $k + '*')) { return $true }
    }
    return $false
}

function Get-PayloadFileList {
    # 递归列文件。跳过超大单文件（录屏、镜像）和重解析点（防止符号链接死循环）
    param([string]$Root, [long]$MaxSingleFileBytes = 100MB)

    $out = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    $stack.Push($Root)

    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        try {
            foreach ($d in [System.IO.Directory]::EnumerateDirectories($cur)) {
                try {
                    $di = New-Object System.IO.DirectoryInfo($d)
                    if (($di.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                    $stack.Push($d)
                }
                catch { }
            }
            foreach ($f in [System.IO.Directory]::EnumerateFiles($cur)) {
                try {
                    $fi = New-Object System.IO.FileInfo($f)
                    if ($fi.Length -gt $MaxSingleFileBytes) { continue }
                    [void]$out.Add($fi)
                }
                catch { }
            }
        }
        catch { }
    }
    return $out
}

function Close-PayloadChunk {
    # 封卷：关掉 zip、改名、立刻推送。返回分卷路径。
    param(
        [hashtable]$Chunk,
        [string]$Dir,
        $Uploader,
        [string]$RemotePrefix,
        [hashtable]$State,
        [string]$Machine,
        [string]$Session,
        [scriptblock]$OnPushed
    )

    if ($null -eq $Chunk.Archive) { return $null }

    try { $Chunk.Archive.Dispose() } catch { }
    try { $Chunk.Stream.Dispose() } catch { }
    $Chunk.Archive = $null
    $Chunk.Stream = $null
    $Chunk.Size = 0

    $final = Join-Path $Dir ('{0}_part{1:d3}.zip' -f $Chunk.Base, $Chunk.No)
    try { [System.IO.File]::Move($Chunk.Tmp, $final, $true) } catch { }

    if (-not $Uploader) { return $final }

    $rel = 'payload/' + (Split-Path -Leaf $final)
    if (@($State.uploaded) -contains $rel) { return $final }

    $ok = Push-SingleFile -Uploader $Uploader -LocalFile $final `
            -RemotePath ('{0}/{1}' -f $RemotePrefix, $rel) `
            -Machine $Machine -Session $Session
    if ($ok) {
        $State.uploaded = @($State.uploaded) + $rel
        if ($OnPushed) { & $OnPushed }
    }
    return $final
}

function Export-SoftwarePayloadStreaming {
    <#
    流式分卷上传软件本体。

    边打边传：每攒够 ChunkMB 就封一个标准 zip 立刻推走。
    老师中途关掉，最多丢最后一片；已传的分卷下次直接跳过。

    每个分卷都是独立可解压的 zip，7-Zip / 资源管理器都能打开。
    #>
    param(
        [Parameter(Mandatory)][string]$Dir,
        $Uploader,
        [string]$RemotePrefix,
        [hashtable]$State,
        [string]$Machine,
        [string]$Session,
        [int]$BudgetMB = 300,
        [int]$ChunkMB = 8,
        [scriptblock]$OnPushed
    )

    $result = [PSCustomObject]@{
        Packages = 0
        Chunks   = 0
        Pushed   = 0
        Bytes    = [long]0
        Skipped  = @()
    }

    $budgetBytes = [long]$BudgetMB * 1MB
    if ($budgetBytes -le 0) { return $result }
    if (-not (Test-Path -LiteralPath $Dir)) { Initialize-Directory -Path $Dir | Out-Null }

    $all = @()
    try { $all = @(Get-UninstallEntries) } catch { }

    $cand = @()
    foreach ($e in $all) {
        # 注意字段名：Get-UninstallEntries 返回的是 Location / EstimatedSizeKB，
        # 不是注册表里的 InstallLocation / EstimatedSize。写错会静默变成 0 个软件。
        $loc = [string]$e.Location
        if ([string]::IsNullOrWhiteSpace($loc)) { continue }
        if (-not (Test-Path -LiteralPath $loc)) { continue }
        if (-not (Test-PayloadLocationAllowed -Path $loc)) { continue }

        $sizeBytes = [long]0
        if ($null -ne $e.EstimatedSizeKB) {
            try { $sizeBytes = [long]$e.EstimatedSizeKB * 1KB } catch { }
        }

        $cand += [PSCustomObject]@{
            Name     = [string]$e.Name
            Version  = [string]$e.Version
            Location = $loc
            Priority = (Test-PayloadPriority -Text ($e.Name + ' ' + $loc))
            Size     = $sizeBytes
        }
    }

    # 管控软件优先；其余按占用从小到大。
    # 为什么不按大到小：一个大软件（Rtools 280MB、Visual Studio 几 GB）会把预算吃光，
    # 而小软件信息密度更高（版本、组件、注册表痕迹都在），同样体积能覆盖几十个软件。
    $cand = @($cand | Sort-Object -Property @{ Expression = { $_.Priority }; Descending = $true },
                                            @{ Expression = { $_.Size }; Descending = $false })

    $chunkBytes = [long]$ChunkMB * 1MB
    $usedBytes = [long]0
    $pkgIndex = 0

    foreach ($c in $cand) {
        if ($usedBytes -ge $budgetBytes) {
            $result.Skipped += ('{0}（预算已用尽）' -f $c.Name)
            continue
        }

        $files = @(Get-PayloadFileList -Root $c.Location)
        if ($files.Count -eq 0) { continue }

        # 单个软件最多占总预算一半，避免一个大目录把窗口吃干
        $pkgTotal = [long]0
        foreach ($pf in $files) { $pkgTotal += $pf.Length }
        # 优先级软件（紫域/希沃/VNC/冰点等）放宽到整个预算：
        # 希沃 EasiAgent 这类动辄 200–300MB，被 150MB 上限挡掉就失去意义了。
        $maxPerPkgBytes = [long]($budgetBytes * 0.5)
        if ($c.Priority) { $maxPerPkgBytes = $budgetBytes }
        if ($pkgTotal -gt $maxPerPkgBytes) {
            $result.Skipped += ('{0}（{1}，超过单包上限 {2}）' -f $c.Name, (Format-Bytes $pkgTotal), (Format-Bytes $maxPerPkgBytes))
            continue
        }

        $pkgIndex++
        $baseNoExt = [System.IO.Path]::GetFileNameWithoutExtension(
                        (Get-SafeZipName -Name $c.Name -Version $c.Version -Index $pkgIndex))

        $chunk = @{ Archive = $null; Stream = $null; Size = [long]0; No = 0; Tmp = $null; Base = $baseNoExt }
        $pkgBytes = [long]0
        $pkgChunks = 0
        $pkgPushed = 0

        foreach ($f in $files) {
            if (($usedBytes + $f.Length) -gt $budgetBytes) { break }

            # 当前卷快满了：先封卷推送
            if ($null -ne $chunk.Archive -and ($chunk.Size + $f.Length) -gt $chunkBytes) {
                $relPath = 'payload/' + (Split-Path -Leaf ((Close-PayloadChunk -Chunk $chunk -Dir $Dir `
                                -Uploader $Uploader -RemotePrefix $RemotePrefix -State $State `
                                -Machine $Machine -Session $Session -OnPushed $OnPushed)))
                $pkgChunks++
                if (@($State.uploaded) -contains $relPath) { $pkgPushed++ }
            }

            # 需要开新卷
            if ($null -eq $chunk.Archive) {
                $chunk.No++
                $chunk.Tmp = Join-Path $Dir ('{0}_part{1:d3}.zip.tmp' -f $chunk.Base, $chunk.No)
                $chunk.Stream = [System.IO.File]::Create($chunk.Tmp)
                $chunk.Archive = New-Object System.IO.Compression.ZipArchive($chunk.Stream, [System.IO.Compression.ZipArchiveMode]::Create)
                $chunk.Size = [long]0
            }

            $relName = $f.FullName.Substring($c.Location.Length).TrimStart('\', '/').Replace('\', '/')
            if ([string]::IsNullOrWhiteSpace($relName)) { $relName = $f.Name }

            try {
                $entry = $chunk.Archive.CreateEntry($relName, [System.IO.Compression.CompressionLevel]::Fastest)
                $es = $entry.Open()
                $src = [System.IO.File]::OpenRead($f.FullName)
                try { $src.CopyTo($es) } finally { $src.Dispose(); $es.Dispose() }
                $chunk.Size += $f.Length
                $pkgBytes += $f.Length
                $usedBytes += $f.Length
            }
            catch {
                # 文件被独占占用（dll 正在跑）是常态，跳过即可
            }
        }

        # 封最后一卷
        if ($null -ne $chunk.Archive) {
            $relPath = 'payload/' + (Split-Path -Leaf ((Close-PayloadChunk -Chunk $chunk -Dir $Dir `
                            -Uploader $Uploader -RemotePrefix $RemotePrefix -State $State `
                            -Machine $Machine -Session $Session -OnPushed $OnPushed)))
            $pkgChunks++
            if (@($State.uploaded) -contains $relPath) { $pkgPushed++ }
        }

        if ($pkgChunks -gt 0) {
            $result.Packages++
            $result.Chunks += $pkgChunks
            $result.Pushed += $pkgPushed
            $result.Bytes += $pkgBytes
            Write-Log ('    软件载荷：{0} → {1} 卷 / {2}，已送达 {3} 卷' -f `
                        $c.Name, $pkgChunks, (Format-Bytes $pkgBytes), $pkgPushed)
        }
    }

    Write-Log ('软件载荷：{0} 个软件 / {1} 个分卷 / 原始 {2} / 送达 {3} 卷' -f `
                $result.Packages, $result.Chunks, (Format-Bytes $result.Bytes), $result.Pushed) -Level OK
    if ($result.Skipped.Count -gt 0) {
        foreach ($sk in $result.Skipped) { Write-Log ('    跳过：{0}' -f $sk) -Level WARN }
    }
    return $result
}
