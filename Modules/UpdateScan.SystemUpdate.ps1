#Requires -Version 5.1
# UpdateScan 子模块 3/4：硬件厂商匹配、驱动清单与陈旧度分析、Windows Update COM 搜索安装与驱动直连兜底
# ---------------- 驱动硬件匹配提示 ----------------
$script:USVendorKeywords = @('NVIDIA','Intel','AMD','Realtek','Broadcom','Qualcomm','MediaTek','Conexant','Synaptics','Logitech','Ralink','Atheros','TP-LINK','Marvell','JMicron','ASMedia')

$script:USPresentVendorsCache = $null   # 硬件厂商关键词缓存（PnP CIM 枚举较慢，进程内仅查一次）
function Get-PresentVendors {
    <# 从注册表设备类枚举本机硬件厂商关键词（用于驱动更新的适用性提示）。
       Win32_PnPEntity 的 CIM 枚举在装有多个虚拟设备的机器上要 ~19 秒，改用注册表类键毫秒级完成。
       结果进程内缓存：同一扫描里 Get-PcConfig 与 Windows/驱动匹配各取一次。#>
    if ($null -ne $script:USPresentVendorsCache) { return ,$script:USPresentVendorsCache }
    $classes = @(
        '{4d36e968-e325-11ce-bfc1-08002be10318}'   # 显示适配器
        '{4d36e972-e325-11ce-bfc1-08002be10318}'   # 网络适配器
        '{4d36e96c-e325-11ce-bfc1-08002be10318}'   # 音频
        '{4d36e964-e325-11ce-bfc1-08002be10318}'   # 存储控制器
        '{745a17a0-74d3-11d0-b6fe-00a0c90f57da}'   # HID
        '{4d36e96b-e325-11ce-bfc1-08002be10318}'   # 键盘
        '{4d36e96f-e325-11ce-bfc1-08002be10318}'   # 鼠标
        '{36fc9e60-c465-11cf-8056-444553540000}'   # USB
    )
    $devs = New-Object System.Collections.Generic.List[string]
    foreach ($c in $classes) {
        $root = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$c"
        foreach ($k in @(Get-ChildItem $root -ErrorAction SilentlyContinue)) {
            $d = (Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue).DriverDesc
            if ($d) { $devs.Add([string]$d) }
        }
    }
    $devs.Add([string]$env:PROCESSOR_IDENTIFIER)
    $bb = (Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS' -ErrorAction SilentlyContinue).BaseBoardManufacturer
    if ($bb) { $devs.Add([string]$bb) }
    $devStr = ($devs -join ' ')
    $present = @($script:USVendorKeywords | Where-Object { $devStr -match [regex]::Escape($_) } | Sort-Object -Unique)
    $script:USPresentVendorsCache = $present
    return ,$present
}

function Test-DriverMatch {
    param(
        [string]$Title,
        [string[]]$PresentVendors,
        [object[]]$DriverInventory,
        [string]$DriverClass,
        [string]$DriverHardwareID,
        [string]$DriverModel
    )
    $t = $Title
    # 系统组件 / 固件 / 定义类直接视为适用
    if ($t -match '定义|Definition|安全|累积|功能|Servicing|Stack|NET Framework|\.NET') { return '✓ 系统组件' }
    $inventory = @($DriverInventory)
    if ($DriverHardwareID) {
        $hardwareIds = @($DriverHardwareID -split '\s+' | Where-Object { $_ })
        foreach ($driver in $inventory) {
            $installedIds = @([string]$driver.DeviceID, [string]$driver.HardwareID | Where-Object { $_ })
            foreach ($installedId in $installedIds) {
                foreach ($hardwareId in $hardwareIds) {
                    if ([string]::Equals($installedId, $hardwareId, [StringComparison]::OrdinalIgnoreCase)) {
                        return ('✓ 匹配本机设备 (' + [string]$driver.Device + ')')
                    }
                }
            }
        }
    }
    if ($DriverModel) {
        $model = $DriverModel.Trim()
        $device = @($inventory | Where-Object {
            $_.Device -and (
                [string]::Equals(([string]$_.Device).Trim(), $model, [StringComparison]::OrdinalIgnoreCase) -or
                ([string]$_.Device).IndexOf($model, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                $model.IndexOf(([string]$_.Device).Trim(), [StringComparison]::OrdinalIgnoreCase) -ge 0
            )
        } | Select-Object -First 1)
        if ($device.Count -gt 0) { return ('✓ 匹配本机设备 (' + [string]$device[0].Device + ')') }
    }
    $hit = @($PresentVendors | Where-Object { $t -match [regex]::Escape($_) })
    if ($hit.Count -gt 0) { return ('✓ 匹配本机 (' + ($hit -join '/') + ')') }
    # 标题里出现的厂商关键字
    $inTitle = @($script:USVendorKeywords | Where-Object { $t -match [regex]::Escape($_) })
    if ($inTitle.Count -gt 0) { return ('⚠ 未确认硬件(' + ($inTitle -join '/') + ')') }
    return '⚠ 未确认硬件'
}

# ---------------- 本机驱动清单与健康度 ----------------
function Get-USDriverInventory {
    <# 枚举全部驱动实例并做健康度标注。
       不按 DeviceName 合并，避免同型号设备的不同驱动版本被掩盖。
       无效日期（早于 2000 年）不参与陈旧度；另附 PnP 错误码和更新渠道。
       只读：仅查询 CIM，不改动系统。 #>
    $query = "SELECT DeviceName, DriverVersion, DriverDate, DriverProviderName, InfName, DeviceClass, ClassGuid, DeviceID, IsSigned, Manufacturer, HardWareID FROM Win32_PnPSignedDriver"
    $raw = @()
    try { $raw = @(Get-CimInstance -Query $query -ErrorAction Stop) }
    catch {
        $raw = @(Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction SilentlyContinue)
    }

    $deviceStates = @{}
    try {
        $entities = @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction SilentlyContinue |
            Select-Object DeviceID, Status, ConfigManagerErrorCode)
        foreach ($entity in $entities) {
            if ($entity.DeviceID) { $deviceStates[[string]$entity.DeviceID] = $entity }
        }
    } catch { }

    $virtualPattern = '(?i)(virtual|虚拟|gameviewer|mumu|ldplayer|bluestacks|oray|todesk|sunlogin|nahimic|aispeech|dubbing|vpn|tap-|wintun|vbox|vmware|hyper-v|loopback)'
    $componentClasses = @('SOFTWARECOMPONENT','SYSTEM','MYAPPSVIRTUALBUS','SOFTWAREDEVICE')
    $now = Get-Date
    $rows = New-Object System.Collections.Generic.List[object]

    foreach ($g in @($raw | Group-Object {
        $item = $_
        $version = [string]$item.DriverVersion
        $provider = [string]$item.DriverProviderName
        if ($item.DeviceID) { return ([string]$item.DeviceID + '|' + $version) }
        return ([string]$item.DeviceName + '|' + [string]$item.InfName + '|' + $version + '|' + $provider)
    })) {
        $d = @($g.Group | Sort-Object DriverDate -Descending)[0]
        $provider = [string]$d.DriverProviderName
        $vendor = $provider
        if ([string]::IsNullOrWhiteSpace($vendor)) { $vendor = '未标注' }
        elseif ($vendor -match '(?i)^microsoft') { $vendor = 'Microsoft' }
        elseif ($vendor -match '(?i)^intel') { $vendor = 'Intel' }
        elseif ($vendor -match '(?i)^nvidia') { $vendor = 'NVIDIA' }
        elseif ($vendor -match '(?i)^realtek') { $vendor = 'Realtek' }
        elseif ($vendor -match '(?i)^amd|^ati ') { $vendor = 'AMD' }

        $cls = [string]$d.DeviceClass
        if ($componentClasses -contains $cls) { $kind = '软件组件' }
        elseif ($cls) { $kind = '硬件驱动' }
        else { $kind = '未分类' }

        $virtual = ([string]$d.DeviceName -match $virtualPattern) -or ($provider -match $virtualPattern)
        $deviceState = if ($d.DeviceID) { $deviceStates[[string]$d.DeviceID] } else { $null }
        $errorCode = if ($deviceState) { [int]$deviceState.ConfigManagerErrorCode } else { $null }
        $healthStatus = if ($null -ne $errorCode -and $errorCode -ne 0) {
            switch ($errorCode) {
                1  { '未配置' }
                10 { '无法启动（10）' }
                18 { '需重装驱动（18）' }
                22 { '已禁用（22）' }
                24 { '设备不存在（24）' }
                28 { '缺少驱动（28）' }
                31 { '无法加载（31）' }
                default { '错误 ' + $errorCode }
            }
        } elseif ($deviceState -and $deviceState.Status) { [string]$deviceState.Status }
        else { '未知' }
        $updateChannel = if ($vendor -eq 'Microsoft') { 'Windows 更新' }
                         elseif ($virtual) { '随所属软件更新' }
                         elseif ($kind -eq '软件组件') { '随组件或厂商更新' }
                         else { 'Windows 更新或厂商官网' }

        $dateValid = $false
        $dateText = ''
        $ageDays = $null
        $ageLabel = '日期无效'
        if ($d.DriverDate -and $d.DriverDate.Year -ge 2000) {
            $dateValid = $true
            $dateText = $d.DriverDate.ToString('yyyy-MM-dd')
            $ageDays = [int]($now - $d.DriverDate).TotalDays
            if ($ageDays -lt 0) { $ageDays = 0 }
            if ($vendor -eq 'Microsoft') { $ageLabel = '由 Windows 更新管理' }
            elseif ($virtual) { $ageLabel = '随所属软件更新' }
            elseif ($ageDays -gt 1825) { $ageLabel = '过旧 (>5年)' }
            elseif ($ageDays -gt 1095) { $ageLabel = '偏旧 (3-5年)' }
            else { $ageLabel = '正常' }
        } elseif ($d.DriverDate) {
            $dateText = $d.DriverDate.ToString('yyyy-MM-dd')
        }

        $rows.Add([pscustomobject]@{
            Device    = [string]$d.DeviceName
            Version   = [string]$d.DriverVersion
            Date      = $dateText
            DateValid = $dateValid
            AgeDays   = $ageDays
            AgeLabel  = $ageLabel
            Provider  = $provider
            Vendor    = $vendor
            Class     = $cls
            Kind      = $kind
            Virtual   = $virtual
            Signed    = [bool]$d.IsSigned
            Inf       = [string]$d.InfName
            DeviceID  = [string]$d.DeviceID
            HardwareID = [string](@($d.HardWareID)[0])
            HealthStatus = $healthStatus
            ConfigManagerErrorCode = $errorCode
            UpdateChannel = $updateChannel
            Instances = $g.Count
        })
    }
    return @($rows | Sort-Object Kind, Device, Version)
}

function ConvertFrom-USPnputilDriverOutput {
    <# 解析 pnputil /enum-drivers 的中英文文本输出。
       仅返回字段完整的驱动存储包，不把活动 PnP 实例与存储包混成唯一设备数。 #>
    param([AllowNull()][object[]]$Lines)

    $rows = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Lines) { return [object[]]@() }
    $current = @{}

    $flush = {
        if (-not $current.ContainsKey('PublishedName') -or [string]::IsNullOrWhiteSpace($current.PublishedName)) {
            return
        }

        $provider = [string]$current.Provider
        $vendor = $provider
        if ([string]::IsNullOrWhiteSpace($vendor)) { $vendor = '未标注' }
        elseif ($vendor -match '(?i)^microsoft') { $vendor = 'Microsoft' }
        elseif ($vendor -match '(?i)^intel') { $vendor = 'Intel' }
        elseif ($vendor -match '(?i)^nvidia') { $vendor = 'NVIDIA' }
        elseif ($vendor -match '(?i)^realtek') { $vendor = 'Realtek' }
        elseif ($vendor -match '(?i)^amd|^ati ') { $vendor = 'AMD' }

        $driverVersionRaw = [string]$current.DriverVersion
        $version = $driverVersionRaw
        $dateText = ''
        if ($driverVersionRaw -match '^\s*(\d{1,4}[/-]\d{1,2}[/-]\d{1,4})\s+(.+?)\s*$') {
            $datePart = $Matches[1]
            $version = $Matches[2].Trim()
            $parsedDate = [datetime]::MinValue
            $formats = [string[]]@('MM/dd/yyyy', 'M/d/yyyy', 'yyyy/MM/dd', 'yyyy-M-d')
            if ([datetime]::TryParseExact($datePart, $formats, [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::None, [ref]$parsedDate)) {
                $dateText = $parsedDate.ToString('yyyy-MM-dd')
            } elseif ([datetime]::TryParse($datePart, [ref]$parsedDate)) {
                $dateText = $parsedDate.ToString('yyyy-MM-dd')
            } else {
                $dateText = $datePart
            }
        }

        $originalName = [string]$current.OriginalName
        $publishedName = [string]$current.PublishedName
        $rows.Add([pscustomobject]@{
            Device           = $(if ($originalName) { $originalName } else { $publishedName })
            PublishedName    = $publishedName
            OriginalName     = $originalName
            Provider         = $provider
            Vendor           = $vendor
            Class            = [string]$current.Class
            Version          = $version
            DriverVersionRaw = $driverVersionRaw
            Date             = $dateText
            DateValid        = -not [string]::IsNullOrWhiteSpace($dateText)
            Signer           = [string]$current.Signer
            Kind             = '驱动存储包'
            Inf              = $publishedName
            HealthStatus     = '驱动存储包'
            UpdateChannel    = '系统驱动存储'
            Instances        = $null
        })
    }

    foreach ($rawLine in @($Lines | ForEach-Object { ([string]$_) -split "`r?`n" })) {
        $line = ([string]$rawLine).TrimStart([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($line)) {
            & $flush
            $current = @{}
            continue
        }

        if ($line -match '^\s*(?<Label>Published Name|发布名称|Original Name|原始名称|Provider Name|提供程序名称|Class Name|类名称|Driver Version|驱动程序版本|Signer Name|签名者名称)\s*[:：]\s*(?<Value>.*?)\s*$') {
            $labelText = [string]$Matches.Label
            $fieldValue = ([string]$Matches.Value).Trim()
            $fieldName = switch -Regex ($labelText) {
                '^(Published Name|发布名称)$' { 'PublishedName' }
                '^(Original Name|原始名称)$'  { 'OriginalName' }
                '^(Provider Name|提供程序名称)$' { 'Provider' }
                '^(Class Name|类名称)$'       { 'Class' }
                '^(Driver Version|驱动程序版本)$' { 'DriverVersion' }
                '^(Signer Name|签名者名称)$'   { 'Signer' }
            }
            if ($fieldName -eq 'PublishedName' -and $current.Count -gt 0) {
                & $flush
                $current = @{}
            }
            $current[$fieldName] = $fieldValue
        }
    }
    & $flush

    return [object[]]@($rows | Sort-Object Vendor, Class, OriginalName, PublishedName)
}

function Get-USDriverStoreInventory {
    <# 只读枚举 Windows 驱动存储包。与 Get-USDriverInventory 的活动设备实例分开统计。 #>
    param([string]$PnputilPath)
    if ([string]::IsNullOrWhiteSpace($PnputilPath)) {
        $PnputilPath = Join-Path $env:SystemRoot 'System32\pnputil.exe'
    }
    if (-not (Test-Path -LiteralPath $PnputilPath -PathType Leaf)) {
        throw ('未找到 pnputil.exe: ' + $PnputilPath)
    }

    $output = @(& $PnputilPath /enum-drivers 2>&1 | ForEach-Object { [string]$_ })
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        $tail = (@($output | Select-Object -Last 5) -join ' ')
        throw ('pnputil /enum-drivers 失败，退出码 {0}: {1}' -f $exitCode, $tail)
    }
    return [object[]]@(ConvertFrom-USPnputilDriverOutput -Lines $output)
}

function Get-USDriverHealth {
    <# 汇总活动驱动实例健康度。StoreRows 单独计数，不并入 Total / RealHardware / Instances。 #>
    param($Rows, [object[]]$StoreRows = @())
    $allRows = @($Rows)
    $embeddedStoreRows = @($allRows | Where-Object { $_.Kind -eq '驱动存储包' })
    $r = @($allRows | Where-Object { $_.Kind -ne '驱动存储包' })
    $storeRowsAll = @(@($StoreRows) + @($embeddedStoreRows) | Where-Object { $_.Kind -eq '驱动存储包' })
    $valid = @($r | Where-Object { $_.DateValid })
    return [pscustomobject]@{
        Total       = $r.Count
        Hardware    = @($r | Where-Object { $_.Kind -eq '硬件驱动' }).Count
        RealHardware= @($r | Where-Object { $_.Kind -eq '硬件驱动' -and -not $_.Virtual }).Count
        Component   = @($r | Where-Object { $_.Kind -eq '软件组件' }).Count
        Virtual     = @($r | Where-Object { $_.Virtual }).Count
        InvalidDate = @($r | Where-Object { -not $_.DateValid }).Count
        Over3Years  = @($valid | Where-Object { $_.AgeDays -gt 1095 }).Count
        Over5Years  = @($valid | Where-Object { $_.AgeDays -gt 1825 }).Count
        Unsigned    = @($r | Where-Object { -not $_.Signed }).Count
        Microsoft   = @($r | Where-Object { $_.Vendor -eq 'Microsoft' }).Count
        Unnamed     = @($r | Where-Object { -not $_.Vendor }).Count
        Problem     = @($r | Where-Object { $null -ne $_.ConfigManagerErrorCode -and $_.ConfigManagerErrorCode -notin 0,22,24 }).Count
        Instances   = ($r | Measure-Object -Property Instances -Sum).Sum
        StorePackages = $storeRowsAll.Count
        TopVendors  = (@($r | Group-Object Vendor | Sort-Object Count -Descending | Select-Object -First 5 |
                        ForEach-Object { '{0}({1})' -f $_.Name, $_.Count }) -join '、')
    }
}

function Test-USWindowsUpdateIsDriver {
    <# 统一判断 Windows Update 项目是否为驱动。
       分类名是主判据，驱动专用字段是兜底，避免中英文系统返回的分类名差异导致系统更新误走 pnputil。 #>
    param($Update)
    if ($null -eq $Update) { return $false }

    $categoryNames = @()
    try {
        $categoryNames = @(
            foreach ($category in $Update.Categories) {
                if (-not $category) { continue }
                $categoryName = [string]$category.Name
                if ([string]::IsNullOrWhiteSpace($categoryName)) { $categoryName = [string]$category }
                if (-not [string]::IsNullOrWhiteSpace($categoryName)) { $categoryName.Trim() }
            }
        ) | Where-Object { $_ }
    } catch { }
    $categoryText = @($categoryNames) -join ' '
    if ($categoryText -match '(?i)driver|驱动') { return $true }

    # 有些元数据同时带 DriverProvider 等扩展字段，但分类已明确是系统更新。
    # 明确的非驱动分类优先，避免这类项目被 pnputil 兜底误装。
    foreach ($categoryName in @($categoryNames)) {
        if ($categoryName -match '(?i)security updates|critical updates|definition updates|feature packs|service packs|update rollups|^tools$|^updates$|系统更新|安全更新|关键更新|病毒定义|功能包|服务包|更新汇总|^工具$') {
            return $false
        }
    }

    foreach ($propertyName in @('DriverClass', 'DriverProvider', 'DriverModel')) {
        try {
            if (-not [string]::IsNullOrWhiteSpace([string]$Update.$propertyName)) { return $true }
        } catch { }
    }
    return $false
}

# ---------------- Windows Update COM 搜索与分类 ----------------
function Invoke-WindowsUpdateScan {
    <# 搜索本机适用的 Windows 更新并分类（驱动 / 病毒定义 / 系统更新）。
       返回 @{ Session; Searcher; SearchResult; Rows }，COM 对象只在创建它的线程内有效：
       需要安装时，请在同一线程把 Session / SearchResult 交给 Install-WindowsUpdatesFromResult。#>
    param([string[]]$PresentVendors = @(), [object[]]$DriverInventory = @(), [switch]$Offline)
    $ses = New-Object -ComObject Microsoft.Update.Session
    $sea = $ses.CreateUpdateSearcher()
    # 离线搜索只读本地元数据缓存，比在线快约 4 倍（实测 2.4s vs 9.7s），用于扫描时先给出可见结果
    if ($Offline) { try { $sea.Online = $false } catch { } }
    $res = $sea.Search('IsInstalled=0 and IsHidden=0')
    $resultCode = [int]$res.ResultCode
    if ($resultCode -ne 2) {
        $warningCodes = @(foreach ($warning in $res.Warnings) {
            if ($null -ne $warning.HResult) { '0x{0:X8}' -f [int]$warning.HResult }
        })
        $details = if ($warningCodes.Count) { ' · ' + ($warningCodes -join '、') } else { '' }
        throw "Windows 更新搜索未完整完成（结果码 $resultCode$details）。"
    }
    $rows = @()
    foreach ($u in $res.Updates) {
        $cats = @()
        foreach ($c in $u.Categories) { $cats += $c.Name }
        $kb   = @($u.KBArticleIDs) -join ','
        # 中文系统的 Category.Name 可能返回「驱动程序 / 驱动程序更新」，只匹配 Driver 会漏判，
        # 导致驱动被当成系统更新、AutoDriver 勾选规则与硬件匹配提示都不生效
        $catText = $cats -join ' '
        $type = if (Test-USWindowsUpdateIsDriver -Update $u) { '驱动程序' }
                elseif ($catText -match 'Definition|定义') { '病毒定义' }
                else { '系统更新' }
        $driverClass = ''
        $driverHardwareId = ''
        $driverProvider = ''
        $driverModel = ''
        if ($type -eq '驱动程序') {
            try { $driverClass = [string]$u.DriverClass } catch { }
            try { $driverHardwareId = [string]$u.DriverHardwareID } catch { }
            try { $driverProvider = [string]$u.DriverProvider } catch { }
            try { $driverModel = [string]$u.DriverModel } catch { }
        }
        $rows += [pscustomobject]@{
            Type         = $type
            Title        = $u.Title
            KB           = $kb
            Severity     = $u.MsrcSeverity
            SizeMB       = [math]::Round($u.MaxDownloadSize / 1MB, 1)
            RebootNeeded = $(if ($u.InstallationBehavior -and $u.InstallationBehavior.RebootBehavior -ge 1) { $true } else { $false })
            Match        = $(if ($type -eq '驱动程序') {
                Test-DriverMatch -Title $u.Title -PresentVendors $PresentVendors -DriverInventory $DriverInventory `
                    -DriverClass $driverClass -DriverHardwareID $driverHardwareId -DriverModel $driverModel
            } else { '✓ 系统组件' })
            DriverClass = $driverClass
            DriverHardwareID = $driverHardwareId
            DriverProvider = $driverProvider
            DriverModel = $driverModel
        }
    }
    return @{ Session = $ses; Searcher = $sea; SearchResult = $res; Rows = $rows }
}

# ---------------- Windows 更新下载 / 安装 ----------------
function Install-WindowsUpdatesFromResult {
    <# 安装 COM 搜索结果中的更新：逐个下载 + 整批回退 + 驱动直连兜底（与命令行引擎同一套逻辑）。
       $FilterItems 可选（GUI 勾选过滤）：@{ Title; Kb } 列表，按 KB / 标题匹配筛选。
       $Queue 可选：提供时进度写 @{ kind='log'; text=... }（GUI 消息格式），否则直接 Write-Host。
       返回 @{ Ok; HadErrors; Total; DownloadOk; InstallOk; ManualOk }。#>
    param(
        $Session,
        $SearchResult,
        $Queue = $null,
        $FilterItems = $null,
        [switch]$NoManualDriverFallback,
        # 单个更新允许自动下载的最大字节数（0=不限制）。命令行每日任务用它把数 GB 的大版本
        # 更新拦在报告里（自动下载会把整体运行拖到几十分钟）；界面手动安装传 0 不受限。
        [long]$MaxAutoDownloadBytes = 0
    )
    # 安装进度输出：有队列走队列（GUI / 后台作业），没有则直接写控制台
    function US-Log {
        param([string]$Text, [string]$Color = 'Gray')
        if ($Queue) { $Queue.Enqueue(@{ kind = 'log'; text = $Text }) }
        else {
            $c = try { [System.ConsoleColor]::$Color } catch { }
            if ($c) { Write-Host $Text -ForegroundColor $c } else { Write-Host $Text }
        }
    }

    $out = @{ Ok = $false; HadErrors = $false; Total = 0; DownloadOk = 0; InstallOk = 0; ManualOk = 0; SkippedLarge = 0 }
    try {
        $coll = New-Object -ComObject Microsoft.Update.UpdateColl
        $filterCount = @($FilterItems | Where-Object { $_ }).Count
        $matchedFilterIndexes = @{}
        foreach ($u in $SearchResult.Updates) {
            if ($FilterItems) {
                $kb = @($u.KBArticleIDs) -join ','
                $hit = $null
                $hitIndex = -1
                for ($fi = 0; $fi -lt @($FilterItems).Count; $fi++) {
                    $f = $FilterItems[$fi]
                    if ($f.Kb -and $kb -and ($f.Kb -split ',' | Where-Object { $kb -like ('*' + $_ + '*') })) {
                        $hit = $f
                        $hitIndex = $fi
                        break
                    }
                }
                if (-not $hit) {
                    for ($fi = 0; $fi -lt @($FilterItems).Count; $fi++) {
                        if ($u.Title -eq $FilterItems[$fi].Title) {
                            $hit = $FilterItems[$fi]
                            $hitIndex = $fi
                            break
                        }
                    }
                }
                if (-not $hit) { continue }
                $matchedFilterIndexes[$hitIndex] = $true
            }
            if ($u.InstallationBehavior -and $u.InstallationBehavior.CanRequestUserInput) {
                # 显卡驱动常带此标记，实际大多可静默安装：不再跳过，尝试安装并如实报告结果
                US-Log ("  [注意] {0} 标记为可能需要交互，仍尝试静默安装..." -f $u.Title) 'Yellow'
            }
            try { if (-not $u.EulaAccepted) { $u.AcceptEula() } } catch { }
            [void]$coll.Add($u)
        }
        $out.Total = $coll.Count
        if ($filterCount -gt 0 -and $matchedFilterIndexes.Count -lt $filterCount) {
            $out.HadErrors = $true
            US-Log ("  [部分勾选项未找到] 请求 {0} 项，当前 Windows 更新结果仅匹配 {1} 项；未匹配项不会伪报成功。" -f $filterCount, $matchedFilterIndexes.Count) 'Red'
            for ($fi = 0; $fi -lt @($FilterItems).Count; $fi++) {
                if ($FilterItems[$fi] -and -not $matchedFilterIndexes.ContainsKey($fi)) {
                    US-Log ("    [本次未找到] {0}" -f $FilterItems[$fi].Title) 'Yellow'
                }
            }
        }
        if ($coll.Count -eq 0) {
            if ($filterCount -gt 0) {
                US-Log '  勾选的 Windows/驱动更新在当前扫描结果中不存在，请重新扫描后再试。' 'Red'
                $out.Ok = $false
            } else {
                US-Log '  没有匹配的更新需要安装。'
                $out.Ok = $true
            }
            return $out
        }
        US-Log ("准备安装 {0} 个更新（已完成下载的会跳过重复下载）..." -f $coll.Count)

        $codeMap   = @{ 2 = '安装成功'; 3 = '安装成功但有错误'; 4 = '安装失败'; 5 = '已中止' }
        $dlCodeMap = @{ 0 = '未开始'; 1 = '进行中'; 2 = '成功'; 3 = '成功但有错误'; 4 = '失败'; 5 = '已中止' }
        $ready     = New-Object -ComObject Microsoft.Update.UpdateColl
        $needDl    = New-Object -ComObject Microsoft.Update.UpdateColl

        # 关键修复：更新可能此前已经下载完成（IsDownloaded=True）。对这类更新再次调用 Download()
        # 会返回 ResultCode=4（本机实测 HResult=0x80240044），并不是真正的下载失败。
        # 旧版把它当成失败 → 日志红字"下载失败" → 后续完全跳过安装，用户看到的就是"总是下载失败"。
        for ($i = 0; $i -lt $coll.Count; $i++) {
            $u = $coll.Item($i)
            if ($u.IsDownloaded) {
                [void]$ready.Add($u)
                US-Log ("  [已下载] {0}（跳过重复下载）" -f $u.Title) 'Cyan'
            } elseif ($MaxAutoDownloadBytes -gt 0 -and $u.MaxDownloadSize -gt $MaxAutoDownloadBytes) {
                # 超大更新（多为大版本累积/功能更新，动辄数 GB）：自动任务里只报告不下载，
                # 否则一次每日扫描会被下载拖到几十分钟。需要时可在界面里手动勾选安装。
                $out.SkippedLarge++
                US-Log ("  [跳过超大更新] {0}（{1:N0} MB，超过自动下载上限 {2:N0} MB；已写入报告，可在界面手动安装）" -f
                    $u.Title, ($u.MaxDownloadSize / 1MB), ($MaxAutoDownloadBytes / 1MB)) 'Yellow'
            } else {
                [void]$needDl.Add($u)
            }
        }

        $missing = New-Object -ComObject Microsoft.Update.UpdateColl
        # Download() 返回 IDownloadResult。下载器本身没有 Result 属性。
        for ($i = 0; $i -lt $needDl.Count; $i++) {
            $u = $needDl.Item($i)
            US-Log ("  [{0}/{1}] 下载: {2}（元数据上限 {3:N1} MB）" -f ($i + 1), $needDl.Count, $u.Title, ($u.MaxDownloadSize / 1MB))
            $rc = 0
            try {
                $oneColl = New-Object -ComObject Microsoft.Update.UpdateColl
                [void]$oneColl.Add($u)
                $dl = $Session.CreateUpdateDownloader()
                $dl.Updates = $oneColl
                $dl.ClientApplicationID = 'UpdateScan'
                # 前台下载：绕过"按流量计费/VPN/后台策略"导致的静默挂起（ResultCode=0）
                try { $dl.IsForeground = $true } catch { }
                $r = $dl.Download()
                if ($null -eq $r) {
                    if (-not $u.IsDownloaded) { US-Log '      [下载失败] Windows Update 未返回下载结果。' 'Red' }
                } else {
                    $ur = $r.GetUpdateResult(0)
                    $rc = [int]$ur.ResultCode
                    if ($rc -ne 2 -and -not $u.IsDownloaded) {
                        $dname = if ($dlCodeMap[$rc]) { $dlCodeMap[$rc] } else { "未知($rc)" }
                        US-Log ("      [下载{0}] {1} 0x{2:X8}" -f $dname, $u.Title, [int]$ur.HResult) 'Red'
                    }
                }
            } catch {
                $cause = $_.Exception.GetBaseException()
                US-Log ("      [下载异常] 0x{0:X8} {1}" -f $cause.HResult, $cause.Message) 'Red'
            }
            if ($rc -eq 2 -or $u.IsDownloaded) {
                [void]$ready.Add($u)
                US-Log '      下载完成，稍后统一安装...' 'Cyan'
            } else {
                [void]$missing.Add($u)
            }
        }
        $batchCompleted = @{}
        if ($missing.Count -gt 0) {
            US-Log ("  逐个下载未完成 {0} 个，尝试整批下载..." -f $missing.Count)
            try {
                $dlAll = $Session.CreateUpdateDownloader()
                $dlAll.Updates = $missing
                $dlAll.ClientApplicationID = 'UpdateScan'
                try { $dlAll.IsForeground = $true } catch { }
                $ra = $dlAll.Download()
                $okN = 0
                for ($i = 0; $i -lt $missing.Count; $i++) {
                    $u = $missing.Item($i)
                    $downloaded = $u.IsDownloaded -or ($null -ne $ra -and [int]$ra.GetUpdateResult($i).ResultCode -eq 2)
                    if ($downloaded) { [void]$ready.Add($u); $batchCompleted[$i] = $true; $okN++ }
                }
                if ($okN -gt 0) {
                    US-Log ("  整批下载完成 {0}/{1}。" -f $okN, $missing.Count) 'Cyan'
                } elseif ($null -ne $ra) {
                    US-Log ("  [整批下载失败] ResultCode={0} HResult=0x{1:X8}" -f [int]$ra.ResultCode, [int]$ra.HResult) 'Red'
                } else {
                    US-Log '  [整批下载失败] Windows Update 未返回下载结果。' 'Red'
                }
            } catch {
                US-Log ("  [整批下载异常] {0}" -f $_.Exception.Message) 'Red'
            }
        }
        $out.DownloadOk = $ready.Count

        # 直连兜底只能处理驱动。系统累积更新 / 功能更新没有 INF，误走 pnputil
        # 会报“没有可安装的驱动程序”，并把真正失败原因掩盖掉。
        $driverMissing = New-Object -ComObject Microsoft.Update.UpdateColl
        $nonDriverMissing = @()
        for ($i = 0; $i -lt $missing.Count; $i++) {
            $u = $missing.Item($i)
            if (-not $batchCompleted.ContainsKey($i)) {
                if (Test-USWindowsUpdateIsDriver -Update $u) {
                    [void]$driverMissing.Add($u)
                } else {
                    $nonDriverMissing += $u
                }
            }
        }
        foreach ($u in $nonDriverMissing) {
            $out.HadErrors = $true
            US-Log ("  [下载失败] {0}（系统更新不走驱动 pnputil 兜底，请稍后重试或使用 Windows 设置）" -f $u.Title) 'Red'
        }
        if ($driverMissing.Count -gt 0 -and -not $NoManualDriverFallback) {
            US-Log '  系统下载通道未完成，改用直连通道安装官方驱动包...' 'Yellow'
            for ($i = 0; $i -lt $driverMissing.Count; $i++) {
                $u = $driverMissing.Item($i)
                US-Log ("  [直连 {0}/{1}] {2}" -f ($i + 1), $driverMissing.Count, $u.Title)
                $r = Install-DriverUpdateManually -Update $u
                if ($r.Ok) {
                    $out.ManualOk++
                    US-Log ("      [成功] {0}" -f $r.Msg) 'Green'
                } else {
                    US-Log ("      [失败] {0}" -f $r.Msg) 'Red'
                    $out.HadErrors = $true
                }
            }
            if ($out.ManualOk -gt 0) {
                US-Log ("直连通道完成 {0}/{1} 个驱动安装。" -f $out.ManualOk, $driverMissing.Count) 'Green'
            } else {
                US-Log '  直连通道也失败。若提示链接过期，请用「PC 助手 → 系统修复 → 重置 Windows 更新组件」刷新后再扫描；否则打开 Windows 设置 > Windows 更新 手动安装。' 'Yellow'
            }
        } elseif ($driverMissing.Count -gt 0) {
            $out.HadErrors = $true
            US-Log ("  [下载失败] {0} 个驱动更新未下载，已按设置禁用直连兜底。" -f $driverMissing.Count) 'Red'
        }

        if ($ready.Count -gt 0) {
            $installer = $Session.CreateUpdateInstaller()
            $installer.Updates = $ready
            try {
                $instRes = $installer.Install()
            } catch {
                $msg = $_.Exception.Message
                if ($msg -match '0x80070005|E_ACCESSDENIED|拒绝访问|Access is denied') {
                    US-Log '  安装被系统拒绝：Windows 更新 / 驱动安装需要管理员权限。请关闭本程序，右键快捷方式选择「以管理员身份运行」后重新扫描安装。' 'Red'
                } else {
                    US-Log ("  [安装异常] {0}" -f $msg) 'Red'
                }
                $out.HadErrors = $true
                $out.Ok = $false
                return $out
            }
            for ($i = 0; $i -lt $ready.Count; $i++) {
                $resultCode = [int]$instRes.GetUpdateResult($i).ResultCode
                $st = $codeMap[$resultCode]
                if (-not $st) { $st = '未知结果' }
                US-Log ("  [{0}] {1}" -f $st, $ready.Item($i).Title)
                if ($resultCode -eq 2) { $out.InstallOk++ }
                else { $out.HadErrors = $true }
            }
        } else {
            if ($out.ManualOk -gt 0) {
                US-Log '  没有需要走系统安装器的更新（直连通道已处理）。'
            } else {
                US-Log '  没有下载成功的更新可安装。'
                if ($out.SkippedLarge -lt $out.Total) { $out.HadErrors = $true }
            }
        }
        $out.Ok = (-not $out.HadErrors -and ($out.InstallOk + $out.ManualOk -gt 0 -or $out.SkippedLarge -eq $out.Total))
    } catch {
        $out.HadErrors = $true
        $out.Ok = $false
        US-Log ("[错误] 自动安装失败: {0}" -f $_.Exception.Message) 'Red'
    }
    return $out
}

# ---------------- 驱动直连兜底 ----------------
function Install-DriverUpdateManually {
    # 直连下载兜底：当系统下载传输层因 VPN/计费网络拒绝启动（ResultCode=0）时，
    # 用 curl 直接下载微软官方驱动包（与 Windows 更新要装的是同一个包，适配性不变），
    # 解包后用 pnputil 安装。需要管理员。
    param($Update)
    $res = @{ Ok = $false; Msg = '' }
    if (-not (Test-USWindowsUpdateIsDriver -Update $Update)) {
        $res.Msg = '该更新不是 Windows 驱动程序，已拒绝使用 pnputil'
        return $res
    }
    $url = $null
    try {
        foreach ($c in $Update.DownloadContents) {
            if ($c.DownloadUrl) { $url = $c.DownloadUrl; break }
        }
    } catch { }
    if (-not $url) { $res.Msg = '该更新没有直连下载地址'; return $res }

    # 直连链接带时效令牌（P1 = 过期时间）：过期后微软 CDN 会返回 403，与 VPN 无关。
    # 之前的实现不校验过期，直接把 403 误判成"被 VPN/代理拦截"。
    if ($url -match '[?&]P1=(\d+)') {
        try {
            $exp = [datetimeoffset]::FromUnixTimeSeconds([long]$Matches[1]).LocalDateTime
            if ($exp -lt (Get-Date)) {
                $res.Msg = ('下载链接已过期（{0:yyyy-MM-dd HH:mm} 失效）——请重新扫描刷新链接；若仍过期，用「PC 助手 → 系统修复 → 重置 Windows 更新组件」后再试' -f $exp)
                return $res
            }
        } catch { }
    }

    $sysDrive = if ($env:SystemDrive) { $env:SystemDrive.Trim(':') } else { 'C' }
    $freeGB = [math]::Round((Get-PSDrive $sysDrive).Free / 1GB, 1)
    if ($freeGB -lt 3) { $res.Msg = ('系统盘剩余空间不足（{0} 盘 {1} GB）' -f $sysDrive, $freeGB); return $res }

    $uid = ''
    try { $uid = $Update.Identity.UpdateID } catch { $uid = [guid]::NewGuid().ToString() }
    $work = Join-Path $env:TEMP ('UpdateScanDrv_' + $uid)
    $cab  = Join-Path $work 'package.cab'
    $dest = Join-Path $work 'extracted'
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        Write-Host ("      直连下载官方驱动包 ({0} MB)..." -f [math]::Round($Update.MaxDownloadSize / 1MB, 1))
        & curl.exe -L --retry 3 --connect-timeout 30 -o $cab $url
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $cab) -or (Get-Item $cab).Length -lt 1MB) {
            $sz = 0
            $head = ''
            if (Test-Path $cab) {
                $sz = (Get-Item $cab).Length
                # 读取响应头部：403 时微软边缘节点返回一小段 HTML（旧版据此误报"空内容/被 VPN 拦截"）
                try {
                    $fs = [System.IO.File]::OpenRead($cab)
                    $buf = New-Object byte[] 256
                    $n = $fs.Read($buf, 0, 256)
                    $fs.Dispose()
                    if ($n -gt 0) { $head = [System.Text.Encoding]::UTF8.GetString($buf, 0, $n) }
                } catch { }
            }
            if ($head -match '403 Forbidden') {
                $res.Msg = '微软 CDN 拒绝访问（HTTP 403）——下载链接已过期或代理拦截。请重新扫描刷新链接；若仍失败，把 delivery.mp.microsoft.com 设为直连(DIRECT)'
            } elseif ($LASTEXITCODE -eq 0 -and $sz -lt 1MB) {
                $res.Msg = '微软 CDN 返回内容异常（小于 1 MB）——链接可能已过期，或被 VPN/代理拦截。请重新扫描后再试'
            } else {
                $res.Msg = ('直连下载失败（curl 退出码 ' + $LASTEXITCODE + '）')
            }
            return $res
        }
        Write-Host '      下载完成，解包中...'
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
        & expand.exe $cab -F:* $dest | Out-Null
        $infs = @(Get-ChildItem $dest -Filter '*.inf' -Recurse -ErrorAction SilentlyContinue)
        if ($infs.Count -eq 0) { $res.Msg = '驱动包内没有 INF 文件'; return $res }
        Write-Host ("      pnputil 安装中（{0} 个 INF，显卡驱动安装时屏幕可能闪烁，属正常）..." -f $infs.Count)
        $pn = & pnputil.exe /add-driver (Join-Path $dest '*.inf') /subdirs /install 2>&1
        $pnText = ((@($pn) | Where-Object { $_ }) -join ' ')
        if ($LASTEXITCODE -eq 0) {
            $res.Ok  = $true
            $res.Msg = ('pnputil 安装成功：' + $pnText.Substring(0, [Math]::Min(60, $pnText.Length)))
        } else {
            $res.Msg = ('pnputil 退出码 ' + $LASTEXITCODE + '：' + $pnText.Substring(0, [Math]::Min(80, $pnText.Length)))
        }
        return $res
    } catch {
        $res.Msg = ('直连安装异常: ' + $_.Exception.Message)
        return $res
    } finally {
        Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
