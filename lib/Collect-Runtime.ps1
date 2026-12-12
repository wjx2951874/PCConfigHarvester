#Requires -Version 5.1
<#
    Collect-Runtime.ps1 —— 第三类：服务 / 任务 / 进程 / 自启（5 个文件）
#>

# 13. services.csv
function Get-ServiceRows {
    $rows = @()
    try {
        $rows = Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | ForEach-Object {
            [PSCustomObject]@{
                Name        = $_.Name
                DisplayName = $_.DisplayName
                State       = $_.State
                StartMode   = $_.StartMode
                StartName   = $_.StartName
                PathName    = $_.PathName
                ProcessId   = $_.ProcessId
                Description = $_.Description
                DelayedAutoStart = $_.DelayedAutoStart
            }
        } | Sort-Object Name
    }
    catch { }
    return $rows
}

# 14. scheduled-tasks.csv
function Get-ScheduledTaskRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $tasks = Get-ScheduledTask -ErrorAction Stop
        foreach ($t in $tasks) {
            $actionText = ''
            try {
                $parts = @()
                foreach ($a in $t.Actions) {
                    if ($a.Execute) { $parts += ($a.Execute + ' ' + $a.Arguments) } else { $parts += "$a" }
                }
                $actionText = $parts -join ' ; '
            } catch { }

            $triggerText = ''
            try {
                $triggerText = ($t.Triggers | ForEach-Object { $_.CimClass.CimClassName }) -join ', '
            } catch { }

            [void]$rows.Add([PSCustomObject]@{
                TaskPath  = $t.TaskPath
                TaskName  = $t.TaskName
                State     = "$($t.State)"
                Author    = $t.Author
                Action    = $actionText
                Triggers  = $triggerText
                RunAsUser = "$($t.Principal.UserId)"
                RunLevel  = "$($t.Principal.RunLevel)"
            })
        }
    }
    catch { }
    return ($rows | Sort-Object TaskPath, TaskName)
}

# 15. processes.csv —— 含 PPID 与完整命令行，用于 netstat PID 交叉归因
function Get-ProcessRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $procs = Get-CimInstance -ClassName Win32_Process -ErrorAction Stop
        foreach ($p in $procs) {
            [void]$rows.Add([PSCustomObject]@{
                Name            = $p.Name
                PID             = $p.ProcessId
                PPID            = $p.ParentProcessId
                ExecutablePath  = $p.ExecutablePath
                CommandLine     = $p.CommandLine
                CreationDate    = $(if ($p.CreationDate) { $p.CreationDate.ToString('yyyy-MM-dd HH:mm:ss') } else { '' })
                SessionId       = $p.SessionId
            })
        }
    }
    catch { }
    return ($rows | Sort-Object PID)
}

# 16. startup-registry.csv
function Get-StartupRegistryRows {
    $keys = @(
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';        Hive = 'HKLM'; Sub = 'Run' },
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce';   Hive = 'HKLM'; Sub = 'RunOnce' },
        @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run';      Hive = 'HKLM32'; Sub = 'Run' },
        @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce'; Hive = 'HKLM32'; Sub = 'RunOnce' },
        @{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';        Hive = 'HKCU'; Sub = 'Run' },
        @{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce';   Hive = 'HKCU'; Sub = 'RunOnce' }
    )
    $rows = New-Object System.Collections.ArrayList
    foreach ($k in $keys) {
        if (-not (Test-RegKey $k.Path)) { continue }
        try {
            $props = Get-ItemProperty -LiteralPath $k.Path -ErrorAction Stop
            foreach ($p in $props.PSObject.Properties) {
                if ($p.Name -like 'PS*') { continue }
                [void]$rows.Add([PSCustomObject]@{
                    Hive  = $k.Hive
                    Key   = $k.Sub
                    Name  = $p.Name
                    Value = [string]$p.Value
                })
            }
        }
        catch { }
    }
    return $rows
}

# 17. startup-folders.csv —— 启动文件夹里的快捷方式（解析目标）
function Get-StartupFolderRows {
    $rows = New-Object System.Collections.ArrayList
    $folders = @(
        @{ Scope = 'User';   Path = [Environment]::GetFolderPath('Startup') },
        @{ Scope = 'Common'; Path = [Environment]::GetFolderPath('CommonStartup') }
    )
    $shell = $null
    try { $shell = New-Object -ComObject WScript.Shell } catch { }

    foreach ($f in $folders) {
        if (-not $f.Path -or -not (Test-Path -LiteralPath $f.Path)) { continue }
        $files = @()
        try { $files = Get-ChildItem -LiteralPath $f.Path -Recurse -File -Force -ErrorAction SilentlyContinue } catch { }
        foreach ($file in $files) {
            $target = ''
            $argsText = ''
            if ($file.Extension -eq '.lnk' -and $shell) {
                try {
                    $sc = $shell.CreateShortcut($file.FullName)
                    $target = $sc.TargetPath
                    $argsText = $sc.Arguments
                }
                catch { }
            }
            [void]$rows.Add([PSCustomObject]@{
                Scope     = $f.Scope
                Folder    = $f.Path
                Name      = $file.Name
                Target    = $target
                Arguments = $argsText
                SizeBytes = $file.Length
            })
        }
    }

    if ($shell) {
        try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell) } catch { }
    }
    return $rows
}