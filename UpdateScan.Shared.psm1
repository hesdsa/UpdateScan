#Requires -Version 5.1
<#
.SYNOPSIS
    UpdateScan 共享模块：命令行引擎（Check-Updates.ps1）与图形界面（UpdateScanGUI.ps1）共用的扫描 / 解析 / 安装逻辑。
.DESCRIPTION
    把过去在引擎与 GUI 中各写一份、且已出现行为分叉的逻辑统一到这里：
      - winget 升级列表解析（JSON 优先 + 文本表格兜底，BOM 安全）
      - winget 目录版本查询（含 .catalog 本地缓存与并发批量解析）
      - Windows Update COM 搜索与分类（含驱动硬件匹配提示）
      - Windows 更新下载 / 安装（逐个下载 + 整批回退 + 驱动直连兜底，进度可走队列）
      - CJK 表格按显示列切分
      - 桌面快捷方式创建、配置无关的公共小工具
    调用方式：Import-Module (Join-Path $base 'UpdateScan.Shared.psm1') -Force
    后台 Runspace 请通过 InitialSessionState.ImportPSModule 注入本模块。
    本文件需保存为 UTF-8 with BOM（Windows PowerShell 5.1 要求）。
#>


# v3.19 模块化架构：按职责加载 Modules\ 下 4 个子模块（保持同一模块作用域与导出契约 100% 兼容）
$script:USSharedRoot = $PSScriptRoot
foreach ($subMod in @('UpdateScan.Catalog.ps1', 'UpdateScan.Installer.ps1', 'UpdateScan.SystemUpdate.ps1', 'UpdateScan.PcTools.ps1', 'UpdateScan.Report.ps1')) {
    . (Join-Path (Join-Path $PSScriptRoot 'Modules') $subMod)
}
. (Join-Path $PSScriptRoot 'UpdateScan.Resources.ps1')
Export-ModuleMember -Function @(
    'Merge-USFleetReports',
    'Export-USHtmlReport',
    'Export-USSoftwareBundle',
    'Find-USSensitiveEngineeringSoftware',
    'Get-USLastWingetError',
    'Get-USFileHash',
    'Get-UpdateScanVersion',
    'Stop-USProcessTree',
    'New-UpdateScanPowerShell',
    'New-UpdateScanRunspacePool',
    'Test-UpdateScanExcluded',
    'Get-WingetExitCodeNote',
    'Test-USTransientWingetCode',
    'Test-USAdminRequiredWingetCode',
    'Get-UpdateScanAutoSkipMap',
    'Add-UpdateScanAutoSkip',
    'Get-DisplayExpanded',
    'Get-ColumnsByPosition',
    'Get-WingetUpgradeList',
    'Get-USLastStoreScan',
    'Get-USStoreLink',
    'Get-WingetUpgradeListCached',
    'Get-USPackageManagerUpgradeList',
    'Get-WingetCatalogVersion',
    'Resolve-AppDbVersion',
    'Invoke-UpdateScanWeb',
    'Get-USInstalledWingetVersion',
    'Test-USVersionSchemeMismatch',
    'Write-USInstallResult',
    'Get-CachedCatalogVersions',
    'Resolve-AppLaunchPath',
    'Get-USSoftwareListRows',
    'Test-USOneDrivePhotosHelperEntry',
    'Get-USInstalledSoftware',
    'Get-USSteamScan',
    'Get-USChromeRolloutUpdate',
    'Invoke-USSteamUpdate',
    'Get-USPaviseFileVersion',
    'Get-USPaviseStartupPath',
    'Get-USPaviseInstallState',
    'Get-USAppResourceScan',
    'Invoke-USAppResourceUpdate',
    'Get-USRuntimeResourceRows',
    'Compare-Version',
    'Get-USDotNetComponentVersions',
    'Get-USLocalVersion',
    'Get-USEffectiveAppDefinitions',
    'Get-USDiscoveredAppSources',
    'Get-DomesticUpgrades',
    'Get-USMergedUpdates',
    'Get-USUpdateNameKey',
    'Get-USInstallerManifest',
    'Get-USEdgeInstallerUrl',
    'Get-USInstallerFramework',
    'Get-USSilentArgs',
    'Test-USIsElevated',
    'Resolve-USInstallerSpec',
    'Invoke-USDownloadFile',
    'Test-USInstallerPackage',
    'Invoke-USSilentInstall',
    'Test-USInstallerNeedsElevation',
    'Invoke-USDirectUpdate',
    'Get-USInstalledVersionByName',
    'Get-USUpdateCoverage',
    'Invoke-AppDbRefresh',
    'Start-AppDbRefreshJob',
    'Get-PresentVendors',
    'Test-DriverMatch',
    'Get-USDriverInventory',
    'ConvertFrom-USPnputilDriverOutput',
    'Get-USDriverStoreInventory',
    'Get-USDriverHealth',
    'Invoke-WindowsUpdateScan',
    'Test-USWindowsUpdateIsDriver',
    'Install-WindowsUpdatesFromResult',
    'Install-DriverUpdateManually',
    'Get-PcConfig',
    'Read-FolderSizeBytes',
    'New-UpdateScanDesktopShortcut',
    'Get-JunkCategories',
    'Invoke-JunkScan',
    'Invoke-JunkCleanup',
    'Invoke-ForceDelete',
    'Get-PerfItems',
    'Set-PerfItems',
    'Get-StartupItemList',
    'Set-StartupItemState',
    'Invoke-OfficialDiskCleanup',
    'Write-USActivity',
    'Get-USActivityLog',
    'Invoke-WingetWithTimeout',
    'New-USRoundedPath',
    'Set-USRound',
    'Get-MemorySnapshot',
    'Test-USCriticalProcess',
    'Invoke-WorkingSetTrim',
    'Invoke-StandbyPurge',
    'Get-DisplayRefreshInfo',
    'Set-DisplayRefresh',
    'Get-ActiveNetworkInfo',
    'Test-PingLatency',
    'Test-DnsSpeed',
    'Get-NetConnSummary',
    'Get-CurrentDns',
    'Set-InterfaceDns',
    'Test-NagleState',
    'Set-NagleOptimized',
    'Set-GlobalTimerResolution',
    'Set-ValorantPriority'
)
