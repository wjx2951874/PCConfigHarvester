#Requires -Version 5.1
<#
    Common.ps1 - 采集器公共内核
    设计原则：任何单点失败都只记录，不中断整体流程。
#>

# Write-Log 与 PS7 内置的 Write-Log 同名。目标运行时是 Windows PowerShell 5.1，
# 其上没有这个内置 cmdlet；本项目也不依赖 PS7 的内置版本，故此处覆盖是安全的。
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Target runtime is Windows PowerShell 5.1, no built-in Write-Log there.')]
param()

$script:HarvestErrors = New-Object System.Collections.ArrayList
$script:HarvestWarnings = New-Object System.Collections.ArrayList
$script:LogPath = $null
$script:Quiet = $false
$script:NoColor = $false

# ---------------------------------------------------------------- 日志

function Set-LogFile {
    param([string]$Path)
    $script:LogPath = $Path
    $dir = Split-Path $Path -Parent
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Set-Content -Path $Path -Value ("== 采集开始 {0} ==" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -Encoding UTF8 -Force
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','OK','WARN','ERROR','STEP')][string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'HH:mm:ss'
    $line = "[$ts][$Level] $Message"
    if ($script:LogPath) {
        Add-Content -Path $script:LogPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    if ($script:Quiet) { return }
    if ($script:NoColor) { Write-Host $line; return }
    $color = 'Gray'
    switch ($Level) {
        'OK'    { $color = 'Green' }
        'WARN'  { $color = 'Yellow' }
        'ERROR' { $color = 'Red' }
        'STEP'  { $color = 'Cyan' }
    }
    Write-Host $line -ForegroundColor $color
}

function Add-HarvestError {
    param([string]$Stage, [string]$Message)
    $obj = [PSCustomObject]@{
        stage = $Stage
        message = $Message
        time  = (Get-Date).ToString('s')
    }
    [void]$script:HarvestErrors.Add($obj)
    Write-Log ("{0} 失败：{1}" -f $Stage, $Message) -Level ERROR
}

function Add-HarvestWarning {
    param([string]$Stage, [string]$Message)
    $obj = [PSCustomObject]@{
        stage = $Stage
        message = $Message
        time  = (Get-Date).ToString('s')
    }
    [void]$script:HarvestWarnings.Add($obj)
    Write-Log ("{0}：{1}" -f $Stage, $Message) -Level WARN
}

# 执行一段采集逻辑，异常被吞掉并记录，返回结果或 $null
function Invoke-Safe {
    param(
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][scriptblock]$Action
    )
    try {
        return (& $Action)
    }
    catch {
        Add-HarvestError -Stage $Stage -Message $_.Exception.Message
        return $null
    }
}

# ---------------------------------------------------------------- 文件与 JSON

function Initialize-Directory {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
    return $Path
}

function Get-SafeFileName {
    param([string]$Name, [int]$MaxLength = 120)
    if ([string]::IsNullOrWhiteSpace($Name)) { return 'unnamed' }
    $invalid = [System.IO.Path]::GetInvalidFileNameChars()
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Name.ToCharArray()) {
        if ($invalid -contains $ch) { [void]$sb.Append('_') }
        else { [void]$sb.Append($ch) }
    }
    $result = $sb.ToString().Trim().TrimEnd('.')
    # 去掉 Windows 保留名
    $reserved = @('CON','PRN','AUX','NUL','COM1','COM2','COM3','COM4','COM5','COM6','COM7','COM8','COM9','LPT1','LPT2','LPT3','LPT4','LPT5','LPT6','LPT7','LPT8','LPT9')
    if ($reserved -contains $result.ToUpperInvariant()) { $result = "_$result" }
    if ($result.Length -gt $MaxLength) { $result = $result.Substring(0, $MaxLength) }
    if ([string]::IsNullOrWhiteSpace($result)) { return 'unnamed' }
    return $result
}

# 写 JSON 文件（无 BOM，UTF-8），避免 PS5.1 的 BOM 干扰下游解析
function Export-JsonFile {
    param(
        [Parameter(Mandatory)]$Object,
        [Parameter(Mandatory)][string]$Path,
        [int]$Depth = 12
    )
    $dir = [System.IO.Path]::GetDirectoryName($Path)
    if ($dir) { Initialize-Directory -Path $dir | Out-Null }
    $json = $Object | ConvertTo-Json -Depth $Depth
    if ($null -eq $json -or $json -eq '') { $json = 'null' }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json, $utf8NoBom)
    Write-Log ("写出 {0}" -f ([System.IO.Path]::GetFileName($Path)))
}

# 写 CSV（UTF-8 无 BOM、CRLF），保证与历史快照逐字节可比
function Export-CsvFile {
    param(
        [Parameter(Mandatory)]$Data,
        [Parameter(Mandatory)][string]$Path
    )
    $dir = [System.IO.Path]::GetDirectoryName($Path)
    if ($dir) { Initialize-Directory -Path $dir | Out-Null }
    if ($null -eq $Data) { return }
    $rows = @($Data)
    if ($rows.Count -eq 0) { return }
    $csv = $rows | ConvertTo-Csv -NoTypeInformation
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, (($csv -join "`r`n") + "`r`n"), $utf8NoBom)
    Write-Log ("写出 {0}  ({1} 行)" -f ([System.IO.Path]::GetFileName($Path)), $rows.Count)
}

# 写纯文本（UTF-8 无 BOM）
function Write-TextFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [AllowEmptyString()][string]$Content
    )
    $dir = [System.IO.Path]::GetDirectoryName($Path)
    if ($dir) { Initialize-Directory -Path $dir | Out-Null }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
    Write-Log ("写出 {0}" -f ([System.IO.Path]::GetFileName($Path)))
}

function Get-DirSizeBytes {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    try {
        $sum = (Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum).Sum
        if ($null -eq $sum) { return 0 }
        return [int64]$sum
    }
    catch { return 0 }
}

function Get-FileSha256 {
    param([string]$Path)
    try {
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    }
    catch { return $null }
}

function Format-Bytes {
    param([int64]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

# ---------------------------------------------------------------- 运行环境

function Test-IsAdmin {
    try {
        $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = New-Object System.Security.Principal.WindowsPrincipal($id)
        return $pr.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch { return $false }
}

function Get-ComputerIdentity {
    $name = $env:COMPUTERNAME
    $user = $env:USERNAME
    $domain = $env:USERDOMAIN
    return [PSCustomObject]@{
        computer   = $name
        user       = $user
        domain     = $domain
        sessionKey = ('{0}_{1}_{2}' -f $name, $user, (Get-Date -Format 'yyyyMMdd_HHmmss'))
    }
}

# 注册表统一读取入口（不存在时返回 $null，不抛异常）
function Get-RegValue {
    param(
        [string]$Path,
        [string]$Name
    )
    try {
        $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
        return $item.$Name
    }
    catch { return $null }
}

function Test-RegKey {
    param([string]$Path)
    try { return (Test-Path -LiteralPath $Path) } catch { return $false }
}

# 枚举某根键下的所有子键名（容错版）
function Get-RegSubKeyNames {
    param([string]$Path)
    try {
        return (Get-ChildItem -LiteralPath $Path -ErrorAction Stop | Select-Object -ExpandProperty PSChildName)
    }
    catch { return @() }
}
# ---------------------------------------------------------------- 敏感名判定

# 统一口径：环境变量、注册表值名、配置文件里的键名都走这一条。
# 命中即把"值"打码，但键名本身保留 —— 键名也是配置结构的一部分。
function Test-SensitiveName {
    param(
        [string]$Name,
        [string[]]$Extra
    )

    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }

    $sensitive = @(
        'TOKEN','SECRET','PASSWORD','PASSWD','PWD','CRED','APIKEY','API_KEY',
        'PRIVATE','AUTH','COOKIE','SESSION','BEARER','ACCESSKEY','ACCESS_KEY',
        'SECRETKEY','SECRET_KEY','SIGNATURE','SALT','CIPHER','ENCRYPTKEY'
    )
    if ($Extra) { $sensitive = $sensitive + $Extra }

    $u = $Name.ToUpperInvariant()
    foreach ($s in $sensitive) {
        if ($u.Contains($s)) { return $true }
    }
    return $false
}
