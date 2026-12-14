#Requires -Version 5.1
<#
.SYNOPSIS
    PC 助手 —— UpdateScan 系列的独立工具：垃圾清理、强制删除、性能加速（游戏优化）、开机启动项管理。
.DESCRIPTION
    与 UpdateScan 更新管家共用同一份共享模块（UpdateScan.Shared.psm1）与 config.ini，
    但界面独立、互不依赖：
      - 垃圾清理：七类垃圾扫描 → 勾选 → 一键清理；新文件保护窗（默认只清理 24 小时前
        的文件，防止误删正在使用的安装包 / 下载）；审计日志；管理员深度清理
      - 强制删除：只读 / 隐藏 / 被占用文件，自动清属性、取得所有权；删不掉可排程重启删除
      - 性能加速：Windows 游戏模式、禁用 Xbox 后台录制、硬件加速 GPU 计划、高性能电源计划
      - 开机启动项：禁用 / 恢复（备份在 HKCU\Software\UpdateScan\StartupBackup 与
        %USERPROFILE%\UpdateScan\StartupBackup，随时可还原）
    计划任务：-AutoClean -OnceDaily 可作为无界面自动清理入口（本工具自己的每日任务）；
    也可以勾选「每日计划任务同时清理垃圾」让 UpdateScan 的每日更新任务顺带清理。
    本文件需保存为 UTF-8 with BOM（Windows PowerShell 5.1 要求）。
#>
[CmdletBinding()]
param(
    # 自检模式：构建完整界面但不进入消息循环、不显示窗口
    [switch]$SelfTest,
    # 无界面自动清理（供计划任务调用）；配合 -OnceDaily 每天最多执行一次
    [switch]$AutoClean,
    [switch]$OnceDaily
)
$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$base       = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$reportRoot = Join-Path $env:USERPROFILE 'UpdateScan'
$auditLog   = Join-Path $reportRoot 'Cleanup.log'

# ---------------- 模块与配置 ----------------
$configModule = Join-Path $base 'Config.ps1'
if (-not (Test-Path $configModule)) { throw "缺少配置模块: $configModule（请保持整个文件夹完整）" }
. $configModule
$sharedModule = Join-Path $base 'UpdateScan.Shared.psm1'
if (-not (Test-Path $sharedModule)) { throw "缺少共享模块: $sharedModule（请保持整个文件夹完整）" }
Import-Module $sharedModule -Force

# 新文件保护窗（小时）：只清理修改时间早于它的垃圾
$script:JunkAge = 24
try {
    $c0 = Read-UpdateScanConfig -BaseDir $base
    if ("$($c0.JunkMinAgeHours)" -match '^\d+$') { $script:JunkAge = [Math]::Max(0, [int]$Matches[0]) }
} catch { }

function Save-JunkAge {
    try { $null = Set-UpdateScanConfigValues -BaseDir $base -Values @{ JunkMinAgeHours = [int]$script:JunkAge } } catch { }
}

# ---------------- 无界面自动清理（计划任务入口） ----------------
if ($AutoClean) {
    $stateFile = Join-Path $reportRoot '.cleanlastrun'
    if ($OnceDaily -and (Test-Path $stateFile)) {
        $ld = ''; $ls = 'ok'
        try {
            $st = @(Get-Content $stateFile -ErrorAction Stop)
            if ($st.Count -ge 1) { $ld = $st[0].Trim() }
            if ($st.Count -ge 2) { $ls = $st[1].Trim() }
        } catch { }
        if ($ld -eq (Get-Date -Format 'yyyy-MM-dd') -and $ls -ne 'failed') {
            Write-Host '今天已经自动清理过，跳过。'
            exit 0
        }
    }
    try {
        Write-Host ('开始自动清理（新文件保护窗 {0} 小时）…' -f $script:JunkAge)
        $r = Invoke-JunkCleanup -CategoryIds @('usertemp', 'wintemp', 'wucache', 'thumbs', 'werdump') `
                                -MinAgeHours $script:JunkAge -AuditLogPath $auditLog
        Write-Host ('自动清理完成，共释放 {0:N1} MB。' -f ($r.FreedBytes / 1MB))
        try { Set-Content -Path $stateFile -Value @((Get-Date -Format 'yyyy-MM-dd'), 'ok') -Encoding UTF8 } catch { }
        exit 0
    } catch {
        Write-Host ('[错误] 自动清理失败: {0}' -f $_.Exception.Message)
        try { Set-Content -Path $stateFile -Value @((Get-Date -Format 'yyyy-MM-dd'), 'failed') -Encoding UTF8 } catch { }
        exit 2
    }
}

# ---------------- 线程消息队列（后台 runspace -> UI 线程） ----------------
$script:MsgQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
$script:Busy     = $false

# ---------------- 后台脚本块 ----------------
$junkScanBody = {
    param($queue, $Ids, $AgeHours)
    try {
        $r = Invoke-JunkScan -CategoryIds $Ids -MinAgeHours $AgeHours
        $queue.Enqueue(@{ kind = 'junk-scan'; data = $r })
    } catch {
        $queue.Enqueue(@{ kind = 'junk-scan'; data = @{} })
    }
}
$junkCleanBody = {
    param($queue, $Ids, $AgeHours, $Audit)
    try {
        $r = Invoke-JunkCleanup -CategoryIds $Ids -MinAgeHours $AgeHours -AuditLogPath $Audit -Queue $queue
        $queue.Enqueue(@{ kind = 'junk-clean'; freed = [long]$r.FreedBytes; ids = $Ids; skipped = [int]$r.RecentSkipped })
    } catch {
        $queue.Enqueue(@{ kind = 'junk-clean'; freed = 0; ids = $Ids; skipped = 0 })
    }
}
$forceBody = {
    param($queue, $Path)
    $r = Invoke-ForceDelete -TargetPath $Path -Queue $queue
    $queue.Enqueue(@{ kind = 'force-done'; ok = [bool]$r.Ok; msg = [string]$r.Msg; scheduled = [bool]$r.Scheduled; path = [string]$r.Path })
}
# 以管理员身份运行一段使用共享模块的脚本（UAC 授权），参数经环境变量传递
function Start-ElevatedCommand {
    param([string]$InnerScript)
    try {
        $script = 'Add-Type -AssemblyName System.Windows.Forms; ' +
                  "Import-Module '$sharedModule' -Force; " +
                  $InnerScript
        $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
        Start-Process powershell.exe -ArgumentList ('-NoProfile -EncodedCommand ' + $enc) -Verb RunAs
        return $true
    } catch { return $false }
}
function Format-SizeText {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return '0 KB'
}

# ====================== 界面 ======================
[System.Windows.Forms.Application]::EnableVisualStyles()
try { [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false) } catch { }

# 导航深色配色（与更新管家同款：深蓝黑导航条 + 蓝色选中高亮 + 浅灰内容区）
$script:USNav      = [System.Drawing.Color]::FromArgb(24,31,46)
$script:USNavHover = [System.Drawing.Color]::FromArgb(38,48,70)
$script:USNavSel   = [System.Drawing.Color]::FromArgb(52,74,138)
$script:USNavText  = [System.Drawing.Color]::FromArgb(155,166,190)
$script:USPrimary  = [System.Drawing.Color]::FromArgb(76,111,255)
$script:USRed      = [System.Drawing.Color]::FromArgb(231,76,60)
$script:USWhite    = [System.Drawing.Color]::White

$form = [System.Windows.Forms.Form]::new()
$form.Text    = ('PC 助手 · 清理与性能加速   (UpdateScan 系列 v{0})' -f (Get-UpdateScanVersion))
$form.Size    = [System.Drawing.Size]::new(1120, 780)
$form.MinimumSize = [System.Drawing.Size]::new(960, 700)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.BackColor = [System.Drawing.Color]::FromArgb(243,246,252)
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
try { $form.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($form, $true, $null) } catch { }
try {
    $icoPath = Join-Path $base 'PCTools.ico'
    if (-not (Test-Path $icoPath)) { $icoPath = Join-Path $base 'UpdateScan.ico' }
    $form.Icon = New-Object System.Drawing.Icon($icoPath)
} catch { }
Set-USRound -Control $form -Radius 10

# ---------------- 自绘标题栏（与更新管家同款：深色导航底 + 无边框拖动） ----------------
function Ensure-USDrag {
    if (-not ('USDrag' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class USDrag {
    [DllImport("user32.dll")] public static extern bool ReleaseCapture();
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, IntPtr l);
    public static void Move(IntPtr h) { ReleaseCapture(); SendMessage(h, 0xA1, (IntPtr)2, IntPtr.Zero); }
}
'@
    }
}
$titleBar = [System.Windows.Forms.Panel]::new()
$titleBar.Location = [System.Drawing.Point]::new(0,0)
$titleBar.Size = [System.Drawing.Size]::new(1120,56)
$titleBar.BackColor = $script:USNav
$titleBar.Add_MouseDown({
    param($s,$e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Ensure-USDrag; [USDrag]::Move($form.Handle) }
})
$form.Controls.Add($titleBar)

$logo = [System.Windows.Forms.Panel]::new()
$logo.Location = [System.Drawing.Point]::new(20,17)
$logo.Size = [System.Drawing.Size]::new(22,22)
$logo.BackColor = $script:USPrimary
Set-USRound -Control $logo -Radius 7
$titleBar.Controls.Add($logo)
$logoDot = [System.Windows.Forms.Panel]::new()
$logoDot.Location = [System.Drawing.Point]::new(6,6)
$logoDot.Size = [System.Drawing.Size]::new(10,10)
$logoDot.BackColor = $script:USWhite
Set-USRound -Control $logoDot -Radius 5
$logo.Controls.Add($logoDot)
$lblAppTitle = [System.Windows.Forms.Label]::new()
$lblAppTitle.Text = 'PC 助手'; $lblAppTitle.Location = [System.Drawing.Point]::new(48,6); $lblAppTitle.Size = [System.Drawing.Size]::new(200,24)
$lblAppTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
$lblAppTitle.ForeColor = $script:USWhite; $lblAppTitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$titleBar.Controls.Add($lblAppTitle)
$lblAppSub = [System.Windows.Forms.Label]::new()
$lblAppSub.Text = '垃圾清理 · 性能加速 · 电竞模式'; $lblAppSub.Location = [System.Drawing.Point]::new(48,30); $lblAppSub.Size = [System.Drawing.Size]::new(280,18)
$lblAppSub.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)
$lblAppSub.ForeColor = $script:USNavText; $lblAppSub.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$titleBar.Controls.Add($lblAppSub)

function New-USWindowButton {
    param([string]$Text,[int]$X,$Hover)
    $b = [System.Windows.Forms.Button]::new()
    $b.Text = $Text
    $b.Location = [System.Drawing.Point]::new($X,10)
    $b.Size = [System.Drawing.Size]::new(38,36)
    $b.Font = New-Object System.Drawing.Font('Segoe UI Symbol', 12)
    $b.ForeColor = $script:USNavText
    $b.BackColor = $script:USNav
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = 0
    $b.FlatAppearance.MouseOverBackColor = $Hover
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.UseVisualStyleBackColor = $false
    return $b
}
$btnMin = New-USWindowButton -Text '—' -X 1020 -Hover $script:USNavHover
$btnMin.Add_Click({ $form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized })
$titleBar.Controls.Add($btnMin)
$btnClose = New-USWindowButton -Text '×' -X 1062 -Hover $script:USRed
$btnClose.Add_Click({ $form.Close() })
$titleBar.Controls.Add($btnClose)

# 双击标题栏最大化 / 还原（无边框窗口没有系统最大化按钮）
$titleBar.Add_MouseDoubleClick({
    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized) {
        $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    } else {
        $form.WindowState = [System.Windows.Forms.FormWindowState]::Maximized
    }
})

# ---------------- 左侧深色导航（替代 TabControl 标签头，与更新管家同款） ----------------
$nav = [System.Windows.Forms.Panel]::new()
$nav.Location = [System.Drawing.Point]::new(0,56)
$nav.Size = [System.Drawing.Size]::new(210,724)
$nav.BackColor = $script:USNav
$form.Controls.Add($nav)
$lblNavCaption = [System.Windows.Forms.Label]::new()
$lblNavCaption.Text = '功能面板'; $lblNavCaption.Location = [System.Drawing.Point]::new(24,26); $lblNavCaption.Size = [System.Drawing.Size]::new(160,20)
$lblNavCaption.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8); $lblNavCaption.ForeColor = $script:USNavText
$nav.Controls.Add($lblNavCaption)

$script:NavButtons = @()
$script:NavIndicators = @{}
function New-USNavButton {
    param([string]$Text,[string]$Icon,[int]$Y,[string]$Tag)
    $b = [System.Windows.Forms.Button]::new()
    $b.Text = "   $Icon    $Text"
    $b.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $b.Location = [System.Drawing.Point]::new(12,$Y)
    $b.Size = [System.Drawing.Size]::new(186,44)
    $b.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
    $b.ForeColor = $script:USNavText
    $b.BackColor = $script:USNav
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = 0
    $b.FlatAppearance.MouseOverBackColor = $script:USNavHover
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.UseVisualStyleBackColor = $false
    $b.Tag = $Tag
    $b.Add_Click({ param($s,$e) Set-PCTab -Tag $s.Tag })
    $bar = [System.Windows.Forms.Panel]::new()
    $bar.Location = [System.Drawing.Point]::new(12, ($Y + 7))
    $bar.Size = [System.Drawing.Size]::new(3, 30)
    $bar.BackColor = $script:USNav
    $nav.Controls.Add($bar)
    $script:NavIndicators[$Tag] = $bar
    $script:NavButtons += $b
    return $b
}
$nav.Controls.Add((New-USNavButton -Text '垃圾清理' -Icon '▤' -Y 66  -Tag 'clean'))
$nav.Controls.Add((New-USNavButton -Text '性能加速' -Icon '▦' -Y 116 -Tag 'perf'))
$nav.Controls.Add((New-USNavButton -Text '电竞模式' -Icon '◔' -Y 166 -Tag 'game'))

# ---------------- 内容区：TabControl 绝对定位（隐藏标签头，由左侧导航切换） ----------------
$tabs = [System.Windows.Forms.TabControl]::new()
$tabs.Location = [System.Drawing.Point]::new(210, 56)
$tabs.Size = [System.Drawing.Size]::new(910, 724)
$tabs.Appearance = [System.Windows.Forms.TabAppearance]::Normal
$tabs.SizeMode = [System.Windows.Forms.TabSizeMode]::Fixed
$tabs.ItemSize = [System.Drawing.Size]::new(1, 1)   # 标签头压到 1px，视觉上隐藏
$tabs.BackColor = [System.Drawing.Color]::White    # 避免隐藏标签头后遗留默认灰底细线
$tabClean = [System.Windows.Forms.TabPage]::new('垃圾清理 / 强制删除')
$tabClean.BackColor = [System.Drawing.Color]::White
$tabClean.Padding = [System.Windows.Forms.Padding]::new(12)
$tabPerf = [System.Windows.Forms.TabPage]::new('性能加速 / 启动项')
$tabPerf.BackColor = [System.Drawing.Color]::White
$tabPerf.Padding = [System.Windows.Forms.Padding]::new(12)
$tabGame = [System.Windows.Forms.TabPage]::new('电竞模式')
$tabGame.BackColor = [System.Drawing.Color]::White
$tabGame.Padding = [System.Windows.Forms.Padding]::new(12)
$tabGame.AutoScroll = $true
[void]$tabs.TabPages.Add($tabClean)
[void]$tabs.TabPages.Add($tabPerf)
[void]$tabs.TabPages.Add($tabGame)
$form.Controls.Add($tabs)

function Set-PCTab {
    param([string]$Tag)
    switch ($Tag) {
        'clean' { $tabs.SelectedTab = $tabClean }
        'perf'  { $tabs.SelectedTab = $tabPerf }
        'game'  { $tabs.SelectedTab = $tabGame }
    }
    foreach ($b in $script:NavButtons) {
        if ($b.Tag -eq $Tag) { $b.BackColor = $script:USNavSel; $b.ForeColor = $script:USWhite }
        else                 { $b.BackColor = $script:USNav;    $b.ForeColor = $script:USNavText }
    }
    foreach ($k in $script:NavIndicators.Keys) {
        $bar = $script:NavIndicators[$k]
        if ($k -eq $Tag) { $bar.BackColor = $script:USPrimary } else { $bar.BackColor = $script:USNav }
    }
}

function New-FLabel { param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H, $Font = $null, $Color = $null)
    $l = [System.Windows.Forms.Label]::new()
    $l.Text = $Text; $l.Location = [System.Drawing.Point]::new($X, $Y); $l.Size = [System.Drawing.Size]::new($W, $H)
    $l.Font = $(if ($Font) { $Font } else { $form.Font })
    $l.ForeColor = $(if ($Color) { $Color } else { [System.Drawing.Color]::FromArgb(30,39,55) })
    return $l
}
$T2 = @{
    Primary  = [System.Drawing.Color]::FromArgb(76,111,255)
    PrimaryD = [System.Drawing.Color]::FromArgb(56,88,224)
    Green    = [System.Drawing.Color]::FromArgb(22,163,74)
    GreenD   = [System.Drawing.Color]::FromArgb(18,135,62)
    Orange   = [System.Drawing.Color]::FromArgb(245,158,11)
    Red      = [System.Drawing.Color]::FromArgb(231,76,60)
    Text     = [System.Drawing.Color]::FromArgb(30,39,55)
    Track    = [System.Drawing.Color]::FromArgb(233,237,246)
    Line     = [System.Drawing.Color]::FromArgb(226,231,241)
    White    = [System.Drawing.Color]::FromArgb(255,255,255)
}
function Apply-FButtonStyle {
    param($Button, [string]$Kind = 'Primary')
    switch ($Kind) {
        'Success' { $Button.BackColor = $T2.Green;  $Button.ForeColor = $T2.White; $hover = $T2.GreenD }
        'Ghost'   { $Button.BackColor = $T2.Track;  $Button.ForeColor = $T2.Text;  $hover = $T2.Line }
        'Danger'  { $Button.BackColor = $T2.Red;    $Button.ForeColor = $T2.White; $hover = [System.Drawing.Color]::FromArgb(178,54,44) }
        default   { $Button.BackColor = $T2.Primary; $Button.ForeColor = $T2.White; $hover = $T2.PrimaryD }
    }
    $Button.FlatAppearance.MouseOverBackColor = $hover
    $Button.FlatAppearance.MouseDownBackColor = $hover
}
function New-FButton { param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H, [string]$Kind = 'Primary')
    $b = [System.Windows.Forms.Button]::new()
    $b.Text = $Text; $b.Location = [System.Drawing.Point]::new($X, $Y); $b.Size = [System.Drawing.Size]::new($W, $H)
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = 0
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.UseVisualStyleBackColor = $false
    $b.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
    Apply-FButtonStyle -Button $b -Kind $Kind
    Set-USRound -Control $b -Radius 8
    return $b
}
function New-FList { param([int]$X, [int]$Y, [int]$W, [int]$H, [string[]]$Columns, [int[]]$Widths, [switch]$NoCheck)
    $lv = [System.Windows.Forms.ListView]::new()
    $lv.Location = [System.Drawing.Point]::new($X, $Y); $lv.Size = [System.Drawing.Size]::new($W, $H)
    $lv.View = [System.Windows.Forms.View]::Details
    if (-not $NoCheck) { $lv.CheckBoxes = $true }
    $lv.FullRowSelect = $true; $lv.HideSelection = $false
    $lv.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $lv.HeaderStyle = [System.Windows.Forms.ColumnHeaderStyle]::Nonclickable
    $lv.BackColor = [System.Drawing.Color]::White
    $lv.ForeColor = [System.Drawing.Color]::FromArgb(30,39,55)
    for ($i = 0; $i -lt $Columns.Count; $i++) { [void]$lv.Columns.Add($Columns[$i], $Widths[$i]) }
    return $lv
}
$F2 = @{ H2 = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
         Small = New-Object System.Drawing.Font('Microsoft YaHei UI', 8) }
$Cmuted = [System.Drawing.Color]::FromArgb(108,117,135)
$Cgreen = [System.Drawing.Color]::FromArgb(22,163,74)
$Cred   = [System.Drawing.Color]::FromArgb(200,50,40)
$Corange= [System.Drawing.Color]::FromArgb(200,130,20)

# ================= 页 1：垃圾清理 =================
$btnJunkScan   = New-FButton -Text '扫描垃圾'       -X 500 -Y 8  -W 96  -H 32
$btnJunkClean  = New-FButton -Text '清理选中项'     -X 602 -Y 8  -W 104 -H 32
$btnJunkAdmin  = New-FButton -Text '管理员深度清理' -X 712 -Y 8  -W 118 -H 32
$btnDism       = New-FButton -Text '组件存储清理 (DISM)' -X 836 -Y 8 -W 140 -H 32
$tabClean.Controls.AddRange(@($btnJunkScan, $btnJunkClean, $btnJunkAdmin, $btnDism))

$lblJunkStatus = New-FLabel -Text '尚未扫描' -X 300 -Y 14 -W 190 -H 22 -Font $F2.Small -Color $Cmuted
$lblJunkStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$tabClean.Controls.Add($lblJunkStatus)

# 第二行：清理预设（快速 / 标准 / 深度）+ 官方磁盘清理
$btnPresetQuick = New-FButton -Text '快速' -X 4   -Y 44 -W 66 -H 32
$btnPresetStd   = New-FButton -Text '标准' -X 74  -Y 44 -W 66 -H 32
$btnPresetDeep  = New-FButton -Text '深度' -X 144 -Y 44 -W 66 -H 32
$btnOfficialClean = New-FButton -Text '官方磁盘清理 —— 调用系统磁盘清理接口（临时文件 / 缩略图 / DirectX 缓存 / 传递优化 / 升级日志 / 错误转储等官方安全类别）' -X 216 -Y 44 -W 764 -H 32
$tabClean.Controls.AddRange(@($btnPresetQuick, $btnPresetStd, $btnPresetDeep, $btnOfficialClean))
function Set-JunkPreset {
    param([string]$Preset)
    $on = switch ($Preset) {
        '快速' { @('usertemp', 'wintemp') }
        '深度' { @('usertemp', 'wintemp', 'wucache', 'thumbs', 'werdump', 'shadercache', 'cbslogs', 'windowsold', 'docache') }
        default { @('usertemp', 'wintemp', 'wucache', 'thumbs', 'werdump') }
    }
    foreach ($it in $lvJunk.Items) { $it.Checked = ($on -contains $it.Tag.Id) }
    $lblJunkStatus.Text = ('已应用「{0}」预设（快速=仅临时文件；标准=常规安全项；深度=含着色器/CBS/Windows.old），可微调后清理' -f $Preset)
}
$btnPresetQuick.Add_Click({ Set-JunkPreset '快速' })
$btnPresetStd.Add_Click({ Set-JunkPreset '标准' })
$btnPresetDeep.Add_Click({ Set-JunkPreset '深度' })

$lvJunk = New-FList -X 4 -Y 84 -W 976 -H 292 -Columns @('类别','文件数','占用大小','说明') -Widths @(180,90,120,560)
$tabClean.Controls.Add($lvJunk)
# 垃圾类别行（勾选状态即清理范围）
foreach ($jc in (Get-JunkCategories)) {
    $li = [System.Windows.Forms.ListViewItem]::new($jc.Name)
    [void]$li.SubItems.Add('—'); [void]$li.SubItems.Add('—')
    [void]$li.SubItems.Add($jc.Desc)
    $li.Tag = $jc
    $li.Checked = [bool]$jc.Default
    [void]$lvJunk.Items.Add($li)
}

$tabClean.Controls.Add((New-FLabel -Text '默认勾选常规安全项；被占用 / 无权限的文件自动跳过并如实报告。' -X 6 -Y 420 -W 520 -H 22 -Font $F2.Small -Color $Cmuted))
$tabClean.Controls.Add((New-FLabel -Text '清理保护：只清理修改时间早于' -X 6 -Y 450 -W 170 -H 22))
$numJunkAge = [System.Windows.Forms.NumericUpDown]::new()
$numJunkAge.Minimum = 0; $numJunkAge.Maximum = 720; $numJunkAge.Value = $script:JunkAge
$numJunkAge.Location = [System.Drawing.Point]::new(178, 446); $numJunkAge.Size = [System.Drawing.Size]::new(60, 24)
$tabClean.Controls.Add($numJunkAge)
$tabClean.Controls.Add((New-FLabel -Text '小时前的文件（0 = 不限；保护窗可防止误删正在使用的安装包 / 下载）' -X 244 -Y 450 -W 500 -H 22 -Font $F2.Small -Color $Cmuted))
$chkJunkDaily = [System.Windows.Forms.CheckBox]::new()
$chkJunkDaily.Text = '每日计划任务同时清理垃圾（随 UpdateScan 每日任务执行）'
$chkJunkDaily.Location = [System.Drawing.Point]::new(6, 480); $chkJunkDaily.Size = [System.Drawing.Size]::new(400, 24)
$tabClean.Controls.Add($chkJunkDaily)
$lblCleanAudit = New-FLabel -Text '' -X 420 -Y 482 -W 420 -H 22 -Font $F2.Small -Color $Cmuted
$lblCleanAudit.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$tabClean.Controls.Add($lblCleanAudit)
$btnViewLog = New-FButton -Text '查看活动日志' -X 862 -Y 478 -W 118 -H 28 -Kind 'Ghost'
$tabClean.Controls.Add($btnViewLog)
$btnViewLog.Add_Click({
    $log = Join-Path $env:USERPROFILE 'UpdateScan\Activity.log'
    if (-not (Test-Path $log)) { [void][System.Windows.Forms.MessageBox]::Show('还没有活动日志。', 'PC 助手', 'OK', 'Information'); return }
    Start-Process notepad.exe $log
})

# ---- 强制删除区 ----
$grpForce = [System.Windows.Forms.GroupBox]::new()
$grpForce.Text = '强制删除（不进回收站，无法撤销）'
$grpForce.Location = [System.Drawing.Point]::new(4, 514); $grpForce.Size = [System.Drawing.Size]::new(976, 150)
$tabClean.Controls.Add($grpForce)
$lblForceStatus = New-FLabel -Text '' -X 400 -Y 22 -W 560 -H 20 -Font $F2.Small -Color $Cmuted
$lblForceStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$grpForce.Controls.Add($lblForceStatus)
$txtForcePath = [System.Windows.Forms.TextBox]::new()
$txtForcePath.Location = [System.Drawing.Point]::new(14, 44); $txtForcePath.Size = [System.Drawing.Size]::new(700, 24)
$grpForce.Controls.Add($txtForcePath)
$btnForceBrowse = New-FButton -Text '浏览…' -X 722 -Y 42 -W 80 -H 28 -Kind Ghost
$grpForce.Controls.Add($btnForceBrowse)
$btnForceDelete = New-FButton -Text '强制删除' -X 810 -Y 42 -W 150 -H 28
$grpForce.Controls.Add($btnForceDelete)
$grpForce.Controls.Add((New-FLabel -Text '支持把文件 / 文件夹拖进输入框。只读 / 隐藏文件自动清属性；无主文件自动取得所有权；被占用删不掉时可选下次重启自动删除（需管理员）。' -X 14 -Y 78 -W 950 -H 40 -Font $F2.Small -Color $Cmuted))

# ================= 页 2：性能加速 =================
$grpPerf = [System.Windows.Forms.GroupBox]::new()
$grpPerf.Text = '游戏与系统性能优化（勾选后点「应用勾选项」；「恢复默认」还原 Windows 默认）'
$grpPerf.Location = [System.Drawing.Point]::new(4, 4); $grpPerf.Size = [System.Drawing.Size]::new(976, 330)
$tabPerf.Controls.Add($grpPerf)
$lblPerfStatus = New-FLabel -Text '' -X 300 -Y 20 -W 650 -H 20 -Font $F2.Small -Color $Cmuted
$lblPerfStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$grpPerf.Controls.Add($lblPerfStatus)
$lvPerf = New-FList -X 12 -Y 44 -W 950 -H 210 -Columns @('优化项','当前状态','建议','说明') -Widths @(230,180,160,360)
$grpPerf.Controls.Add($lvPerf)
$btnPerfApply   = New-FButton -Text '应用勾选项' -X 12  -Y 268 -W 130 -H 34
$btnPerfRestore = New-FButton -Text '恢复默认'   -X 152 -Y 268 -W 110 -H 34
$btnPerfRefresh = New-FButton -Text '刷新状态'   -X 272 -Y 268 -W 100 -H 34
$grpPerf.Controls.AddRange(@($btnPerfApply, $btnPerfRestore, $btnPerfRefresh))
$grpPerf.Controls.Add((New-FLabel -Text '需管理员的项目会弹出 UAC 授权；硬件加速 GPU 计划需重启生效；笔记本开高性能会更耗电。' -X 390 -Y 276 -W 570 -H 22 -Font $F2.Small -Color $Cmuted))

$grpStartup = [System.Windows.Forms.GroupBox]::new()
$grpStartup.Text = '开机启动项（禁用可加快开机、降低后台占用；随时可恢复）'
$grpStartup.Location = [System.Drawing.Point]::new(4, 340); $grpStartup.Size = [System.Drawing.Size]::new(976, 240)
$tabPerf.Controls.Add($grpStartup)
$lblStartupStatus = New-FLabel -Text '' -X 300 -Y 20 -W 650 -H 20 -Font $F2.Small -Color $Cmuted
$lblStartupStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$grpStartup.Controls.Add($lblStartupStatus)
$lvStartup = New-FList -X 12 -Y 44 -W 950 -H 140 -NoCheck -Columns @('名称','来源','命令','状态') -Widths @(200,150,460,110)
$grpStartup.Controls.Add($lvStartup)
$btnStartupDisable = New-FButton -Text '禁用选中项' -X 12  -Y 194 -W 120 -H 32
$btnStartupRestore = New-FButton -Text '恢复启用'   -X 142 -Y 194 -W 110 -H 32
$btnStartupRefresh = New-FButton -Text '刷新'       -X 262 -Y 194 -W 80  -H 32
$grpStartup.Controls.AddRange(@($btnStartupDisable, $btnStartupRestore, $btnStartupRefresh))
$btnFlushDns = New-FButton -Text '刷新 DNS 缓存' -X 500 -Y 194 -W 130 -H 32
$btnRestartExplorer = New-FButton -Text '重启资源管理器' -X 640 -Y 194 -W 150 -H 32
$grpStartup.Controls.AddRange(@($btnFlushDns, $btnRestartExplorer))

# ---- 系统修复（借鉴 winutil 的 Fixes：全部官方工具） ----
$grpFix = [System.Windows.Forms.GroupBox]::new()
$grpFix.Text = '系统修复（官方工具，需管理员授权，耗时几分钟到十几分钟）'
$grpFix.Location = [System.Drawing.Point]::new(4, 588); $grpFix.Size = [System.Drawing.Size]::new(976, 86)
$tabPerf.Controls.Add($grpFix)
$lblFixStatus = New-FLabel -Text '' -X 500 -Y 22 -W 460 -H 46 -Font $F2.Small -Color $Cmuted
$grpFix.Controls.Add($lblFixStatus)
$btnFixSfc  = New-FButton -Text 'SFC 系统扫描'          -X 14  -Y 30 -W 130 -H 32
$btnFixDism = New-FButton -Text 'DISM 系统映像修复'     -X 152 -Y 30 -W 150 -H 32
$btnFixWu   = New-FButton -Text '重置 Windows 更新组件' -X 310 -Y 30 -W 180 -H 32
$btnFixNet  = New-FButton -Text '网络重置 (Winsock)'    -X 498 -Y 30 -W 150 -H 32
$grpFix.Controls.AddRange(@($btnFixSfc, $btnFixDism, $btnFixWu, $btnFixNet))

# ---------------- 函数 ----------------
function Get-SelectedJunkIds {
    return @($lvJunk.Items | Where-Object { $_.Checked } | ForEach-Object { $_.Tag.Id })
}
function Update-JunkRows {
    foreach ($it in $lvJunk.Items) {
        $c = $it.Tag
        $m = $null
        if ($script:JunkScanResult -and $script:JunkScanResult.ContainsKey($c.Id)) { $m = $script:JunkScanResult[$c.Id] }
        if ($m) {
            $it.SubItems[1].Text = [string]$m.Count
            $it.SubItems[2].Text = Format-SizeText -Bytes ([double]$m.Bytes)
        } else {
            $it.SubItems[1].Text = '—'
            $it.SubItems[2].Text = '—'
        }
    }
}
function Set-Busy {
    param([bool]$On)
    $script:Busy = $On
    if ($On) { $script:BusyStart = [DateTime]::Now } else { $script:BusyStart = $null }
    $btnJunkScan.Enabled = -not $On; $btnJunkClean.Enabled = -not $On; $btnJunkAdmin.Enabled = -not $On
    $btnForceDelete.Enabled = -not $On
    $btnPerfApply.Enabled = -not $On; $btnPerfRestore.Enabled = -not $On
    $btnStartupDisable.Enabled = -not $On; $btnStartupRestore.Enabled = -not $On
}
function Refresh-PerfRows {
    $lvPerf.Items.Clear()
    foreach ($p in (Get-PerfItems)) {
        $li = [System.Windows.Forms.ListViewItem]::new($p.Name)
        [void]$li.SubItems.Add($p.State)
        [void]$li.SubItems.Add($p.Suggest)
        [void]$li.SubItems.Add($p.Desc)
        $li.Tag = $p
        $met = switch ($p.Id) {
            'gamemode'  { $p.State -eq '已开启' }
            'gamedvr'   { $p.State -eq '已禁用' }
            'hags'      { $p.State -eq '已开启' }
            'powerplan' { $p.State -match '高性能' }
            'bgapps'    { $p.State -eq '已禁用' }
            'mmcss'     { $p.State -eq '已优化' }
            default     { $false }
        }
        $li.Checked = -not $met
        if (-not $met) { $li.ForeColor = [System.Drawing.Color]::FromArgb(30,39,55) } else { $li.ForeColor = $Cmuted }
        [void]$lvPerf.Items.Add($li)
    }
}
function Refresh-StartupRows {
    $lvStartup.Items.Clear()
    foreach ($s in (Get-StartupItemList)) {
        $li = [System.Windows.Forms.ListViewItem]::new($s.Name)
        $loc = $s.Loc
        if ($s.Admin) { $loc += '（需管理员）' }
        [void]$li.SubItems.Add($loc)
        $cmd = [string]$s.Cmd
        if ($cmd.Length -gt 90) { $cmd = $cmd.Substring(0, 90) + '…' }
        [void]$li.SubItems.Add($cmd)
        [void]$li.SubItems.Add($(if ($s.Disabled) { '已禁用' } else { '已启用' }))
        $li.Tag = $s
        if ($s.Disabled) { $li.ForeColor = $Cmuted }
        [void]$lvStartup.Items.Add($li)
    }
    $n = @($lvStartup.Items).Count
    $d = @($lvStartup.Items | Where-Object { $_.Tag.Disabled }).Count
    $lblStartupStatus.Text = ('共 {0} 项，其中已禁用 {1} 项' -f $n, $d)
}
function Set-StartupItemsBatch {
    <# 批量启用/禁用：普通项就地处理，HKLM 项合并成一次管理员提权（避免多个 UAC 弹窗） #>
    param($Jobs)   # @{ Loc; Name; Disabled }
    $okN = 0; $failN = 0; $msgs = @()
    $adminJobs = @($Jobs | Where-Object { $_.Loc -notin @('HKCU Run', '启动文件夹') })
    $userJobs  = @($Jobs | Where-Object { $_.Loc -in @('HKCU Run', '启动文件夹') })
    foreach ($j in $userJobs) {
        $r = Set-StartupItemState -Loc $j.Loc -Name $j.Name -Disabled ([bool]$j.Disabled)
        if ($r.Ok) { $okN++ } else { $failN++; $msgs += ('失败 ' + $j.Name + ': ' + $r.Msg) }
    }
    if ($adminJobs.Count -gt 0) {
        $payload = @($adminJobs | ForEach-Object { @{ Loc = $_.Loc; Name = $_.Name; Disabled = [bool]$_.Disabled } }) | ConvertTo-Json -Compress
        $env:USSTUP = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($payload))
        $inner = '$items = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:USSTUP)) | ConvertFrom-Json; ' +
                 '$msgs = @(); ' +
                 'foreach ($it in @($items)) { $r = Set-StartupItemState -Loc $it.Loc -Name $it.Name -Disabled ([bool]$it.Disabled); ' +
                 'if ($r.Ok) { $msgs += ("OK  " + $it.Name) } else { $msgs += ("失败 " + $it.Name + ": " + $r.Msg) } }; ' +
                 '[System.Windows.Forms.MessageBox]::Show(($msgs -join [Environment]::NewLine), "启动项管理", "OK", "Information")'
        if (Start-ElevatedCommand -InnerScript $inner) {
            $lblStartupStatus.Text = '已请求管理员处理（请在 UAC 弹窗确认），结果会弹窗报告'
        } else {
            $failN += $adminJobs.Count; $msgs += '管理员授权被取消'
        }
    }
    return @{ OkN = $okN; FailN = $failN; Msgs = $msgs }
}

# ---------------- 事件：垃圾清理 ----------------
$btnJunkScan.Add_Click({
    $script:JunkAge = [int]$numJunkAge.Value
    Save-JunkAge
    Set-Busy -On $true
    $lblJunkStatus.Text = '正在扫描垃圾文件…'
    $pj = [powershell]::Create()
    [void]$pj.AddScript(($junkScanBody.ToString())).AddArgument($script:MsgQueue).AddArgument((Get-SelectedJunkIds)).AddArgument([double]$script:JunkAge)
    $script:JunkScanHandle = $pj.BeginInvoke(); $script:JunkScanPipe = $pj
})
$btnJunkClean.Add_Click({
    $ids = Get-SelectedJunkIds
    if ($ids.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('请先勾选要清理的类别。', 'PC 助手', 'OK', 'Information'); return }
    if ($ids -contains 'windowsold') {
        $r = [System.Windows.Forms.MessageBox]::Show(("即将删除旧系统备份 Windows.old——删除后将【无法回滚到之前的系统】！`n`n只在确认当前系统使用正常、不再需要还原时才继续。真的要删除吗？"), '高危操作确认', 'YesNo', 'Warning', 'Button2')
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    $script:JunkAge = [int]$numJunkAge.Value
    Save-JunkAge
    $total = 0
    if ($script:JunkScanResult) {
        foreach ($id in $ids) { if ($script:JunkScanResult.ContainsKey($id)) { $total += [double]$script:JunkScanResult[$id].Bytes } }
    }
    $hint = if ($script:JunkScanResult) { ('预计可释放约 {0}（实际以清理结果为准）。' -f (Format-SizeText -Bytes $total)) }
            else { '尚未扫描，无法预估体积；也可以直接清理。' }
    $r = [System.Windows.Forms.MessageBox]::Show(("确定清理选中的 {0} 个类别吗？`n`n{1}" -f $ids.Count, $hint), '确认清理', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Set-Busy -On $true
    $lblJunkStatus.Text = '正在清理…'
    $pc = [powershell]::Create()
    [void]$pc.AddScript(($junkCleanBody.ToString())).AddArgument($script:MsgQueue).AddArgument($ids).AddArgument([double]$script:JunkAge).AddArgument($auditLog)
    $script:JunkCleanHandle = $pc.BeginInvoke(); $script:JunkCleanPipe = $pc
})
$btnJunkAdmin.Add_Click({
    $ids = Get-SelectedJunkIds
    if ($ids.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('请先勾选要清理的类别。', 'PC 助手', 'OK', 'Information'); return }
    if ($ids -contains 'windowsold') {
        $r = [System.Windows.Forms.MessageBox]::Show(("管理员清理也包含【删除旧系统备份 Windows.old】——删除后将【无法回滚到之前的系统】！确定继续吗？"), '高危操作确认', 'YesNo', 'Warning', 'Button2')
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    $r = [System.Windows.Forms.MessageBox]::Show(('将在管理员权限下清理选中的 {0} 个类别（可清除系统临时文件、更新缓存等普通权限删不掉的内容）。继续吗？' -f $ids.Count), '管理员深度清理', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $env:USJUNK = ($ids -join ',')
    $env:USJUNKAGE = [string]$script:JunkAge
    $env:USJUNKAUDIT = $auditLog
    Write-USActivity -Action '管理员深度清理' -Detail ($ids -join ',')
    $inner = '$ids = $env:USJUNK -split ","; ' +
             '$r = Invoke-JunkCleanup -CategoryIds $ids -MinAgeHours ([double]$env:USJUNKAGE) -AuditLogPath $env:USJUNKAUDIT; ' +
             '$m = "管理员清理完成，共释放 " + [math]::Round($r.FreedBytes / 1MB, 1) + " MB"; ' +
             '[System.Windows.Forms.MessageBox]::Show($m, "PC 助手 · 垃圾清理", "OK", "Information")'
    if (Start-ElevatedCommand -InnerScript $inner) { $lblJunkStatus.Text = '已请求管理员清理（请在 UAC 弹窗确认），完成后弹窗报告' }
    else { $lblJunkStatus.Text = '已取消管理员授权' }
})
# 组件存储清理（DISM 官方接口，WinSxS；需管理员，可能需要几分钟）
$btnDism.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('使用 Windows 官方 DISM 接口清理组件存储（WinSxS）中被取代的旧组件版本。`n`n通常可释放数 GB，耗时几分钟到十几分钟，期间请勿关机。继续吗？'.Replace('`n', [Environment]::NewLine), '组件存储清理 (DISM)', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Write-USActivity -Action 'DISM 组件存储清理'
    $lblJunkStatus.Text = 'DISM 组件存储清理进行中（可能需要几分钟到十几分钟），完成后弹窗报告…'
    $lblJunkStatus.ForeColor = $Corange
    $inner = '$p = Start-Process -FilePath dism.exe -ArgumentList "/Online","/Cleanup-Image","/StartComponentCleanup" -Wait -PassThru -WindowStyle Hidden; ' +
             '$m = if ($p.ExitCode -eq 0) { "组件存储清理完成（WinSxS 空间已优化）。" } else { "DISM 退出码 " + $p.ExitCode + "（组件清理未完成，0x80 系列通常是正在安装更新，可稍后重试）。" }; ' +
             '[System.Windows.Forms.MessageBox]::Show($m, "PC 助手 · 组件存储清理", "OK", "Information")'
    if (Start-ElevatedCommand -InnerScript $inner) { $lblJunkStatus.Text = '已请求管理员执行 DISM 清理（请在 UAC 弹窗确认）' }
    else { $lblJunkStatus.Text = '已取消管理员授权'; $lblJunkStatus.ForeColor = $Cmuted }
})

# 官方磁盘清理（VolumeCaches 白名单 + cleanmgr /sagerun）
$btnOfficialClean.Add_Click({
    $nl = [Environment]::NewLine
    $r = [System.Windows.Forms.MessageBox]::Show(('调用 Windows 自带磁盘清理接口（cleanmgr）清理官方安全类别：' + $nl + '临时文件、缩略图、DirectX 着色器缓存、传递优化、回收站、升级日志、错误转储等。' + $nl + $nl + '需要管理员授权；清理窗口出现前可能静默运行几分钟。继续吗？'), '官方磁盘清理', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Write-USActivity -Action '官方磁盘清理'
    $lblJunkStatus.Text = '已请求管理员执行官方磁盘清理（UAC 确认后运行，完成弹窗报告）…'
    $lblJunkStatus.ForeColor = $Corange
    $inner = '$r = Invoke-OfficialDiskCleanup; [System.Windows.Forms.MessageBox]::Show($r, "PC 助手 · 官方磁盘清理", "OK", "Information")'
    if (-not (Start-ElevatedCommand -InnerScript $inner)) { $lblJunkStatus.Text = '已取消管理员授权'; $lblJunkStatus.ForeColor = $Cmuted }
})

# 每日自动清理开关（复用 UpdateScan 的每日任务，加 -CleanJunk 参数）
try {
    $t0 = Get-ScheduledTask -TaskName 'Daily-UpdateScan' -ErrorAction SilentlyContinue
    if ($t0 -and $t0.Actions.Count -gt 0 -and $t0.Actions[0].Arguments -match '(^|\s)-CleanJunk(\s|$)') { $chkJunkDaily.Checked = $true }
} catch { }
$chkJunkDaily.Add_Click({
    $task = Get-ScheduledTask -TaskName 'Daily-UpdateScan' -ErrorAction SilentlyContinue
    if (-not $task) {
        $chkJunkDaily.Checked = $false
        [void][System.Windows.Forms.MessageBox]::Show('尚未注册 UpdateScan 每日计划任务（在 UpdateScan 的「设置」页可注册）。注册后即可开启每日自动清理。', 'PC 助手', 'OK', 'Information')
        return
    }
    $rp = Join-Path $base 'Register-DailyTask.ps1'
    $installArg = if ($task.Actions.Count -gt 0 -and $task.Actions[0].Arguments -match '(^|\s)-Install(\s|$)') { ' -Install' } else { '' }
    $cleanArg = if ($chkJunkDaily.Checked) { ' -CleanJunk' } else { '' }
    try {
        Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Time {1}{2}{3}' -f $rp, ([string](Read-UpdateScanConfig -BaseDir $base).Time), $installArg, $cleanArg) -Verb RunAs
        $lblJunkStatus.Text = '正在按新设置重新注册每日任务（请在 UAC 弹窗确认）…'
    } catch {
        $chkJunkDaily.Checked = -not $chkJunkDaily.Checked
        $lblJunkStatus.Text = '已取消（重新注册需要管理员授权）'
        return
    }
    Start-Sleep -Seconds 3
    $t1 = Get-ScheduledTask -TaskName 'Daily-UpdateScan' -ErrorAction SilentlyContinue
    $has = $false
    if ($t1 -and $t1.Actions.Count -gt 0 -and $t1.Actions[0].Arguments -match '(^|\s)-CleanJunk(\s|$)') { $has = $true }
    $chkJunkDaily.Checked = $has
    $lblJunkStatus.Text = if ($has) { '已开启：每日任务将同时自动清理垃圾' } else { '已关闭每日自动清理' }
})

# ---------------- 事件：强制删除 ----------------
$btnForceBrowse.Add_Click({
    $fbd = [System.Windows.Forms.FolderBrowserDialog]::new()
    $fbd.Description = '选择要强制删除的文件夹（删除文件可把文件拖进输入框或粘贴完整路径）'
    if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtForcePath.Text = $fbd.SelectedPath }
    $fbd.Dispose()
})
$btnForceDelete.Add_Click({
    if ($script:Busy) { return }
    $p = $txtForcePath.Text.Trim().Trim('"')
    if (-not $p) { [void][System.Windows.Forms.MessageBox]::Show('请先填入或拖入要删除的文件 / 文件夹路径。', 'PC 助手', 'OK', 'Information'); return }
    if (-not (Test-Path -LiteralPath $p)) { [void][System.Windows.Forms.MessageBox]::Show('路径不存在，请检查。', 'PC 助手', 'OK', 'Error'); return }
    $kind = if (Test-Path -LiteralPath $p -PathType Container) { '文件夹（含全部内容）' } else { '文件' }
    $r = [System.Windows.Forms.MessageBox]::Show(("确定要强制删除以下{0}吗？`n`n{1}`n`n此操作不进回收站，无法撤销！" -f $kind, $p), '确认强制删除', 'YesNo', 'Warning', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Set-Busy -On $true
    $lblForceStatus.Text = '正在删除…'
    $lblForceStatus.ForeColor = $Cmuted
    $pf = [powershell]::Create()
    [void]$pf.AddScript(($forceBody.ToString())).AddArgument($script:MsgQueue).AddArgument($p)
    $script:ForceHandle = $pf.BeginInvoke(); $script:ForcePipe = $pf
})
$txtForcePath.AllowDrop = $true
$txtForcePath.Add_DragEnter({
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = [System.Windows.Forms.DragDropEffects]::Copy }
})
$txtForcePath.Add_DragDrop({
    param($s, $e)
    try {
        $files = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
        if ($files -and $files.Count -gt 0) { $txtForcePath.Text = [string]$files[0] }
    } catch { }
})

# ---------------- 事件：性能加速 ----------------
$btnPerfRefresh.Add_Click({ Refresh-PerfRows })
$btnPerfApply.Add_Click({
    $checkedRows = @($lvPerf.Items | Where-Object { $_.Checked })
    if ($checkedRows.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('请先勾选要应用的优化项。', 'PC 助手', 'OK', 'Information'); return }
    $userIds = @($checkedRows | Where-Object { -not $_.Tag.Admin } | ForEach-Object { $_.Tag.Id })
    $adminIds = @($checkedRows | Where-Object { $_.Tag.Admin } | ForEach-Object { $_.Tag.Id })
    Write-USActivity -Action '应用性能优化' -Detail (($userIds + $adminIds) -join ',')
    $rep = @()
    if ($userIds.Count -gt 0) { $rep += (Set-PerfItems -Ids $userIds) }
    if ($adminIds.Count -gt 0) {
        $r = [System.Windows.Forms.MessageBox]::Show(('勾选中包含需要管理员权限的项目（{0}）。以管理员身份应用吗？' -f ($adminIds -join '、')), '需要管理员权限', 'YesNo', 'Question')
        if ($r -eq [System.Windows.Forms.DialogResult]::Yes) {
            $env:USPERF = ($adminIds -join ',')
            $inner = '$ids = $env:USPERF -split ","; ' +
                     '$r = Set-PerfItems -Ids $ids; ' +
                     '[System.Windows.Forms.MessageBox]::Show($r, "PC 助手 · 性能加速", "OK", "Information")'
            if (Start-ElevatedCommand -InnerScript $inner) { $rep += '管理员项目: 已请求授权（请在 UAC 弹窗确认），结果弹窗报告' }
            else { $rep += '管理员项目: 已取消授权' }
        } else { $rep += '管理员项目: 已跳过' }
    }
    $lblPerfStatus.Text = (($rep -join ' ｜ ') -replace "`n", ' ｜ ')
    Refresh-PerfRows
})
$btnPerfRestore.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('把所有性能优化项恢复为 Windows 默认？电源计划将切回「平衡」，游戏调度恢复系统默认值。', '恢复默认', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $all = @(Get-PerfItems)
    $rep = @()
    $userIds = @($all | Where-Object { -not $_.Admin } | ForEach-Object { $_.Id })
    $adminIds = @($all | Where-Object { $_.Admin } | ForEach-Object { $_.Id })
    Write-USActivity -Action '恢复性能默认' -Detail ($adminIds -join ',')
    if ($userIds.Count -gt 0) { $rep += (Set-PerfItems -Ids $userIds -Restore) }
    if ($adminIds.Count -gt 0) {
        $env:USPERF = ($adminIds -join ',')
        $inner = '$r = Set-PerfItems -Ids ($env:USPERF -split ",") -Restore; ' +
                 '[System.Windows.Forms.MessageBox]::Show($r, "PC 助手 · 恢复默认", "OK", "Information")'
        if (Start-ElevatedCommand -InnerScript $inner) { $rep += '管理员项目: 已请求授权恢复默认' } else { $rep += '管理员项目: 已取消授权' }
    }
    $lblPerfStatus.Text = (($rep -join ' ｜ ') -replace "`n", ' ｜ ')
    Refresh-PerfRows
})

# ---------------- 事件：启动项与快捷工具 ----------------
$btnStartupRefresh.Add_Click({ Refresh-StartupRows })
$btnStartupDisable.Add_Click({
    $sel = @($lvStartup.SelectedItems | Where-Object { -not $_.Tag.Disabled } | ForEach-Object { @{ Loc = $_.Tag.Loc; Name = $_.Tag.Name; Disabled = $true } })
    if ($sel.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('请先选择「已启用」的启动项。', 'PC 助手', 'OK', 'Information'); return }
    $r = [System.Windows.Forms.MessageBox]::Show(('禁用选中的 {0} 个启动项？（只是不再开机自启，不卸载软件，随时可恢复）' -f $sel.Count), '禁用启动项', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $res = Set-StartupItemsBatch -Jobs $sel
    Write-USActivity -Action '启动项禁用' -Detail ('成功 {0}，失败 {1}' -f $res.OkN, $res.FailN)
    $lblStartupStatus.Text = ('禁用完成：成功 {0}，失败 {1}' -f $res.OkN, $res.FailN)
    if ($res.Msgs.Count -gt 0) { $lblStartupStatus.Text += '（详情见弹窗）'; [void][System.Windows.Forms.MessageBox]::Show(($res.Msgs -join "`n"), 'PC 助手', 'OK', 'Information') }
    Refresh-StartupRows
})
$btnStartupRestore.Add_Click({
    $sel = @($lvStartup.SelectedItems | Where-Object { $_.Tag.Disabled } | ForEach-Object { @{ Loc = $_.Tag.Loc; Name = $_.Tag.Name; Disabled = $false } })
    if ($sel.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('请先选择「已禁用」的启动项。', 'PC 助手', 'OK', 'Information'); return }
    $res = Set-StartupItemsBatch -Jobs $sel
    Write-USActivity -Action '启动项恢复' -Detail ('成功 {0}，失败 {1}' -f $res.OkN, $res.FailN)
    $lblStartupStatus.Text = ('恢复完成：成功 {0}，失败 {1}' -f $res.OkN, $res.FailN)
    if ($res.Msgs.Count -gt 0) { $lblStartupStatus.Text += '（详情见弹窗）'; [void][System.Windows.Forms.MessageBox]::Show(($res.Msgs -join "`n"), 'PC 助手', 'OK', 'Information') }
    Refresh-StartupRows
})
$btnFlushDns.Add_Click({
    try {
        $null = & ipconfig.exe /flushdns 2>&1
        $lblStartupStatus.Text = 'DNS 缓存已刷新（网页域名解析重新加速）'
        $lblStartupStatus.ForeColor = $Cgreen
    } catch {
        $lblStartupStatus.Text = 'DNS 刷新失败: ' + $_.Exception.Message
        $lblStartupStatus.ForeColor = $Cred
    }
})
$btnRestartExplorer.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('重启资源管理器（explorer.exe）？桌面和任务栏会闪断几秒，可释放其占用的内存、修复托盘异常。', '重启资源管理器', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    try {
        Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
        if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
        $lblStartupStatus.Text = '资源管理器已重启'
        $lblStartupStatus.ForeColor = $Cgreen
    } catch {
        $lblStartupStatus.Text = '重启失败: ' + $_.Exception.Message
        $lblStartupStatus.ForeColor = $Cred
    }
})

# ---------------- 事件：系统修复（借鉴 winutil 的 Fixes，全部官方工具） ----------------
$btnFixSfc.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('运行系统文件检查器（sfc /scannow）扫描并修复受损的系统文件？耗时几分钟到十几分钟，期间请勿关机。', 'SFC 系统扫描', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $lblFixStatus.ForeColor = $Corange
    $lblFixStatus.Text = 'SFC 扫描进行中（几分钟到十几分钟），完成后弹窗报告…'
    $inner = '$o = & sfc.exe /scannow 2>&1 | Out-String; ' +
             '$lines = @($o -split "\r?\n" | Where-Object { $_.Trim() }); ' +
             '$tail = (@($lines | Select-Object -Last 5) -join [Environment]::NewLine); ' +
             '[System.Windows.Forms.MessageBox]::Show("SFC 扫描完成。结果末尾：" + [Environment]::NewLine + $tail, "PC 助手 · SFC 系统扫描", "OK", "Information")'
    if (-not (Start-ElevatedCommand -InnerScript $inner)) { $lblFixStatus.Text = '已取消管理员授权'; $lblFixStatus.ForeColor = $Cmuted }
})
$btnFixDism.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('运行 DISM 系统映像修复（RestoreHealth）？会联网修复组件存储损坏，耗时 5~20 分钟。建议修复后再做一次 SFC 扫描。', 'DISM 系统映像修复', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $lblFixStatus.ForeColor = $Corange
    $lblFixStatus.Text = 'DISM RestoreHealth 进行中（5~20 分钟），完成后弹窗报告…'
    $inner = '$p = Start-Process -FilePath dism.exe -ArgumentList "/Online","/Cleanup-Image","/RestoreHealth" -Wait -PassThru -WindowStyle Hidden; ' +
             '$m = if ($p.ExitCode -eq 0) { "系统映像修复完成（DISM RestoreHealth）。建议再运行一次 SFC 系统扫描。" } else { "DISM 退出码 " + $p.ExitCode + "（常见原因：正在安装更新或网络受限，可稍后重试）。" }; ' +
             '[System.Windows.Forms.MessageBox]::Show($m, "PC 助手 · DISM 系统映像修复", "OK", "Information")'
    if (-not (Start-ElevatedCommand -InnerScript $inner)) { $lblFixStatus.Text = '已取消管理员授权'; $lblFixStatus.ForeColor = $Cmuted }
})
$btnFixWu.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('重置 Windows 更新组件？将停止更新服务、把 SoftwareDistribution 缓存改名备份并重启服务——用于修复更新卡死 / 反复失败。（若当前正在下载或安装更新，请先完成或稍后再试）', '重置 Windows 更新组件', 'YesNo', 'Warning', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $lblFixStatus.ForeColor = $Corange
    $lblFixStatus.Text = '正在重置更新组件…完成后弹窗报告'
    $inner = '$svcs = @("wuauserv","bits","cryptsvc","msiserver"); ' +
             'foreach ($s in $svcs) { Stop-Service -Name $s -Force -ErrorAction SilentlyContinue }; ' +
             '$sd = Join-Path $env:SystemRoot "SoftwareDistribution"; ' +
             'if (Test-Path $sd) { if (Test-Path ($sd + ".old")) { Remove-Item ($sd + ".old") -Recurse -Force -ErrorAction SilentlyContinue }; Rename-Item -LiteralPath $sd -NewName "SoftwareDistribution.old" -ErrorAction SilentlyContinue }; ' +
             'foreach ($s in $svcs) { Start-Service -Name $s -ErrorAction SilentlyContinue }; ' +
             '[System.Windows.Forms.MessageBox]::Show("Windows 更新组件已重置（旧缓存改名备份、服务已重启）。如更新仍有问题请重启电脑后再试。", "PC 助手 · 更新组件重置", "OK", "Information")'
    if (-not (Start-ElevatedCommand -InnerScript $inner)) { $lblFixStatus.Text = '已取消管理员授权'; $lblFixStatus.ForeColor = $Cmuted }
})
$btnFixNet.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('重置网络组件（Winsock / TCP-IP）？用于修复网页打不开、商店/更新连不上等问题，需要重启电脑生效。', '网络重置', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $lblFixStatus.ForeColor = $Corange
    $lblFixStatus.Text = '正在重置网络组件…需要重启电脑生效'
    $inner = '$null = & netsh.exe winsock reset 2>&1; $null = & netsh.exe int ip reset 2>&1; ' +
             '[System.Windows.Forms.MessageBox]::Show("网络组件已重置（Winsock / IP）。需要重启电脑后生效。", "PC 助手 · 网络重置", "OK", "Information")'
    if (-not (Start-ElevatedCommand -InnerScript $inner)) { $lblFixStatus.Text = '已取消管理员授权'; $lblFixStatus.ForeColor = $Cmuted }
})

# ================= 页 3：电竞模式 =================
$grpEsports = [System.Windows.Forms.GroupBox]::new()
$grpEsports.Text = '一键电竞模式（游戏模式 + 关后台录制 + 禁后台应用 + 游戏调度 + 高性能电源 + 内存释放 + DNS 刷新）'
$grpEsports.Location = [System.Drawing.Point]::new(4, 4); $grpEsports.Size = [System.Drawing.Size]::new(976, 90)
$tabGame.Controls.Add($grpEsports)
$btnEsportsOn  = New-FButton -Text '一键开启电竞模式' -X 14  -Y 28 -W 200 -H 44
$btnEsportsOff = New-FButton -Text '一键还原'         -X 228 -Y 28 -W 130 -H 44
$grpEsports.Controls.AddRange(@($btnEsportsOn, $btnEsportsOff))
$lblMemLive  = New-FLabel -Text '内存 —'   -X 400 -Y 12 -W 560 -H 30 -Font $F2.Small
$lblDispLive = New-FLabel -Text '刷新率 —' -X 400 -Y 44 -W 290 -H 30 -Font $F2.Small -Color $Cmuted
$lblNetLive  = New-FLabel -Text '电竞模式: 未开启' -X 700 -Y 44 -W 260 -H 30 -Font $F2.Small -Color $Cmuted
$grpEsports.Controls.AddRange(@($lblMemLive, $lblDispLive, $lblNetLive))

# ---- 网络优化 ----
$grpNet = [System.Windows.Forms.GroupBox]::new()
$grpNet.Text = '网络优化（延迟测试 / DNS 测速切换 / 游戏 TCP 参数）'
$grpNet.Location = [System.Drawing.Point]::new(4, 100); $grpNet.Size = [System.Drawing.Size]::new(976, 184)
$tabGame.Controls.Add($grpNet)
$btnPing       = New-FButton -Text '延迟测试'          -X 14  -Y 28 -W 120 -H 32
$btnDnsTest    = New-FButton -Text 'DNS 测速并切换'    -X 142 -Y 28 -W 150 -H 32
$btnDnsRestore = New-FButton -Text '还原 DNS'          -X 300 -Y 28 -W 110 -H 32
$btnNagleOn    = New-FButton -Text '启用游戏 TCP 参数' -X 418 -Y 28 -W 160 -H 32
$btnNagleOff   = New-FButton -Text '恢复 TCP 默认'     -X 586 -Y 28 -W 140 -H 32
$btnNetProc    = New-FButton -Text '后台流量检测'      -X 734 -Y 28 -W 150 -H 32
$grpNet.Controls.AddRange(@($btnPing, $btnDnsTest, $btnDnsRestore, $btnNagleOn, $btnNagleOff, $btnNetProc))
$lvNet = New-FList -X 14 -Y 66 -W 560 -H 100 -NoCheck -Columns @('目标','平均延迟','最低','丢包') -Widths @(200,120,120,100)
$grpNet.Controls.Add($lvNet)
$lblNetInfo = New-FLabel -Text '' -X 590 -Y 64 -W 372 -H 106 -Font $F2.Small -Color $Cmuted
$grpNet.Controls.Add($lblNetInfo)

# ---- 内存优化 ----
$grpMem = [System.Windows.Forms.GroupBox]::new()
$grpMem.Text = '内存优化'
$grpMem.Location = [System.Drawing.Point]::new(4, 290); $grpMem.Size = [System.Drawing.Size]::new(976, 104)
$tabGame.Controls.Add($grpMem)
$btnTrim    = New-FButton -Text '释放工作集内存'       -X 14  -Y 30 -W 170 -H 34
$btnStandby = New-FButton -Text '清理待机内存（管理员）' -X 196 -Y 30 -W 200 -H 34
$grpMem.Controls.AddRange(@($btnTrim, $btnStandby))
$lblMemResult = New-FLabel -Text '提示：清理待机内存可让游戏更快拿到干净内存页（ISLC 同款原理）' -X 410 -Y 24 -W 550 -H 56 -Font $F2.Small -Color $Cmuted
$grpMem.Controls.Add($lblMemResult)

# ---- 刷新率 ----
$grpRefresh = [System.Windows.Forms.GroupBox]::new()
$grpRefresh.Text = '显示刷新率（高刷屏常见坑：面板 144Hz 但系统停在 60Hz）'
$grpRefresh.Location = [System.Drawing.Point]::new(4, 400); $grpRefresh.Size = [System.Drawing.Size]::new(976, 78)
$tabGame.Controls.Add($grpRefresh)
$lblRefreshInfo = New-FLabel -Text '' -X 14 -Y 26 -W 370 -H 40 -Font $F2.Small
$grpRefresh.Controls.Add($lblRefreshInfo)
$btnRefreshMax     = New-FButton -Text '切换到最高刷新率' -X 400 -Y 26 -W 180 -H 32
$btnRefreshRestore = New-FButton -Text '恢复原刷新率'     -X 590 -Y 26 -W 150 -H 32
$grpRefresh.Controls.AddRange(@($btnRefreshMax, $btnRefreshRestore))

# ---- 进程管理 ----
$grpProc = [System.Windows.Forms.GroupBox]::new()
$grpProc.Text = '进程管理（按内存排序，游戏前可关闭占用大户）'
$grpProc.Location = [System.Drawing.Point]::new(4, 484); $grpProc.Size = [System.Drawing.Size]::new(976, 180)
$tabGame.Controls.Add($grpProc)
$lvProc = New-FList -X 14 -Y 28 -W 948 -H 100 -NoCheck -Columns @('进程名','PID','内存占用','说明') -Widths @(380,90,140,320)
$grpProc.Controls.Add($lvProc)
$btnProcRefresh = New-FButton -Text '刷新' -X 14 -Y 136 -W 90 -H 32
$btnProcKill    = New-FButton -Text '结束选中进程' -X 114 -Y 136 -W 150 -H 32
$grpProc.Controls.AddRange(@($btnProcRefresh, $btnProcKill))
$grpProc.Controls.Add((New-FLabel -Text '双保险确认；系统关键进程（explorer / svchost / lsass 等）受保护，不可结束。' -X 280 -Y 142 -W 680 -H 22 -Font $F2.Small -Color $Cmuted))

# ---- 无畏契约专项优化（游戏加加式 FPS 低延迟：本机 NVIDIA 卡、主要玩无畏契约） ----
$grpValorant = [System.Windows.Forms.GroupBox]::new()
$grpValorant.Text = '无畏契约（VALORANT）专项优化 · 竞技 FPS 低延迟'
$grpValorant.Location = [System.Drawing.Point]::new(4, 670); $grpValorant.Size = [System.Drawing.Size]::new(976, 104)
$tabGame.Controls.Add($grpValorant)
$btnValorant = New-FButton -Text '专项优化（推荐）' -X 14 -Y 30 -W 180 -H 44
$grpValorant.Controls.Add($btnValorant)
$lblValorant = New-FLabel -Text '一键执行：系统定时器 0.5ms（低延迟） + 关闭鼠标加速 + 提升游戏进程优先级。建议游戏运行时点击效果最佳。' -X 210 -Y 26 -W 750 -H 56 -Font $F2.Small -Color $Cmuted
$grpValorant.Controls.Add($lblValorant)

# 电竞模式后台作业与状态
$pingBody = {
    param($queue, $Targets)
    try { $r = Test-PingLatency -Targets $Targets; $queue.Enqueue(@{ kind = 'game-ping'; data = $r }) }
    catch { $queue.Enqueue(@{ kind = 'game-ping'; data = @() }) }
}
$dnsBody = {
    param($queue)
    try { $r = Test-DnsSpeed; $queue.Enqueue(@{ kind = 'dns-test'; data = $r }) }
    catch { $queue.Enqueue(@{ kind = 'dns-test'; data = @() }) }
}
$script:DnsBackup    = $null
$script:RefreshBackup = $null
$script:EsportsOn    = $false

function Refresh-ProcList {
    $lvProc.Items.Clear()
    $procs = @(Get-Process -ErrorAction SilentlyContinue | Sort-Object WS -Descending | Select-Object -First 25)
    foreach ($p in $procs) {
        $protected = (Test-USCriticalProcess -Name $p.ProcessName) -or ($p.Id -eq $PID)
        $li = [System.Windows.Forms.ListViewItem]::new($p.ProcessName)
        [void]$li.SubItems.Add([string]$p.Id)
        [void]$li.SubItems.Add(([math]::Round($p.WS / 1MB, 0)).ToString() + ' MB')
        [void]$li.SubItems.Add($(if ($protected) { '系统关键（受保护）' } else { '可结束' }))
        $li.Tag = @{ Proc = $p; IsProtected = $protected }
        if ($protected) { $li.ForeColor = $Cmuted }
        [void]$lvProc.Items.Add($li)
    }
}
function Refresh-GameInfo {
    try {
        $info = Get-ActiveNetworkInfo
        if ($info) {
            $nag = Test-NagleState -Guid $info.Guid
            $lblNetInfo.Text = ('网卡: {0}（{1}）' + [Environment]::NewLine +
                                '速度: {2}    IP: {3}' + [Environment]::NewLine +
                                '网关: {4}    DNS: {5}' + [Environment]::NewLine +
                                '游戏 TCP 参数: {6}' -f $info.Name, $info.Desc, $info.Link, $info.IP, $info.Gateway, $info.DNS,
                                $(if ($nag) { '已启用' } else { '默认' }))
        } else {
            $lblNetInfo.Text = '未检测到活动网卡'
        }
        $d = Get-DisplayRefreshInfo
        if ($d) {
            $script:DisplayInfo = $d   # 会话内显示模式基本不变，缓存给实时区复用，避免每格重复枚举显示模式
            if (-not $script:RefreshBackup) { $script:RefreshBackup = $d.Current }
            $lblRefreshInfo.Text = ('当前 {0} Hz    最高可达 {1} Hz    分辨率 {2} x {3}' -f $d.Current, $d.Max, $d.Width, $d.Height)
        }
    } catch { }
    Refresh-ProcList
}

# 电竞模式事件
$btnEsportsOn.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('开启电竞模式将执行：' + [Environment]::NewLine +
        '① 开启 Windows 游戏模式' + [Environment]::NewLine +
        '② 关闭 Xbox 后台录制' + [Environment]::NewLine +
        '③ 禁用 Store 应用后台运行' + [Environment]::NewLine +
        '④ 游戏调度 MMCSS + 高性能电源 + 关闭后台 P2P 偷带宽（需管理员授权）' + [Environment]::NewLine +
        '⑤ 释放工作集内存 + 清理待机内存（管理员）' + [Environment]::NewLine +
        '⑥ 刷新 DNS 缓存' + [Environment]::NewLine + [Environment]::NewLine +
        '全部可通过「一键还原」恢复。继续吗？', '电竞模式', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $rep = @()
    try { $rep += (Set-PerfItems -Ids @('gamemode', 'gamedvr', 'bgapps')) } catch { }
    try {
        $trim = Invoke-WorkingSetTrim
        $rep += ('内存: 释放 ' + $trim.FreedMB + ' MB（' + $trim.Trimmed + ' 个进程）')
    } catch { }
    try { $null = & ipconfig.exe /flushdns 2>&1; $rep += 'DNS 缓存已刷新' } catch { }
    $env:USPERF = 'mmcss,powerplan,deliveryopt'
    $inner = '$r = Set-PerfItems -Ids ($env:USPERF -split ","); ' +
             '$m = Invoke-StandbyPurge; ' +
             '$t = if ($m.Ok) { "  待机内存已清理" } else { "" }; ' +
             '[System.Windows.Forms.MessageBox]::Show($r + $t, "PC 助手 · 电竞模式", "OK", "Information")'
    if (Start-ElevatedCommand -InnerScript $inner) { $rep += '管理员项: 游戏调度 + 高性能电源 + 待机内存（UAC 确认后执行）' }
    else { $rep += '管理员项: 已取消授权' }
    $script:EsportsOn = $true
    Write-USActivity -Action '电竞模式开启'
    $lblNetLive.Text = '电竞模式: 已开启'
    $lblNetLive.ForeColor = $Cgreen
    [void][System.Windows.Forms.MessageBox]::Show(($rep -join [Environment]::NewLine), '电竞模式已开启', 'OK', 'Information')
})
$btnEsportsOff.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('把电竞模式改过的项目（游戏模式 / 后台录制 / 后台应用 / 游戏调度 / 电源计划 / 后台 P2P 分享）恢复 Windows 默认？', '一键还原', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $rep = @()
    try { $rep += (Set-PerfItems -Ids @('gamemode', 'gamedvr', 'bgapps') -Restore) } catch { }
    $env:USPERF = 'mmcss,powerplan,deliveryopt'
    $inner = '$r = Set-PerfItems -Ids ($env:USPERF -split ",") -Restore; ' +
             '[System.Windows.Forms.MessageBox]::Show($r, "PC 助手 · 电竞模式还原", "OK", "Information")'
    if (Start-ElevatedCommand -InnerScript $inner) { $rep += '管理员项: 已请求授权还原' } else { $rep += '管理员项: 已取消授权' }
    $script:EsportsOn = $false
    Write-USActivity -Action '电竞模式还原'
    $lblNetLive.Text = '电竞模式: 未开启'
    $lblNetLive.ForeColor = $Cmuted
    [void][System.Windows.Forms.MessageBox]::Show(($rep -join [Environment]::NewLine), '已还原', 'OK', 'Information')
})
$btnPing.Add_Click({
    if ($script:Busy) { return }
    $info = Get-ActiveNetworkInfo
    $targets = @()
    if ($info -and $info.Gateway) { $targets += $info.Gateway }
    $targets += @('223.5.5.5', '119.29.29.29')
    Set-Busy -On $true
    $lblNetInfo.ForeColor = $Corange
    $pp = [powershell]::Create()
    [void]$pp.AddScript(($pingBody.ToString())).AddArgument($script:MsgQueue).AddArgument($targets)
    $script:PingHandle = $pp.BeginInvoke(); $script:PingPipe = $pp
})
$btnDnsTest.Add_Click({
    if ($script:Busy) { return }
    Set-Busy -On $true
    $lblNetInfo.ForeColor = $Corange
    $pd = [powershell]::Create()
    [void]$pd.AddScript(($dnsBody.ToString())).AddArgument($script:MsgQueue)
    $script:DnsHandle = $pd.BeginInvoke(); $script:DnsPipe = $pd
})
$btnDnsRestore.Add_Click({
    if (-not $script:DnsBackup) { [void][System.Windows.Forms.MessageBox]::Show('本次会话没有切换过 DNS。', 'PC 助手', 'OK', 'Information'); return }
    $info = Get-ActiveNetworkInfo
    if (-not $info) { return }
    $env:USDNSIF = [string]$info.IfIndex
    $env:USDNSOLD = ($script:DnsBackup -join '|')
    $inner = '$old = @($env:USDNSOLD -split "\|" | Where-Object { $_ }); ' +
             'Set-InterfaceDns -IfIndex ([int]$env:USDNSIF) -Servers $old; ' +
             '$m = if ($old.Count) { "DNS 已还原为: " + ($old -join ", ") } else { "DNS 已恢复自动获取" }; ' +
             '[System.Windows.Forms.MessageBox]::Show($m, "PC 助手 · 还原 DNS", "OK", "Information")'
    if (Start-ElevatedCommand -InnerScript $inner) { $lblNetInfo.ForeColor = $Cgreen }
})
$btnNagleOn.Add_Click({
    $info = Get-ActiveNetworkInfo
    if (-not $info -or -not $info.Guid) { [void][System.Windows.Forms.MessageBox]::Show('未找到活动网卡。', 'PC 助手', 'OK', 'Information'); return }
    $r = [System.Windows.Forms.MessageBox]::Show('启用游戏 TCP 参数（关闭 Nagle 算法：TcpAckFrequency=1 + TCPNoDelay=1，仅活动网卡）？可降低小型包延迟，适合竞技游戏；网页/下载速度通常不受影响。需管理员授权。', '游戏 TCP 参数', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $env:USNAGLEGUID = $info.Guid
    $inner = '$r = Set-NagleOptimized -Guid $env:USNAGLEGUID -Optimized $true; ' +
             '$m = if ($r) { "游戏 TCP 参数已启用（完全生效可能需要重连网络）。" } else { "写入失败（需要管理员权限）。" }; ' +
             '[System.Windows.Forms.MessageBox]::Show($m, "PC 助手", "OK", "Information")'
    if (Start-ElevatedCommand -InnerScript $inner) { Refresh-GameInfo }
})
$btnNagleOff.Add_Click({
    $info = Get-ActiveNetworkInfo
    if (-not $info -or -not $info.Guid) { return }
    $env:USNAGLEGUID = $info.Guid
    $inner = '$r = Set-NagleOptimized -Guid $env:USNAGLEGUID -Optimized $false; ' +
             '$m = if ($r) { "已恢复 TCP 默认参数。" } else { "操作失败（需要管理员权限）。" }; ' +
             '[System.Windows.Forms.MessageBox]::Show($m, "PC 助手", "OK", "Information")'
    if (Start-ElevatedCommand -InnerScript $inner) { Refresh-GameInfo }
})
$btnNetProc.Add_Click({
    $btnNetProc.Enabled = $false
    try {
        $rows = @(Get-NetConnSummary -Top 15)
        if ($rows.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('未检测到任何已建立的 TCP / UDP 连接。', '后台流量检测', 'OK', 'Information')
            return
        }
        $lines = @('后台联网活跃度 TOP（列 = 连接总数 · 进程名 · TCP连接 · UDP端点）：', '')
        foreach ($r in $rows) {
            $h = if ($r.Hint) { ('    ' + $r.Hint) } else { '' }
            $lines += ('{0,3}  {1}   TCP {2} · UDP {3}{4}' -f $r.Total, $r.Name, $r.Tcp, $r.Udp, $h)
        }
        $lines += ''
        $lines += '提示：连接数多不直接等于占带宽，但通常是下载器 / 网盘 / BT / 云同步 / 大量后台标签在活动。'
        $lines += '若发现下载器、网盘、BT 在后台偷传，结束它们即可缓解跳 ping。'
        [void][System.Windows.Forms.MessageBox]::Show(($lines -join [Environment]::NewLine), '后台流量检测', 'OK', 'Information')
    } finally { $btnNetProc.Enabled = $true }
})
$btnTrim.Add_Click({
    try {
        $lblMemResult.Text = '正在释放工作集内存…'
        $lblMemResult.ForeColor = $Corange
        $trim = Invoke-WorkingSetTrim
        $lblMemResult.Text = ('已释放 {0} MB 可用内存（{1} 个进程），可用 {2} GB → {3} GB。被释放的程序下次活动时会稍慢一瞬，属正常现象。' -f
            $trim.FreedMB, $trim.Trimmed, $trim.BeforeGB, $trim.AfterGB)
        $lblMemResult.ForeColor = $Cgreen
    } catch {
        $lblMemResult.Text = '内存释放失败: ' + $_.Exception.Message
        $lblMemResult.ForeColor = $Cred
    }
})
$btnStandby.Add_Click({
    $inner = '$m = Invoke-StandbyPurge; ' +
             '$t = if ($m.Ok) { "待机内存列表已清理，游戏可获得更连续的物理内存。" } else { "清理失败（NTSTATUS 0x{0:X8}）——需要以管理员身份运行本程序或确认 UAC 授权。" -f $m.Status }; ' +
             '[System.Windows.Forms.MessageBox]::Show($t, "PC 助手 · 待机内存", "OK", "Information")'
    if (Start-ElevatedCommand -InnerScript $inner) { $lblMemResult.Text = '已请求管理员清理待机内存（UAC 确认后执行）' }
})
$btnValorant.Add_Click({
    $rep = @()
    # ① 系统定时器分辨率 → 0.5ms（游戏加加 / TimerResolution 同款，显著降低输入到渲染延迟）
    try {
        $t = Set-GlobalTimerResolution -Enable
        $rep += ('① 定时器分辨率: ' + $(if ($t.Ok) { ('0.5ms（当前 {0}µs）' -f $t.CurrentUs) } else { ('请求失败 ' + $t.Status) }))
    } catch { $rep += ('① 定时器分辨率: 异常 ' + $_.Exception.Message) }
    # ② 关闭鼠标加速（HKCU，永久生效且可在「性能加速」页勾选还原）
    try { $rep += ('② 鼠标加速: ' + (Set-PerfItems -Ids @('mouseaccel'))) }
    catch { $rep += ('② 鼠标加速: 异常 ' + $_.Exception.Message) }
    # ③ 提升运行中的无畏契约进程为高优先级
    try { $rep += ('③ 进程优先级: ' + (Set-ValorantPriority)) }
    catch { $rep += ('③ 进程优先级: 异常 ' + $_.Exception.Message) }
    $rep += ''
    $rep += '提示：0.5ms 定时器在本程序运行期间保持，关闭 PC 助手后恢复系统默认。'
    Write-USActivity -Action '无畏契约专项优化'
    $lblValorant.ForeColor = $Cgreen
    $lblValorant.Text = '已执行：定时器 0.5ms · 鼠标加速关闭 · 进程优先级提升'
    [void][System.Windows.Forms.MessageBox]::Show(($rep -join [Environment]::NewLine), '无畏契约专项优化', 'OK', 'Information')
})
$btnRefreshMax.Add_Click({
    $d = Get-DisplayRefreshInfo
    if (-not $d) { [void][System.Windows.Forms.MessageBox]::Show('无法读取显示器信息。', 'PC 助手', 'OK', 'Error'); return }
    if (-not $script:RefreshBackup) { $script:RefreshBackup = $d.Current }
    if ($d.Max -le $d.Current) { [void][System.Windows.Forms.MessageBox]::Show(('当前已是最高刷新率（' + $d.Current + ' Hz）。'), 'PC 助手', 'OK', 'Information'); return }
    $r = [System.Windows.Forms.MessageBox]::Show(('把刷新率从 ' + $d.Current + ' Hz 切换到 ' + $d.Max + ' Hz？' + [Environment]::NewLine + '屏幕会黑一下；此设置重启后自动还原（安全）。'), '切换刷新率', 'YesNo', 'Question', 'Button2')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $res = Set-DisplayRefresh -Frequency $d.Max
    if ($res.Ok) {
        $lblRefreshInfo.Text = ('当前 {0} Hz    最高可达 {1} Hz    分辨率 {2} x {3}' -f $d.Max, $d.Max, $d.Width, $d.Height)
        $lblRefreshInfo.ForeColor = $Cgreen
        Write-USActivity -Action '切换刷新率' -Detail ([string]$d.Max + ' Hz')
    } else {
        [void][System.Windows.Forms.MessageBox]::Show('切换失败（' + $res.Msg + '）。', 'PC 助手', 'OK', 'Error')
    }
})
$btnRefreshRestore.Add_Click({
    if (-not $script:RefreshBackup) { [void][System.Windows.Forms.MessageBox]::Show('本次会话没有改过刷新率。', 'PC 助手', 'OK', 'Information'); return }
    $res = Set-DisplayRefresh -Frequency $script:RefreshBackup
    if ($res.Ok) { $lblRefreshInfo.ForeColor = $Cmuted; Refresh-GameInfo }
})
$btnProcRefresh.Add_Click({ Refresh-ProcList })
$btnProcKill.Add_Click({
    $it = $lvProc.SelectedItems | Select-Object -First 1
    if (-not $it) { [void][System.Windows.Forms.MessageBox]::Show('请先选择一个进程。', 'PC 助手', 'OK', 'Information'); return }
    $t = $it.Tag
    if ($t.IsProtected) { [void][System.Windows.Forms.MessageBox]::Show('该进程是系统关键进程，受保护不可结束。', 'PC 助手', 'OK', 'Warning'); return }
    $p = $t.Proc
    $r1 = [System.Windows.Forms.MessageBox]::Show(('确定结束进程「' + $p.ProcessName + '」（PID ' + $p.Id + '）？'), '结束进程', 'YesNo', 'Warning', 'Button2')
    if ($r1 -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $r2 = [System.Windows.Forms.MessageBox]::Show('再次确认：该进程将被强制结束，未保存的数据会丢失。继续？', '二次确认', 'YesNo', 'Warning', 'Button2')
    if ($r2 -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    try {
        Stop-Process -Id $p.Id -Force -ErrorAction Stop
        [void][System.Windows.Forms.MessageBox]::Show('进程已结束。', 'PC 助手', 'OK', 'Information')
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('结束失败（' + $_.Exception.Message + '）——系统级进程需要管理员权限。'), 'PC 助手', 'OK', 'Error')
    }
    Refresh-ProcList
})

# ---------------- UI 定时器（消费后台消息） ----------------
$timer = [System.Windows.Forms.Timer]::new()
$timer.Interval = 350
$timer.Add_Tick({
    try {
        # 忙碌看门狗：后台操作超过 15 分钟无回音（作业异常崩溃）→ 自动解锁界面
        if ($script:Busy -and $script:BusyStart -and (([DateTime]::Now - $script:BusyStart).TotalMinutes -gt 15)) {
            Set-Busy -On $false
            $lblJunkStatus.Text = '操作超时已自动解锁（后台任务可能仍在进行，稍后重试即可）'
            $lblJunkStatus.ForeColor = $Corange
        }
        # 电竞模式实时状态（约每 4 秒，仅当该页可见且不忙时；显示刷新率用缓存不重复枚举）
        if (-not $script:LiveTick) { $script:LiveTick = 0 }
        $script:LiveTick++
        if ($tabs.SelectedTab -eq $tabGame -and ($script:LiveTick % 12) -eq 0 -and -not $script:Busy) {
            try {
                $mm = Get-MemorySnapshot
                $lblMemLive.Text = ('内存负载 {0}%   可用 {1} / {2} GB   进程 {3} 个' -f $mm.LoadPct, $mm.AvailGB, $mm.TotalGB, $mm.ProcCount)
            } catch { }
            try {
                # 显示刷新率复用启动时算好的缓存，实时区不再重复枚举显示模式
                if (-not $script:DisplayInfo) { $script:DisplayInfo = Get-DisplayRefreshInfo }
                $dd = $script:DisplayInfo
                if ($dd) { $lblDispLive.Text = ('刷新率 {0} Hz（最高可达 {1} Hz）· {2} x {3}' -f $dd.Current, $dd.Max, $dd.Width, $dd.Height) }
            } catch { }
        }
        $msgs = [System.Collections.Generic.List[object]]::new()
        $msg = $null
        while ($script:MsgQueue.TryDequeue([ref]$msg)) { $msgs.Add($msg) }
        foreach ($m in $msgs) {
        switch ($m.kind) {
            'log' { }   # 本工具没有日志区，进度已在各状态标签展示
            'junk-scan' {
                if ($script:JunkScanPipe) { try { [void]$script:JunkScanPipe.EndInvoke($script:JunkScanHandle) } catch { }; try { $script:JunkScanPipe.Dispose() } catch { }; $script:JunkScanPipe = $null }
                $script:JunkScanResult = $m.data
                if (-not $script:JunkScanResult) { $script:JunkScanResult = @{} }
                Update-JunkRows
                Set-Busy -On $false
                $total = 0
                foreach ($k in @($script:JunkScanResult.Keys)) { $total += [double]$script:JunkScanResult[$k].Bytes }
                $lblJunkStatus.Text = ('扫描完成：共 {0} 垃圾' -f (Format-SizeText -Bytes $total))
                $lblJunkStatus.ForeColor = $Cgreen
            }
            'junk-clean' {
                if ($script:JunkCleanPipe) { try { [void]$script:JunkCleanPipe.EndInvoke($script:JunkCleanHandle) } catch { }; try { $script:JunkCleanPipe.Dispose() } catch { }; $script:JunkCleanPipe = $null }
                foreach ($id in @($m.ids)) {
                    if ($script:JunkScanResult -and $script:JunkScanResult.ContainsKey($id)) { $script:JunkScanResult[$id] = @{ Bytes = 0; Count = 0 } }
                }
                Update-JunkRows
                $skip = if ($m.skipped -gt 0) { '，按保护窗跳过新文件 ' + $m.skipped + ' 个' } else { '' }
                $lblJunkStatus.Text = ('清理完成，释放 {0}{1}；正在重新统计…' -f (Format-SizeText -Bytes ([double]$m.freed)), $skip)
                $lblJunkStatus.ForeColor = $Cgreen
                $lblCleanAudit.Text = ('审计日志: ' + $auditLog)
                Write-USActivity -Action '垃圾清理' -Detail ('释放 {0:N1} MB，按保护窗跳过新文件 {1} 个' -f ($m.freed / 1MB), $m.skipped)
                # 自动重新统计，让数字反映清理后的真实状态
                $pj2 = [powershell]::Create()
                [void]$pj2.AddScript(($junkScanBody.ToString())).AddArgument($script:MsgQueue).AddArgument((Get-SelectedJunkIds)).AddArgument([double]$script:JunkAge)
                $script:JunkScanHandle = $pj2.BeginInvoke(); $script:JunkScanPipe = $pj2
            }
            'force-done' {
                if ($script:ForcePipe) { try { [void]$script:ForcePipe.EndInvoke($script:ForceHandle) } catch { }; try { $script:ForcePipe.Dispose() } catch { }; $script:ForcePipe = $null }
                Set-Busy -On $false
                $lblForceStatus.Text = $m.msg
                $lblForceStatus.ForeColor = if ($m.ok) { $Cgreen } else { $Cred }
                Write-USActivity -Action '强制删除' -Detail $m.msg
                if (-not $m.ok) {
                    $a = [System.Windows.Forms.MessageBox]::Show(('删除失败：' + $m.msg + "`n`n以管理员身份重试吗？"), '强制删除', 'YesNo', 'Question')
                    if ($a -eq [System.Windows.Forms.DialogResult]::Yes) {
                        $env:USDEL = $m.path
                        $inner = '$r = Invoke-ForceDelete -TargetPath $env:USDEL; ' +
                                 '$mm = if ($r.Ok) { $r.Msg } else { "删除失败: " + $r.Msg }; ' +
                                 '[System.Windows.Forms.MessageBox]::Show($mm, "PC 助手 · 强制删除", "OK", "Information")'
                        if (Start-ElevatedCommand -InnerScript $inner) { $lblForceStatus.Text = '已请求管理员权限重试（请在 UAC 弹窗确认）' }
                    }
                }
            }
            'game-ping' {
                if ($script:PingPipe) { try { [void]$script:PingPipe.EndInvoke($script:PingHandle) } catch { }; try { $script:PingPipe.Dispose() } catch { }; $script:PingPipe = $null }
                Set-Busy -On $false
                $lblNetInfo.ForeColor = [System.Drawing.Color]::FromArgb(30,39,55)
                $lvNet.Items.Clear()
                foreach ($t in @($m.data)) {
                    $li = [System.Windows.Forms.ListViewItem]::new([string]$t.Target)
                    [void]$li.SubItems.Add($(if ($t.Avg -ge 0) { ([string]$t.Avg + ' ms') } else { '超时' }))
                    [void]$li.SubItems.Add($(if ($t.Min -ge 0) { ([string]$t.Min + ' ms') } else { '—' }))
                    [void]$li.SubItems.Add(('{0}/{1}' -f $t.Loss, $t.Sent))
                    if ($t.Avg -lt 0)     { $li.ForeColor = $Cred }
                    elseif ($t.Avg -lt 60) { $li.ForeColor = $Cgreen }
                    elseif ($t.Avg -lt 120) { $li.ForeColor = $Corange }
                    else { $li.ForeColor = $Cred }
                    [void]$lvNet.Items.Add($li)
                }
            }
            'dns-test' {
                if ($script:DnsPipe) { try { [void]$script:DnsPipe.EndInvoke($script:DnsHandle) } catch { }; try { $script:DnsPipe.Dispose() } catch { }; $script:DnsPipe = $null }
                Set-Busy -On $false
                $lblNetInfo.ForeColor = [System.Drawing.Color]::FromArgb(30,39,55)
                $all = @($m.data)
                $best = @($all | Where-Object { $_.AvgMs -ge 0 } | Select-Object -First 2)
                if ($all.Count -eq 0 -or $best.Count -eq 0) {
                    [void][System.Windows.Forms.MessageBox]::Show('公共 DNS 均不可达（可能被防火墙拦截），保持当前设置。', 'PC 助手', 'OK', 'Information')
                    return
                }
                $info = Get-ActiveNetworkInfo
                if (-not $info) { return }
                $script:DnsBackup = @(Get-CurrentDns -IfIndex $info.IfIndex)
                Write-USActivity -Action 'DNS 测速切换' -Detail ('最快 ' + $best[0].Server)
                $list = (@($all | ForEach-Object { $_.Server + ' ' + $(if ($_.AvgMs -ge 0) { ([string]$_.AvgMs + 'ms') } else { '超时' }) }) -join ' ｜ ')
                $r = [System.Windows.Forms.MessageBox]::Show(('测速结果：' + [Environment]::NewLine + $list + [Environment]::NewLine + [Environment]::NewLine +
                    ('切换到最快的 {0}（备用 {1}）？' -f $best[0].Server, $(if ($best.Count -gt 1) { $best[1].Server } else { '无' })) + [Environment]::NewLine +
                    ('当前 DNS（{0}）已备份，可随时用「还原 DNS」恢复。' -f $info.DNS)), '切换 DNS', 'YesNo', 'Question', 'Button2')
                if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
                $env:USDNSIF = [string]$info.IfIndex
                $env:USDNS1 = $best[0].Server
                $env:USDNS2 = if ($best.Count -gt 1) { $best[1].Server } else { '' }
                $inner = '$s = @($env:USDNS1); if ($env:USDNS2) { $s += $env:USDNS2 }; ' +
                         'Set-InterfaceDns -IfIndex ([int]$env:USDNSIF) -Servers $s; ' +
                         '[System.Windows.Forms.MessageBox]::Show(("DNS 已切换为: " + ($s -join ", ")), "PC 助手 · DNS", "OK", "Information")'
                if (Start-ElevatedCommand -InnerScript $inner) { $lblNetInfo.ForeColor = $Cgreen }
            }
        }
    }
    } catch { }
})

# ---------------- 主题收尾：GroupBox 配色 + 关键按钮分级配色 ----------------
foreach ($g in @($grpEsports, $grpNet, $grpMem, $grpRefresh, $grpProc, $grpPerf, $grpStartup, $grpFix, $grpForce)) {
    try {
        $g.BackColor = [System.Drawing.Color]::White
        $g.ForeColor = $T2.Text
    } catch { }
}
foreach ($pair in @(
    @($btnJunkClean, 'Success'), @($btnJunkAdmin, 'Ghost'), @($btnDism, 'Ghost'), @($btnOfficialClean, 'Ghost'),
    @($btnPresetQuick, 'Ghost'), @($btnPresetStd, 'Ghost'), @($btnPresetDeep, 'Ghost'),
    @($btnForceBrowse, 'Ghost'), @($btnForceDelete, 'Danger'), @($btnViewLog, 'Ghost'),
    @($btnEsportsOff, 'Ghost'), @($btnDnsTest, 'Success'), @($btnDnsRestore, 'Ghost'),
    @($btnNagleOn, 'Ghost'), @($btnNagleOff, 'Ghost'), @($btnNetProc, 'Ghost'),
    @($btnStandby, 'Ghost'), @($btnRefreshMax, 'Success'), @($btnRefreshRestore, 'Ghost'),
    @($btnProcKill, 'Danger'), @($btnProcRefresh, 'Ghost'),
    @($btnPerfRestore, 'Ghost'), @($btnPerfRefresh, 'Ghost'),
    @($btnStartupDisable, 'Ghost'), @($btnStartupRestore, 'Ghost'), @($btnStartupRefresh, 'Ghost'),
    @($btnFlushDns, 'Ghost'), @($btnRestartExplorer, 'Ghost'),
    @($btnFixSfc, 'Ghost'), @($btnFixDism, 'Ghost'), @($btnFixWu, 'Ghost'), @($btnFixNet, 'Ghost')
)) {
    try { Apply-FButtonStyle -Button $pair[0] -Kind $pair[1] } catch { }
}

# ---------------- 启动 ----------------
if ($SelfTest) {
    # 自检不进入消息循环（BeginInvoke 不会执行），需同步填充以输出真实列表计数
    Refresh-PerfRows
    Refresh-StartupRows
    Refresh-GameInfo
    Write-Host ("SELFTEST_OK tabs=3 junkRows={0} perfRows={1} startupRows={2} gameRows={3} version={4}" -f $lvJunk.Items.Count, $lvPerf.Items.Count, $lvStartup.Items.Count, $lvProc.Items.Count, (Get-UpdateScanVersion))
    return
}
# 关窗收尾：后台操作进行中先确认
$form.Add_FormClosing({
    param($s, $e)
    if ($script:Busy) {
        $r = [System.Windows.Forms.MessageBox]::Show('后台操作正在进行，现在退出可能中断。确定退出吗？', 'PC 助手', 'YesNo', 'Warning', 'Button2')
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { $e.Cancel = $true; return }
    }
    foreach ($p in @($script:JunkScanPipe, $script:JunkCleanPipe, $script:ForcePipe)) { if ($p) { try { $p.Stop() } catch { } } }
})

# 托盘（与更新管家同款）：最小化隐藏到托盘，双击 / 菜单恢复
$script:UseTray2 = $false
try {
    $icoPath2 = Join-Path $base 'PCTools.ico'
    if (Test-Path $icoPath2) {
        $script:TrayIcon = [System.Windows.Forms.NotifyIcon]::new()
        $script:TrayIcon.Icon = [System.Drawing.Icon]::new($icoPath2)
        $script:TrayIcon.Text = 'PC 助手 · 清理与性能加速'
        $tm2 = New-Object System.Windows.Forms.ContextMenuStrip
        $miOpen2 = $tm2.Items.Add('打开主界面')
        $miOpen2.Add_Click({ Show-GameWindow })
        [void]$tm2.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $miExit2 = $tm2.Items.Add('退出')
        $miExit2.Add_Click({ $form.Close() })
        $script:TrayIcon.ContextMenuStrip = $tm2
        $script:TrayIcon.Add_DoubleClick({ Show-GameWindow })
        $script:TrayIcon.Visible = $true
        $script:UseTray2 = $true
    }
} catch { $script:UseTray2 = $false }
function Show-GameWindow {
    $form.Show()
    $form.ShowInTaskbar = $true
    $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    $form.Activate()
}
$form.Add_Resize({
    $w = $form.ClientSize.Width; $h = $form.ClientSize.Height
    $titleBar.Size     = [System.Drawing.Size]::new($w, 56)
    $btnMin.Location   = [System.Drawing.Point]::new($w - 100, 10)
    $btnClose.Location = [System.Drawing.Point]::new($w - 58, 10)
    $nav.Size          = [System.Drawing.Size]::new(210, [Math]::Max(240, $h - 56))
    $tabs.Location     = [System.Drawing.Point]::new(210, 56)
    $tabs.Size         = [System.Drawing.Size]::new([Math]::Max(320, $w - 210), [Math]::Max(240, $h - 56))
    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized -and $script:UseTray2) {
        $form.Hide()
        $form.ShowInTaskbar = $false
    }
})
Set-PCTab -Tag 'clean'   # 初始选中第一页，点亮左侧导航高亮

# 首次启动静默创建桌面快捷方式（失败不影响使用）
try { New-UpdateScanDesktopShortcut -BaseDir $base -ShortcutName 'PC助手' -VbsName 'PCTools.vbs' -Description 'PC 助手 · 垃圾清理与性能加速（UpdateScan 系列）' -IconName 'PCTools.ico' | Out-Null } catch { }

$form.Add_Shown({
    $form.Activate()
    # 先让窗口画出首帧，再把较重的初始化（网卡/显示/性能项/启动项/进程列表）排到消息循环之后执行，
    # 避免启动时同步跑 CIM 查询 + 全进程枚举导致的数秒白屏等待
    $form.BeginInvoke([System.Windows.Forms.MethodInvoker]{
        Refresh-PerfRows
        Refresh-StartupRows
        Refresh-GameInfo
    })
})
$timer.Start()
[System.Windows.Forms.Application]::Run($form)
$timer.Dispose()
if ($script:TrayIcon) { try { $script:TrayIcon.Visible = $false; $script:TrayIcon.Dispose() } catch { } }
foreach ($p in @($script:JunkScanPipe, $script:JunkCleanPipe, $script:ForcePipe)) {
    if ($p) { try { $p.Dispose() } catch { } }
}