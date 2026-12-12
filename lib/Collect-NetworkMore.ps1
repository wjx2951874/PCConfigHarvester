# NetworkMore.ps1 —— 网络追加层
# 目标：把协议栈、无线、硬件层、地址转换、防火墙明细全部摊开。
# 与 Collect-NetworkDeep.ps1 的分工：那边用 Get-Net* 拿结构化状态，
# 这里用 netsh / 注册表 / WMI 补它拿不到的，尤其是 IPv6 转换技术和 WLAN。

function Get-WifiProfileRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $profiles = & netsh.exe wlan show profiles 2>&1
    }
    catch {
        Add-HarvestError -Stage 'wifi-profiles' -Message $_.Exception.Message
        return $rows
    }
    $names = @()
    foreach ($line in $profiles) {
        $t = [string]$line
        if ($t -match 'All User Profile\s*:\s*(.+)$') { $names += $Matches[1].Trim() }
        elseif ($t -match '所有用户配置文件\s*:\s*(.+)$') { $names += $Matches[1].Trim() }
    }
    foreach ($n in $names) {
        $auth = ''; $cipher = ''; $conn = ''
        try {
            $d = & netsh.exe wlan show profile name="$n" 2>&1
            foreach ($line in $d) {
                $t = [string]$line
                if ($t -match 'Authentication\s*:\s*(.+)$' -or $t -match '身份验证\s*:\s*(.+)$') { $auth = $Matches[1].Trim() }
                elseif ($t -match 'Cipher\s*:\s*(.+)$' -or $t -match '密码\s*:\s*(.+)$') { $cipher = $Matches[1].Trim() }
                elseif ($t -match 'Connection mode\s*:\s*(.+)$' -or $t -match '连接模式\s*:\s*(.+)$') { $conn = $Matches[1].Trim() }
                elseif ($t -match 'Key Content\s*:\s*(.+)$') {
                    # 明文密码：统一打码，避免随包外泄
                    $cipher = $cipher
                }
            }
        }
        catch { }
        [void]$rows.Add([PSCustomObject]@{
            SSID           = $n
            Authentication = $auth
            Cipher         = $cipher
            ConnectionMode = $conn
            KeyContent     = '<REDACTED>'
        })
    }
    return $rows
}

function Get-WlanText {
    $out = New-Object System.Collections.ArrayList
    foreach ($cmd in @('show all', 'show interfaces', 'show settings')) {
        [void]$out.Add('==== netsh wlan ' + $cmd + ' ====')
        try {
            $r = & netsh.exe wlan $cmd.Split(' ') 2>&1
            foreach ($l in $r) { [void]$out.Add([string]$l) }
        }
        catch { [void]$out.Add('执行失败: ' + $_.Exception.Message) }
        [void]$out.Add('')
    }
    return ($out -join "`r`n")
}

function Get-NicHardwareRows {
    $rows = New-Object System.Collections.ArrayList
    $pnp = @()
    try { $pnp = Get-CimInstance -ClassName Win32_PnPEntity -Filter "PNPClass='Net'" -ErrorAction Stop } catch { }
    $wmi = @()
    try { $wmi = Get-CimInstance -ClassName Win32_NetworkAdapter -ErrorAction Stop } catch { }

    $map = @{}
    foreach ($w in $wmi) {
        if ($w.PNPDeviceID) { $map[$w.PNPDeviceID] = $w }
    }

    foreach ($p in $pnp) {
        $w = $null
        if ($p.PNPDeviceID -and $map.ContainsKey($p.PNPDeviceID)) { $w = $map[$p.PNPDeviceID] }
        [void]$rows.Add([PSCustomObject]@{
            Name            = $p.Name
            PNPDeviceID     = $p.PNPDeviceID
            Manufacturer    = $p.Manufacturer
            Service         = $p.Service
            Status          = $p.Status
            MACAddress      = if ($w) { $w.MACAddress } else { '' }
            SpeedBps        = if ($w) { $w.Speed } else { '' }
            AdapterType     = if ($w) { $w.AdapterType } else { '' }
            NetEnabled      = if ($w) { $w.NetEnabled } else { '' }
            GUID            = if ($w) { $w.GUID } else { '' }
            DeviceID        = if ($w) { $w.DeviceID } else { '' }
        })
    }
    return $rows
}

function Get-NicDriverRows {
    $rows = New-Object System.Collections.ArrayList
    $pnp = @()
    try { $pnp = Get-CimInstance -ClassName Win32_PnPEntity -Filter "PNPClass='Net'" -ErrorAction Stop } catch { }
    foreach ($p in $pnp) {
        if (-not $p.PNPDeviceID) { continue }
        $drv = $null
        try {
            $inst = Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction SilentlyContinue |
                    Where-Object { $_.DeviceID -eq $p.PNPDeviceID } | Select-Object -First 1
            $drv = $inst
        }
        catch { }
        [void]$rows.Add([PSCustomObject]@{
            Name            = $p.Name
            DriverVersion   = if ($drv) { $drv.DriverVersion } else { '' }
            DriverDate      = if ($drv) { $drv.DriverDate } else { '' }
            DriverProvider  = if ($drv) { $drv.DriverProviderName } else { '' }
            InfName         = if ($drv) { $drv.InfName } else { '' }
            IsSigned        = if ($drv) { $drv.IsSigned } else { '' }
            Signer          = if ($drv) { $drv.Signer } else { '' }
        })
    }
    return $rows
}

function Get-QosPolicyText {
    $out = New-Object System.Collections.ArrayList
    try {
        $r = & netsh.exe wlan show settings 2>&1
        [void]$out.Add('==== netsh int tcp show global ====')
        $t = & netsh.exe int tcp show global 2>&1
        foreach ($l in $t) { [void]$out.Add([string]$l) }
        [void]$out.Add('')
        [void]$out.Add('==== netsh int tcp show supplemental ====')
        $s = & netsh.exe int tcp show supplemental 2>&1
        foreach ($l in $s) { [void]$out.Add([string]$l) }
    }
    catch { Add-HarvestError -Stage 'qos' -Message $_.Exception.Message }
    try {
        $g = Get-NetQosPolicy -ErrorAction Stop
        [void]$out.Add('')
        [void]$out.Add('==== Get-NetQosPolicy ====')
        foreach ($p in $g) {
            [void]$out.Add(('Name={0} AppPathNameMatchCondition={1} DSCPAction={2} ThrottleRateActionBitsPerSecond={3}' -f `
                $p.Name, $p.AppPathNameMatchCondition, $p.DSCPAction, $p.ThrottleRateActionBitsPerSecond))
        }
    }
    catch { }
    return ($out -join "`r`n")
}

function Get-LmHostsText {
    $p = Join-Path $env:SystemRoot 'System32\drivers\etc\lmhosts.sam'
    $out = New-Object System.Collections.ArrayList
    [void]$out.Add('路径: ' + $p)
    if (Test-Path -LiteralPath $p) {
        try {
            Get-Content -LiteralPath $p -Encoding Default | ForEach-Object { [void]$out.Add([string]$_) }
        }
        catch { [void]$out.Add('读取失败: ' + $_.Exception.Message) }
    }
    else {
        [void]$out.Add('（不存在）')
    }
    return ($out -join "`r`n")
}

function Get-NetBiosConfigText {
    $out = New-Object System.Collections.ArrayList
    $k = 'HKLM:\SYSTEM\CurrentControlSet\Services\NetBT\Parameters'
    if (Test-Path -LiteralPath $k) {
        try {
            $p = Get-ItemProperty -LiteralPath $k -ErrorAction Stop
            foreach ($n in @('NodeType','EnableLMHOSTS','EnableProxy','NameServerList','BcastNameQueryCount')) {
                [void]$out.Add(('{0,-22}: {1}' -f $n, $p.$n))
            }
        }
        catch { }
    }
    try {
        [void]$out.Add('')
        [void]$out.Add('==== nbtstat -n ====')
        $r = & nbtstat.exe -n 2>&1
        foreach ($l in $r) { [void]$out.Add([string]$l) }
    }
    catch { }
    return ($out -join "`r`n")
}

function Get-DnsCacheRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $c = Get-DnsClientCache -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'dns-cache' -Message $_.Exception.Message
        return $rows
    }
    foreach ($x in $c) {
        [void]$rows.Add([PSCustomObject]@{
            Entry        = $x.Entry
            Name         = $x.Name
            Type         = $x.Type
            Status       = $x.Status
            Section      = $x.Section
            TimeToLive   = $x.TimeToLive
            DataLength   = $x.DataLength
            Data         = $x.Data
        })
    }
    return $rows
}

function Get-TcpConnectionRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $c = Get-NetTCPConnection -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'tcp-connections' -Message $_.Exception.Message
        return $rows
    }
    foreach ($x in $c) {
        $pname = ''
        try { $pname = (Get-Process -Id $x.OwningProcess -ErrorAction SilentlyContinue).ProcessName } catch { }
        [void]$rows.Add([PSCustomObject]@{
            LocalAddress  = $x.LocalAddress
            LocalPort     = $x.LocalPort
            RemoteAddress = $x.RemoteAddress
            RemotePort    = $x.RemotePort
            State         = $x.State
            OwningProcess = $x.OwningProcess
            ProcessName   = $pname
            CreationTime  = $x.CreationTime
        })
    }
    return $rows
}

function Get-UdpEndpointRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $c = Get-NetUDPEndpoint -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'udp-endpoints' -Message $_.Exception.Message
        return $rows
    }
    foreach ($x in $c) {
        $pname = ''
        try { $pname = (Get-Process -Id $x.OwningProcess -ErrorAction SilentlyContinue).ProcessName } catch { }
        [void]$rows.Add([PSCustomObject]@{
            LocalAddress  = $x.LocalAddress
            LocalPort     = $x.LocalPort
            OwningProcess = $x.OwningProcess
            ProcessName   = $pname
            CreationTime  = $x.CreationTime
        })
    }
    return $rows
}

function Get-Ipv6TransitionText {
    $out = New-Object System.Collections.ArrayList
    $cmds = @(
        @('int', 'isatap', 'show', 'state'),
        @('int', 'isatap', 'show', 'routers'),
        @('int', 'teredo', 'show', 'state'),
        @('int', 'teredo', 'show', 'servers'),
        @('int', '6to4', 'show', 'state'),
        @('int', 'ipv6', 'show', 'global'),
        @('int', 'ipv6', 'show', 'binding'),
        @('int', 'ipv6', 'show', 'privacy'),
        @('int', 'ipv6', 'show', 'v2tlifetime'),
        @('int', 'ipv6', 'show', 'timezone'),
        @('int', 'ipv6', 'show', 'joinproxy'),
        @('int', 'ipv6', 'show', 'prefixpolicies')
    )
    foreach ($c in $cmds) {
        [void]$out.Add('==== netsh ' + ($c -join ' ') + ' ====')
        try {
            $r = & netsh.exe @c 2>&1
            foreach ($l in $r) { [void]$out.Add([string]$l) }
        }
        catch { [void]$out.Add('执行失败: ' + $_.Exception.Message) }
        [void]$out.Add('')
    }
    return ($out -join "`r`n")
}

function Get-FirewallDetailText {
    $out = New-Object System.Collections.ArrayList
    try {
        $r = & netsh.exe advfirewall firewall show rule name=all verbose 2>&1
        foreach ($l in $r) { [void]$out.Add([string]$l) }
    }
    catch {
        Add-HarvestError -Stage 'firewall-detail' -Message $_.Exception.Message
        [void]$out.Add('防火墙明细导出失败: ' + $_.Exception.Message)
    }
    return ($out -join "`r`n")
}

function Get-RoutePolicyText {
    $out = New-Object System.Collections.ArrayList
    $cmds = @(
        @('int', 'ipv4', 'show', 'destinationcache'),
        @('int', 'ipv6', 'show', 'destinationcache'),
        @('int', 'ipv4', 'show', 'route'),
        @('int', 'ipv6', 'show', 'route')
    )
    foreach ($c in $cmds) {
        [void]$out.Add('==== netsh ' + ($c -join ' ') + ' ====')
        try {
            $r = & netsh.exe @c 2>&1
            foreach ($l in $r) { [void]$out.Add([string]$l) }
        }
        catch { }
        [void]$out.Add('')
    }
    return ($out -join "`r`n")
}

function Get-ProxyPacText {
    $out = New-Object System.Collections.ArrayList
    try {
        $r = & netsh.exe winhttp show proxy 2>&1
        [void]$out.Add('==== netsh winhttp show proxy ====')
        foreach ($l in $r) { [void]$out.Add([string]$l) }
    }
    catch { }
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    try {
        $p = Get-ItemProperty -LiteralPath $k -ErrorAction Stop
        [void]$out.Add('')
        [void]$out.Add('==== IE / 系统代理 ====')
        foreach ($n in @('ProxyEnable','ProxyServer','ProxyOverride','AutoConfigURL','AutoDetect')) {
            [void]$out.Add(('{0,-16}: {1}' -f $n, $p.$n))
        }
    }
    catch { }
    return ($out -join "`r`n")
}

function Get-NetshInterfaceText {
    $out = New-Object System.Collections.ArrayList
    foreach ($c in @(@('interface','show','interface'), @('interface','show','interface','verbose'))) {
        [void]$out.Add('==== netsh ' + ($c -join ' ') + ' ====')
        try {
            $r = & netsh.exe @c 2>&1
            foreach ($l in $r) { [void]$out.Add([string]$l) }
        }
        catch { }
        [void]$out.Add('')
    }
    return ($out -join "`r`n")
}

function Get-NetshFirewallText {
    $out = New-Object System.Collections.ArrayList
    foreach ($c in @(@('advfirewall','show','allprofiles'), @('advfirewall','show','currentprofile'))) {
        [void]$out.Add('==== netsh ' + ($c -join ' ') + ' ====')
        try {
            $r = & netsh.exe @c 2>&1
            foreach ($l in $r) { [void]$out.Add([string]$l) }
        }
        catch { }
        [void]$out.Add('')
    }
    return ($out -join "`r`n")
}

function Get-NetshHttpText {
    $out = New-Object System.Collections.ArrayList
    try {
        $r = & netsh.exe http show servicestate view=requestq verbose=yes 2>&1
        foreach ($l in $r) { [void]$out.Add([string]$l) }
    }
    catch {
        Add-HarvestError -Stage 'netsh-http' -Message $_.Exception.Message
    }
    return ($out -join "`r`n")
}

function Get-NetworkProfileRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $p = Get-NetConnectionProfile -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'network-profiles' -Message $_.Exception.Message
        return $rows
    }
    foreach ($x in $p) {
        [void]$rows.Add([PSCustomObject]@{
            Name             = $x.Name
            InterfaceAlias   = $x.InterfaceAlias
            InterfaceIndex   = $x.InterfaceIndex
            NetworkCategory  = $x.NetworkCategory
            IPv4Connectivity = $x.IPv4Connectivity
            IPv6Connectivity = $x.IPv6Connectivity
        })
    }
    return $rows
}

function Get-NetAdapterStatisticsRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $s = Get-NetAdapterStatistics -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'adapter-statistics' -Message $_.Exception.Message
        return $rows
    }
    foreach ($x in $s) {
        [void]$rows.Add([PSCustomObject]@{
            Name              = $x.Name
            ReceivedBytes     = $x.ReceivedBytes
            ReceivedUnicast   = $x.ReceivedUnicastPackets
            ReceivedDiscarded = $x.ReceivedDiscardedPackets
            ReceivedErrors    = $x.ReceivedPacketErrors
            SentBytes         = $x.SentBytes
            SentUnicast       = $x.SentUnicastPackets
            SentDiscarded     = $x.SentDiscardedPackets
            SentErrors        = $x.SentPacketErrors
        })
    }
    return $rows
}

function Get-ArpDetailRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $n = Get-NetNeighbor -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'arp-detail' -Message $_.Exception.Message
        return $rows
    }
    foreach ($x in $n) {
        [void]$rows.Add([PSCustomObject]@{
            InterfaceAlias = $x.InterfaceAlias
            IPAddress      = $x.IPAddress
            LinkLayerAddress = $x.LinkLayerAddress
            State          = $x.State
            AddressFamily  = $x.AddressFamily
            IsPermanent    = $x.IsPermanent
        })
    }
    return $rows
}

function Get-DhcpConfigText {
    $out = New-Object System.Collections.ArrayList
    try {
        $r = & ipconfig.exe /allcompartments /all 2>&1
        foreach ($l in $r) { [void]$out.Add([string]$l) }
    }
    catch { }
    try {
        [void]$out.Add('')
        [void]$out.Add('==== Get-DhcpServerv4Lease（本机若为 DHCP 服务端）====')
        $l = Get-DhcpServerv4Lease -ErrorAction Stop
        foreach ($x in $l) {
            [void]$out.Add(('{0} {1} {2}' -f $x.IPAddress, $x.ClientId, $x.LeaseExpiryTime))
        }
    }
    catch { }
    return ($out -join "`r`n")
}