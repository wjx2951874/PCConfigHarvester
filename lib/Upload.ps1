#Requires -Version 5.1
<#
    Upload.ps1 —— 上传层
    目标：把采集好的文件送到指定位置。支持四种后端，按配置顺序探测。
      github  GitHub Contents API（走 HTTPS 443，最容易被放行）
      http    自建接收端，POST JSON（配合 server/receiver.py）
      rclone  rclone copyto（可覆盖 R2 / S3 / WebDAV / 网盘）
      scp     系统自带 OpenSSH
    设计原则：单文件失败不影响其他文件；全部失败则本地留包并写 UPLOAD-PENDING.json。
#>

# 老系统默认 TLS 1.0，访 GitHub 会直接失败，这里强制 1.2
function Initialize-Tls {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    }
    catch {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11
        }
        catch { }
    }
}

function Get-Config {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        return ($raw | ConvertFrom-Json)
    }
    catch {
        Add-HarvestError -Stage 'config' -Message ('配置解析失败: ' + $_.Exception.Message)
        return $null
    }
}

function Resolve-Token {
    param($Target, [string]$Root)

    # 1) 环境变量
    if ($Target.tokenEnv) {
        $v = [Environment]::GetEnvironmentVariable($Target.tokenEnv)
        if ($v) { return $v }
    }

    # 2) 持久盘上的 token.txt
    # C 盘每次开机还原，环境变量和 config 明文都留不住，只有 E 盘的文件
    # 能跨开机存活。广播场景下这条才是主力，另两条是备份。
    $roots = @()
    if ($Root) { $roots += $Root }
    if ($script:HarvesterRoot) { $roots += $script:HarvesterRoot }

    foreach ($r in $roots) {
        $tf = Join-Path $r 'token.txt'
        if (Test-Path -LiteralPath $tf) {
            try {
                $v = ([System.IO.File]::ReadAllText($tf)).Trim()
                if ($v) { return $v }
            }
            catch { }
        }
    }

    # 3) 配置文件明文（不推荐，仅兜底）
    if ($Target.token) { return $Target.token }
    return $null
}

# ---------------------------------------------------------------- 探测

function Test-GitHubReachable {
    param([string]$Token)
    Initialize-Tls
    try {
        $h = @{ 'User-Agent' = 'schoolwjs-harvester' }
        if ($Token) { $h['Authorization'] = "Bearer $Token" }
        $null = Invoke-RestMethod -Uri 'https://api.github.com/rate_limit' -Headers $h -TimeoutSec 8 -ErrorAction Stop
        return $true
    }
    catch { return $false }
}

function Test-HttpEndpoint {
    param([string]$Url, [string]$Token)
    Initialize-Tls
    if (-not $Url) { return $false }
    try {
        $probe = $Url.TrimEnd('/') + '/health'
        $h = @{}
        if ($Token) { $h['Authorization'] = "Bearer $Token" }
        $null = Invoke-RestMethod -Uri $probe -Headers $h -TimeoutSec 6 -ErrorAction Stop
        return $true
    }
    catch {
        # 服务端没实现 /health 时，退一步看主机是否可达
        try {
            $u = [Uri]$Url
            $tcp = New-Object System.Net.Sockets.TcpClient
            $iar = $tcp.BeginConnect($u.Host, $u.Port, $null, $null)
            $ok = $iar.AsyncWaitHandle.WaitOne(4000)
            $tcp.Close()
            return $ok
        }
        catch { return $false }
    }
}

function Test-RcloneAvailable {
    $r = Get-Command rclone.exe -ErrorAction SilentlyContinue
    if (-not $r) { $r = Get-Command rclone -ErrorAction SilentlyContinue }
    return ($null -ne $r)
}

function Test-ScpAvailable {
    $s = Get-Command scp.exe -ErrorAction SilentlyContinue
    if (-not $s) { $s = Get-Command scp -ErrorAction SilentlyContinue }
    return ($null -ne $s)
}

# ---------------------------------------------------------------- 各后端上传

function Push-GitHubFile {
    param(
        [string]$Owner, [string]$Repo, [string]$Branch,
        [string]$RemotePath, [string]$LocalFile, [string]$Token, [string]$Message
    )
    Initialize-Tls
    $headers = @{
        'Authorization' = "Bearer $Token"
        'Accept'        = 'application/vnd.github+json'
        'User-Agent'    = 'schoolwjs-harvester'
    }
    $uri = 'https://api.github.com/repos/{0}/{1}/contents/{2}' -f $Owner, $Repo, $RemotePath

    $bytes = [System.IO.File]::ReadAllBytes($LocalFile)
    $b64 = [Convert]::ToBase64String($bytes)

    # 已存在则取 sha，否则 API 会报 422
    $sha = $null
    try {
        $existing = Invoke-RestMethod -Uri $uri -Headers $headers -Method Get -TimeoutSec 20 -ErrorAction Stop
        if ($existing -and $existing.sha) { $sha = $existing.sha }
    }
    catch { }

    $payload = [ordered]@{
        message = $Message
        content = $b64
        branch  = $Branch
    }
    if ($sha) { $payload['sha'] = $sha }

    $json = $payload | ConvertTo-Json -Compress -Depth 5
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($json)

    $resp = Invoke-RestMethod -Uri $uri -Headers $headers -Method Put -Body $bodyBytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 60 -ErrorAction Stop
    if ($resp -and $resp.content -and $resp.content.sha) { return $true }
    return $false
}

function Push-HttpFile {
    param(
        [string]$BaseUrl, [string]$Token,
        [string]$Machine, [string]$Session, [string]$RelativePath, [string]$LocalFile
    )
    Initialize-Tls
    $headers = @{ 'User-Agent' = 'schoolwjs-harvester' }
    if ($Token) { $headers['Authorization'] = "Bearer $Token" }

    $bytes = [System.IO.File]::ReadAllBytes($LocalFile)
    $b64 = [Convert]::ToBase64String($bytes)
    $sha = (Get-FileHash -LiteralPath $LocalFile -Algorithm SHA256).Hash.ToLowerInvariant()

    $payload = [ordered]@{
        machine  = $Machine
        session  = $Session
        path     = $RelativePath
        sha256   = $sha
        size     = $bytes.Length
        encoding = 'base64'
        content  = $b64
    }
    $json = $payload | ConvertTo-Json -Compress -Depth 5
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($json)

    $uri = $BaseUrl.TrimEnd('/') + '/api/upload'
    $null = Invoke-RestMethod -Uri $uri -Headers $headers -Method Post -Body $bodyBytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 120 -ErrorAction Stop
    return $true
}

function Push-RcloneFile {
    param([string]$Remote, [string]$RemoteSubPath, [string]$LocalFile)
    $exe = 'rclone'
    $r = Get-Command rclone.exe -ErrorAction SilentlyContinue
    if ($r) { $exe = $r.Source }
    $dest = $Remote.TrimEnd('/') + '/' + $RemoteSubPath
    $out = & $exe copyto $LocalFile $dest --no-traverse 2>&1
    if ($LASTEXITCODE -eq 0) { return $true }
    Add-HarvestWarning -Stage 'upload/rclone' -Message ("{0} -> {1} 失败: {2}" -f (Split-Path $LocalFile -Leaf), $dest, ($out | Out-String).Trim())
    return $false
}

function Push-ScpFile {
    param(
        [string]$HostName, [string]$User, [int]$Port, [string]$KeyFile,
        [string]$RemotePath, [string]$LocalFile
    )
    $exe = 'scp'
    $r = Get-Command scp.exe -ErrorAction SilentlyContinue
    if ($r) { $exe = $r.Source }

    $argList = @('-o', 'StrictHostKeyChecking=no', '-o', 'ConnectTimeout=8', '-P', "$Port")
    if ($KeyFile -and (Test-Path -LiteralPath $KeyFile)) { $argList += @('-i', $KeyFile) }
    $dest = '{0}@{1}:{2}' -f $User, $HostName, ($RemotePath.TrimEnd('/') + '/' + (Split-Path $LocalFile -Leaf))
    $argList += @($LocalFile, $dest)

    $out = & $exe @argList 2>&1
    if ($LASTEXITCODE -eq 0) { return $true }
    Add-HarvestWarning -Stage 'upload/scp' -Message ("scp 失败: " + ($out | Out-String).Trim())
    return $false
}

# ---------------------------------------------------------------- 即时上传（逐文件）

# 探测一次，挑出第一个可用的后端，返回上传上下文；全部不可用返回 $null
function Initialize-Uploader {
    param($Config)

    if (-not $Config -or -not $Config.targets) { return $null }

    foreach ($t in $Config.targets) {
        $type = "$($t.type)".ToLowerInvariant()
        $token = Resolve-Token -Target $t -Root $script:HarvesterRoot

        switch ($type) {
            'github' {
                if (Test-GitHubReachable -Token $token) {
                    Write-Log ("上传后端就绪：github ({0}/{1})" -f $t.owner, $t.repo) -Level OK
                    return @{ backend='github'; target=$t; token=$token }
                }
                Write-Log 'github 不可达，尝试下一个后端' -Level WARN
            }
            'http' {
                if (Test-HttpEndpoint -Url $t.url -Token $token) {
                    Write-Log ("上传后端就绪：http ({0})" -f $t.url) -Level OK
                    return @{ backend='http'; target=$t; token=$token }
                }
                Write-Log 'http 端点不可达，尝试下一个后端' -Level WARN
            }
            'rclone' {
                if (Test-RcloneAvailable) {
                    Write-Log ("上传后端就绪：rclone ({0})" -f $t.remote) -Level OK
                    return @{ backend='rclone'; target=$t; token=$null }
                }
                Write-Log '未找到 rclone，尝试下一个后端' -Level WARN
            }
            'scp' {
                if (Test-ScpAvailable) {
                    Write-Log ("上传后端就绪：scp ({0}@{1})" -f $t.user, $t.host) -Level OK
                    return @{ backend='scp'; target=$t; token=$null }
                }
                Write-Log '未找到 scp，尝试下一个后端' -Level WARN
            }
        }
    }
    return $null
}

# 推单个文件；失败重试 3 次（间隔递增），仍失败则返回 $false 但继续流程
function Push-SingleFile {
    param(
        [Parameter(Mandatory)]$Uploader,
        [Parameter(Mandatory)][string]$LocalFile,
        [Parameter(Mandatory)][string]$RemotePath,
        [string]$Machine,
        [string]$Session
    )

    if (-not (Test-Path -LiteralPath $LocalFile)) { return $false }
    $t = $Uploader.target
    $name = [System.IO.Path]::GetFileName($LocalFile)
    $delay = 800

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            switch ($Uploader.backend) {
                'github' {
                    $ok = Push-GitHubFile -Owner $t.owner -Repo $t.repo -Branch $t.branch `
                            -RemotePath $RemotePath -LocalFile $LocalFile `
                            -Token $Uploader.token -Message ("harvest: {0}" -f $name)
                    if ($ok) { return $true }
                }
                'http' {
                    $ok = Push-HttpFile -BaseUrl $t.url -Token $Uploader.token `
                            -Machine $Machine -Session $Session `
                            -RelativePath $RemotePath -LocalFile $LocalFile
                    if ($ok) { return $true }
                }
                'rclone' {
                    if (Push-RcloneFile -Remote $t.remote -RemoteSubPath $RemotePath -LocalFile $LocalFile) { return $true }
                }
                'scp' {
                    $remoteDir = Split-Path -Path ($RemotePath -replace '/', '\') -Parent
                    if (Push-ScpFile -HostName $t.host -User $t.user -Port ([int]$t.port) `
                            -KeyFile $t.key -RemotePath ($t.remotePath.TrimEnd('/') + '/' + ($remoteDir -replace '\\','/')) `
                            -LocalFile $LocalFile) { return $true }
                }
            }
        }
        catch {
            Write-Log ("    上传异常（第 {0} 次）{1}: {2}" -f $attempt, $name, $_.Exception.Message) -Level WARN
        }
        if ($attempt -lt 3) { Start-Sleep -Milliseconds $delay; $delay *= 2 }
    }

    Add-HarvestWarning -Stage 'upload' -Message ("{0} 三次重试后仍未送达" -f $name)
    return $false
}

# ---------------------------------------------------------------- 批量上传（收尾补传用）

function Invoke-UploadAll {
    param(
        [string]$PackageDir,        # 本地采集目录
        $Config,                    # config 对象
        [string]$Machine,
        [string]$Session,
        [string]$RemotePrefix      # 例如 data/2026-12-11_1430
    )

    $result = [ordered]@{
        attempted = 0
        succeeded = 0
        failed    = 0
        backend   = $null
        errors    = @()
    }

    if (-not $Config -or -not $Config.targets) {
        Add-HarvestWarning -Stage 'upload' -Message '未配置上传目标，跳过上传'
        return $result
    }

    # 收集待传文件（排除本地日志）
    $files = Get-ChildItem -LiteralPath $PackageDir -Recurse -File -Force |
             Where-Object { $_.FullName -notlike '*\_logs\*' }

    foreach ($t in $Config.targets) {
        $type = "$($t.type)".ToLowerInvariant()
        $token = Resolve-Token -Target $t -Root $script:HarvesterRoot

        Write-Log ("尝试后端: {0}" -f $type) -Level STEP

        switch ($type) {
            'github' {
                if (-not (Test-GitHubReachable -Token $token)) {
                    Add-HarvestWarning -Stage 'upload/github' -Message 'GitHub 不可达，跳过'
                    continue
                }
                $ok = 0; $bad = 0
                foreach ($f in $files) {
                    $rel = $f.FullName.Substring($PackageDir.Length).TrimStart('\') -replace '\\','/'
                    $remote = ('{0}/{1}/{2}' -f $t.pathPrefix.TrimEnd('/'), $RemotePrefix, $rel)
                    $result.attempted++
                    try {
                        $r = Push-GitHubFile -Owner $t.owner -Repo $t.repo -Branch $t.branch `
                                -RemotePath $remote -LocalFile $f.FullName -Token $token `
                                -Message ("harvest: {0}" -f $rel)
                        if ($r) { $ok++; $result.succeeded++ } else { $bad++; $result.failed++ }
                    }
                    catch {
                        $bad++; $result.failed++
                        $result.errors += ("{0}: {1}" -f $rel, $_.Exception.Message)
                        Write-Log ("    推送失败 {0}: {1}" -f $rel, $_.Exception.Message) -Level WARN
                    }
                    Start-Sleep -Milliseconds 120   # 避免触发二级限流
                }
                Write-Log ("GitHub 推送完成: 成功 {0} / 失败 {1}" -f $ok, $bad) -Level OK
                if ($ok -gt 0) { $result.backend = 'github' }
                if ($ok -gt 0) { return $result }
            }

            'http' {
                if (-not (Test-HttpEndpoint -Url $t.url -Token $token)) {
                    Add-HarvestWarning -Stage 'upload/http' -Message ('端点不可达: ' + $t.url)
                    continue
                }
                $ok = 0; $bad = 0
                foreach ($f in $files) {
                    $rel = $f.FullName.Substring($PackageDir.Length).TrimStart('\') -replace '\\','/'
                    $result.attempted++
                    try {
                        $r = Push-HttpFile -BaseUrl $t.url -Token $token -Machine $Machine -Session $Session `
                                -RelativePath ('{0}/{1}' -f $RemotePrefix, $rel) -LocalFile $f.FullName
                        if ($r) { $ok++; $result.succeeded++ } else { $bad++; $result.failed++ }
                    }
                    catch {
                        $bad++; $result.failed++
                        $result.errors += ("{0}: {1}" -f $rel, $_.Exception.Message)
                    }
                }
                Write-Log ("HTTP 上传完成: 成功 {0} / 失败 {1}" -f $ok, $bad) -Level OK
                if ($ok -gt 0) { $result.backend = 'http'; return $result }
            }

            'rclone' {
                if (-not (Test-RcloneAvailable)) {
                    Add-HarvestWarning -Stage 'upload/rclone' -Message '未找到 rclone，跳过'
                    continue
                }
                $ok = 0; $bad = 0
                foreach ($f in $files) {
                    $rel = $f.FullName.Substring($PackageDir.Length).TrimStart('\') -replace '\\','/'
                    $result.attempted++
                    $r = Push-RcloneFile -Remote $t.remote -RemoteSubPath ('{0}/{1}' -f $RemotePrefix, $rel) -LocalFile $f.FullName
                    if ($r) { $ok++; $result.succeeded++ } else { $bad++; $result.failed++ }
                }
                Write-Log ("rclone 上传完成: 成功 {0} / 失败 {1}" -f $ok, $bad) -Level OK
                if ($ok -gt 0) { $result.backend = 'rclone'; return $result }
            }

            'scp' {
                if (-not (Test-ScpAvailable)) {
                    Add-HarvestWarning -Stage 'upload/scp' -Message '未找到 scp，跳过'
                    continue
                }
                $ok = 0; $bad = 0
                foreach ($f in $files) {
                    $result.attempted++
                    $r = Push-ScpFile -HostName $t.host -User $t.user -Port ([int]$t.port) `
                            -KeyFile $t.key -RemotePath ($t.remotePath.TrimEnd('/') + '/' + $RemotePrefix) `
                            -LocalFile $f.FullName
                    if ($r) { $ok++; $result.succeeded++ } else { $bad++; $result.failed++ }
                }
                Write-Log ("scp 上传完成: 成功 {0} / 失败 {1}" -f $ok, $bad) -Level OK
                if ($ok -gt 0) { $result.backend = 'scp'; return $result }
            }

            default {
                Add-HarvestWarning -Stage 'upload' -Message ("未知后端类型: {0}" -f $type)
            }
        }
    }

    return $result
}