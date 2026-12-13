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
    [ValidateSet('fast','full')][string]$Mode = 'full',
    [string]$OutDir,
    [switch]$Upload,
    [switch]$Resume,
    [switch]$Fresh,
    [int]$ResumeWindowHours = 72,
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
. (Join-Path $LibDir 'Collect-NetworkDeep.ps1')
. (Join-Path $LibDir 'Collect-ControlDeep.ps1')
. (Join-Path $LibDir 'Collect-SystemDeep.ps1')
. (Join-Path $LibDir 'Collect-NetworkMore.ps1')
. (Join-Path $LibDir 'Collect-Payload.ps1')
. (Join-Path $LibDir 'Collect-Admin.ps1')
. (Join-Path $LibDir 'Collect-Extra.ps1')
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
        $s = $null
        try {
            $s = Get-Content -LiteralPath $sp -Raw -Encoding UTF8 | ConvertFrom-Json
        }
        catch {
            # state.json 被掐断过（进程死在写入瞬间）。会话目录本身可能是好的，
            # 不能因为这一个文件坏了就把整轮进度丢掉——先接上，后面按文件系统恢复。
            Write-Log ("{0} 的 state.json 已损坏，按已有文件恢复进度" -f $c.Name) -Level WARN
            $s = @{ done = @(); failed = @(); uploaded = @(); status = 'running'; startedAt = ''; remotePrefix = '' }
        }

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

# 单轮采集的文件数上限。约束从「广播窗口 40-60 秒」放宽到「30 分钟内采全」，
# 所以 full 档基本等于不设限；被中途关掉由断点续采兜底，不必为速度牺牲完整性。
$script:MaxFiles = if ($Mode -eq 'full') { 200000 } else { 1200 }

# 目录统计的时间预算（秒）。上一版为了挤进广播窗口压到 40 秒，导致超大目录
# 只统计一部分。现在允许 30 分钟，full 档给足时间，尽量数全。
$script:TreeBudgetSeconds = if ($Mode -eq 'full') { 600 } else { 15 }

# 配置内容层单次最多收多少个配置文件。放宽到 3000 后原始体积可能几十 MB，
# 压完仍在可接受范围，30 分钟窗口扛得住。
$script:MaxConfigFiles = if ($Mode -eq 'full') { 3000 } else { 600 }

# 软件载荷总预算（MB）。0 表示不打包软件本体。
# 机房机器上 VS/Adobe 这类目录动辄几 GB，必须有上限，否则 30 分钟窗口被吃光。
$script:PayloadBudgetMB = if ($Mode -eq 'full') { 300 } else { 0 }
$script:PayloadMaxPerPackageMB = 200
# 分卷大小：8MB 是「断点粒度」和「往返开销」的平衡点。
# 太小会产生大量小请求（每个 ~90ms 往返），太大丢了重传代价高。
$script:PayloadChunkMB = if ($Mode -eq 'full') { 8 } else { 0 }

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
# 网络与管控的核心项：fast 档也要。IPv6 地址和接口开关是「这台机器怎么联网」
# 的根，缺了它们，光有 ipconfig 文本没法做对比分析。
$items += @(
    @{ Id='net-ip-addresses';   File='net-ip-addresses.csv';  Cat='网络协议栈'; Type='csv'; Action={ Get-NetIpAddressRows } },
    @{ Id='net-ip-interfaces';  File='net-ip-interfaces.csv'; Cat='网络协议栈'; Type='csv'; Action={ Get-NetIpInterfaceRows } },
    @{ Id='control-processes';  File='control-processes.csv'; Cat='管控软件解剖'; Type='csv'; Action={ Get-ControlProcessRows } }
)

if ($Mode -eq 'full') {
    $items += @(
        @{ Id='registry-hkcu-software'; File='registry-hkcu-software.csv'; Cat='配置内容'; Type='csv';
           Action={ Get-RegistryConfigRows -Hive HKCU -RootPath 'Software' -MaxDepth 3 -MaxRows 8000 } },

        @{ Id='registry-hklm-software'; File='registry-hklm-software.csv'; Cat='配置内容'; Type='csv';
           Action={ Get-RegistryConfigRows -Hive HKLM -RootPath 'SOFTWARE' -MaxDepth 3 -MaxRows 8000 } },

        @{ Id='config-files-index'; File='config-files-index.csv'; Cat='配置内容'; Type='csv';
           Action={ Get-ConfigBundle -MaxFiles $script:MaxConfigFiles -DestDir $sessionDir } },

        @{ Id='config-files-zip'; File='config-files.zip'; Cat='配置内容'; Type='filepath';
           Action={ Compress-ConfigBundle -SessionDir $sessionDir } },

        # ---- 网络协议栈深度（IPv6 为主）----
        @{ Id='net-adapters';          File='net-adapters.csv';           Cat='网络协议栈'; Type='csv'; Action={ Get-NetAdapterDetailRows } },
        @{ Id='net-adapter-advanced';  File='net-adapter-advanced.csv';   Cat='网络协议栈'; Type='csv'; Action={ Get-NetAdapterAdvancedRows } },
        @{ Id='net-adapter-binding';   File='net-adapter-binding.csv';    Cat='网络协议栈'; Type='csv'; Action={ Get-NetAdapterBindingRows } },
        @{ Id='net-protocol';          File='net-protocol.txt';           Cat='网络协议栈'; Type='text'; Action={ Get-NetProtocolText } },
        @{ Id='net-routes';            File='net-routes.csv';             Cat='网络协议栈'; Type='csv'; Action={ Get-NetRouteRows } },
        @{ Id='net-neighbors';         File='net-neighbors.csv';          Cat='网络协议栈'; Type='csv'; Action={ Get-NetNeighborRows } },
        @{ Id='net-dns';               File='net-dns.csv';                Cat='网络协议栈'; Type='csv'; Action={ Get-NetDnsRows } },
        @{ Id='net-dns-global';        File='net-dns-global.txt';         Cat='网络协议栈'; Type='text'; Action={ Get-NetDnsGlobalText } },
        @{ Id='net-tcp-settings';      File='net-tcp-settings.csv';       Cat='网络协议栈'; Type='csv'; Action={ Get-NetTcpSettingRows } },
        @{ Id='net-offload';           File='net-offload.txt';            Cat='网络协议栈'; Type='text'; Action={ Get-NetOffloadText } },
        @{ Id='net-netsh-ipv6';        File='net-netsh-ipv6.txt';         Cat='网络协议栈'; Type='text'; Action={ Get-NetshIpv6Text } },
        @{ Id='net-netsh-tcp';         File='net-netsh-tcp.txt';          Cat='网络协议栈'; Type='text'; Action={ Get-NetshTcpText } },
        @{ Id='net-proxy';             File='net-proxy.txt';              Cat='网络协议栈'; Type='text'; Action={ Get-NetProxyText } },
        @{ Id='net-connection-profiles';File='net-connection-profiles.csv';Cat='网络协议栈'; Type='csv'; Action={ Get-NetConnectionProfileRows } },
        @{ Id='net-wmi-adapter';       File='net-wmi-adapter.csv';        Cat='网络协议栈'; Type='csv'; Action={ Get-NetWmiAdapterRows } },

        # ---- 管控软件解剖 ----
        @{ Id='control-modules';       File='control-modules.csv';        Cat='管控软件解剖'; Type='csv'; Action={ Get-ControlModuleRows } },
        @{ Id='control-services';      File='control-services.csv';       Cat='管控软件解剖'; Type='csv'; Action={ Get-ControlServiceRows } },
        @{ Id='control-drivers';       File='control-drivers.csv';        Cat='管控软件解剖'; Type='csv'; Action={ Get-ControlDriverRows } },
        @{ Id='control-connections';   File='control-connections.csv';    Cat='管控软件解剖'; Type='csv'; Action={ Get-ControlConnectionRows } },
        @{ Id='control-registry';      File='control-registry.txt';       Cat='管控软件解剖'; Type='text'; Action={ Get-ControlRegistryText } },
        @{ Id='control-files-detail';  File='control-files-detail.csv';   Cat='管控软件解剖'; Type='csv'; Action={ Get-ControlFileDetailRows } },
        # 这两项共用一次扫描结果，否则会把同一个目录遍历两遍
        @{ Id='control-config-index';  File='control-config-index.csv';   Cat='管控软件解剖'; Type='csv'
           Action={ if (-not $script:ControlConfigCache) { $script:ControlConfigCache = Get-ControlConfigBundle -SessionDir $sessionDir }; $script:ControlConfigCache.Index } },
        @{ Id='control-config-zip';    File='control-config.zip';         Cat='管控软件解剖'; Type='filepath'
           Action={ if (-not $script:ControlConfigCache) { $script:ControlConfigCache = Get-ControlConfigBundle -SessionDir $sessionDir }; $script:ControlConfigCache.ZipPath } },

        # ---- 身份与授权：换台机器就不同的东西 ----
        @{ Id='win-product-key';   File='win-product-key.txt';   Cat='系统深度'; Type='text'; Action={ Get-WindowsProductKeyText } },
        @{ Id='disk-volumes';      File='disk-volumes.csv';      Cat='系统深度'; Type='csv';  Action={ Get-DiskVolumeRows } },
        @{ Id='bitlocker';         File='bitlocker.csv';         Cat='系统深度'; Type='csv';  Action={ Get-BitLockerRows } },
        @{ Id='tpm-info';          File='tpm-info.txt';          Cat='系统深度'; Type='text'; Action={ Get-TpmInfoText } },
        @{ Id='bcd-config';        File='bcd-config.txt';        Cat='系统深度'; Type='text'; Action={ Get-BcdConfigText } },
        @{ Id='bios-board';        File='bios-board.csv';        Cat='系统深度'; Type='csv';  Action={ Get-BiosBoardRows } },
        @{ Id='root-certs';        File='root-certs.csv';        Cat='系统深度'; Type='csv';  Action={ Get-RootCertRows } },
        @{ Id='local-groups';      File='local-groups.csv';      Cat='系统深度'; Type='csv';  Action={ Get-LocalGroupRows } },

        # ---- 外设与显示 ----
        @{ Id='printers';          File='printers.csv';          Cat='系统深度'; Type='csv';  Action={ Get-PrinterRows } },
        @{ Id='mapped-drives';     File='mapped-drives.csv';     Cat='系统深度'; Type='csv';  Action={ Get-MappedDriveRows } },
        @{ Id='usb-history';       File='usb-history.csv';       Cat='系统深度'; Type='csv';  Action={ Get-UsbHistoryRows } },
        @{ Id='gpu';               File='gpu.csv';               Cat='系统深度'; Type='csv';  Action={ Get-GpuRows } },
        @{ Id='monitors';          File='monitors.csv';          Cat='系统深度'; Type='csv';  Action={ Get-MonitorRows } },
        @{ Id='fonts';             File='fonts.csv';             Cat='系统深度'; Type='csv';  Action={ Get-FontRows } },

        # ---- 应用与策略 ----
        @{ Id='uwp-apps';          File='uwp-apps.csv';          Cat='系统深度'; Type='csv';  Action={ Get-UwpAppRows } },
        @{ Id='windows-features';  File='windows-features.csv';  Cat='系统深度'; Type='csv';  Action={ Get-OptionalFeatureRows } },
        @{ Id='gpo-result';        File='gpo-result.txt';        Cat='系统深度'; Type='text'; Action={ Get-GpoResultText } },
        @{ Id='defender-config';   File='defender-config.txt';   Cat='系统深度'; Type='text'; Action={ Get-DefenderConfigText } },
        @{ Id='smb-config';        File='smb-config.txt';        Cat='系统深度'; Type='text'; Action={ Get-SmbConfigText } },
        @{ Id='rdp-config';        File='rdp-config.txt';        Cat='系统深度'; Type='text'; Action={ Get-RdpConfigText } },
        @{ Id='winrm-config';      File='winrm-config.txt';      Cat='系统深度'; Type='text'; Action={ Get-WinRmConfigText } },
        @{ Id='timezone-region';   File='timezone-region.txt';   Cat='系统深度'; Type='text'; Action={ Get-TimeZoneText } },
        @{ Id='input-methods';     File='input-methods.csv';     Cat='系统深度'; Type='csv';  Action={ Get-InputMethodRows } },

        # ---- 网络追加：无线、硬件、转换、明细 ----
        @{ Id='wifi-profiles';     File='wifi-profiles.csv';     Cat='网络追加'; Type='csv';  Action={ Get-WifiProfileRows } },
        @{ Id='wlan-all';          File='wlan-all.txt';          Cat='网络追加'; Type='text'; Action={ Get-WlanText } },
        @{ Id='nic-hardware';      File='nic-hardware.csv';      Cat='网络追加'; Type='csv';  Action={ Get-NicHardwareRows } },
        @{ Id='nic-drivers';       File='nic-drivers.csv';       Cat='网络追加'; Type='csv';  Action={ Get-NicDriverRows } },
        @{ Id='adapter-statistics';File='adapter-statistics.csv';Cat='网络追加'; Type='csv';  Action={ Get-NetAdapterStatisticsRows } },
        @{ Id='ipv6-transition';   File='ipv6-transition.txt';   Cat='网络追加'; Type='text'; Action={ Get-Ipv6TransitionText } },
        @{ Id='route-policy';      File='route-policy.txt';      Cat='网络追加'; Type='text'; Action={ Get-RoutePolicyText } },
        @{ Id='dns-cache';         File='dns-cache.csv';         Cat='网络追加'; Type='csv';  Action={ Get-DnsCacheRows } },
        @{ Id='tcp-connections';   File='tcp-connections.csv';   Cat='网络追加'; Type='csv';  Action={ Get-TcpConnectionRows } },
        @{ Id='udp-endpoints';     File='udp-endpoints.csv';     Cat='网络追加'; Type='csv';  Action={ Get-UdpEndpointRows } },
        @{ Id='arp-detail';        File='arp-detail.csv';        Cat='网络追加'; Type='csv';  Action={ Get-ArpDetailRows } },
        @{ Id='firewall-detail';   File='firewall-detail.txt';   Cat='网络追加'; Type='text'; Action={ Get-FirewallDetailText } },
        @{ Id='netsh-interface';   File='netsh-interface.txt';   Cat='网络追加'; Type='text'; Action={ Get-NetshInterfaceText } },
        @{ Id='netsh-firewall';    File='netsh-firewall.txt';    Cat='网络追加'; Type='text'; Action={ Get-NetshFirewallText } },
        @{ Id='netsh-http';        File='netsh-http.txt';        Cat='网络追加'; Type='text'; Action={ Get-NetshHttpText } },
        @{ Id='proxy-pac';         File='proxy-pac.txt';         Cat='网络追加'; Type='text'; Action={ Get-ProxyPacText } },
        @{ Id='qos-policy';        File='qos-policy.txt';        Cat='网络追加'; Type='text'; Action={ Get-QosPolicyText } },
        @{ Id='netbios-config';    File='netbios-config.txt';    Cat='网络追加'; Type='text'; Action={ Get-NetBiosConfigText } },
        @{ Id='lmhosts';           File='lmhosts.txt';           Cat='网络追加'; Type='text'; Action={ Get-LmHostsText } },
        @{ Id='dhcp-config';       File='dhcp-config.txt';       Cat='网络追加'; Type='text'; Action={ Get-DhcpConfigText } },

        # ---- 日常痕迹与运行环境 ----
        @{ Id='shortcuts';         File='shortcuts.csv';         Cat='痕迹'; Type='csv';  Action={ Get-ShortcutRows } },
        @{ Id='recent-docs';       File='recent-docs.csv';       Cat='痕迹'; Type='csv';  Action={ Get-RecentDocRows } },
        @{ Id='office-addins';     File='office-addins.csv';     Cat='痕迹'; Type='csv';  Action={ Get-OfficeAddinRows } },
        @{ Id='browser-ext';       File='browser-extensions.csv'; Cat='痕迹'; Type='csv'; Action={ Get-BrowserExtensionRows } },

        # ---- 运行环境与补丁 ----
        @{ Id='dotnet';            File='dotnet.csv';            Cat='环境'; Type='csv';  Action={ Get-DotNetRows } },
        @{ Id='vc-runtime';        File='vc-runtime.csv';        Cat='环境'; Type='csv';  Action={ Get-VcRuntimeRows } },

        # ---- 服务与网络运行态 ----
        @{ Id='service-signature'; File='service-signature.csv'; Cat='运行态'; Type='csv'; Action={ Get-ServiceSignatureRows } },
        @{ Id='port-process';      File='port-process.csv';      Cat='运行态'; Type='csv'; Action={ Get-PortProcessRows } },
        @{ Id='share-acl';         File='share-acl.csv';         Cat='运行态'; Type='csv'; Action={ Get-ShareAclRows } },
        @{ Id='task-xml';          File='task-xml.txt';          Cat='运行态'; Type='text'; Action={ Get-ScheduledTaskXmlText } },

        # ---- 软件载荷：把软件本体打包带走（每个软件一个 zip）----
        @{ Id='software-payload';  File='payload';                Cat='软件载荷'; Type='filelist'
           Action={ $null } }
    )

    # ---- 管理员专属：有权限就自动补上，没有就静默跳过 ----
    # 这些项在非管理员下不是「返回空」而是直接抛拒绝访问，
    # 所以按权限决定要不要放进列表，而不是放进去再失败。
    $script:IsAdmin = Test-IsAdmin
    if ($script:IsAdmin -and $Mode -eq 'full') {
        $items += @(
            @{ Id='security-events';   File='security-events.csv';   Cat='管理员'; Type='csv';  Action={ Get-SecurityEventRows } },
            @{ Id='audit-policy';      File='audit-policy.txt';      Cat='管理员'; Type='text'; Action={ Get-AuditPolicyText } },
            @{ Id='security-policy';   File='security-policy.txt';   Cat='管理员'; Type='text'; Action={ Get-SecurityPolicyText } },
            @{ Id='process-detail';    File='process-detail.csv';    Cat='管理员'; Type='csv';  Action={ Get-ProcessDetailRows } },
            @{ Id='driver-signature';  File='driver-signature.csv';  Cat='管理员'; Type='csv';  Action={ Get-DriverSignatureRows } },
            @{ Id='logon-sessions';    File='logon-sessions.txt';    Cat='管理员'; Type='text'; Action={ Get-LogonSessionText } },
            @{ Id='wmi-persistence';   File='wmi-persistence.csv';   Cat='管理员'; Type='csv';  Action={ Get-WmiPersistenceRows } }
        )
        Write-Log ("管理员权限：追加 {0} 项高权限采集" -f 7) -Level OK
    }
    else {
        Write-Log '非管理员运行：跳过 7 项高权限采集（Security 日志、进程命令行、驱动签名等）' -Level WARN
    }

}

# ---------------------------------------------------------------- 进度文件

# 写一份人能直接看懂的进度，放两个位置：
#   会话目录里一份（归档用），输出根目录一份（每次覆盖，方便找最新的）
# 窗口是隐藏的，不写这个文件，用户看不到任何反馈。
function Write-ProgressFile {
    param(
        [string]$SessionPath,
        [string]$RootPath,
        [string]$Mode,
        [int]$Done,
        [int]$Total,
        [int]$Uploaded,
        [string]$Current,
        [string]$State
    )
    $lines = @(
        'schoolwjs 采集进度',
        ('更新于 : ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')),
        ('模式   : ' + $Mode),
        ('进度   : {0} / {1}' -f $Done, $Total),
        ('已上传 : ' + $Uploaded),
        ('当前项 : ' + $Current),
        ('状态   : ' + $State),
        '',
        '如果被老师关掉，不用管。再次从开始菜单打开 schoolwjs，',
        '会自动接上这次的进度继续采、继续传，不会从头再来。'
    )
    $text = ($lines -join "`r`n") + "`r`n"
    foreach ($p in @($SessionPath, $RootPath)) {
        if (-not $p) { continue }
        try { Write-TextFile -Path $p -Content $text } catch { }
    }
}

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

}

function Save-State {
    try {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $json = $state | ConvertTo-Json -Depth 6
        [System.IO.File]::WriteAllText($statePath, $json, $utf8NoBom)
    }
    catch { }
}

# ---------------------------------------------------------------- 丢失恢复
# 老师「关闭所有程序」是 TerminateProcess，进程随时可能死在写 state.json 的
# 那一瞬间。文件被截断后 ConvertFrom-Json 会失败，上一轮的 done 清单就没了。
# 这时候按文件系统反推：会话目录里已经存在且非空的产出文件，就是采过的项。
# 宁可多算一项（跳过重采），也不能少算（重头再来）。
if ($resumeState -and $state.done.Count -eq 0) {
    Write-Log 'state.json 里的已完成清单不可用，改为按会话目录已有文件推断' -Level WARN
}
if ($resumeState) {
    $recovered = 0
    foreach ($it in $items) {
        if ($state.done -contains $it.Id) { continue }
        $p = Join-Path $sessionDir $it.File
        if (-not (Test-Path -LiteralPath $p)) { continue }
        if ((Get-Item -LiteralPath $p).Length -le 0) { continue }
        $state.done = @($state.done) + $it.Id
        $recovered++
    }
    if ($recovered -gt 0) {
        Write-Log ("按文件系统补回 {0} 项已完成记录（进度合计 {1} 项）" -f $recovered, $state.done.Count) -Level OK
    }
    Write-Log ("断点续采：接上 {0}，已完成 {1} 项、已送达 {2} 项" -f `
        [System.IO.Path]::GetFileName($sessionDir), $state.done.Count, $state.uploaded.Count) -Level OK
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
# 小文件批处理队列：攒够 16 个或循环结束就打包发走
$pendingSmall = New-Object System.Collections.ArrayList
$bundleSeq = 0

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

        # filelist（软件包目录）：逐个包补推，已在 uploaded 里的跳过
        if ($item.Type -eq 'filelist') {
            $inner = @()
            try { $inner = @(Get-ChildItem -LiteralPath $p -File -ErrorAction SilentlyContinue) } catch { }
            foreach ($f in $inner) {
                $rel = '{0}/{1}' -f $item.File, $f.Name
                if ($uploadedSet -contains $rel) { continue }
                if (@($state.uploaded) -contains $rel) { continue }
                $ok = Push-SingleFile -Uploader $uploader -LocalFile $f.FullName `
                        -RemotePath ('{0}/{1}' -f $remotePrefix, $rel) `
                        -Machine $identity.computer -Session $stamp
                if ($ok) {
                    $state.uploaded = @($state.uploaded) + $rel
                    Save-State
                    $pushedCount++
                    $backfill++
                }
            }
            continue
        }

        # 小文件进批量子，和本轮采集共用同一批请求
        $bsz = 0
        try { $bsz = (Get-Item -LiteralPath $p).Length } catch { }
        if (($item.Type -in @('csv', 'text', 'json')) -and ($bsz -lt 512KB)) {
            [void]$pendingSmall.Add([PSCustomObject]@{ File = $item.File; Path = $p })
            continue
        }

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
    $listFiles = @()

    if ($state.done -contains $it.Id -and (Test-Path -LiteralPath $target)) {
        # filelist 是目录：只有当目录里每个文件都已在 uploaded 里，才算真的完成。
        # 否则说明上次有包没传上去，必须重走一遍把缺的补推。
        $canSkip = $true
        if ($it.Type -eq 'filelist') {
            $pending = @()
            try {
                $pending = @(Get-ChildItem -LiteralPath $target -File -ErrorAction SilentlyContinue |
                             Where-Object { @($state.uploaded) -notcontains ($it.File + '/' + $_.Name) })
            }
            catch { }
            if ($pending.Count -gt 0) {
                $canSkip = $false
                Write-Log ("续传：{0} 还有 {1} 个包没送达，继续补推" -f $it.File, $pending.Count) -Level WARN
            }
        }
        if ($canSkip) {
            Write-Log ("跳过（已完成）{0}" -f $it.File)
            [void]$written.Add([PSCustomObject]@{ Id=$it.Id; File=$it.File; Cat=$it.Cat; Status='skipped' })
            continue
        }
    }

    Write-Log ("[{0}/{1}] {2}" -f ($written.Count + 1), $items.Count, $it.File) -Level STEP
    Write-ProgressFile -SessionPath (Join-Path $sessionDir 'PROGRESS.txt') `
        -RootPath (Join-Path $root 'PROGRESS.txt') `
        -Mode $Mode -Done $written.Count -Total $items.Count `
        -Uploaded $state.uploaded.Count -Current $it.File -State '采集中'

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
            'filelist' {
                # 软件本体：边打包边上传，每 8MB 一卷，封卷即推。
                # 上传和记账都在函数内部完成，这里只累加计数。
                $target = Join-Path $sessionDir $it.File
                Initialize-Directory -Path $target | Out-Null
                $pr = Export-SoftwarePayloadStreaming -Dir $target `
                        -Uploader $uploader -RemotePrefix $remotePrefix `
                        -State $state -Machine $identity.computer -Session $stamp `
                        -BudgetMB $script:PayloadBudgetMB -ChunkMB $script:PayloadChunkMB `
                        -OnPushed { Save-State }
                $pushedCount += [int]$pr.Pushed
                $listFiles = @()
                if ($pr.Packages -eq 0) {
                    Write-Log ("    {0} 无内容（没有可打包的软件）" -f $it.File) -Level WARN
                }
            }
        }
        $state.done = @($state.done) + $it.Id
        Save-State

        # 采完一项立刻送走：即使下一秒被老师杀掉，这一项也已到服务器
        if ($uploader) {
            if ($it.Type -eq 'filelist') {
                # 每个软件包单独上传、单独记账：中断后已传的不会再传。
                foreach ($lf in $listFiles) {
                    $leaf = Split-Path -Leaf $lf
                    $rel = '{0}/{1}' -f $it.File, $leaf
                    if (@($state.uploaded) -contains $rel) {
                        Write-Log ('    - 已传过 {0}' -f $leaf)
                        continue
                    }
                    $sz = 0
                    try { $sz = (Get-Item -LiteralPath $lf).Length } catch { }
                    Write-Log ('    ↑ 上传 {0}（{1}）' -f $leaf, (Format-Bytes $sz))
                    $ok = Push-SingleFile -Uploader $uploader -LocalFile $lf `
                            -RemotePath ('{0}/{1}' -f $remotePrefix, $rel) `
                            -Machine $identity.computer -Session $stamp
                    if ($ok) {
                        $pushedCount++
                        $state.uploaded = @($state.uploaded) + $rel
                        Save-State
                        Write-Log ('    ↑ 已送达 {0}' -f $leaf) -Level OK
                    }
                    else {
                        Write-Log ('    × 未送达 {0}（下次启动会补）' -f $leaf) -Level WARN
                    }
                }
            }
            else {
                # 小文件先攒着，攒到 16 个打包一次发走；大文件直接单传
                $sz = 0
                try { $sz = (Get-Item -LiteralPath $target).Length } catch { }
                $isSmall = ($it.Type -in @('csv', 'text', 'json')) -and ($sz -lt 512KB)

                if ($isSmall) {
                    [void]$pendingSmall.Add([PSCustomObject]@{ File = $it.File; Path = $target })
                    if ($pendingSmall.Count -ge 16) {
                        $bundleSeq++
                        $sent = @(Send-SmallBundle -Items $pendingSmall -SessionDir $sessionDir `
                                    -RemotePrefix $remotePrefix -Machine $identity.computer `
                                    -Session $stamp -Uploader $uploader -Seq $bundleSeq)
                        foreach ($sf in $sent) {
                            if (@($state.uploaded) -notcontains $sf) { $state.uploaded = @($state.uploaded) + $sf }
                        }
                        if ($sent.Count -gt 0) { $pushedCount += $sent.Count; Save-State }
                        $pendingSmall.Clear()
                    }
                }
                else {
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
            }
        }

        [void]$written.Add([PSCustomObject]@{ Id=$it.Id; File=$it.File; Cat=$it.Cat; Status='ok' })
    }
    catch {
        Add-HarvestError -Stage $it.Id -Message $_.Exception.Message
        [void]$written.Add([PSCustomObject]@{ Id=$it.Id; File=$it.File; Cat=$it.Cat; Status='failed' })
    }
}

# 主循环结束：把还攒着的小文件发掉
if ($uploader -and $pendingSmall.Count -gt 0) {
    $bundleSeq++
    $sent = @(Send-SmallBundle -Items $pendingSmall -SessionDir $sessionDir `
                -RemotePrefix $remotePrefix -Machine $identity.computer `
                -Session $stamp -Uploader $uploader -Seq $bundleSeq)
    foreach ($sf in $sent) {
        if (@($state.uploaded) -notcontains $sf) { $state.uploaded = @($state.uploaded) + $sf }
    }
    if ($sent.Count -gt 0) { $pushedCount += $sent.Count; Save-State }
    $pendingSmall.Clear()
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
# 完成判定按「每一项都送达」来算，而不是比数量。
# 软件载荷一项对应多个包，用数量比会把没传完的会话误判成 complete。
$allDelivered = $false
if ($Upload -and $uploader -and $okCount -gt 0) {
    $allDelivered = $true
    foreach ($doneId in $state.done) {
        $doneItem = $items | Where-Object { $_.Id -eq $doneId } | Select-Object -First 1
        if (-not $doneItem) { continue }
        if ($doneItem.Type -eq 'filelist') {
            $dir = Join-Path $sessionDir $doneItem.File
            $pkgs = @()
            try { $pkgs = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue) } catch { }
            foreach ($pk in $pkgs) {
                if (@($state.uploaded) -notcontains ($doneItem.File + '/' + $pk.Name)) {
                    $allDelivered = $false
                    break
                }
            }
        }
        elseif (@($state.uploaded) -notcontains $doneItem.File) {
            $allDelivered = $false
        }
        if (-not $allDelivered) { break }
    }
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

# 收尾时把进度文件改成最终态，免得用户下次打开看到卡在中间
$progressState = if ($state.status -eq 'complete') { '已完成，全部上传成功' } else { '采完了，但还有文件没传上去（下次打开会自动补传）' }
Write-ProgressFile -SessionPath (Join-Path $sessionDir 'PROGRESS.txt') `
    -RootPath (Join-Path $root 'PROGRESS.txt') `
    -Mode $Mode -Done $written.Count -Total $items.Count `
    -Uploaded $state.uploaded.Count -Current '-' -State $progressState

Write-Log '========================================' -Level STEP
Write-Log '全部结束。' -Level STEP

# 广播期间窗口不可见、鼠标被拦截，任何等待都没有意义，默认立刻退出。
# 想留窗口看结果（机房外场景）再加 -KeepWindow。
if ($KeepWindow) {
    Write-Log '窗口保留 30 秒，可查看上面的汇总。'
    Start-Sleep -Seconds 30
}