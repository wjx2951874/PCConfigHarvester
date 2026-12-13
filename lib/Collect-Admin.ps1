#requires -Version 5.1
<#
管理员专属采集。

这些项在非管理员下要么直接被拒绝（Security 日志、WMI 订阅），
要么只能看到自己的那一份（进程命令行）。价值极高：
Security 日志能还原「谁在什么时候登录、谁起了什么进程」，
进程命令行能看出管控软件到底带了什么参数在跑，
驱动签名能判断有没有未签名的可疑驱动。
#>

function Get-System32Path {
    # $env:SystemRoot 在某些环境下为空（非 Windows、精简镜像），不能直接 Join-Path
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($env:SystemRoot)) { return $Name }
    return (Join-Path (Join-Path $env:SystemRoot 'System32') $Name)
}

function Get-SecurityEventRows {
    param([int]$MaxEvents = 5000, [int]$Hours = 24)

    # 关键事件：登录/注销、特权分配、进程创建、账户与组变更、登录失败
    $ids = @(4624, 4625, 4634, 4647, 4648, 4672, 4673, 4688, 4689, 4720, 4722, 4723, 4724, 4725, 4726, 4740, 4776)
    $rows = @()

    try {
        $filter = @{
            LogName   = 'Security'
            Id        = $ids
            StartTime = (Get-Date).AddHours(-$Hours)
        }
        $evts = Get-WinEvent -FilterHashtable $filter -MaxEvents $MaxEvents -ErrorAction Stop
        foreach ($e in $evts) {
            $msg = ''
            try { $msg = $e.Message } catch { }
            if ($msg.Length -gt 600) { $msg = $msg.Substring(0, 600) }
            $msg = $msg -replace '[\\r\\n]+', ' '
            $rows += [PSCustomObject]@{
                Time     = $e.TimeCreated.ToString('s')
                Id       = $e.Id
                Level    = $e.LevelDisplayName
                Provider = $e.ProviderName
                Message  = $msg
            }
        }
    }
    catch {
        Add-HarvestWarning -Stage 'security-events' -Message $_.Exception.Message
    }
    return $rows
}

function Get-AuditPolicyText {
    # 审核策略决定了上面那些事件到底会不会被记录，值得留档
    return (Invoke-CmdCapture -Exe (Get-System32Path 'auditpol.exe') -Arguments @('/get', '/category:*'))
}

function Get-SecurityPolicyText {
    # secedit 导出本地安全策略：密码策略、账户锁定、审核、用户权限分配
    # 导出文件是 UTF-16，必须转码后才能写进 UTF-8 的输出
    if ([string]::IsNullOrWhiteSpace($env:SystemRoot)) {
        return '[secedit] 当前环境不是 Windows，跳过'
    }
    $tmpDir = if ([string]::IsNullOrWhiteSpace($env:TEMP)) { [System.IO.Path]::GetTempPath() } else { $env:TEMP }
    $tmp = Join-Path $tmpDir ('secpol-{0}.inf' -f ([guid]::NewGuid().ToString('N')))
    try {
        $exe = Get-System32Path 'secedit.exe'
        & $exe /export /cfg $tmp /quiet 2>&1 | Out-Null
        if (Test-Path -LiteralPath $tmp) {
            return [System.IO.File]::ReadAllText($tmp, [System.Text.Encoding]::Unicode)
        }
        return '[secedit] 未生成导出文件'
    }
    catch {
        return ('[secedit 失败] {0}' -f $_.Exception.Message)
    }
    finally {
        try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } } catch { }
    }
}

function Get-ProcessDetailRows {
    # 全机进程的完整命令行 + 运行账户 + 父进程。
    # 这是判断「管控软件在跑什么」最直接的证据。
    $rows = @()
    try {
        $procs = Get-CimInstance -ClassName Win32_Process -ErrorAction Stop
        foreach ($p in $procs) {
            $owner = ''
            try {
                $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction Stop
                if ($o -and $o.User) { $owner = ('{0}\{1}' -f $o.Domain, $o.User) }
            }
            catch { }

            $cmd = [string]$p.CommandLine
            if ($cmd.Length -gt 1000) { $cmd = $cmd.Substring(0, 1000) }

            $rows += [PSCustomObject]@{
                Pid          = $p.ProcessId
                ParentPid    = $p.ParentProcessId
                Name         = $p.Name
                Owner        = $owner
                ExecutablePath = $p.ExecutablePath
                CommandLine  = $cmd
                Created      = if ($p.CreationDate) { $p.CreationDate.ToString('s') } else { '' }
            }
        }
    }
    catch {
        Add-HarvestWarning -Stage 'process-detail' -Message $_.Exception.Message
    }
    return $rows
}

function Get-DriverSignatureRows {
    # 已装驱动的签名者与签名状态，能筛出未签名/来源可疑的驱动
    $rows = @()
    try {
        $drv = Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction Stop
        foreach ($d in $drv) {
            if ([string]::IsNullOrWhiteSpace([string]$d.DeviceName)) { continue }
            $rows += [PSCustomObject]@{
                DeviceName   = $d.DeviceName
                DeviceClass  = $d.DeviceClass
                DriverVersion = $d.DriverVersion
                Provider     = $d.DriverProviderName
                Signer       = $d.Signer
                IsSigned     = $d.IsSigned
                DriverDate   = if ($d.DriverDate) { ([datetime]$d.DriverDate).ToString('s') } else { '' }
                InfName      = $d.InfName
            }
        }
    }
    catch {
        Add-HarvestWarning -Stage 'driver-signature' -Message $_.Exception.Message
    }
    return $rows
}

function Get-LogonSessionText {
    # 当前登录会话与已建立的共享连接，能看出除了我还有谁连进来了
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('==== quser ====')
    [void]$sb.AppendLine((Invoke-CmdCapture -Exe (Get-System32Path 'quser.exe') -Arguments @()))
    [void]$sb.AppendLine('==== net session ====')
    [void]$sb.AppendLine((Invoke-CmdCapture -Exe (Get-System32Path 'net.exe') -Arguments @('session')))
    [void]$sb.AppendLine('==== query session ====')
    [void]$sb.AppendLine((Invoke-CmdCapture -Exe (Get-System32Path 'query.exe') -Arguments @('session')))
    return $sb.ToString()
}

function Get-WmiPersistenceRows {
    # WMI 事件订阅是常见的无文件常驻后门，管控软件也可能用
    $rows = @()
    try {
        $filters = @(Get-CimInstance -Namespace 'root/subscription' -ClassName '__EventFilter' -ErrorAction Stop)
        foreach ($f in $filters) {
            $rows += [PSCustomObject]@{ Kind = 'EventFilter'; Name = $f.Name; Detail = $f.Query }
        }
    }
    catch { }
    try {
        $consumers = @(Get-CimInstance -Namespace 'root/subscription' -ClassName 'CommandLineEventConsumer' -ErrorAction Stop)
        foreach ($c in $consumers) {
            $rows += [PSCustomObject]@{ Kind = 'CommandLineConsumer'; Name = $c.Name; Detail = $c.CommandLineTemplate }
        }
    }
    catch { }
    try {
        $consumers2 = @(Get-CimInstance -Namespace 'root/subscription' -ClassName 'ActiveScriptEventConsumer' -ErrorAction Stop)
        foreach ($c in $consumers2) {
            $rows += [PSCustomObject]@{ Kind = 'ScriptConsumer'; Name = $c.Name; Detail = $c.ScriptText }
        }
    }
    catch { }
    try {
        $bindings = @(Get-CimInstance -Namespace 'root/subscription' -ClassName '__FilterToConsumerBinding' -ErrorAction Stop)
        foreach ($b in $bindings) {
            $rows += [PSCustomObject]@{ Kind = 'Binding'; Name = ([string]$b.Filter); Detail = ([string]$b.Consumer) }
        }
    }
    catch { }
    return $rows
}
