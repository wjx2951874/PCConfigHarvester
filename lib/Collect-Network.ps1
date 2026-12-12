#Requires -Version 5.1
<#
    Collect-Network.ps1 —— 第四类：网络 / 端口 / 防火墙（8 个文件）
    说明：txt 类保留命令原始输出，便于人工核对与事后审计。
#>

function Invoke-CmdCapture {
    param([string]$Exe, [string[]]$Arguments)
    try {
        $out = & $Exe @Arguments 2>&1 | Out-String
        return $out
    }
    catch {
        return ("[执行失败] {0} {1}`r`n{2}" -f $Exe, ($Arguments -join ' '), $_.Exception.Message)
    }
}

# 18. ipconfig-all.txt
function Get-IpconfigText {
    return (Invoke-CmdCapture -Exe 'ipconfig.exe' -Arguments @('/all'))
}

# 19. route-print.txt
function Get-RouteText {
    return (Invoke-CmdCapture -Exe 'route.exe' -Arguments @('print'))
}

# 20. arp-table.txt
function Get-ArpText {
    return (Invoke-CmdCapture -Exe 'arp.exe' -Arguments @('-a'))
}

# 21. netstat-all.txt
function Get-NetstatText {
    return (Invoke-CmdCapture -Exe 'netstat.exe' -Arguments @('-ano'))
}

# 22. firewall-profiles.csv
function Get-FirewallProfileRows {
    $rows = @()
    try {
        $rows = Get-NetFirewallProfile -ErrorAction Stop | ForEach-Object {
            [PSCustomObject]@{
                Name             = $_.Name
                Enabled          = $_.Enabled
                DefaultInboundAction  = "$($_.DefaultInboundAction)"
                DefaultOutboundAction = "$($_.DefaultOutboundAction)"
                NotifyOnListen   = $_.NotifyOnListen
                LogAllowed       = $_.LogAllowed
                LogBlocked       = $_.LogBlocked
                LogFileName      = $_.LogFileName
            }
        }
    }
    catch { }
    return $rows
}

# 23. firewall-rules.csv —— 摘要口径
function Get-FirewallRuleRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $rules = Get-NetFirewallRule -ErrorAction Stop
        foreach ($r in $rules) {
            [void]$rows.Add([PSCustomObject]@{
                DisplayName  = $r.DisplayName
                Name         = $r.Name
                Direction    = "$($r.Direction)"
                Action       = "$($r.Action)"
                Enabled      = "$($r.Enabled)"
                Profile      = "$($r.Profile)"
                Group        = $r.Group
                Description  = $r.Description
            })
        }
    }
    catch { }
    return $rows
}

# 24. smb-shares.csv
function Get-SmbShareRows {
    $rows = @()
    try {
        $rows = Get-SmbShare -ErrorAction Stop | ForEach-Object {
            [PSCustomObject]@{
                Name        = $_.Name
                Path        = $_.Path
                Description = $_.Description
                Special     = $_.Special
                ShareType   = "$($_.ShareType)"
            }
        }
    }
    catch { }
    return $rows
}

# 25. hosts.txt —— 原样复制
function Get-HostsText {
    # $env:WINDIR 偶尔为空（精简系统/异常会话），回退到标准路径，避免 Join-Path 拿到 null 报错
    $winDir = $env:WINDIR
    if ([string]::IsNullOrWhiteSpace($winDir)) { $winDir = 'C:\Windows' }

    $p = Join-Path $winDir 'System32\drivers\etc\hosts'
    if (Test-Path -LiteralPath $p) {
        try {
            return [System.IO.File]::ReadAllText($p)
        }
        catch {
            return ("[读取失败] " + $_.Exception.Message)
        }
    }
    return "[未找到 hosts 文件: $p]"
}