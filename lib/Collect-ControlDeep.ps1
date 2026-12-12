#Requires -Version 5.1
<#
    Collect-ControlDeep.ps1 —— 管控软件深度解剖

    目标不是「装了什么」，而是「它是怎么实现的」：
      - 哪些进程在跑，父进程是谁，命令行是什么，公司/产品/版本
      - 每个进程加载了哪些 DLL（钩子、屏幕捕获、输入拦截都在模块层）
      - 哪些服务在支撑，依赖关系、启动账户、可执行路径
      - 装了哪些内核驱动（键鼠钩子、显示镜像通常走驱动）
      - 占用了哪些端口和连接
      - 注册表里存了什么配置
      - 配置文件的实际内容
      - 可执行文件的数字签名是否有效（判断是否被改过）

    识别不只看进程名，还看可执行路径和服务路径里是否命中关键词，
    避免对方改了进程名就漏掉。
#>

# 管控/电子教室/远程控制/还原软件的特征名。
# 名单来自三处：本机已有实测（紫域 Mythware、希沃、TightVNC、OpenSSH），
# 国内机房常见产品，以及能接管或监控终端的通用远程工具。
# 宁可多命中几个，也不要让真正在管这台机器的进程漏掉。
$script:ControlKeywords = @(
    # 紫域 / 极域（Mythware，同一家）
    'Mythware', 'StudentMain', 'STUDSRV', 'MasterHelper', 'TopDomain', '极域',
    # 希沃
    'Seewo', 'Easi', 'guesttool',
    # 远控与电子教室
    'TightVNC', 'tvnserver', 'NetSupport', 'Veyon', 'iTALC',
    'LanStar', 'Netop', 'Radmin',
    # 通用远程控制
    'TeamViewer', 'AnyDesk', 'SunloginClient', 'ToDesk', '向日葵',
    # 还原与影子系统
    'DeepFreeze', 'ShadowDefender', 'Shadow Defender', '冰点',
    # 这台机器上实测存在的 SSH 通道
    'sshd',
    # 国产网络准入/桌面管理
    'Ruijie', 'H3C', 'Sangfor', '深信服'
)

function Test-ControlKeyword {
    param([string]$Text)
    if (-not $Text) { return $false }
    foreach ($k in $script:ControlKeywords) {
        if ($Text -like ('*' + $k + '*')) { return $true }
    }
    return $false
}

# 1. control-processes.csv —— 管控进程详情
function Get-ControlProcessRows {
    $rows = New-Object System.Collections.ArrayList
    $procs = @()
    try {
        $procs = Get-CimInstance -ClassName Win32_Process -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'control-deep' -Message ('Win32_Process 查询失败: ' + $_.Exception.Message)
        return $rows
    }

    foreach ($p in $procs) {
        $hit = (Test-ControlKeyword $p.Name) -or (Test-ControlKeyword $p.ExecutablePath) -or (Test-ControlKeyword $p.CommandLine)
        if (-not $hit) { continue }

        $company = ''; $product = ''; $fileVer = ''; $desc = ''
        $threads = ''; $handles = ''; $ws = ''; $owner = ''
        try {
            $fp = $p.ExecutablePath
            if ($fp -and (Test-Path -LiteralPath $fp)) {
                $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($fp)
                $company = $vi.CompanyName
                $product = $vi.ProductName
                $fileVer = $vi.FileVersion
                $desc = $vi.FileDescription
            }
        } catch { }
        try {
            $gp = Get-Process -Id $p.ProcessId -ErrorAction Stop
            $threads = $gp.Threads.Count
            $handles = $gp.HandleCount
            $ws = $gp.WorkingSet64
        } catch { }
        try {
            $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction Stop
            if ($o -and $o.User) { $owner = ('{0}\{1}' -f $o.Domain, $o.User) }
        } catch { }

        [void]$rows.Add([PSCustomObject]@{
            Name          = $p.Name
            PID           = $p.ProcessId
            PPID          = $p.ParentProcessId
            ExecutablePath= $p.ExecutablePath
            CommandLine   = $p.CommandLine
            CreationDate  = if ($p.CreationDate) { $p.CreationDate.ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
            SessionId     = $p.SessionId
            Owner         = $owner
            Threads       = $threads
            Handles       = $handles
            WorkingSetMB  = if ($ws -ne '') { [math]::Round($ws / 1MB, 1) } else { '' }
            Company       = $company
            Product       = $product
            FileVersion   = $fileVer
            Description   = $desc
        })
    }
    return $rows
}

# 2. control-modules.csv —— 管控进程加载的模块
# 钩子、屏幕采集、输入注入都在这一层，是「怎么实现」最直接的证据
function Get-ControlModuleRows {
    $rows = New-Object System.Collections.ArrayList
    $targets = @()
    try {
        $targets = Get-CimInstance -ClassName Win32_Process -ErrorAction Stop |
                   Where-Object {
                       (Test-ControlKeyword $_.Name) -or (Test-ControlKeyword $_.ExecutablePath)
                   }
    }
    catch { return $rows }

    foreach ($p in $targets) {
        $mods = @()
        try {
            $mods = (Get-Process -Id $p.ProcessId -ErrorAction Stop).Modules
        }
        catch {
            # 64 位系统上 32 位进程的模块可能读不到，记一下就好
            continue
        }
        foreach ($m in $mods) {
            $ver = ''; $company = ''
            try {
                $ver = $m.FileVersionInfo.FileVersion
                $company = $m.FileVersionInfo.CompanyName
            } catch { }
            [void]$rows.Add([PSCustomObject]@{
                ProcessName = $p.Name
                PID         = $p.ProcessId
                ModuleName  = $m.ModuleName
                FileName    = $m.FileName
                SizeKB      = [math]::Round($m.ModuleMemorySize / 1KB, 1)
                FileVersion = $ver
                Company     = $company
            })
        }
    }
    return $rows
}

# 3. control-services.csv —— 管控相关服务（含依赖关系）
function Get-ControlServiceRows {
    $rows = New-Object System.Collections.ArrayList
    $svcs = @()
    try {
        $svcs = Get-CimInstance -ClassName Win32_Service -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'control-deep' -Message ('Win32_Service 查询失败: ' + $_.Exception.Message)
        return $rows
    }

    foreach ($s in $svcs) {
        $hit = (Test-ControlKeyword $s.Name) -or (Test-ControlKeyword $s.DisplayName) -or (Test-ControlKeyword $s.PathName)
        if (-not $hit) { continue }

        $sig = ''
        try {
            $exe = $null
            if ($s.PathName -match '^"([^"]+)"') { $exe = $matches[1] }
            elseif ($s.PathName -match '^(\S+\.exe)') { $exe = $matches[1] }
            if ($exe -and (Test-Path -LiteralPath $exe)) {
                $sg = Get-AuthenticodeSignature -LiteralPath $exe -ErrorAction Stop
                $sig = ('{0} / {1}' -f $sg.Status, $sg.SignerCertificate.Subject)
            }
        } catch { }

        [void]$rows.Add([PSCustomObject]@{
            Name        = $s.Name
            DisplayName = $s.DisplayName
            State       = $s.State
            StartMode   = $s.StartMode
            StartName   = $s.StartName
            PathName    = $s.PathName
            ProcessId   = $s.ProcessId
            ServiceType = $s.ServiceType
            Description = $s.Description
            Signature   = $sig
        })
    }
    return $rows
}

# 4. control-drivers.csv —— 内核驱动（键鼠钩子、显示镜像走这层）
function Get-ControlDriverRows {
    $rows = New-Object System.Collections.ArrayList
    $drv = @()
    try {
        $drv = Get-CimInstance -ClassName Win32_SystemDriver -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'control-deep' -Message ('Win32_SystemDriver 查询失败: ' + $_.Exception.Message)
        return $rows
    }

    foreach ($d in $drv) {
        $hit = (Test-ControlKeyword $d.Name) -or
               (Test-ControlKeyword $d.DisplayName) -or
               (Test-ControlKeyword $d.PathName) -or
               (Test-ControlKeyword $d.Description)
        if (-not $hit) { continue }
        $sz = ''
        try {
            if ($d.PathName) {
                $p = $d.PathName -replace '^\\\?\?\\', ''
                if (Test-Path -LiteralPath $p) { $sz = [math]::Round((Get-Item $p).Length / 1KB, 1) }
            }
        } catch { }
        [void]$rows.Add([PSCustomObject]@{
            Name        = $d.Name
            DisplayName = $d.DisplayName
            State       = $d.State
            StartMode   = $d.StartMode
            PathName    = $d.PathName
            ServiceType = $d.ServiceType
            SizeKB      = $sz
            Description = $d.Description
        })
    }
    return $rows
}

# 5. control-connections.csv —— 管控进程占用的端口与连接
function Get-ControlConnectionRows {
    $rows = New-Object System.Collections.ArrayList
    $pidSet = @{}
    try {
        Get-CimInstance -ClassName Win32_Process -ErrorAction Stop |
            Where-Object { (Test-ControlKeyword $_.Name) -or (Test-ControlKeyword $_.ExecutablePath) } |
            ForEach-Object { $pidSet[[int]$_.ProcessId] = $_.Name }
    }
    catch { return $rows }

    if ($pidSet.Count -eq 0) { return $rows }

    $tcp = @()
    try { $tcp = Get-NetTCPConnection -ErrorAction Stop } catch { }
    foreach ($c in $tcp) {
        if (-not $pidSet.ContainsKey([int]$c.OwningProcess)) { continue }
        [void]$rows.Add([PSCustomObject]@{
            Protocol     = 'TCP'
            ProcessName  = $pidSet[[int]$c.OwningProcess]
            PID          = $c.OwningProcess
            LocalAddress = $c.LocalAddress
            LocalPort    = $c.LocalPort
            RemoteAddress= $c.RemoteAddress
            RemotePort   = $c.RemotePort
            State        = $c.State
        })
    }

    $udp = @()
    try { $udp = Get-NetUDPEndpoint -ErrorAction Stop } catch { }
    foreach ($u in $udp) {
        if (-not $pidSet.ContainsKey([int]$u.OwningProcess)) { continue }
        [void]$rows.Add([PSCustomObject]@{
            Protocol     = 'UDP'
            ProcessName  = $pidSet[[int]$u.OwningProcess]
            PID          = $u.OwningProcess
            LocalAddress = $u.LocalAddress
            LocalPort    = $u.LocalPort
            RemoteAddress= ''
            RemotePort   = ''
            State        = 'Listen'
        })
    }
    return $rows
}

# 6. control-registry.txt —— 管控软件的注册表配置
# 递归导出关键键，值名保留，敏感名打码
function Get-ControlRegistryText {
    $sb = New-Object System.Text.StringBuilder
    $keys = @(
        'HKLM:\SOFTWARE\Mythware',
        'HKLM:\SOFTWARE\WOW6432Node\Mythware',
        'HKLM:\SOFTWARE\Seewo',
        'HKLM:\SOFTWARE\WOW6432Node\Seewo',
        'HKLM:\SOFTWARE\TopDomain',
        'HKLM:\SOFTWARE\WOW6432Node\TopDomain',
        'HKLM:\SOFTWARE\TightVNC',
        'HKLM:\SOFTWARE\WOW6432Node\TightVNC',
        'HKCU:\SOFTWARE\Mythware',
        'HKCU:\SOFTWARE\Seewo',
        'HKLM:\SYSTEM\CurrentControlSet\Services\STUDSRV',
        'HKLM:\SYSTEM\CurrentControlSet\Services\StudentMain',
        'HKLM:\SYSTEM\CurrentControlSet\Services\MasterHelper'
    )

    $stack = New-Object System.Collections.Stack
    foreach ($k in $keys) { $stack.Push($k) }
    $emitted = 0
    $maxNodes = 2000

    while ($stack.Count -gt 0 -and $emitted -lt $maxNodes) {
        $cur = [string]$stack.Pop()
        if (-not (Test-Path -LiteralPath $cur)) { continue }
        $emitted++

        [void]$sb.AppendLine('')
        [void]$sb.AppendLine(('[' + $cur + ']'))
        try {
            $item = Get-Item -LiteralPath $cur -ErrorAction Stop
            foreach ($name in $item.GetValueNames()) {
                $v = ''
                try { $v = $item.GetValue($name) } catch { }
                if ($null -eq $v) { $v = '' }
                if ($v -is [byte[]]) { $v = ('<binary {0} bytes>' -f $v.Length) }
                elseif ($v -is [array]) { $v = ($v -join ';') }
                $shown = [string]$v
                if (Test-SensitiveName -Name $name) { $shown = '<REDACTED>' }
                if ($shown.Length -gt 512) { $shown = $shown.Substring(0, 512) + '...' }
                [void]$sb.AppendLine(('  {0} = {1}' -f $name, $shown))
            }
        }
        catch { [void]$sb.AppendLine('  [读取失败]') }

        try {
            foreach ($sub in (Get-ChildItem -LiteralPath $cur -ErrorAction Stop)) {
                $stack.Push($sub.PSPath -replace '^Microsoft\.PowerShell\.Core\\Registry::', '' -replace '^HKEY_LOCAL_MACHINE', 'HKLM:' -replace '^HKEY_CURRENT_USER', 'HKCU:')
            }
        }
        catch { }
    }

    if ($stack.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine(('[截断] 还有 {0} 个节点未导出，已达上限 {1}' -f $stack.Count, $maxNodes))
    }

    if ($emitted -eq 0) { return '[未发现管控软件注册表键]' }
    return $sb.ToString()
}

# 7. control-files-detail.csv —— 管控目录文件 + 版本 + 签名
# 签名是判断「是否被改过」最硬的证据，但验证慢，限量
function Get-ControlFileDetailRows {
    param([int]$MaxSignCheck = 300)

    $rows = New-Object System.Collections.ArrayList
    $roots = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Mythware'),
        (Join-Path $env:ProgramFiles 'Mythware'),
        (Join-Path $env:ProgramData 'Mythware'),
        (Join-Path $env:ProgramFiles 'Seewo'),
        (Join-Path ${env:ProgramFiles(x86)} 'Seewo'),
        (Join-Path $env:ProgramData 'Seewo'),
        (Join-Path $env:LOCALAPPDATA 'Seewo'),
        (Join-Path $env:ProgramFiles 'EasiAgent'),
        (Join-Path $env:ProgramData 'EasiUpdate3'),
        (Join-Path $env:ProgramFiles 'TightVNC'),
        (Join-Path ${env:ProgramFiles(x86)} 'TightVNC')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }

    $signCount = 0
    foreach ($r in $roots) {
        $files = @()
        try { $files = Get-ChildItem -LiteralPath $r -Recurse -File -Force -ErrorAction SilentlyContinue } catch { continue }
        foreach ($f in $files) {
            $ver = ''; $company = ''; $product = ''
            try {
                $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($f.FullName)
                $ver = $vi.FileVersion
                $company = $vi.CompanyName
                $product = $vi.ProductName
            } catch { }

            $sig = ''
            $ext = $f.Extension.ToLowerInvariant()
            if (($ext -eq '.exe' -or $ext -eq '.dll' -or $ext -eq '.sys') -and $signCount -lt $MaxSignCheck) {
                $signCount++
                try {
                    $sg = Get-AuthenticodeSignature -LiteralPath $f.FullName -ErrorAction Stop
                    $sig = [string]$sg.Status
                } catch { $sig = 'ERR' }
            }

            [void]$rows.Add([PSCustomObject]@{
                Root        = $r
                RelativePath= $f.FullName.Substring($r.Length).TrimStart('\')
                SizeBytes   = $f.Length
                LastWrite   = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
                FileVersion = $ver
                Company     = $company
                Product     = $product
                Signature   = $sig
            })
        }
    }
    return $rows
}

# 8. control-config.zip —— 管控软件的配置文件内容
# 和 config-files.zip 的区别：那个是全机 AppData 抽样，这个专盯管控软件目录，
# 深度更深、格式更全（含 .dat/.bin 以外的一切文本配置）
function Get-ControlConfigBundle {
    param([string]$SessionDir, [int]$MaxFiles = 300, [int64]$MaxFileBytes = 262144)

    $bundleRoot = Join-Path $SessionDir 'control-config'
    $allowed = @('.ini', '.xml', '.json', '.cfg', '.conf', '.dat', '.properties', '.txt', '.log', '.cnf')
    $skipName = @('*.log')

    $roots = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Mythware'),
        (Join-Path $env:ProgramFiles 'Mythware'),
        (Join-Path $env:ProgramData 'Mythware'),
        (Join-Path $env:ProgramFiles 'Seewo'),
        (Join-Path ${env:ProgramFiles(x86)} 'Seewo'),
        (Join-Path $env:ProgramData 'Seewo'),
        (Join-Path $env:LOCALAPPDATA 'Seewo'),
        (Join-Path $env:ProgramData 'EasiUpdate3'),
        (Join-Path $env:ProgramFiles 'TightVNC')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }

    $index = New-Object System.Collections.ArrayList
    $copied = 0

    foreach ($r in $roots) {
        if ($copied -ge $MaxFiles) { break }
        $files = @()
        try { $files = Get-ChildItem -LiteralPath $r -Recurse -File -Force -ErrorAction SilentlyContinue } catch { continue }
        foreach ($f in $files) {
            if ($copied -ge $MaxFiles) { break }
            $ext = $f.Extension.ToLowerInvariant()
            if ($allowed -notcontains $ext) { continue }
            if ($f.Length -gt $MaxFileBytes) { continue }
            $isSkip = $false
            foreach ($pat in $skipName) { if ($f.Name -like $pat) { $isSkip = $true; break } }
            if ($isSkip) { continue }
            if (Test-SensitiveName -Name $f.Name) { continue }

            $group = Split-Path -Leaf $r
            $rel = $f.FullName.Substring($r.Length).TrimStart('\')
            $dest = Join-Path (Join-Path $bundleRoot $group) $rel
            $destDir = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destDir)) {
                New-Item -ItemType Directory -Path $destDir -Force | Out-Null
            }
            try {
                Copy-Item -LiteralPath $f.FullName -Destination $dest -Force -ErrorAction Stop
                $copied++
                [void]$index.Add([PSCustomObject]@{
                    Group       = $group
                    RelativePath= $rel
                    SizeBytes   = $f.Length
                    LastWrite   = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
                })
            }
            catch { }
        }
    }

    $zipPath = $null
    if ($copied -gt 0) {
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
            $zipPath = Join-Path $SessionDir 'control-config.zip'
            if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
            [System.IO.Compression.ZipFile]::CreateFromDirectory($bundleRoot, $zipPath)
            Remove-Item -LiteralPath $bundleRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        catch {
            Add-HarvestError -Stage 'control-deep' -Message ('管控配置打包失败: ' + $_.Exception.Message)
        }
    }

    return @{
        Index   = $index
        ZipPath = $zipPath
        Count   = $copied
    }
}