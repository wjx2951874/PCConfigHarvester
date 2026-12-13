#requires -Version 5.1
<#
补充采集项：日常痕迹与运行环境。

这些是「换台机器就完全不同」的东西——这台机器上装过什么运行库、
桌面上放了哪些快捷方式指向哪里、谁在监听哪些端口、共享给了谁。
单独看每一项价值不大，合起来能还原这台机器到底被怎么用。
#>

function Resolve-LnkTarget {
    param([string]$Path)
    $r = [PSCustomObject]@{ Target = ''; Arguments = ''; WorkDir = '' }
    try {
        $sh = New-Object -ComObject WScript.Shell
        $lnk = $sh.CreateShortcut($Path)
        $r.Target = $lnk.TargetPath
        $r.Arguments = $lnk.Arguments
        $r.WorkDir = $lnk.WorkingDirectory
        [System.Runtime.InteropServices.Marshal]::ReleaseComObject($sh) | Out-Null
    }
    catch { }
    return $r
}

function Get-ShortcutRows {
    # 桌面 + 开始菜单（用户与公共两套）。快捷方式指向哪，比软件清单更能说明实际用途。
    $roots = @(
        [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('CommonDesktopDirectory'),
        [Environment]::GetFolderPath('Programs'),
        [Environment]::GetFolderPath('CommonPrograms')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique

    $rows = @()
    foreach ($r in $roots) {
        $lnks = @()
        try { $lnks = @(Get-ChildItem -LiteralPath $r -Filter '*.lnk' -Recurse -File -ErrorAction SilentlyContinue) } catch { }
        foreach ($l in $lnks) {
            $t = Resolve-LnkTarget -Path $l.FullName
            $rows += [PSCustomObject]@{
                Scope     = if ($r -like '*Common*') { '公共' } else { '用户' }
                Name      = $l.Name
                Folder    = $l.DirectoryName
                Target    = $t.Target
                Arguments = $t.Arguments
                WorkDir   = $t.WorkDir
                Modified  = $l.LastWriteTime.ToString('s')
            }
        }
    }
    return $rows
}

function Get-EnvVarRows {
    $rows = @()
    foreach ($scope in @('Machine', 'User')) {
        $vars = $null
        # 非 Windows 平台不支持 Machine/User 作用域，会直接抛异常
        try { $vars = [Environment]::GetEnvironmentVariables($scope) } catch { }
        if (-not $vars) { continue }
        foreach ($k in ($vars.Keys | Sort-Object)) {
            $rows += [PSCustomObject]@{ Scope = $scope; Name = $k; Value = [string]$vars[$k] }
        }
    }
    if ($rows.Count -eq 0) {
        try {
            $p = [Environment]::GetEnvironmentVariables('Process')
            foreach ($k in ($p.Keys | Sort-Object)) {
                $rows += [PSCustomObject]@{ Scope = 'Process'; Name = $k; Value = [string]$p[$k] }
            }
        }
        catch { }
    }
    return $rows
}

function Get-HotFixRows {
    $rows = @()
    try {
        foreach ($h in (Get-HotFix -ErrorAction Stop)) {
            $rows += [PSCustomObject]@{
                HotFixId    = $h.HotFixID
                Description = $h.Description
                InstalledOn = if ($h.InstalledOn) { $h.InstalledOn.ToString('s') } else { '' }
                InstalledBy = $h.InstalledBy
            }
        }
    }
    catch { }
    return $rows
}

function Get-DotNetRows {
    # .NET Framework 的真实版本只能看注册表 Release 号，不是 4.8 这种营销号
    $rows = @()
    $map = @{
        533320 = '4.8.1'; 528040 = '4.8'; 461808 = '4.7.2'; 461308 = '4.7.1'; 460798 = '4.7'
        394802 = '4.6.2'; 394254 = '4.6.1'; 393295 = '4.6'; 379893 = '4.5.2'; 378675 = '4.5.1'
        378389 = '4.5'
    }
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full',
        'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Client'
    )
    foreach ($k in $keys) {
        try {
            $rel = Get-ItemProperty -LiteralPath $k -ErrorAction Stop
            $ver = '未知'
            foreach ($r in ($map.Keys | Sort-Object -Descending)) {
                if ([int]$rel.Release -ge $r) { $ver = $map[$r]; break }
            }
            $rows += [PSCustomObject]@{ Component = (Split-Path $k -Leaf); Version = $ver; Release = $rel.Release; InstallPath = $rel.InstallPath }
        }
        catch { }
    }
    # PowerShell 运行时
    foreach ($psv in @($PSVersionTable.PSVersion.ToString(), $PSVersionTable.CLRVersion.ToString())) {
        $rows += [PSCustomObject]@{ Component = 'PowerShell/CLR'; Version = $psv; Release = ''; InstallPath = '' }
    }
    return $rows
}

function Get-VcRuntimeRows {
    # VC++ 运行库版本决定了很多软件能不能跑，也是常见漏洞来源
    $rows = @()
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($p in $paths) {
        try {
            foreach ($i in (Get-ItemProperty -Path $p -ErrorAction SilentlyContinue)) {
                $n = [string]$i.DisplayName
                if ($n -match 'Visual C\+\+|VC\+\+') {
                    $rows += [PSCustomObject]@{ Name = $n; Version = $i.DisplayVersion; Publisher = $i.Publisher; InstallDate = $i.InstallDate }
                }
            }
        }
        catch { }
    }
    return $rows
}

function Get-ScheduledTaskXmlText {
    # XML 里能看到触发器、运行账户、隐藏标志——比 schtasks 表格信息多得多
    $exe = if ($env:SystemRoot) { Join-Path $env:SystemRoot 'System32\schtasks.exe' } else { 'schtasks.exe' }
    return (Invoke-CmdCapture -Exe $exe -Arguments @('/query', '/xml', 'ONE'))
}

function Get-ServiceSignatureRows {
    # 服务的可执行文件签名状态，未签名的系统服务值得警惕
    $rows = @()
    try {
        $svcs = @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop)
        foreach ($s in $svcs) {
            $raw = [string]$s.PathName
            $exePath = ''
            if ($raw -match '^\s*"([^"]+)"') { $exePath = $Matches[1] }
            elseif ($raw -match '^\s*(\S+\.exe)') { $exePath = $Matches[1] }
            if ([string]::IsNullOrWhiteSpace($exePath)) { continue }
            if (-not (Test-Path -LiteralPath $exePath)) { continue }
            $status = ''
            $signer = ''
            try {
                $sig = Get-AuthenticodeSignature -LiteralPath $exePath -ErrorAction Stop
                $status = [string]$sig.Status
                if ($sig.SignerCertificate) { $signer = $sig.SignerCertificate.Subject }
            }
            catch { }
            $rows += [PSCustomObject]@{
                Name    = $s.Name
                State   = $s.State
                Mode    = $s.StartMode
                ExePath = $exePath
                SigStatus = $status
                Signer  = $signer
            }
        }
    }
    catch {
        Add-HarvestWarning -Stage 'service-signature' -Message $_.Exception.Message
    }
    return $rows
}

function Get-PortProcessRows {
    # 监听端口 → 进程 → 服务，一眼看出谁在对外开服务
    $rows = @()
    try {
        $conns = @(Get-NetTCPConnection -State Listen -ErrorAction Stop)
        $procMap = @{}
        try {
            foreach ($p in (Get-Process -ErrorAction Stop)) { $procMap[$p.Id] = $p.ProcessName }
        }
        catch { }
        $svcMap = @{}
        try {
            foreach ($s in (Get-CimInstance Win32_Service -ErrorAction Stop)) {
                if ($s.ProcessId -gt 0) { $svcMap[[int]$s.ProcessId] = $s.Name }
            }
        }
        catch { }

        foreach ($c in $conns) {
            $pname = ''
            if ($procMap.ContainsKey([int]$c.OwningProcess)) { $pname = $procMap[[int]$c.OwningProcess] }
            $sname = ''
            if ($svcMap.ContainsKey([int]$c.OwningProcess)) { $sname = $svcMap[[int]$c.OwningProcess] }
            $rows += [PSCustomObject]@{
                LocalAddress  = $c.LocalAddress
                LocalPort     = $c.LocalPort
                ProcessId     = $c.OwningProcess
                ProcessName   = $pname
                ServiceName   = $sname
            }
        }
    }
    catch {
        Add-HarvestWarning -Stage 'port-process' -Message $_.Exception.Message
    }
    return $rows
}

function Get-ShareAclRows {
    $rows = @()
    try {
        foreach ($sh in (Get-SmbShare -ErrorAction Stop)) {
            $aclText = ''
            try {
                $acc = @(Get-SmbShareAccess -Name $sh.Name -ErrorAction Stop)
                $aclText = ($acc | ForEach-Object { '{0}:{1}' -f $_.AccountName, $_.AccessRight }) -join '; '
            }
            catch { }
            $rows += [PSCustomObject]@{
                Name        = $sh.Name
                Path        = $sh.Path
                Description = $sh.Description
                Access      = $aclText
            }
        }
    }
    catch { }
    return $rows
}

function Get-OfficeAddinRows {
    # Office 加载项是宏病毒的常见落点，也常被教学软件挂钩
    $rows = @()
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Office\*\*\Addins\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Office\*\*\Addins\*',
        'HKCU:\SOFTWARE\Microsoft\Office\*\*\Addins\*',
        'HKLM:\SOFTWARE\Microsoft\Office\Excel\Addins\*',
        'HKLM:\SOFTWARE\Microsoft\Office\Word\Addins\*'
    )
    foreach ($p in $paths) {
        try {
            foreach ($k in (Get-ItemProperty -Path $p -ErrorAction SilentlyContinue)) {
                $rows += [PSCustomObject]@{
                    Key         = $k.PSPath
                    FriendlyName = $k.FriendlyName
                    Description = $k.Description
                    LoadBehavior = $k.LoadBehavior
                    Manifest    = $k.Manifest
                }
            }
        }
        catch { }
    }
    return $rows
}

function Get-RecentDocRows {
    # 最近打开过的文件——这台机器实际在干什么的直接证据
    $dir = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'Microsoft\Windows\Recent'
    $rows = @()
    if (-not (Test-Path -LiteralPath $dir)) { return $rows }
    $lnks = @()
    try { $lnks = @(Get-ChildItem -LiteralPath $dir -Filter '*.lnk' -File -ErrorAction SilentlyContinue) } catch { }
    foreach ($l in $lnks) {
        $t = Resolve-LnkTarget -Path $l.FullName
        $rows += [PSCustomObject]@{
            LnkName  = $l.Name
            Target   = $t.Target
            LastOpen = $l.LastWriteTime.ToString('s')
        }
    }
    return $rows
}

function Get-PowerPlanText {
    $exe = if ($env:SystemRoot) { Join-Path $env:SystemRoot 'System32\powercfg.exe' } else { 'powercfg.exe' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('==== powercfg /list ====')
    [void]$sb.AppendLine((Invoke-CmdCapture -Exe $exe -Arguments @('/list')))
    [void]$sb.AppendLine('==== 当前方案详情 ====')
    [void]$sb.AppendLine((Invoke-CmdCapture -Exe $exe -Arguments @('/query')))
    return $sb.ToString()
}

function Get-BrowserExtensionRows {
    # Chrome / Edge 装的扩展，能看出有没有被装了监控类插件
    $rows = @()
    $bases = @(
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data')
    )
    foreach ($b in $bases) {
        if (-not (Test-Path -LiteralPath $b)) { continue }
        $browser = if ($b -like '*Chrome*') { 'Chrome' } else { 'Edge' }
        $profiles = @()
        try { $profiles = @(Get-ChildItem -LiteralPath $b -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile*' }) } catch { }
        foreach ($p in $profiles) {
            $extRoot = Join-Path $p.FullName 'Extensions'
            if (-not (Test-Path -LiteralPath $extRoot)) { continue }
            $exts = @()
            try { $exts = @(Get-ChildItem -LiteralPath $extRoot -Directory -ErrorAction SilentlyContinue) } catch { }
            foreach ($e in $exts) {
                $name = ''
                $ver = ''
                try {
                    $sub = @(Get-ChildItem -LiteralPath $e.FullName -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
                    if ($sub.Count -gt 0) {
                        $ver = $sub[0].Name
                        $mf = Join-Path $sub[0].FullName 'manifest.json'
                        if (Test-Path -LiteralPath $mf) {
                            $j = [System.IO.File]::ReadAllText($mf)
                            if ($j -match '"name"\s*:\s*"([^"]+)"') { $name = $Matches[1] }
                        }
                    }
                }
                catch { }
                $rows += [PSCustomObject]@{ Browser = $browser; Profile = $p.Name; ExtensionId = $e.Name; Name = $name; Version = $ver }
            }
        }
    }
    return $rows
}
