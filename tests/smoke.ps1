#Requires -Version 5.1
<#
    冒烟测试：不依赖 Windows 专有组件，在 Linux/macOS 的 pwsh 上也能跑。
    覆盖的都是真实踩过的坑，不是凑数的断言。

    用法：
        pwsh -File tests/smoke.ps1
    退出码 0 表示全过。
#>

[CmdletBinding()]
param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0

function Test-Case {
    param(
        [string]$Name,
        [scriptblock]$Body
    )
    try {
        $result = & $Body
        if ($result -eq $true) {
            Write-Host ("  [PASS] " + $Name) -ForegroundColor Green
            $script:Pass++
        }
        else {
            Write-Host ("  [FAIL] " + $Name) -ForegroundColor Red
            $script:Fail++
        }
    }
    catch {
        Write-Host ("  [FAIL] " + $Name + "  -> " + $_.Exception.Message) -ForegroundColor Red
        $script:Fail++
    }
}

# 顶层 dot-source：放在 Test-Case 的 scriptblock 里会让函数只存活于该局部作用域
. (Join-Path $Root 'lib/Common.ps1')
. (Join-Path $Root 'lib/Collect-Software.ps1')
. (Join-Path $Root 'lib/Collect-Config.ps1')
. (Join-Path $Root 'lib/Upload.ps1')
. (Join-Path $Root 'lib/Collect-ControlDeep.ps1')
. (Join-Path $Root 'lib/Collect-SystemDeep.ps1')
. (Join-Path $Root 'lib/Collect-NetworkMore.ps1')
. (Join-Path $Root 'lib/Collect-Payload.ps1')
. (Join-Path $Root 'lib/Collect-Admin.ps1')
. (Join-Path $Root 'lib/Collect-Extra.ps1')

Write-Host ''
Write-Host 'schoolwjs 采集器 · 冒烟测试' -ForegroundColor Cyan
Write-Host ('根目录: ' + $Root)
Write-Host ''

# ---------------------------------------------------------------- 1. 模块加载

Write-Host '[1] 模块加载'

Test-Case 'Common.ps1 函数可见' {
    $null -ne (Get-Command Test-SensitiveName -ErrorAction SilentlyContinue)
}

Test-Case 'Collect-Config.ps1 函数可见' {
    $null -ne (Get-Command Get-RegistryConfigRows -ErrorAction SilentlyContinue)
}

Test-Case 'Upload.ps1 函数可见' {
    $null -ne (Get-Command Resolve-Token -ErrorAction SilentlyContinue)
}

# ---------------------------------------------------------------- 2. 脱敏规则

Write-Host '[2] 敏感名判定'

Test-Case 'Password 命中' { Test-SensitiveName -Name 'Password' }
Test-Case 'ApiToken 命中' { Test-SensitiveName -Name 'ApiToken' }
Test-Case 'AccessKeyId 命中' { Test-SensitiveName -Name 'AccessKeyId' }
Test-Case 'InstallPath 不命中' { -not (Test-SensitiveName -Name 'InstallPath') }
Test-Case 'DisplayName 不命中' { -not (Test-SensitiveName -Name 'DisplayName') }
Test-Case '空值不命中' { -not (Test-SensitiveName -Name '') }

# ---------------------------------------------------------------- 3. 文件写出

Write-Host '[3] CSV 写出'

Test-Case 'CSV 无 BOM 且中文往返' {
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('smoke_' + [guid]::NewGuid().ToString('N') + '.csv')
    $rows = @(
        [PSCustomObject]@{ Name = '7-Zip'; Ver = '23.01' },
        [PSCustomObject]@{ Name = '中文软件'; Ver = '1.0' }
    )
    Export-CsvFile -Data $rows -Path $tmp
    $bytes = [System.IO.File]::ReadAllBytes($tmp)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $back = Import-Csv $tmp
    $ok = (-not $hasBom) -and ($back.Count -eq 2) -and ($back[1].Name -eq '中文软件')
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    $ok
}

Test-Case 'Initialize-Directory 幂等' {
    $d = Join-Path ([System.IO.Path]::GetTempPath()) ('smokedir_' + [guid]::NewGuid().ToString('N'))
    Initialize-Directory -Path $d | Out-Null
    Initialize-Directory -Path $d | Out-Null
    $ok = Test-Path -LiteralPath $d
    Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
    $ok
}

# ---------------------------------------------------------------- 4. 断点续采

Write-Host '[4] 断点续采发现'

Test-Case '能识别未完成会话' {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('smoke_resume_' + [guid]::NewGuid().ToString('N'))
    $sess = Join-Path $root 'data_2026-01-01_1200'
    Initialize-Directory -Path $sess | Out-Null
    $state = @{ done = @('a'); failed = @(); uploaded = @(); status = 'running'; startedAt = '2026-01-01T12:00:00'; remotePrefix = 'x' }
    [System.IO.File]::WriteAllText((Join-Path $sess 'state.json'), ($state | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))

    $found = $null
    foreach ($c in @(Get-ChildItem -LiteralPath $root -Directory -Filter 'data_*')) {
        $sp = Join-Path $c.FullName 'state.json'
        if (Test-Path -LiteralPath $sp) {
            $s = Get-Content -LiteralPath $sp -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($s.status -ne 'complete') { $found = $c.Name }
        }
    }
    $ok = ($found -eq 'data_2026-01-01_1200')
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    $ok
}

Test-Case '已完成会话被跳过' {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('smoke_resume_' + [guid]::NewGuid().ToString('N'))
    $sess = Join-Path $root 'data_2026-01-01_1200'
    Initialize-Directory -Path $sess | Out-Null
    $state = @{ done = @('a'); failed = @(); uploaded = @('a'); status = 'complete'; startedAt = 'x'; remotePrefix = 'x' }
    [System.IO.File]::WriteAllText((Join-Path $sess 'state.json'), ($state | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))

    $found = $null
    foreach ($c in @(Get-ChildItem -LiteralPath $root -Directory -Filter 'data_*')) {
        $sp = Join-Path $c.FullName 'state.json'
        if (Test-Path -LiteralPath $sp) {
            $s = Get-Content -LiteralPath $sp -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($s.status -ne 'complete') { $found = $c.Name }
        }
    }
    $ok = ($null -eq $found)
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    $ok
}

# ---------------------------------------------------------------- 5. 配置层筛选

Write-Host '[5] 配置内容层筛选'

Test-Case '排除缓存目录与凭据文件' {
    $base = Join-Path ([System.IO.Path]::GetTempPath()) ('smoke_cfg_' + [guid]::NewGuid().ToString('N'))
    $app = Join-Path $base 'appdata'
    $out = Join-Path $base 'out'
    Initialize-Directory -Path (Join-Path $app 'Good') | Out-Null
    Initialize-Directory -Path (Join-Path $app 'App/Cache') | Out-Null
    Initialize-Directory -Path (Join-Path $app 'App/node_modules/pkg') | Out-Null
    Initialize-Directory -Path $out | Out-Null

    [System.IO.File]::WriteAllText((Join-Path $app 'Good/settings.json'), '{"a":1}')
    [System.IO.File]::WriteAllText((Join-Path $app 'App/Cache/state.json'), '{"b":2}')
    [System.IO.File]::WriteAllText((Join-Path $app 'App/.env'), 'SECRET=1')

    $oldAppData = $env:APPDATA
    $oldLocal = $env:LOCALAPPDATA
    $oldPd = $env:ProgramData
    try {
        $env:APPDATA = $app
        $env:LOCALAPPDATA = ''
        $env:ProgramData = ''
        $rows = @(Get-ConfigBundle -MaxFiles 50 -DestDir $out)
        $ok = ($rows.Count -eq 1) -and ($rows[0].RelPath -like '*settings.json')
    }
    finally {
        $env:APPDATA = $oldAppData
        $env:LOCALAPPDATA = $oldLocal
        $env:ProgramData = $oldPd
        Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
    }
    $ok
}

Test-Case '压缩包保留目录结构' {
    $base = Join-Path ([System.IO.Path]::GetTempPath()) ('smoke_zip_' + [guid]::NewGuid().ToString('N'))
    $src = Join-Path $base 'config-files/Roaming/App'
    Initialize-Directory -Path $src | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $src 'conf.ini'), 'x=1')
    $zip = Compress-ConfigBundle -SessionDir $base
    $ok = $false
    if ($zip -and (Test-Path -LiteralPath $zip)) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
        $z = [System.IO.Compression.ZipFile]::OpenRead($zip)
        $ok = ($z.Entries.Count -eq 1) -and ($z.Entries[0].FullName -like 'Roaming/App/conf.ini')
        $z.Dispose()
    }
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
    $ok
}

Test-Case '目录统计：正常计数' {
    $base = Join-Path ([System.IO.Path]::GetTempPath()) ('smoke_tree_' + [guid]::NewGuid().ToString('N'))
    $sub = Join-Path $base 'a/b'
    Initialize-Directory -Path $sub | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $base 'one.txt'), 'aaaa')
    [System.IO.File]::WriteAllText((Join-Path $sub 'two.txt'), 'bb')
    $st = Get-TreeStats -Path $base
    $ok = ($st.Files -eq 2) -and ($st.Bytes -eq 6) -and (-not $st.Truncated)
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
    $ok
}

Test-Case '目录统计：预算耗尽即停' {
    # 用过去的截止时间模拟「一开始就没预算」
    $past = [datetime]::UtcNow.AddSeconds(-5)
    $st = Get-TreeStats -Path ([System.IO.Path]::GetTempPath()) -Deadline $past
    ($st.Truncated -eq $true) -and ($st.Files -eq 0)
}

Test-Case '目录统计：不存在路径不抛异常' {
    $tmp = [System.IO.Path]::GetTempPath()
    $p = Join-Path $tmp ('no_such_dir_' + [guid]::NewGuid().ToString('N'))
    $st = Get-TreeStats -Path $p
    ($st.Files -eq 0) -and (-not $st.Truncated)
}

# ---------------------------------------------------------------- 汇总

Test-Case '管控关键词：紫域学生端命中' { Test-ControlKeyword -Text 'StudentMain.exe' }
Test-Case '管控关键词：紫域服务命中' { Test-ControlKeyword -Text 'STUDSRV' }
Test-Case '管控关键词：希沃命中' { Test-ControlKeyword -Text 'SeewoGuestAgent.exe' }
Test-Case '管控关键词：TightVNC 命中' { Test-ControlKeyword -Text 'tvnserver.exe' }
Test-Case '管控关键词：普通进程不命中' { -not (Test-ControlKeyword -Text 'notepad.exe') }
Test-Case '管控关键词：空值不命中' { -not (Test-ControlKeyword -Text '') }

Test-Case 'SystemDeep 关键函数可见' {
    (Get-Command Get-WindowsProductKeyText) -and (Get-Command Get-DiskVolumeRows) -and (Get-Command Get-RootCertRows)
}
Test-Case 'NetworkMore 关键函数可见' {
    (Get-Command Get-Ipv6TransitionText) -and (Get-Command Get-WifiProfileRows) -and (Get-Command Get-TcpConnectionRows)
}
Test-Case '产品密钥解码算法能跑' {
    $bytes = New-Object byte[] 164
    for ($i = 0; $i -lt 164; $i++) { $bytes[$i] = 0 }
    $k = ConvertFrom-DigitalProductId -Bytes $bytes
    ($k.Length -eq 29 -and $k.Substring(5,1) -eq '-')
}

Test-Case 'Payload: 过滤系统目录' { -not (Test-PayloadLocationAllowed -Path $env:SystemRoot) }
Test-Case 'Payload: 过滤空路径' { -not (Test-PayloadLocationAllowed -Path '') }
Test-Case 'Payload: 文件名消毒去掉冒号' {
    $n = Get-SafeZipName -Name 'a:b' -Version '' -Index 1
    ($n -notmatch ':')
}
Test-Case 'Payload: 文件名带序号' {
    (Get-SafeZipName -Name 'x' -Version '' -Index 7) -like '007_*'
}

Test-Case 'Admin: 7 个函数全部可见' {
    $names = @('Get-SecurityEventRows','Get-AuditPolicyText','Get-SecurityPolicyText',
               'Get-ProcessDetailRows','Get-DriverSignatureRows','Get-LogonSessionText',
               'Get-WmiPersistenceRows')
    (@($names | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }).Count -eq 0)
}
Test-Case 'Admin: 无权限时安全日志返回数组不抛错' {
    $r = @(Get-SecurityEventRows -MaxEvents 5)
    ($r.Count -ge 0)
}
Test-Case 'Admin: 安全策略文本可返回' {
    (Get-SecurityPolicyText) -is [string]
}

Test-Case 'Extra: 13 个函数全部可见' {
    $names = @('Resolve-LnkTarget','Get-ShortcutRows','Get-EnvVarRows','Get-HotFixRows','Get-DotNetRows',
               'Get-VcRuntimeRows','Get-ScheduledTaskXmlText','Get-ServiceSignatureRows','Get-PortProcessRows',
               'Get-ShareAclRows','Get-OfficeAddinRows','Get-RecentDocRows','Get-PowerPlanText','Get-BrowserExtensionRows')
    (@($names | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }).Count -eq 0)
}
Test-Case 'Extra: 环境变量能读到' {
    (@(Get-EnvVarRows).Count -gt 0)
}
Test-Case 'Extra: 分卷命名不撞车' {
    $a = Get-SafeZipName -Name 'A' -Version '1' -Index 1
    $b = Get-SafeZipName -Name 'A' -Version '1' -Index 2
    ($a -ne $b)
}
Test-Case 'Payload: 优先级识别管控软件' {
    (Test-PayloadPriority -Text 'Mythware Student') -and -not (Test-PayloadPriority -Text 'Notepad++')
}

Write-Host ''
Write-Host ('通过 {0} / 失败 {1}' -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
Write-Host ''

if ($script:Fail -gt 0) { exit 1 }
exit 0