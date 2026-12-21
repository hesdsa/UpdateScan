#Requires -Version 5.1
# UpdateScan 子模块 6/6：本机配置画像（CPU / 内存 / 显卡 / 整机厂商 / 磁盘）与驱动更新顾问（按厂商映射官方更新渠道）

function Get-USVendorDriverChannels {
    <# 驱动厂商 -> 官方更新渠道。仅给出官方入口，不托管、不改写任何第三方驱动包。#>
    return @(
        [pscustomobject]@{ Match='(?i)nvidia';              Vendor='NVIDIA';   Tool='NVIDIA App（显卡驱动官方渠道）';              Url='https://www.nvidia.com/en-us/software/nvidia-app/';              WingetId='' }
        [pscustomobject]@{ Match='(?i)\bintel\b';           Vendor='Intel';    Tool='Intel Driver & Support Assistant';            Url='https://www.intel.com/content/www/us/en/support/detect.html';    WingetId='Intel.IntelDriverAndSupportAssistant' }
        [pscustomobject]@{ Match='(?i)\bamd\b|advanced micro|ati tech'; Vendor='AMD'; Tool='AMD Software: Adrenalin / Chipset 驱动'; Url='https://www.amd.com/en/support/download/drivers.html'; WingetId='' }
        [pscustomobject]@{ Match='(?i)realtek';             Vendor='Realtek';  Tool='整机厂商驱动页或 Windows 更新（Realtek 不提供通用在线更新器）'; Url='https://www.realtek.com/Download'; WingetId='' }
        [pscustomobject]@{ Match='(?i)qualcomm|atheros';    Vendor='Qualcomm'; Tool='整机厂商驱动页或 Windows 更新';             Url='https://www.qualcomm.com/support';                              WingetId='' }
        [pscustomobject]@{ Match='(?i)mediatek|ralink';     Vendor='MediaTek'; Tool='整机厂商驱动页或 Windows 更新';             Url='https://www.mediatek.com/support';                              WingetId='' }
        [pscustomobject]@{ Match='(?i)logitech';            Vendor='Logitech'; Tool='Logi Options+';                               Url='https://www.logitech.com/en-us/software/logi-options-plus.html'; WingetId='' }
        [pscustomobject]@{ Match='(?i)broadcom';            Vendor='Broadcom'; Tool='整机厂商驱动页或 Windows 更新';             Url='https://www.broadcom.com/support/download-search';              WingetId='' }
        [pscustomobject]@{ Match='(?i)synaptics|elan';      Vendor='触控板';   Tool='整机厂商驱动页或 Windows 更新';             Url='';                                                              WingetId='' }
    )
}

function Get-USOemChannel {
    param([string]$Manufacturer)
    $m = ([string]$Manufacturer).ToLowerInvariant()
    $map = @(
        @{ K='lenovo';    Tool='Lenovo Vantage / Legion Zone（联想官方更新）';   Url='https://support.lenovo.com/solutions/ht003029' }
        @{ K='dell';      Tool='Dell SupportAssist（戴尔官方更新）';            Url='https://www.dell.com/support/home' }
        @{ K='hewlett|^hp'; Tool='HP Support Assistant（惠普官方更新）';        Url='https://support.hp.com/us-en/help/hp-support-assistant' }
        @{ K='asus';      Tool='MyASUS（华硕官方更新）';                        Url='https://www.asus.com/support/myasus-deeplink' }
        @{ K='acer';      Tool='Acer Care Center（宏碁官方更新）';              Url='https://www.acer.com/support' }
        @{ K='micro-star|msi'; Tool='MSI Center（微星官方更新）';               Url='https://www.msi.com/Landing/MSI-Center' }
        @{ K='gigabyte';  Tool='GIGABYTE Control Center（技嘉官方更新）';       Url='https://www.gigabyte.com/Consumer/Software/GIGABYTE-Control-Center' }
        @{ K='microsoft'; Tool='Surface 驱动与固件随 Windows 更新下发';         Url='https://support.microsoft.com/surface' }
    )
    foreach ($e in $map) {
        if ($m -match $e.K) { return [pscustomobject]@{ Tool = $e.Tool; Url = $e.Url } }
    }
    return [pscustomobject]@{ Tool = '整机/主板厂商官网驱动页或 Windows 更新'; Url = '' }
}

function Get-USDriverAdvisor {
    <# 按驱动厂商聚合本机硬件驱动，给出陈旧度判断与官方更新渠道（Microsoft 驱动统一走 Windows 更新，不在此列）#>
    [CmdletBinding()]
    param([object[]]$Drivers = @())

    $channels = @(Get-USVendorDriverChannels)
    $groups = @{}
    foreach ($d in @($Drivers)) {
        if (-not $d) { continue }
        if ([string]$d.Kind -ne '真实硬件') { continue }
        if ($d.PSObject.Properties['Virtual'] -and [bool]$d.Virtual) { continue }
        $prov = ([string]$d.Provider).Trim()
        if (-not $prov) { $prov = '未知厂商' }
        if ($prov -match '(?i)^microsoft') { continue }
        $age = 0
        try { $age = [int]$d.AgeDays } catch { $age = 0 }
        $hasErr = $false
        if ($d.PSObject.Properties['HealthStatus'] -and ([string]$d.HealthStatus) -like '错误*') { $hasErr = $true }
        if (-not $groups.ContainsKey($prov)) {
            $groups[$prov] = [pscustomobject]@{ Provider = $prov; Devices = 0; Stale = 0; Errors = 0; MaxAge = 0; Sample = [string]$d.Device; Newest = ''; Oldest = '' }
        }
        $g = $groups[$prov]
        $g.Devices++
        if ($age -ge 1095) { $g.Stale++ }
        if ($hasErr) { $g.Errors++ }
        if ($age -gt $g.MaxAge) { $g.MaxAge = $age; $g.Oldest = [string]$d.Date }
        $ds = [string]$d.Date
        if ($ds -and ($g.Newest -eq '' -or $ds -gt $g.Newest)) { $g.Newest = $ds }
    }

    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($g in $groups.Values) {
        $ch = $null
        foreach ($c in $channels) { if ($g.Provider -match $c.Match) { $ch = $c; break } }
        $priority = if ($g.Errors -gt 0 -or $g.MaxAge -ge 1825) { '建议更新' }
                    elseif ($g.MaxAge -ge 1095) { '留意' }
                    else { '正常' }
        $advice = if ($priority -eq '正常') { '驱动日期较新，无需处理' }
                  elseif ($ch) { '建议通过 ' + $ch.Tool + ' 检查更新' }
                  else { '建议通过 Windows 更新或整机/主板厂商官网检查驱动' }
        $rows.Add([pscustomobject]@{
            Vendor    = $(if ($ch) { $ch.Vendor } else { $g.Provider })
            Provider  = $g.Provider
            Devices   = $g.Devices
            Stale     = $g.Stale
            Errors    = $g.Errors
            Oldest    = $g.Oldest
            Newest    = $g.Newest
            Sample    = $g.Sample
            Priority  = $priority
            Channel   = $(if ($ch) { $ch.Tool } else { 'Windows 更新 / 整机厂商官网' })
            Url       = $(if ($ch) { $ch.Url } else { '' })
            WingetId  = $(if ($ch) { $ch.WingetId } else { '' })
            Advice    = $advice
        })
    }
    $order = @{ '建议更新' = 0; '留意' = 1; '正常' = 2 }
    return @($rows | Sort-Object @{ Expression = { $order[[string]$_.Priority] } }, @{ Expression = { $_.Devices }; Descending = $true })
}

function Get-USSystemProfile {
    <# 安装后首次启动自动检测：整机 / CPU / 内存 / 显卡 / 磁盘 / 驱动健康，并给出驱动更新顾问与整机厂商官方渠道。#>
    [CmdletBinding()]
    param([object[]]$Drivers = $null, [switch]$SkipDrivers)

    $os   = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cs   = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $cpu  = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue | Select-Object -First 1
    $enc  = Get-CimInstance Win32_SystemEnclosure -ErrorAction SilentlyContinue | Select-Object -First 1
    $pc   = $null
    try { $pc = Get-PcConfig } catch { }

    $disks = @()
    try {
        $disks = @(Get-CimInstance Win32_DiskDrive -ErrorAction SilentlyContinue | ForEach-Object {
            '{0} {1} GB' -f ([string]$_.Model).Trim(), [math]::Round(([double]$_.Size) / 1GB, 0)
        })
    } catch { }

    $isLaptop = $false
    try { $isLaptop = (@($enc.ChassisTypes) | Where-Object { $_ -in 8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32 }).Count -gt 0 } catch { }

    if (-not $SkipDrivers -and $null -eq $Drivers) {
        try { $Drivers = @(Get-USDriverInventory) } catch { $Drivers = @() }
    }
    $driverRows = @($Drivers | Where-Object { $_ })
    $advisor = @(Get-USDriverAdvisor -Drivers $driverRows)
    $manufacturer = if ($cs) { ([string]$cs.Manufacturer).Trim() } else { '' }
    $oem = Get-USOemChannel -Manufacturer $manufacturer

    $hwDrivers  = @($driverRows | Where-Object { [string]$_.Kind -eq '真实硬件' })
    $errDrivers = @($driverRows | Where-Object { $_.PSObject.Properties['HealthStatus'] -and ([string]$_.HealthStatus) -like '错误*' })

    return [pscustomobject]@{
        Computer       = [string]$env:COMPUTERNAME
        Manufacturer   = $manufacturer
        Model          = $(if ($cs) { ([string]$cs.Model).Trim() } else { '' })
        FormFactor     = $(if ($isLaptop) { '笔记本' } else { '台式机/一体机' })
        Os             = $(if ($os) { ([string]$os.Caption + ' ' + [string]$os.OSArchitecture).Trim() } else { '' })
        Build          = $(if ($os) { [string]$os.Version } else { '' })
        Cpu            = $(if ($cpu) { ([string]$cpu.Name).Trim() } else { '' })
        Cores          = $(if ($cpu) { [int]$cpu.NumberOfCores } else { 0 })
        Threads        = $(if ($cpu) { [int]$cpu.NumberOfLogicalProcessors } else { 0 })
        MemoryGB       = $(if ($pc) { $pc.MemoryGB } else { 0 })
        Gpu            = $(if ($pc) { [string]$pc.Gpu } else { '' })
        Board          = $(if ($pc) { [string]$pc.Board } else { '' })
        BiosVersion    = $(if ($bios) { ([string]$bios.SMBIOSBIOSVersion).Trim() } else { '' })
        BiosDate       = $(if ($bios -and $bios.ReleaseDate) { ([datetime]$bios.ReleaseDate).ToString('yyyy-MM-dd') } else { '' })
        Disks          = $disks
        DriversChecked  = (-not $SkipDrivers)
        HardwareDrivers = $hwDrivers.Count
        DriverErrors    = $errDrivers.Count
        DriverAdvisor   = $advisor
        OemTool         = $oem.Tool
        OemUrl          = $oem.Url
    }
}

function Format-USSystemProfileText {
    <# 人类可读的画像摘要（图形界面首次启动向导 / CLI 共用）#>
    param($Profile)
    if (-not $Profile) { return '' }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(('整机：{0} {1}（{2}）' -f $Profile.Manufacturer, $Profile.Model, $Profile.FormFactor))
    $lines.Add(('系统：{0}  Build {1}' -f $Profile.Os, $Profile.Build))
    $lines.Add(('处理器：{0}（{1} 核 {2} 线程）' -f $Profile.Cpu, $Profile.Cores, $Profile.Threads))
    $lines.Add(('内存：{0} GB    显卡：{1}' -f $Profile.MemoryGB, $Profile.Gpu))
    if ($Profile.BiosVersion) { $lines.Add(('BIOS：{0}（{1}）' -f $Profile.BiosVersion, $Profile.BiosDate)) }
    if (@($Profile.Disks).Count -gt 0) { $lines.Add(('磁盘：' + (@($Profile.Disks) -join '；'))) }
    $driversChecked = $true
    if ($Profile.PSObject.Properties['DriversChecked']) { $driversChecked = [bool]$Profile.DriversChecked }
    if ($driversChecked) {
        $lines.Add(('硬件驱动 {0} 项，设备报错 {1} 项' -f $Profile.HardwareDrivers, $Profile.DriverErrors))
        $adv = @($Profile.DriverAdvisor | Where-Object { $_.Priority -ne '正常' })
        if ($adv.Count -gt 0) {
            $lines.Add('')
            $lines.Add('驱动更新建议：')
            foreach ($a in ($adv | Select-Object -First 8)) {
                $lines.Add(('  [{0}] {1}：{2} 项设备，最旧驱动 {3} → {4}' -f $a.Priority, $a.Vendor, $a.Devices, $a.Oldest, $a.Channel))
            }
        } else {
            $lines.Add('第三方硬件驱动日期均较新。')
        }
    } else {
        $lines.Add('硬件驱动：将在后续驱动扫描阶段检查。')
    }
    $lines.Add('')
    $lines.Add(('整机官方更新渠道：{0}' -f $Profile.OemTool))
    return ($lines -join "`n")
}
