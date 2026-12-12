# SystemDeep.ps1 —— 系统深度层
# 目标：把「只有这台机器才有」的东西尽量挖干净。
# 与 Collect-System.ps1 的分工：那边是画像（装了什么、谁在用），
# 这里是身份与授权（密钥、证书、卷、固件），以及只有管理员才看得到的东西。
# 所有函数都必须能容错：缺权限就记一条失败，不能让整轮采集挂掉。

function ConvertFrom-DigitalProductId {
    param([byte[]]$Bytes)
    # 算法要读到 $Bytes[66]，所以至少 67 字节；真实 DigitalProductId 是 164 字节
    if (-not $Bytes -or $Bytes.Length -lt 67) { return '' }
    $chars = 'BCDFGHJKMPQRTVWXY2346789'
    $key = New-Object char[] 29
    $last = 0
    for ($i = 24; $i -ge 0; $i--) {
        $cur = 0
        for ($j = 14; $j -ge 0; $j--) {
            $cur = $cur * 256
            $cur = $cur + $Bytes[$j + 52]
            $Bytes[$j + 52] = [byte][math]::Floor($cur / 24)
            $cur = $cur % 24
        }
        $last = $cur
        if ($i -gt 0) {
            $key[$i] = $chars[$cur]
        }
    }
    $key[0] = $chars[$last]
    $s = -join $key
    return ($s.Substring(0, 5) + '-' + $s.Substring(5, 5) + '-' + $s.Substring(10, 5) +
            '-' + $s.Substring(15, 5) + '-' + $s.Substring(20, 5))
}

function Get-WindowsProductKeyText {
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('== Windows 授权信息 ==')
    try {
        $svc = Get-CimInstance -ClassName SoftwareLicensingService -ErrorAction Stop
        [void]$lines.Add('LicenseStatus       : ' + $svc.LicenseStatus)
        [void]$lines.Add('PartialProductKey   : ' + $svc.PartialProductKey)
        [void]$lines.Add('OA3xOriginalProductKey: ' + $svc.OA3xOriginalProductKey)
        [void]$lines.Add('OA3xOriginalProductKeyDescription: ' + $svc.OA3xOriginalProductKeyDescription)
    }
    catch {
        Add-HarvestError -Stage 'win-product-key' -Message ('SoftwareLicensingService 查询失败: ' + $_.Exception.Message)
        [void]$lines.Add('SoftwareLicensingService 查询失败（通常需要管理员）')
    }
    try {
        $dp = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name DigitalProductId -ErrorAction Stop
        $decoded = ConvertFrom-DigitalProductId -Bytes $dp.DigitalProductId
        [void]$lines.Add('DigitalProductId 解码结果: ' + $decoded)
    }
    catch {
        [void]$lines.Add('DigitalProductId 读取失败: ' + $_.Exception.Message)
    }
    try {
        $ed = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        [void]$lines.Add('ProductName         : ' + $ed.ProductName)
        [void]$lines.Add('EditionID           : ' + $ed.EditionID)
        [void]$lines.Add('DisplayVersion      : ' + $ed.DisplayVersion)
        [void]$lines.Add('BuildLabEx          : ' + $ed.BuildLabEx)
        [void]$lines.Add('InstallDate         : ' + $ed.InstallDate)
        [void]$lines.Add('RegisteredOwner     : ' + $ed.RegisteredOwner)
        [void]$lines.Add('RegisteredOrganization: ' + $ed.RegisteredOrganization)
    }
    catch { }
    return ($lines -join "`r`n")
}

function Get-PrinterRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $ps = Get-CimInstance -ClassName Win32_Printer -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'printers' -Message $_.Exception.Message
        return $rows
    }
    foreach ($p in $ps) {
        $port = ''
        try { $port = $p.PortName } catch { }
        $driver = ''
        try { $driver = $p.DriverName } catch { }
        [void]$rows.Add([PSCustomObject]@{
            Name         = $p.Name
            Default      = $p.Default
            Shared       = $p.Shared
            ShareName    = $p.ShareName
            Port         = $port
            Driver       = $driver
            Location     = $p.Location
            Comment      = $p.Comment
            Network      = $p.Network
            Local        = $p.Local
            WorkOffline  = $p.WorkOffline
            Status       = $p.PrinterStatus
        })
    }
    return $rows
}

function Get-MappedDriveRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $ds = Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction Stop |
              Where-Object { $_.DriveType -eq 4 }
    }
    catch {
        Add-HarvestError -Stage 'mapped-drives' -Message $_.Exception.Message
        return $rows
    }
    foreach ($d in $ds) {
        [void]$rows.Add([PSCustomObject]@{
            Drive      = $d.DeviceID
            RemotePath = $d.ProviderName
            VolumeName = $d.VolumeName
            FileSystem = $d.FileSystem
            SizeBytes  = $d.Size
        })
    }
    return $rows
}

function Get-RootCertRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $certs = Get-ChildItem -Path 'Cert:\LocalMachine\Root' -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'root-certs' -Message $_.Exception.Message
        return $rows
    }
    foreach ($c in $certs) {
        [void]$rows.Add([PSCustomObject]@{
            Subject        = $c.Subject
            Issuer         = $c.Issuer
            Thumbprint     = $c.Thumbprint
            NotBefore      = $c.NotBefore
            NotAfter       = $c.NotAfter
            HasPrivateKey  = $c.HasPrivateKey
            SerialNumber   = $c.SerialNumber
        })
    }
    return $rows
}

function Get-UsbHistoryRows {
    $rows = New-Object System.Collections.ArrayList
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Enum\USBSTOR'
    if (-not (Test-Path -LiteralPath $base)) { return $rows }
    try {
        $devices = Get-ChildItem -LiteralPath $base -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'usb-history' -Message $_.Exception.Message
        return $rows
    }
    foreach ($dev in $devices) {
        $instances = @()
        try { $instances = Get-ChildItem -LiteralPath $dev.PSPath -ErrorAction SilentlyContinue } catch { }
        if ($instances.Count -eq 0) {
            [void]$rows.Add([PSCustomObject]@{
                DeviceClass = $dev.PSChildName; Instance = ''; FriendlyName = ''; Service = ''; LastSeen = ''
            })
            continue
        }
        foreach ($inst in $instances) {
            $props = $null
            try { $props = Get-ItemProperty -LiteralPath $inst.PSPath -ErrorAction SilentlyContinue } catch { }
            [void]$rows.Add([PSCustomObject]@{
                DeviceClass  = $dev.PSChildName
                Instance     = $inst.PSChildName
                FriendlyName = if ($props) { $props.FriendlyName } else { '' }
                Service      = if ($props) { $props.Service } else { '' }
                LastSeen     = ''
            })
        }
    }
    return $rows
}

function Get-UwpAppRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $pkgs = Get-AppxPackage -AllUsers -ErrorAction Stop
    }
    catch {
        try { $pkgs = Get-AppxPackage -ErrorAction Stop }
        catch {
            Add-HarvestError -Stage 'uwp-apps' -Message $_.Exception.Message
            return $rows
        }
    }
    foreach ($p in $pkgs) {
        [void]$rows.Add([PSCustomObject]@{
            Name            = $p.Name
            PackageFullName = $p.PackageFullName
            Version         = $p.Version
            Publisher       = $p.Publisher
            Architecture    = $p.Architecture
            InstallLocation = $p.InstallLocation
            IsFramework     = $p.IsFramework
            SignatureKind   = $p.SignatureKind
        })
    }
    return $rows
}

function Get-DiskVolumeRows {
    $rows = New-Object System.Collections.ArrayList
    $disks = @()
    $vols = @()
    $parts = @()
    try { $disks = Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction Stop } catch { }
    try { $vols = Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction Stop } catch { }
    try { $parts = Get-CimInstance -ClassName Win32_DiskPartition -ErrorAction Stop } catch { }

    foreach ($d in $disks) {
        [void]$rows.Add([PSCustomObject]@{
            Kind      = 'disk'
            Id        = $d.DeviceID
            Label     = $d.Caption
            SizeBytes = $d.Size
            FileSystem= ''
            FreeBytes = ''
            Serial    = $d.SerialNumber
            Interface = $d.InterfaceType
            MediaType = $d.MediaType
            Status    = $d.Status
        })
    }
    foreach ($p in $parts) {
        [void]$rows.Add([PSCustomObject]@{
            Kind      = 'partition'
            Id        = $p.DeviceID
            Label     = $p.Name
            SizeBytes = $p.Size
            FileSystem= $p.FileSystem
            FreeBytes = ''
            Serial    = ''
            Interface = ''
            MediaType = ''
            Status    = $p.Status
        })
    }
    foreach ($v in $vols) {
        [void]$rows.Add([PSCustomObject]@{
            Kind      = 'volume'
            Id        = $v.DeviceID
            Label     = $v.VolumeName
            SizeBytes = $v.Size
            FileSystem= $v.FileSystem
            FreeBytes = $v.FreeSpace
            Serial    = $v.VolumeSerialNumber
            Interface = ''
            MediaType = ('DriveType=' + $v.DriveType)
            Status    = ''
        })
    }
    return $rows
}

function Get-BitLockerRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $bl = Get-BitLockerVolume -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'bitlocker' -Message ('BitLocker 查询失败（通常需要管理员）: ' + $_.Exception.Message)
        return $rows
    }
    foreach ($v in $bl) {
        [void]$rows.Add([PSCustomObject]@{
            MountPoint        = $v.MountPoint
            VolumeType        = $v.VolumeType
            EncryptionMethod  = $v.EncryptionMethod
            ProtectionStatus  = $v.ProtectionStatus
            LockStatus        = $v.LockStatus
            KeyProtectorCount = @($v.KeyProtector).Count
            EncryptionPercent = $v.EncryptionPercentage
        })
    }
    return $rows
}

function Get-GpoResultText {
    $out = New-Object System.Collections.ArrayList
    try {
        $r = & gpresult.exe /r /scope:computer 2>&1
        foreach ($l in $r) { [void]$out.Add([string]$l) }
        [void]$out.Add('')
        [void]$out.Add('=== 用户作用域 ===')
        $r2 = & gpresult.exe /r /scope:user 2>&1
        foreach ($l in $r2) { [void]$out.Add([string]$l) }
    }
    catch {
        Add-HarvestError -Stage 'gpo-result' -Message $_.Exception.Message
        [void]$out.Add('gpresult 执行失败: ' + $_.Exception.Message)
    }
    return ($out -join "`r`n")
}

function Get-FontRows {
    $rows = New-Object System.Collections.ArrayList
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts',
        'HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts'
    )
    foreach ($k in $keys) {
        if (-not (Test-Path -LiteralPath $k)) { continue }
        try {
            $p = Get-ItemProperty -LiteralPath $k -ErrorAction Stop
        }
        catch { continue }
        foreach ($name in $p.PSObject.Properties.Name) {
            if ($name -like 'PS*') { continue }
            [void]$rows.Add([PSCustomObject]@{
                Hive = $k.Split('\')[0]
                Name = $name
                File = $p.$name
            })
        }
    }
    return $rows
}

function Get-TpmInfoText {
    $out = New-Object System.Collections.ArrayList
    try {
        $t = Get-Tpm -ErrorAction Stop
        [void]$out.Add('TpmPresent      : ' + $t.TpmPresent)
        [void]$out.Add('TpmReady        : ' + $t.TpmReady)
        [void]$out.Add('TpmEnabled      : ' + $t.TpmEnabled)
        [void]$out.Add('TpmActivated    : ' + $t.TpmActivated)
        [void]$out.Add('TpmOwned        : ' + $t.TpmOwned)
        [void]$out.Add('ManufacturerId  : ' + $t.ManufacturerId)
        [void]$out.Add('ManufacturerVersion: ' + $t.ManufacturerVersion)
        [void]$out.Add('SpecVersion     : ' + $t.SpecVersion)
    }
    catch {
        Add-HarvestError -Stage 'tpm' -Message ('TPM 查询失败（通常需要管理员）: ' + $_.Exception.Message)
        [void]$out.Add('TPM 查询失败: ' + $_.Exception.Message)
    }
    try {
        $w = Get-CimInstance -Namespace 'root\CIMV2\Security\MicrosoftTpm' -ClassName Win32_Tpm -ErrorAction Stop
        [void]$out.Add('')
        [void]$out.Add('== Win32_Tpm ==')
        [void]$out.Add('SpecVersion  : ' + $w.SpecVersion)
        [void]$out.Add('ManufacturerId: ' + $w.ManufacturerId)
        [void]$out.Add('IsEnabled_InitialValue: ' + $w.IsEnabled_InitialValue)
    }
    catch { }
    return ($out -join "`r`n")
}

function Get-BcdConfigText {
    try {
        $r = & bcdedit.exe /enum all 2>&1
        return (($r | ForEach-Object { [string]$_ }) -join "`r`n")
    }
    catch {
        Add-HarvestError -Stage 'bcd-config' -Message $_.Exception.Message
        return ('bcdedit 执行失败（需要管理员）: ' + $_.Exception.Message)
    }
}

function Get-BiosBoardRows {
    $rows = New-Object System.Collections.ArrayList
    $pairs = @(
        @{ Class = 'Win32_BIOS';        Kind = 'BIOS' },
        @{ Class = 'Win32_BaseBoard';   Kind = 'BaseBoard' },
        @{ Class = 'Win32_ComputerSystemProduct'; Kind = 'SystemProduct' },
        @{ Class = 'Win32_SystemEnclosure'; Kind = 'Enclosure' }
    )
    foreach ($pair in $pairs) {
        try {
            $o = Get-CimInstance -ClassName $pair.Class -ErrorAction Stop
        }
        catch {
            Add-HarvestError -Stage 'bios-board' -Message ($pair.Class + ': ' + $_.Exception.Message)
            continue
        }
        foreach ($prop in $o.PSObject.Properties) {
            if ($prop.Name -like 'Cim*' -or $prop.Name -eq 'PSComputerName') { continue }
            $v = $prop.Value
            if ($null -eq $v) { continue }
            [void]$rows.Add([PSCustomObject]@{
                Kind  = $pair.Kind
                Field = $prop.Name
                Value = [string]$v
            })
        }
    }
    return $rows
}

function Get-GpuRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $g = Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'gpu' -Message $_.Exception.Message
        return $rows
    }
    foreach ($v in $g) {
        [void]$rows.Add([PSCustomObject]@{
            Name            = $v.Name
            VideoProcessor  = $v.VideoProcessor
            DriverVersion   = $v.DriverVersion
            DriverDate      = $v.DriverDate
            AdapterRAM      = $v.AdapterRAM
            VideoModeDesc   = $v.VideoModeDescription
            CurrentHRes     = $v.CurrentHorizontalResolution
            CurrentVRes     = $v.CurrentVerticalResolution
            RefreshRate     = $v.CurrentRefreshRate
            Status          = $v.Status
        })
    }
    return $rows
}

function Get-MonitorRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $m = Get-CimInstance -ClassName Win32_DesktopMonitor -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'monitors' -Message $_.Exception.Message
        return $rows
    }
    foreach ($d in $m) {
        [void]$rows.Add([PSCustomObject]@{
            Name         = $d.Name
            MonitorType  = $d.MonitorType
            ScreenWidth  = $d.ScreenWidth
            ScreenHeight = $d.ScreenHeight
            Availability = $d.Availability
        })
    }
    return $rows
}

function Get-TimeZoneText {
    $out = New-Object System.Collections.ArrayList
    try {
        $tz = Get-TimeZone
        [void]$out.Add('Id          : ' + $tz.Id)
        [void]$out.Add('DisplayName : ' + $tz.DisplayName)
        [void]$out.Add('BaseUtcOffset: ' + $tz.BaseUtcOffset)
        [void]$out.Add('SupportsDaylightSavingTime: ' + $tz.SupportsDaylightSavingTime)
    }
    catch { Add-HarvestError -Stage 'timezone' -Message $_.Exception.Message }
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        [void]$out.Add('')
        [void]$out.Add('== 区域 ==')
        [void]$out.Add('Locale     : ' + (Get-Culture).Name)
        [void]$out.Add('UICulture  : ' + (Get-UICulture).Name)
        [void]$out.Add('SystemLocale: ' + $cs.SystemLocale)
        [void]$out.Add('SystemLanguage: ' + (Get-WinSystemLocale).Name)
        [void]$out.Add('KeyboardLayout: ' + $cs.KeyboardLayout)
    }
    catch { }
    return ($out -join "`r`n")
}

function Get-InputMethodRows {
    $rows = New-Object System.Collections.ArrayList
    $base = 'HKCU:\Keyboard Layout\Preload'
    if (Test-Path -LiteralPath $base) {
        try {
            $p = Get-ItemProperty -LiteralPath $base -ErrorAction Stop
            foreach ($n in $p.PSObject.Properties.Name) {
                if ($n -like 'PS*') { continue }
                [void]$rows.Add([PSCustomObject]@{ Hive='HKCU'; Slot=$n; Layout=$p.$n })
            }
        }
        catch { }
    }
    $base2 = 'HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts'
    if (Test-Path -LiteralPath $base2) {
        try {
            $subs = Get-ChildItem -LiteralPath $base2 -ErrorAction SilentlyContinue
            foreach ($s in $subs) {
                $q = Get-ItemProperty -LiteralPath $s.PSPath -ErrorAction SilentlyContinue
                [void]$rows.Add([PSCustomObject]@{
                    Hive   = 'HKLM'
                    Slot   = $s.PSChildName
                    Layout = if ($q) { $q.'Layout Text' } else { '' }
                })
            }
        }
        catch { }
    }
    return $rows
}

function Get-DefenderConfigText {
    $out = New-Object System.Collections.ArrayList
    try {
        $st = Get-MpComputerStatus -ErrorAction Stop
        foreach ($n in @('AMServiceEnabled','AntivirusEnabled','RealTimeProtectionEnabled',
                         'BehaviorMonitorEnabled','IoavProtectionEnabled','OnAccessProtectionEnabled',
                         'AntispywareEnabled','IsTamperProtected','AntivirusSignatureVersion',
                         'AntivirusSignatureLastUpdated','QuickScanStartTime','FullScanStartTime')) {
            [void]$out.Add(('{0,-32}: {1}' -f $n, $st.$n))
        }
    }
    catch {
        Add-HarvestError -Stage 'defender' -Message ('Defender 查询失败: ' + $_.Exception.Message)
        [void]$out.Add('Defender 查询失败: ' + $_.Exception.Message)
    }
    try {
        $pref = Get-MpPreference -ErrorAction Stop
        [void]$out.Add('')
        [void]$out.Add('== 策略偏好 ==')
        [void]$out.Add('DisableRealtimeMonitoring : ' + $pref.DisableRealtimeMonitoring)
        [void]$out.Add('ExclusionPath             : ' + (@($pref.ExclusionPath) -join '; '))
        [void]$out.Add('ExclusionExtension        : ' + (@($pref.ExclusionExtension) -join '; '))
        [void]$out.Add('ExclusionProcess          : ' + (@($pref.ExclusionProcess) -join '; '))
        [void]$out.Add('AttackSurfaceReductionRules_Ids: ' + (@($pref.AttackSurfaceReductionRules_Ids) -join '; '))
    }
    catch { }
    return ($out -join "`r`n")
}

function Get-OptionalFeatureRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $f = Get-WindowsOptionalFeature -Online -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'features' -Message ('可选功能查询失败（需要管理员）: ' + $_.Exception.Message)
        return $rows
    }
    foreach ($x in $f) {
        [void]$rows.Add([PSCustomObject]@{
            FeatureName = $x.FeatureName
            State       = $x.State
        })
    }
    return $rows
}

function Get-LocalGroupRows {
    $rows = New-Object System.Collections.ArrayList
    try {
        $groups = Get-LocalGroup -ErrorAction Stop
    }
    catch {
        Add-HarvestError -Stage 'local-groups' -Message $_.Exception.Message
        return $rows
    }
    foreach ($g in $groups) {
        $members = @()
        try { $members = Get-LocalGroupMember -Group $g.Name -ErrorAction SilentlyContinue } catch { }
        $names = @()
        foreach ($m in $members) { $names += $m.Name }
        [void]$rows.Add([PSCustomObject]@{
            Group       = $g.Name
            Description = $g.Description
            MemberCount = $names.Count
            Members     = ($names -join '; ')
        })
    }
    return $rows
}

function Get-RdpConfigText {
    $out = New-Object System.Collections.ArrayList
    $k = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    try {
        $p = Get-ItemProperty -LiteralPath $k -ErrorAction Stop
        [void]$out.Add('fDenyTSConnections : ' + $p.fDenyTSConnections)
    }
    catch { }
    $k2 = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
    try {
        $p2 = Get-ItemProperty -LiteralPath $k2 -ErrorAction Stop
        foreach ($n in @('PortNumber','UserAuthentication','SecurityLayer','MinEncryptionLevel','fEnableWinStation')) {
            [void]$out.Add(('{0,-22}: {1}' -f $n, $p2.$n))
        }
    }
    catch { }
    return ($out -join "`r`n")
}

function Get-WinRmConfigText {
    $out = New-Object System.Collections.ArrayList
    # PowerShell 7 下 winrm.exe 不一定在 PATH 里，先用完整路径试，
    # 不行就走 WSMan 提供程序，两条都失败才算采不到。
    $done = $false
    $exe = Join-Path $env:SystemRoot 'System32\winrm.cmd'
    if (Test-Path -LiteralPath $exe) {
        try {
            $r = & $exe enumerate winrm/config 2>&1
            foreach ($l in $r) { [void]$out.Add([string]$l) }
            $done = $true
        }
        catch { }
    }
    if (-not $done) {
        try {
            $nodes = Get-ChildItem -Path 'WSMan:\localhost' -Recurse -ErrorAction Stop
            foreach ($n in $nodes) {
                [void]$out.Add(('{0} = {1}' -f $n.Name, $n.Value))
            }
            $done = $true
        }
        catch {
            Add-HarvestError -Stage 'winrm' -Message ('WinRM 配置读取失败: ' + $_.Exception.Message)
            [void]$out.Add('WinRM 配置读取失败: ' + $_.Exception.Message)
        }
    }
    return ($out -join "`r`n")
}

function Get-SmbConfigText {
    $out = New-Object System.Collections.ArrayList
    try {
        $s = Get-SmbServerConfiguration -ErrorAction Stop
        foreach ($n in @('EnableSMB1Protocol','EnableSMB2Protocol','RequireSecuritySignature',
                         'EnableSecuritySignature','EncryptData','EnableInsecureGuestLogons',
                         'RestrictNamedPipeAccess','Smb2CreditsMin','Smb2CreditsMax')) {
            [void]$out.Add(('{0,-30}: {1}' -f $n, $s.$n))
        }
    }
    catch {
        Add-HarvestError -Stage 'smb-config' -Message $_.Exception.Message
        [void]$out.Add('Get-SmbServerConfiguration 失败: ' + $_.Exception.Message)
    }
    try {
        [void]$out.Add('')
        [void]$out.Add('== 已建立的 SMB 会话 ==')
        $sess = Get-SmbSession -ErrorAction Stop
        foreach ($x in $sess) {
            [void]$out.Add(('{0} -> {1} 用户={2} 打开文件={3}' -f $x.ClientComputerName, $x.ClientUserName, $x.NumOpens))
        }
    }
    catch { }
    return ($out -join "`r`n")
}