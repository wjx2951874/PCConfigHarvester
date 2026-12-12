#Requires -Version 5.1
<#
    Collect-NetworkDeep.ps1 —— 网络协议栈深度采集（IPv6 优先）

    和 Collect-Network.ps1 的分工：
      前者是 ipconfig / route / arp 的文本快照，回答「现在通不通」；
      后者采集协议栈的实际配置，回答「这台机器被怎么配的」。

    后者才包含 IPv6 的关键信息：
      - 每个接口的 RouterDiscovery / Advertise / Forwarding / Dhcp 开关
      - 临时地址（隐私扩展）策略、DAD 次数、首选/有效生命周期
      - 地址选择前缀策略（prefixpolicies，决定同时有 IPv4/IPv6 时优先用哪个）
      - Teredo / ISATAP / 6to4 隧道状态
      - 每接口的 offload 开关（IPv6 校验和、LSO、RSS）
    这些在 ipconfig 里一条都看不到。

    所有 cmdlet 均 try/catch：Win10 家庭版或精简镜像可能缺 NetTCPIP 模块，
    缺了只记录失败，不中断整轮采集。
#>

# 通用：把对象数组按指定字段转行，字段缺失留空，不抛异常
function ConvertTo-RowSet {
    param($InputObject, [string[]]$Fields)

    $rows = New-Object System.Collections.ArrayList
    foreach ($o in @($InputObject)) {
        if ($null -eq $o) { continue }
        $h = @{}
        foreach ($f in $Fields) {
            $v = $null
            try { $v = $o.$f } catch { }
            if ($null -eq $v) { $v = '' }
            elseif ($v -is [array]) { $v = ($v -join ';') }
            elseif ($v -is [datetime]) { $v = $v.ToString('yyyy-MM-dd HH:mm:ss') }
            elseif ($v -is [timespan]) { $v = [string]$v }
            $h[$f] = $v
        }
        [void]$rows.Add([PSCustomObject]$h)
    }
    return $rows
}

function Invoke-NetQuery {
    param([string]$Label, [scriptblock]$Body)
    try {
        return (& $Body)
    }
    catch {
        Add-HarvestError -Stage 'network-deep' -Message ("{0} 失败: {1}" -f $Label, $_.Exception.Message)
        return $null
    }
}

# 1. net-adapters.csv —— 网卡清单（含隐藏网卡，虚拟网卡也在这里）
function Get-NetAdapterDetailRows {
    $data = Invoke-NetQuery 'Get-NetAdapter' { Get-NetAdapter -IncludeHidden -ErrorAction Stop }
    if (-not $data) { return @() }
    return (ConvertTo-RowSet -InputObject $data -Fields @(
        'Name', 'InterfaceDescription', 'Status', 'MacAddress', 'LinkSpeed',
        'MtuSize', 'ifIndex', 'InterfaceGuid', 'DriverVersion', 'DriverDate',
        'DriverProvider', 'DriverFileName', 'MediaType', 'PhysicalMediaType',
        'VlanID', 'ConnectorPresent', 'Virtual', 'EndPointInterface'
    ))
}

# 2. net-adapter-advanced.csv —— 网卡高级属性（IPv6 offload、节能等全在这）
function Get-NetAdapterAdvancedRows {
    $rows = New-Object System.Collections.ArrayList
    $adapters = Invoke-NetQuery 'Get-NetAdapter' { Get-NetAdapter -IncludeHidden -ErrorAction Stop }
    if (-not $adapters) { return $rows }
    foreach ($a in $adapters) {
        $props = Invoke-NetQuery ('高级属性 ' + $a.Name) {
            Get-NetAdapterAdvancedProperty -Name $a.Name -ErrorAction SilentlyContinue
        }
        foreach ($p in @($props)) {
            if (-not $p) { continue }
            [void]$rows.Add([PSCustomObject]@{
                Adapter          = $a.Name
                Keyword          = $p.RegistryKeyword
                DisplayName      = $p.DisplayName
                DisplayValue     = $p.DisplayValue
                RegistryValue    = ($p.RegistryValue -join ';')
            })
        }
    }
    return $rows
}

# 3. net-adapter-binding.csv —— 协议绑定状态（IPv6 是否被解绑，是常见「IPv6 不通」的原因）
function Get-NetAdapterBindingRows {
    $data = Invoke-NetQuery 'Get-NetAdapterBinding' { Get-NetAdapterBinding -AllBindings -ErrorAction Stop }
    if (-not $data) { return @() }
    return (ConvertTo-RowSet -InputObject $data -Fields @(
        'Name', 'DisplayName', 'ComponentID', 'Enabled', 'PolicyStore'
    ))
}

# 4. net-ip-addresses.csv —— 全部 IP 地址，含 IPv6 生命周期与来源
function Get-NetIpAddressRows {
    $data = Invoke-NetQuery 'Get-NetIPAddress' { Get-NetIPAddress -ErrorAction Stop }
    if (-not $data) { return @() }
    return (ConvertTo-RowSet -InputObject $data -Fields @(
        'InterfaceAlias', 'InterfaceIndex', 'AddressFamily', 'IPAddress',
        'PrefixLength', 'PrefixOrigin', 'SuffixOrigin', 'AddressState',
        'ValidLifetime', 'PreferredLifetime', 'LeaseLifetime',
        'SkipAsSource', 'DadState', 'PolicyStore', 'Store'
    ))
}

# 5. net-ip-interfaces.csv —— 每接口的协议行为开关（IPv6 配置的核心）
function Get-NetIpInterfaceRows {
    $data = Invoke-NetQuery 'Get-NetIPInterface' { Get-NetIPInterface -IncludeAllCompartments -ErrorAction Stop }
    if (-not $data) { return @() }
    return (ConvertTo-RowSet -InputObject $data -Fields @(
        'InterfaceAlias', 'InterfaceIndex', 'AddressFamily', 'NlMtu', 'ConnectionState',
        'Dhcp', 'Metric', 'IgnoreDefaultRoutes', 'AdvertiseDefaultRoute',
        'RouterDiscovery', 'RouterPreference', 'Advertising', 'Forwarding',
        'WeakHostSend', 'WeakHostReceive', 'ManagedAddressConfiguration',
        'OtherStatefulConfiguration', 'ClampMss', 'PolicyStore'
    ))
}

# 6. net-protocol.txt —— IPv4 / IPv6 全局协议参数
function Get-NetProtocolText {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('====== IPv6 全局参数 (Get-NetIPv6Protocol) ======')
    try {
        (Get-NetIPv6Protocol -ErrorAction Stop | Format-List * | Out-String) -split "`r?`n" |
            Where-Object { $_ -match '\S' } | ForEach-Object { [void]$sb.AppendLine($_) }
    }
    catch {
        [void]$sb.AppendLine('[不可用] ' + $_.Exception.Message)
    }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('====== IPv4 全局参数 (Get-NetIPv4Protocol) ======')
    try {
        (Get-NetIPv4Protocol -ErrorAction Stop | Format-List * | Out-String) -split "`r?`n" |
            Where-Object { $_ -match '\S' } | ForEach-Object { [void]$sb.AppendLine($_) }
    }
    catch {
        [void]$sb.AppendLine('[不可用] ' + $_.Exception.Message)
    }
    return $sb.ToString()
}

# 7. net-routes.csv —— 全地址族路由表
function Get-NetRouteRows {
    $data = Invoke-NetQuery 'Get-NetRoute' { Get-NetRoute -IncludeAllCompartments -ErrorAction Stop }
    if (-not $data) { return @() }
    return (ConvertTo-RowSet -InputObject $data -Fields @(
        'InterfaceAlias', 'InterfaceIndex', 'AddressFamily', 'DestinationPrefix',
        'NextHop', 'RouteMetric', 'InterfaceMetric', 'Protocol', 'Store', 'PolicyStore'
    ))
}

# 8. net-neighbors.csv —— 邻居缓存（IPv6 的 NDP 也在这里）
function Get-NetNeighborRows {
    $data = Invoke-NetQuery 'Get-NetNeighbor' { Get-NetNeighbor -ErrorAction Stop }
    if (-not $data) { return @() }
    return (ConvertTo-RowSet -InputObject $data -Fields @(
        'InterfaceAlias', 'InterfaceIndex', 'AddressFamily', 'IPAddress',
        'LinkLayerAddress', 'State', 'PolicyStore'
    ))
}

# 9. net-dns.csv —— 每接口 DNS 服务器（IPv6 DNS 也在这）
function Get-NetDnsRows {
    $rows = New-Object System.Collections.ArrayList
    $srv = Invoke-NetQuery 'Get-DnsClientServerAddress' { Get-DnsClientServerAddress -ErrorAction Stop }
    foreach ($s in @($srv)) {
        if (-not $s) { continue }
        [void]$rows.Add([PSCustomObject]@{
            InterfaceAlias = $s.InterfaceAlias
            InterfaceIndex = $s.InterfaceIndex
            AddressFamily  = $s.AddressFamily
            Server         = ($s.ServerAddresses -join ';')
        })
    }
    return $rows
}

# 10. net-dns-global.txt —— DNS 全局设置（后缀搜索列表、加密 DNS）
function Get-NetDnsGlobalText {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('====== DNS 全局设置 ======')
    try {
        (Get-DnsClientGlobalSetting -ErrorAction Stop | Format-List * | Out-String) -split "`r?`n" |
            Where-Object { $_ -match '\S' } | ForEach-Object { [void]$sb.AppendLine($_) }
    }
    catch { [void]$sb.AppendLine('[不可用] ' + $_.Exception.Message) }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('====== 每接口 DNS 后缀与解析策略 ======')
    try {
        (Get-DnsClient -ErrorAction Stop | Format-Table -AutoSize | Out-String) -split "`r?`n" |
            Where-Object { $_ -match '\S' } | ForEach-Object { [void]$sb.AppendLine($_) }
    }
    catch { [void]$sb.AppendLine('[不可用] ' + $_.Exception.Message) }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('====== hosts 之外的 DNS 策略 (Get-DnsClientNrptPolicy) ======')
    try {
        (Get-DnsClientNrptPolicy -ErrorAction Stop | Format-Table -AutoSize | Out-String) -split "`r?`n" |
            Where-Object { $_ -match '\S' } | ForEach-Object { [void]$sb.AppendLine($_) }
    }
    catch { [void]$sb.AppendLine('[无 NRPT 策略或不可用]') }
    return $sb.ToString()
}

# 11. net-tcp-settings.csv —— TCP 配置模板（影响跨网段吞吐）
function Get-NetTcpSettingRows {
    $data = Invoke-NetQuery 'Get-NetTCPSetting' { Get-NetTCPSetting -ErrorAction Stop }
    if (-not $data) { return @() }
    return (ConvertTo-RowSet -InputObject $data -Fields @(
        'SettingName', 'MinRto', 'InitialRto', 'MaxSynRetransmissions',
        'AutoTuningLevelLocal', 'AutoTuningLevelGroupPolicy', 'AutoTuningLevelEffective',
        'EcnCapability', 'Timestamps', 'InitialCongestionWindow', 'CongestionProvider',
        'CwndRestart', 'ForceWS', 'MemoryPressureProtection', 'ScalingHeuristics'
    ))
}

# 12. net-offload.txt —— 全局 offload 开关
function Get-NetOffloadText {
    $sb = New-Object System.Text.StringBuilder
    foreach ($fn in @('Get-NetOffloadGlobalSetting', 'Get-NetAdapterRss', 'Get-NetAdapterLso', 'Get-NetAdapterChecksumOffload')) {
        [void]$sb.AppendLine(('====== {0} ======' -f $fn))
        try {
            $cmd = Get-Command $fn -ErrorAction Stop
            $r = & $cmd -ErrorAction SilentlyContinue
            ($r | Format-List * | Out-String) -split "`r?`n" |
                Where-Object { $_ -match '\S' } | ForEach-Object { [void]$sb.AppendLine($_) }
        }
        catch { [void]$sb.AppendLine('[不可用] ' + $_.Exception.Message) }
        [void]$sb.AppendLine('')
    }
    return $sb.ToString()
}

# 13. net-netsh-ipv6.txt —— netsh 的 IPv6 全部子命令
# 这些是 Get-Net* 覆盖不到的：前缀策略、临时地址行为、隧道状态
function Get-NetshIpv6Text {
    $sb = New-Object System.Text.StringBuilder
    $subs = @(
        @('interface', 'ipv6', 'show', 'global'),
        @('interface', 'ipv6', 'show', 'privacy'),
        @('interface', 'ipv6', 'show', 'prefixpolicies'),
        @('interface', 'ipv6', 'show', 'interface', 'level=verbose'),
        @('interface', 'ipv6', 'show', 'route'),
        @('interface', 'ipv6', 'show', 'neighbors'),
        @('interface', 'ipv6', 'show', 'dnsservers'),
        @('interface', 'ipv6', 'show', 'siteprefixes'),
        @('interface', 'ipv6', 'show', 'teredo'),
        @('interface', 'ipv6', 'show', 'isatap'),
        @('interface', 'ipv6', 'show', '6to4'),
        @('interface', 'ipv6', 'show', 'subinterfaces'),
        @('interface', 'ipv4', 'show', 'global'),
        @('interface', 'ipv4', 'show', 'interfaces', 'level=verbose'),
        @('interface', 'portproxy', 'show', 'all')
    )
    foreach ($s in $subs) {
        [void]$sb.AppendLine(('====== netsh {0} ======' -f ($s -join ' ')))
        [void]$sb.AppendLine((Invoke-CmdCapture -Exe 'netsh.exe' -Arguments $s))
        [void]$sb.AppendLine('')
    }
    return $sb.ToString()
}

# 14. net-netsh-tcp.txt —— TCP 全局参数
function Get-NetshTcpText {
    $sb = New-Object System.Text.StringBuilder
    foreach ($s in @(
        @('interface', 'tcp', 'show', 'global'),
        @('interface', 'tcp', 'show', 'supplemental'),
        @('interface', 'tcp', 'show', 'heuristics'),
        @('interface', 'tcp', 'show', 'offload')
    )) {
        [void]$sb.AppendLine(('====== netsh {0} ======' -f ($s -join ' ')))
        [void]$sb.AppendLine((Invoke-CmdCapture -Exe 'netsh.exe' -Arguments $s))
        [void]$sb.AppendLine('')
    }
    return $sb.ToString()
}

# 15. net-proxy.txt —— 系统代理（WinHTTP + IE 两条独立链路，学校常在这设代理）
function Get-NetProxyText {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('====== WinHTTP 代理 (netsh winhttp show proxy) ======')
    [void]$sb.AppendLine((Invoke-CmdCapture -Exe 'netsh.exe' -Arguments @('winhttp', 'show', 'proxy')))
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('====== 系统代理开关 (Internet Settings) ======')
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    try {
        if (Test-Path $key) {
            $p = Get-ItemProperty -Path $key -ErrorAction Stop
            foreach ($n in @('ProxyEnable', 'ProxyServer', 'ProxyOverride', 'AutoConfigURL', 'AutoDetect')) {
                $v = $null
                try { $v = $p.$n } catch { }
                [void]$sb.AppendLine(('{0,-16}: {1}' -f $n, $(if ($null -eq $v) { '(未设置)' } else { $v })))
            }
        }
        else { [void]$sb.AppendLine('[注册表键不存在]') }
    }
    catch { [void]$sb.AppendLine('[读取失败] ' + $_.Exception.Message) }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('====== 环境变量代理 ======')
    foreach ($n in @('HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'http_proxy', 'https_proxy')) {
        $v = [Environment]::GetEnvironmentVariable($n)
        [void]$sb.AppendLine(('{0,-14}: {1}' -f $n, $(if ($v) { $v } else { '(未设置)' })))
    }
    return $sb.ToString()
}

# 16. net-connection-profiles.csv —— 网络位置类型（公用/专用，影响防火墙策略）
function Get-NetConnectionProfileRows {
    $data = Invoke-NetQuery 'Get-NetConnectionProfile' { Get-NetConnectionProfile -ErrorAction Stop }
    if (-not $data) { return @() }
    return (ConvertTo-RowSet -InputObject $data -Fields @(
        'Name', 'InterfaceAlias', 'InterfaceIndex', 'NetworkCategory',
        'IPv4Connectivity', 'IPv6Connectivity'
    ))
}

# 17. net-wmi-adapter.csv —— WMI 视角的网卡配置（含 DHCP 服务器、租约）
# 和 NetTCPIP 模块互补：这里能看到 DHCP 下发的实际参数
function Get-NetWmiAdapterRows {
    $data = Invoke-NetQuery 'Win32_NetworkAdapterConfiguration' {
        Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -ErrorAction Stop |
            Where-Object { $_.IPEnabled -or $_.MACAddress }
    }
    if (-not $data) { return @() }
    return (ConvertTo-RowSet -InputObject $data -Fields @(
        'Description', 'MACAddress', 'Index', 'DHCPEnabled', 'DHCPServer',
        'DHCPLeaseObtained', 'DHCPLeaseExpires', 'IPAddress', 'IPSubnet',
        'DefaultIPGateway', 'DNSServerSearchOrder', 'DNSDomain', 'DNSDomainSuffixSearchOrder',
        'DNSHostName', 'Domain', 'WINSPrimaryServer', 'WINSSecondaryServer',
        'IPFilterSecurityEnabled', 'IPSecPermitTCPPorts'
    ))
}