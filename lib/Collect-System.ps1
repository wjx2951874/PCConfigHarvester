#Requires -Version 5.1
<#
    Collect-System.ps1 —— 第一类：系统 / 硬件 / 账户（7 个文件）
    对应 DATA-DICTIONARY.md 第一节，文件名与列口径保持一致，便于与历史快照 diff。
#>

function Get-SystemInfoText {
    $sb = New-Object System.Text.StringBuilder
    $w = { param($t) [void]$sb.AppendLine($t) }

    & $w "====== 系统 / 硬件 / 固件 ======"
    & $w ("生成时间: {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'))
    & $w ""

    $queries = @(
        @{ Label = 'ComputerSystem'; Class = 'Win32_ComputerSystem' },
        @{ Label = 'OperatingSystem'; Class = 'Win32_OperatingSystem' },
        @{ Label = 'BIOS'; Class = 'Win32_BIOS' },
        @{ Label = 'BaseBoard'; Class = 'Win32_BaseBoard' },
        @{ Label = 'Processor'; Class = 'Win32_Processor' },
        @{ Label = 'PhysicalMemory'; Class = 'Win32_PhysicalMemory' },
        @{ Label = 'VideoController'; Class = 'Win32_VideoController' },
        @{ Label = 'LogicalDisk'; Class = 'Win32_LogicalDisk' },
        @{ Label = 'DiskDrive'; Class = 'Win32_DiskDrive' },
        @{ Label = 'Partition'; Class = 'Win32_DiskPartition' },
        @{ Label = 'Volume'; Class = 'Win32_Volume' }
    )

    foreach ($q in $queries) {
        & $w ("------ {0} ({1}) ------" -f $q.Label, $q.Class)
        try {
            $items = Get-CimInstance -ClassName $q.Class -ErrorAction Stop
            if (-not $items) {
                & $w "  (无数据)"
            }
            else {
                foreach ($it in $items) {
                    foreach ($prop in $it.CimInstanceProperties) {
                        $v = $prop.Value
                        if ($null -eq $v) { continue }
                        if ($prop.Name -in @('CimClass','CimInstanceProperties','CimSystemProperties','PSComputerName')) { continue }
                        & $w ("  {0,-28}: {1}" -f $prop.Name, $v)
                    }
                    & $w "  ---"
                }
            }
        }
        catch {
            & $w ("  [读取失败] {0}" -f $_.Exception.Message)
        }
        & $w ""
    }

    return $sb.ToString()
}

function Get-HotfixRows {
    $rows = @()
    try {
        $rows = Get-HotFix -ErrorAction Stop | Sort-Object -Property InstalledOn -Descending | ForEach-Object {
            [PSCustomObject]@{
                HotFixID    = $_.HotFixID
                Description = $_.Description
                InstalledOn = $(if ($_.InstalledOn) { $_.InstalledOn.ToString('yyyy-MM-dd') } else { '' })
                InstalledBy = $_.InstalledBy
                Caption     = $_.Caption
            }
        }
    }
    catch { }
    return $rows
}

function Get-LocalUserRows {
    $rows = @()
    try {
        $rows = Get-CimInstance -ClassName Win32_UserAccount -Filter "LocalAccount=True" -ErrorAction Stop | ForEach-Object {
            [PSCustomObject]@{
                Name            = $_.Name
                FullName        = $_.FullName
                Disabled        = $_.Disabled
                Lockout         = $_.Lockout
                PasswordRequired= $_.PasswordRequired
                PasswordChangeable = $_.PasswordChangeable
                SID             = $_.SID
                SIDType         = $_.SIDType
                Status          = $_.Status
            }
        }
    }
    catch { }
    return $rows
}

function Get-AdminMemberRows {
    $rows = @()
    try {
        $rows = Get-LocalGroupMember -Group 'Administrators' -ErrorAction Stop | ForEach-Object {
            [PSCustomObject]@{
                Name       = $_.Name
                ObjectClass= $_.ObjectClass
                PrincipalSource = "$($_.PrincipalSource)"
                SID        = "$($_.SID)"
            }
        }
    }
    catch {
        # 老系统回退
        try {
            $rows = Get-CimInstance -ClassName Win32_GroupUser -ErrorAction Stop |
                Where-Object { $_.GroupComponent -like '*"Administrators"' } |
                ForEach-Object { [PSCustomObject]@{ Name = $_.PartComponent; ObjectClass=''; PrincipalSource=''; SID='' } }
        }
        catch { }
    }
    return $rows
}

function Get-PagefileRows {
    $rows = @()
    try {
        $rows = Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction Stop | ForEach-Object {
            [PSCustomObject]@{
                Name          = $_.Name
                AllocatedBaseSizeMB = $_.AllocatedBaseSize
                CurrentUsageMB      = $_.CurrentUsage
                PeakUsageMB         = $_.PeakUsage
                TempPageFile        = $_.TempPageFile
            }
        }
    }
    catch { }
    return $rows
}

function Get-PowerSchemeText {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("====== 电源方案 ======")
    try {
        $out = & powercfg.exe /getactivescheme 2>&1 | Out-String
        [void]$sb.AppendLine($out.Trim())
    }
    catch {
        [void]$sb.AppendLine("[读取失败] " + $_.Exception.Message)
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("------ 全部方案 ------")
    try {
        $all = & powercfg.exe /list 2>&1 | Out-String
        [void]$sb.AppendLine($all.Trim())
    }
    catch { }
    return $sb.ToString()
}

# 环境变量（按 DATA-DICTIONARY 口径过滤敏感名）
function Get-EnvVarRows {
    $sensitive = @('TOKEN','SECRET','PASSWORD','PASSWD','PWD','CRED','APIKEY','API_KEY','PRIVATE','AUTH','COOKIE','SESSION','BEARER')
    $rows = New-Object System.Collections.ArrayList
    foreach ($scope in @('Machine','User')) {
        try {
            $vars = [Environment]::GetEnvironmentVariables($scope)
            foreach ($k in ($vars.Keys | Sort-Object)) {
                $name = [string]$k
                $masked = $false
                foreach ($s in $sensitive) {
                    if ($name.ToUpperInvariant().Contains($s)) { $masked = $true; break }
                }
                [void]$rows.Add([PSCustomObject]@{
                    Scope   = $scope
                    Name    = $name
                    Value   = $(if ($masked) { '<REDACTED>' } else { [string]$vars[$k] })
                    Redacted= $masked
                })
            }
        }
        catch { }
    }
    return $rows
}