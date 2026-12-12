#Requires -Version 5.1
<#
    Collect-Tailscale.ps1 —— 第五类：Tailscale（4 个文件）
    注意：只采状态与文件清单，不读密钥内容。
#>

function Get-TailscaleExePath {
    $candidates = @(
        (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Tailscale\tailscale.exe'),
        (Join-Path $env:LOCALAPPDATA 'Tailscale\tailscale.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    $cmd = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Invoke-Tailscale {
    param([string]$Exe, [string[]]$Arguments)
    if (-not $Exe) { return "[未找到 tailscale.exe]" }
    try {
        return (& $Exe @Arguments 2>&1 | Out-String)
    }
    catch {
        return ("[执行失败] {0}" -f $_.Exception.Message)
    }
}

# 26 / 27 / 28
function Get-TailscaleStatusText {
    $exe = Get-TailscaleExePath
    return (Invoke-Tailscale -Exe $exe -Arguments @('status'))
}

function Get-TailscaleStatusJson {
    $exe = Get-TailscaleExePath
    return (Invoke-Tailscale -Exe $exe -Arguments @('status','--json'))
}

function Get-TailscaleNetcheckText {
    $exe = Get-TailscaleExePath
    return (Invoke-Tailscale -Exe $exe -Arguments @('netcheck'))
}

# 29. tailscale-files.csv —— 安装与状态目录文件清单（不含内容）
function Get-TailscaleFileRows {
    $roots = @(
        (Join-Path $env:ProgramFiles 'Tailscale'),
        (Join-Path $env:ProgramData 'Tailscale'),
        (Join-Path $env:LOCALAPPDATA 'Tailscale')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }

    $rows = New-Object System.Collections.ArrayList
    foreach ($r in $roots) {
        $files = @()
        try {
            $files = Get-ChildItem -LiteralPath $r -Recurse -File -Force -ErrorAction SilentlyContinue
        }
        catch { continue }
        foreach ($f in $files) {
            [void]$rows.Add([PSCustomObject]@{
                Root       = $r
                RelativePath = $f.FullName.Substring($r.Length).TrimStart('\')
                SizeBytes  = $f.Length
                LastWrite  = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
            })
        }
    }
    return $rows
}