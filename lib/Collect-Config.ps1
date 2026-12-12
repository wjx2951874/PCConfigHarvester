# 配置内容层：把「软件装了什么」升级成「软件怎么配的」
#
# 跟前面那 32 个画像文件的区别：
#   画像层回答「装了哪些软件」
#   这一层回答「这些软件的配置项是什么」
#
# 设计取舍：
#   - 注册表用迭代栈而不是递归，HKCU\Software 深起来会把调用栈打爆
#   - 值名命中敏感词只打码"值"，键名保留，否则配置结构就没了
#   - 配置文件走扩展名白名单 + 目录黑名单，否则 AppData 能扫出几十万文件
#   - 明显是凭据的文件（.env / 私钥 / *.pem）直接跳过，不进包

# ---------------------------------------------------------------- 注册表配置

function Get-RegistryConfigRows {
    param(
        [ValidateSet('HKCU','HKLM')][string]$Hive = 'HKCU',
        [string]$RootPath = 'Software',
        [int]$MaxDepth = 3,
        [int]$MaxRows = 8000,
        [int]$MaxValueChars = 512
    )

    $rows = New-Object System.Collections.ArrayList

    $base = $null
    if ($Hive -eq 'HKCU') { $base = [Microsoft.Win32.Registry]::CurrentUser }
    else { $base = [Microsoft.Win32.Registry]::LocalMachine }

    $root = $null
    try { $root = $base.OpenSubKey($RootPath) }
    catch { return $rows }
    if (-not $root) { return $rows }

    # 用栈做深度优先，避免递归过深
    $stack = New-Object System.Collections.Stack
    $stack.Push([PSCustomObject]@{ Key = $root; Path = $RootPath; Depth = 0 })

    try {
        while ($stack.Count -gt 0 -and $rows.Count -lt $MaxRows) {
            $cur = $stack.Pop()
            $key = $cur.Key
            $path = $cur.Path
            $depth = $cur.Depth

            # --- 当前键的值 ---
            $names = @()
            try { $names = $key.GetValueNames() } catch { }

            foreach ($vn in $names) {
                if ($rows.Count -ge $MaxRows) { break }

                $kind = ''
                $data = ''
                try {
                    $kind = [string]$key.GetValueKind($vn)
                    $v = $key.GetValue($vn, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)

                    if ($null -eq $v) {
                        $data = ''
                    }
                    elseif ($v -is [byte[]]) {
                        $data = ('<BINARY {0} bytes>' -f $v.Length)
                    }
                    elseif ($v -is [array]) {
                        $data = ($v -join ' | ')
                    }
                    else {
                        $data = [string]$v
                    }
                }
                catch {
                    $data = '<READ_ERROR>'
                }

                if ($data.Length -gt $MaxValueChars) {
                    $data = $data.Substring(0, $MaxValueChars) + '...[truncated]'
                }

                $masked = Test-SensitiveName -Name $vn
                if ($masked) { $data = '<REDACTED>' }

                [void]$rows.Add([PSCustomObject]@{
                    Hive      = $Hive
                    KeyPath   = $path
                    ValueName = $(if ([string]::IsNullOrEmpty($vn)) { '(Default)' } else { $vn })
                    ValueType = $kind
                    ValueData = $data
                    Redacted  = $masked
                })
            }

            # --- 下钻子键 ---
            if ($depth -ge $MaxDepth) { continue }

            $subs = @()
            try { $subs = $key.GetSubKeyNames() } catch { }

            foreach ($sn in $subs) {
                if ($rows.Count -ge $MaxRows) { break }
                $sub = $null
                try { $sub = $key.OpenSubKey($sn) } catch { }
                if ($sub) {
                    $stack.Push([PSCustomObject]@{
                        Key   = $sub
                        Path  = ($path + '\' + $sn)
                        Depth = ($depth + 1)
                    })
                }
            }
        }
    }
    finally {
        $root.Close()
    }

    return $rows
}

# ---------------------------------------------------------------- 配置文件副本

function Get-ConfigBundle {
    param(
        [int]$MaxFiles = 600,
        [long]$MaxFileBytes = 262144,       # 单文件 256KB 上限
        [string]$DestDir,
        [switch]$SkipCopy
    )

    $rows = New-Object System.Collections.ArrayList

    # 只收这几类，其他扩展名一律不看
    $exts = @('.json','.ini','.xml','.conf','.cfg','.yaml','.yml','.toml',
              '.properties','.config','.settings','.plist')

    # 这些目录里全是缓存和构建产物，扫进去毫无价值还极慢
    $skipDirs = @(
        'Cache','Caches','CacheStorage','Code Cache','GPUCache','Service Worker',
        'Temp','Tmp','Logs','logs','log','node_modules','.git','Crashpad',
        'CrashDumps','ShaderCache','blob_storage','IndexedDB','Local Storage',
        'Session Storage','WebStorage','INetCache','WER'
    )

    # 明显是凭据的文件，不进包。宁可少采，不可把私钥传上服务器。
    $skipFileNames = @('.env','id_rsa','id_ed25519','id_ecdsa','credentials','credentials.json','htpasswd')

    $roots = @(
        @{ Env = $env:APPDATA;       Label = 'Roaming' },
        @{ Env = $env:LOCALAPPDATA;  Label = 'Local' },
        @{ Env = $env:ProgramData;   Label = 'ProgramData' }
    )

    $fileRoot = $null
    if (-not $SkipCopy -and $DestDir) {
        $fileRoot = Join-Path $DestDir 'config-files'
        Initialize-Directory -Path $fileRoot | Out-Null
    }

    foreach ($r in $roots) {
        if ([string]::IsNullOrWhiteSpace($r.Env)) { continue }
        if (-not (Test-Path -LiteralPath $r.Env)) { continue }
        if ($rows.Count -ge $MaxFiles) { break }

        $found = @()
        try {
            # 只下 3 层。AppData 全递归能扫出几十万文件，没必要也不现实。
            $found = @(Get-ChildItem -LiteralPath $r.Env -Recurse -File -Depth 3 -ErrorAction SilentlyContinue)
        }
        catch { continue }

        foreach ($f in $found) {
            if ($rows.Count -ge $MaxFiles) { break }
            if ($f.Length -gt $MaxFileBytes) { continue }
            if ($f.Length -eq 0) { continue }

            if ($exts -notcontains $f.Extension.ToLowerInvariant()) { continue }

            $lowerName = $f.Name.ToLowerInvariant()
            $isCred = $false
            foreach ($sk in $skipFileNames) {
                if ($lowerName -eq $sk) { $isCred = $true; break }
            }
            if (-not $isCred -and ($lowerName -like '*.pem' -or $lowerName -like '*.key' -or $lowerName -like '*.pfx' -or $lowerName -like '*.p12')) {
                $isCred = $true
            }
            if ($isCred) { continue }

            $rel = $f.FullName
            if ($rel.StartsWith($r.Env)) { $rel = $rel.Substring($r.Env.Length).TrimStart('\') }

            # 按路径段精确匹配，不能用 -like '*\Cache\*'：那样只认反斜杠，
            # 而且 \) 会被当成正则/通配边界，Linux 和 Windows 都容易漏。
            $inSkipDir = $false
            $segments = $rel -split '[\\/]'
            foreach ($seg in $segments) {
                if ($skipDirs -contains $seg) { $inSkipDir = $true; break }
            }
            if ($inSkipDir) { continue }

            $copied = $false
            $note = ''

            if ($fileRoot) {
                try {
                    $targetDir = Join-Path $fileRoot (Join-Path $r.Label ([System.IO.Path]::GetDirectoryName($rel)))
                    Initialize-Directory -Path $targetDir | Out-Null
                    Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $targetDir $f.Name) -Force -ErrorAction Stop
                    $copied = $true
                }
                catch {
                    $note = $_.Exception.Message
                }
            }

            [void]$rows.Add([PSCustomObject]@{
                Root      = $r.Label
                RelPath   = $rel
                SizeBytes = $f.Length
                Modified  = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
                Sha256    = (Get-FileSha256 -Path $f.FullName)
                Copied    = $copied
                Note      = $note
            })
        }
    }

    return $rows
}

# 把 config-files 目录压成单文件，方便复用现成的单文件上传路径
function Compress-ConfigBundle {
    param([string]$SessionDir)

    $src = Join-Path $SessionDir 'config-files'
    if (-not (Test-Path -LiteralPath $src)) { return $null }

    $items = @(Get-ChildItem -LiteralPath $src -Recurse -File -ErrorAction SilentlyContinue)
    if ($items.Count -eq 0) { return $null }

    $zip = Join-Path $SessionDir 'config-files.zip'
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue }

    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
        [System.IO.Compression.ZipFile]::CreateFromDirectory($src, $zip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
        return $zip
    }
    catch {
        Add-HarvestError -Stage 'config-bundle' -Message ('压缩失败: ' + $_.Exception.Message)
        return $null
    }
}