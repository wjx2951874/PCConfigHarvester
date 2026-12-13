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

# ---------------------------------------------------------------- 腾讯云 COS

# COS 的签名（q-sign-algorithm=sha1）是三层嵌套：先算 SignKey，再算
# HttpString 的 SHA1，最后用 SignKey 对 StringToSign 做 HMAC。
# 全部用 .NET 原生类实现，不依赖 COS SDK，也不依赖 rclone，
# 保证机房机器装完就能传，不用额外放一个 20MB 的 exe。

function Get-Sha1Hex {
    param([byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    try { $hash = $sha.ComputeHash($Bytes) }
    finally { $sha.Dispose() }
    return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
}

function Get-HmacSha1Hex {
    param([string]$Key, [string]$Message)
    $h = New-Object System.Security.Cryptography.HMACSHA1
    try {
        $h.Key = [System.Text.Encoding]::UTF8.GetBytes($Key)
        $hash = $h.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Message))
    }
    finally { $h.Dispose() }
    return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
}

function Get-CosAuthorization {
    param(
        [Parameter(Mandatory)][string]$SecretId,
        [Parameter(Mandatory)][string]$SecretKey,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][string]$Path,
        [int]$TtlSeconds = 900
    )
    $now = [int]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
    $keyTime = '{0};{1}' -f $now, ($now + $TtlSeconds)

    $signKey = Get-HmacSha1Hex -Key $SecretKey -Message $keyTime

    # HttpString 的空行不能省：method\npath\n<query>\nhost=...\n
    $httpString = $Method.ToLowerInvariant() + "`n" + $Path + "`n" + "`n" + 'host=' + $HostName + "`n"
    $httpSha = Get-Sha1Hex -Bytes ([System.Text.Encoding]::UTF8.GetBytes($httpString))
    $stringToSign = "sha1`n" + $keyTime + "`n" + $httpSha + "`n"
    $signature = Get-HmacSha1Hex -Key $signKey -Message $stringToSign

    return ('q-sign-algorithm=sha1&q-ak={0}&q-sign-time={1}&q-key-time={1}&q-header-list=host&q-url-param-list=&q-signature={2}' -f $SecretId, $keyTime, $signature)
}

function Resolve-CosCredentials {
    param($Target, [string]$Root)

    $id = $null; $key = $null
    if ($Target.secretIdEnv) { $id = [Environment]::GetEnvironmentVariable($Target.secretIdEnv) }
    if ($Target.secretKeyEnv) { $key = [Environment]::GetEnvironmentVariable($Target.secretKeyEnv) }
    if ($id -and $key) { return @{ SecretId = $id; SecretKey = $key } }

    # 持久盘上的 cos.txt，两行：SecretId / SecretKey。
    # 比环境变量可靠：C 盘还原会清掉注册表里的环境变量，E 盘文件还在。
    $roots = @()
    if ($Root) { $roots += $Root }
    if ($script:HarvesterRoot) { $roots += $script:HarvesterRoot }
    foreach ($r in $roots) {
        $cf = Join-Path $r 'cos.txt'
        if (Test-Path -LiteralPath $cf) {
            try {
                $lines = @([System.IO.File]::ReadAllLines($cf) | Where-Object { $_.Trim() })
                if ($lines.Count -ge 2) {
                    return @{ SecretId = $lines[0].Trim(); SecretKey = $lines[1].Trim() }
                }
            }
            catch { }
        }
    }

    if ($Target.secretId -and $Target.secretKey) {
        return @{ SecretId = $Target.secretId; SecretKey = $Target.secretKey }
    }
    return $null
}

function Test-CosReachable {
    param([string]$Bucket, [string]$Region, $Cred)

    $hostName = '{0}.cos.{1}.myqcloud.com' -f $Bucket, $Region
    try {
        $auth = Get-CosAuthorization -SecretId $Cred.SecretId -SecretKey $Cred.SecretKey `
                  -Method 'head' -HostName $hostName -Path '/'
        $req = [System.Net.HttpWebRequest]::Create("https://$hostName/")
        $req.Method = 'HEAD'
        $req.Timeout = 15000
        $req.Headers.Add('Authorization', $auth)
        $resp = $req.GetResponse()
        try { $code = [int]$resp.StatusCode } finally { $resp.Dispose() }
        return ($code -ge 200 -and $code -lt 300)
    }
    catch {
        Write-Log ('    COS 探测失败：' + $_.Exception.Message) -Level WARN
        return $false
    }
}

function Push-CosFile {
    param(
        [string]$Bucket, [string]$Region, $Cred,
        [string]$RemotePath, [string]$LocalFile
    )

    $hostName = '{0}.cos.{1}.myqcloud.com' -f $Bucket, $Region
    $path = '/' + $RemotePath.TrimStart('/')
    $auth = Get-CosAuthorization -SecretId $Cred.SecretId -SecretKey $Cred.SecretKey `
              -Method 'put' -HostName $hostName -Path $path
    $url = "https://$hostName$path"

    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = 'PUT'
    $req.ContentType = 'application/octet-stream'
    # 超时按体积算：小文件 120 秒够，几百兆的软件包必须放开，
    # 否则慢网上一定在传完之前断掉。按 300 KB/s 的下限估时，留足余量。
    $sizeBytes = 0
    try { $sizeBytes = (Get-Item -LiteralPath $LocalFile).Length } catch { }
    $sizeMB = [math]::Ceiling($sizeBytes / 1MB)
    $timeoutMs = [int][math]::Max(120000, ($sizeMB * 4000))
    if ($timeoutMs -gt 1800000) { $timeoutMs = 1800000 }
    $req.Timeout = $timeoutMs
    $req.ReadWriteTimeout = $timeoutMs
    $req.Headers.Add('Authorization', $auth)

    $fs = [System.IO.File]::OpenRead($LocalFile)
    try {
        $req.ContentLength = $fs.Length
        $stream = $req.GetRequestStream()
        try { $fs.CopyTo($stream) }
        finally { $stream.Dispose() }
        $resp = $req.GetResponse()
        try { $code = [int]$resp.StatusCode }
        finally { $resp.Dispose() }
    }
    finally { $fs.Dispose() }

    return ($code -ge 200 -and $code -lt 300)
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
            'cos' {
                $cred = Resolve-CosCredentials -Target $t -Root $script:HarvesterRoot
                if ($cred -and (Test-CosReachable -Bucket $t.bucket -Region $t.region -Cred $cred)) {
                    Write-Log ("上传后端就绪：cos ({0} @ {1})" -f $t.bucket, $t.region) -Level OK
                    return @{ backend='cos'; target=$t; token=$null; cred=$cred }
                }
                Write-Log 'COS 不可达或缺少密钥，尝试下一个后端' -Level WARN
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
                'cos' {
                    # COS 是通用对象存储，可能和别的业务共用一个 bucket，
                    # 用 pathPrefix 把本工具的数据隔到独立前缀下
                    $cosPath = $RemotePath
                    if ($t.pathPrefix) { $cosPath = $t.pathPrefix.TrimEnd('/') + '/' + $RemotePath }
                    if (Push-CosFile -Bucket $t.bucket -Region $t.region -Cred $Uploader.cred `
                            -RemotePath $cosPath -LocalFile $LocalFile) { return $true }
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

function Send-SmallBundle {
    <#
    把一批小文件打成一个 zip 一次发走。

    为什么值得：实测每个独立 PUT 要 660ms（新建 TLS 连接），
    复用连接 144ms，合并成一个包后平摊到 18ms。116 个小文件
    从 76 秒降到几秒，这是数量级的差别，不是优化技巧。
    #>
    param(
        $Items,
        [string]$SessionDir,
        [string]$RemotePrefix,
        [string]$Machine,
        [string]$Session,
        $Uploader,
        [int]$Seq
    )

    if (-not $Items -or @($Items).Count -eq 0) { return @() }

    $list = @($Items)
    $zipName = '_bundle_{0:d3}.zip' -f $Seq
    $zipPath = Join-Path $SessionDir $zipName

    try {
        $fs = [System.IO.File]::Create($zipPath)
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($it in $list) {
                $p = $it.Path
                if (-not (Test-Path -LiteralPath $p)) { continue }
                try {
                    $entry = $zip.CreateEntry($it.File, [System.IO.Compression.CompressionLevel]::Fastest)
                    $es = $entry.Open()
                    $src = [System.IO.File]::OpenRead($p)
                    try { $src.CopyTo($es) } finally { $src.Dispose(); $es.Dispose() }
                }
                catch { }
            }
        }
        finally {
            $zip.Dispose()
            $fs.Dispose()
        }
    }
    catch {
        Add-HarvestWarning -Stage 'bundle' -Message $_.Exception.Message
        return @()
    }

    $rel = '_bundles/' + $zipName
    $ok = Push-SingleFile -Uploader $Uploader -LocalFile $zipPath `
            -RemotePath ('{0}/{1}' -f $RemotePrefix, $rel) `
            -Machine $Machine -Session $Session

    if (-not $ok) {
        Write-Log ('    × 批次 {0}（{1} 个文件）未送达，下次续采会补' -f $Seq, $list.Count) -Level WARN
        return @()
    }

    Write-Log ('    ↑ 批次 {0}：{1} 个文件一次送达' -f $Seq, $list.Count) -Level OK
    return @($list | ForEach-Object { $_.File })
}
