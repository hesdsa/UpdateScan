#Requires -Version 5.1
# UpdateScan 子模块 5/5：可视化单文件 HTML 体检审计报告与装机软件束（Software Bundle）导出引擎

function ConvertTo-USHtmlSafe {
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function ConvertTo-USSafeHref {
    param([AllowNull()][string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    $u = $Url.Trim()
    if ($u -match '^(?i)(https?://|ms-windows-store://)') {
        return [System.Net.WebUtility]::HtmlEncode($u)
    }
    return ''
}

function Export-USHtmlReport {
    <# 生成零外部依赖、支持深浅主题与 A4 打印 PDF 的单文件 HTML 软件与更新体检报告 #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OutputPath,
        [string]$ReportDir = '',
        [string]$ReportRoot = (Join-Path $env:USERPROFILE 'UpdateScan'),
        [string[]]$ExcludeTokens = @(),
        [object[]]$AppUpdates = $null,
        [object[]]$CoverageRows = $null,
        [object[]]$EngineeringSuites = $null,
        [object]$HardwareProfile = $null,
        [int]$InstalledTotal = -1,
        [int]$DriverTotal = -1
    )

    if (-not $ReportDir -and (Test-Path -LiteralPath $ReportRoot -PathType Container)) {
        $latest = Get-ChildItem -LiteralPath $ReportRoot -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}_\d{6}$' } |
            Sort-Object Name -Descending |
            Select-Object -First 1
        if ($latest) { $ReportDir = $latest.FullName }
    }

    if ($null -eq $AppUpdates) {
        $updCsv = if ($ReportDir) { Join-Path $ReportDir 'AppUpdates.csv' } else { '' }
        $AppUpdates = if ($updCsv -and (Test-Path -LiteralPath $updCsv)) { @(Import-Csv -LiteralPath $updCsv -Encoding UTF8) } else { @() }
    }
    if ($null -eq $CoverageRows) {
        $covCsv = if ($ReportDir) { Join-Path $ReportDir 'PublisherCoverage.csv' } else { '' }
        $CoverageRows = if ($covCsv -and (Test-Path -LiteralPath $covCsv)) { @(Import-Csv -LiteralPath $covCsv -Encoding UTF8) } else { @() }
    }
    if ($InstalledTotal -lt 0) {
        $swCsv = if ($ReportDir) { Join-Path $ReportDir 'Software.csv' } else { '' }
        $InstalledTotal = if ($swCsv -and (Test-Path -LiteralPath $swCsv)) { @(Import-Csv -LiteralPath $swCsv -Encoding UTF8).Count } else { 0 }
    }
    if ($DriverTotal -lt 0) {
        $drvCsv = if ($ReportDir) { Join-Path $ReportDir 'Drivers.csv' } else { '' }
        if (-not ($drvCsv -and (Test-Path -LiteralPath $drvCsv)) -and (Test-Path -LiteralPath $ReportRoot -PathType Container)) {
            foreach ($d in @(Get-ChildItem -LiteralPath $ReportRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}_\d{6}$' } | Sort-Object Name -Descending)) {
                $cand = Join-Path $d.FullName 'Drivers.csv'
                if (Test-Path -LiteralPath $cand) { $drvCsv = $cand; break }
            }
        }
        $DriverTotal = if ($drvCsv -and (Test-Path -LiteralPath $drvCsv)) { @(Import-Csv -LiteralPath $drvCsv -Encoding UTF8).Count } else { 0 }
    }

    if (-not $ExcludeTokens -or $ExcludeTokens.Count -eq 0) {
        $cfgScript = Join-Path $script:USSharedRoot 'Config.ps1'
        if (Test-Path -LiteralPath $cfgScript) {
            . $cfgScript
            $ExcludeTokens = @(Get-ExcludeTokens -Config (Read-UpdateScanConfig -BaseDir $script:USSharedRoot))
        }
    }

    if ($null -eq $EngineeringSuites) {
        try {
            $EngineeringSuites = @(Find-USSensitiveEngineeringSoftware -ExcludeTokens $ExcludeTokens)
        } catch {
            $EngineeringSuites = @()
        }
    }

    if ($null -eq $HardwareProfile) {
        try {
            if (Get-Command Get-USSystemProfile -ErrorAction SilentlyContinue) {
                $HardwareProfile = Get-USSystemProfile -SkipDrivers
            }
        } catch {
            $HardwareProfile = $null
        }
    }
    $hwCardHtml = ''
    if ($HardwareProfile) {
        $hwModel = ConvertTo-USHtmlSafe (('{0} {1}（{2}）' -f $HardwareProfile.Manufacturer, $HardwareProfile.Model, $HardwareProfile.FormFactor).Trim())
        $hwOs    = ConvertTo-USHtmlSafe (('{0} Build {1}' -f $HardwareProfile.Os, $HardwareProfile.Build).Trim())
        $hwCpu   = ConvertTo-USHtmlSafe (('{0}（{1} 核 {2} 线程）' -f $HardwareProfile.Cpu, $HardwareProfile.Cores, $HardwareProfile.Threads).Trim())
        $hwGpu   = ConvertTo-USHtmlSafe ([string]$HardwareProfile.Gpu)
        $hwMem   = ConvertTo-USHtmlSafe ([string]$HardwareProfile.MemoryGB)
        $hwDisks = ConvertTo-USHtmlSafe ((@($HardwareProfile.Disks) -join '；'))
        $hwOem   = ConvertTo-USHtmlSafe ([string]$HardwareProfile.OemTool)
        $hwOemHref = ConvertTo-USSafeHref ([string]$HardwareProfile.OemUrl)
        $hwOemCell = if ($hwOemHref) { '<a href="' + $hwOemHref + '" target="_blank" rel="noopener noreferrer">' + $hwOem + '</a>' } else { $hwOem }
        $hwCardHtml = @"
  <div class="card">
    <h2>本机硬件配置与原厂驱动渠道</h2>
    <div style="font-size:13px;line-height:1.8;">
      <strong>整机设备：</strong>$hwModel &nbsp;|&nbsp; <strong>操作系统：</strong>$hwOs<br/>
      <strong>处理器：</strong>$hwCpu &nbsp;|&nbsp; <strong>内存：</strong>$hwMem GB &nbsp;|&nbsp; <strong>显卡：</strong>$hwGpu<br/>
      <strong>磁盘：</strong>$(if ($hwDisks) { $hwDisks } else { '—' }) &nbsp;|&nbsp; <strong>整机官方更新渠道：</strong>$hwOemCell
    </div>
  </div>
"@
    }

    $autoUpdCount = @($AppUpdates | Where-Object { $_.Excluded -ne '是' -and $_.Action -in @('自动升级','自动安装','商店更新') }).Count
    $manualUpdCount = @($AppUpdates | Where-Object { $_.Excluded -ne '是' -and $_.Action -notin @('自动升级','自动安装','商店更新') }).Count
    $excludedUpdCount = @($AppUpdates | Where-Object { $_.Excluded -eq '是' }).Count
    $verifiedCovCount = @($CoverageRows | Where-Object { $_.Status -eq '已核实' }).Count
    $unmanagedCovCount = @($CoverageRows | Where-Object { $_.Status -eq '未纳管' }).Count

    $verStr = ConvertTo-USHtmlSafe (Get-UpdateScanVersion)
    $hostStr = ConvertTo-USHtmlSafe ([string]$env:COMPUTERNAME)
    $timeStr = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    $tokensHtml = if ($ExcludeTokens.Count -gt 0) {
        ($ExcludeTokens | ForEach-Object { '<span class="tag tag-lock">' + (ConvertTo-USHtmlSafe $_) + '</span>' }) -join ' '
    } else {
        '<span class="muted">未配置关键词</span>'
    }

    $engRowsHtml = New-Object System.Text.StringBuilder
    if ($EngineeringSuites.Count -gt 0) {
        foreach ($es in $EngineeringSuites) {
            $badge = if ($es.AlreadyProtected) { '<span class="badge badge-ok">已加锁保护</span>' } else { '<span class="badge badge-warn">未加锁（建议词: ' + (ConvertTo-USHtmlSafe $es.RecommendedToken) + '）</span>' }
            [void]$engRowsHtml.AppendLine(('<tr><td><strong>{0}</strong></td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td></tr>' -f
                (ConvertTo-USHtmlSafe $es.Suite),
                (ConvertTo-USHtmlSafe $es.Category),
                (ConvertTo-USHtmlSafe $es.SampleApp),
                [int]$es.MatchedCount,
                $badge))
        }
    } else {
        [void]$engRowsHtml.AppendLine('<tr><td colspan="5" class="muted">本机未检出常见许可证敏感型工业/科研套件。</td></tr>')
    }

    $updRowsHtml = New-Object System.Text.StringBuilder
    if ($AppUpdates.Count -gt 0) {
        foreach ($u in $AppUpdates) {
            $isExcl = ([string]$u.Excluded -eq '是')
            $act = [string]$u.Action
            $badgeCls = if ($isExcl) { 'badge-muted' }
                        elseif ($act -in @('自动升级','自动安装','商店更新')) { 'badge-ok' }
                        else { 'badge-warn' }
            $actText = if ($isExcl) { '已排除保护' } else { $act }
            $avail = if (-not [string]::IsNullOrWhiteSpace([string]$u.AvailableVersion)) { [string]$u.AvailableVersion }
                     elseif (-not [string]::IsNullOrWhiteSpace([string]$u.CatalogVersion)) { ([string]$u.CatalogVersion + ' (目录)') }
                     else { '—' }
            $safeHref = ConvertTo-USSafeHref ([string]$u.Url)
            $nameCell = ConvertTo-USHtmlSafe ([string]$u.Name)
            if ($safeHref) {
                $nameCell = ('<a href="{0}" target="_blank" rel="noopener noreferrer">{1}</a>' -f $safeHref, $nameCell)
            }
            [void]$updRowsHtml.AppendLine(('<tr><td>{0}</td><td class="mono">{1}</td><td class="mono">{2}</td><td>{3}</td><td><span class="badge {4}">{5}</span></td><td class="note">{6}</td></tr>' -f
                $nameCell,
                (ConvertTo-USHtmlSafe ([string]$u.CurrentVersion).Trim()),
                (ConvertTo-USHtmlSafe $avail.Trim()),
                (ConvertTo-USHtmlSafe ([string]$u.Source)),
                $badgeCls,
                (ConvertTo-USHtmlSafe $actText),
                (ConvertTo-USHtmlSafe ([string]$u.Note))))
        }
    } else {
        [void]$updRowsHtml.AppendLine('<tr><td colspan="6" class="muted">全部应用均为最新状态，无待处理更新。</td></tr>')
    }

    $covPillsHtml = New-Object System.Text.StringBuilder
    if ($CoverageRows.Count -gt 0) {
        foreach ($g in @($CoverageRows | Group-Object Status | Sort-Object Count -Descending)) {
            [void]$covPillsHtml.Append(('<span class="pill"><strong>{0}</strong> · {1}</span>' -f (ConvertTo-USHtmlSafe $g.Name), $g.Count))
        }
    } else {
        [void]$covPillsHtml.Append('<span class="muted">暂无官网覆盖明细</span>')
    }

    $histRowsHtml = New-Object System.Text.StringBuilder
    $histCsv = Join-Path $ReportRoot 'history.csv'
    if (Test-Path -LiteralPath $histCsv) {
        foreach ($h in @(Import-Csv -LiteralPath $histCsv -Encoding UTF8 | Select-Object -Last 10)) {
            [void]$histRowsHtml.AppendLine(('<tr><td class="mono">{0}</td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td><td>{5}s</td></tr>' -f
                (ConvertTo-USHtmlSafe $h.'时间'),
                (ConvertTo-USHtmlSafe $h.'已装软件'),
                (ConvertTo-USHtmlSafe $h.'待升应用'),
                (ConvertTo-USHtmlSafe $h.'排除'),
                (ConvertTo-USHtmlSafe $h.'Win更新'),
                (ConvertTo-USHtmlSafe $h.'耗时秒')))
        }
    }

    $html = @"
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>UpdateScan 软件与环境体检报告 - $hostStr</title>
<style>
:root { --bg:#f4f6f9; --card:#ffffff; --text:#1e293b; --muted:#64748b; --border:#e2e8f0; --accent:#2563eb; --ok-bg:#dcfce7; --ok-fg:#166534; --warn-bg:#fef3c7; --warn-fg:#92400e; --mut-bg:#f1f5f9; --mut-fg:#475569; }
@media (prefers-color-scheme: dark) {
  :root { --bg:#0f172a; --card:#1e293b; --text:#f1f5f9; --muted:#94a3b8; --border:#334155; --accent:#60a5fa; --ok-bg:#064e3b; --ok-fg:#a7f3d0; --warn-bg:#78350f; --warn-fg:#fde68a; --mut-bg:#334155; --mut-fg:#cbd5e1; }
}
@media print {
  :root { --bg:#ffffff; --card:#ffffff; --text:#000000; --muted:#475569; --border:#cbd5e1; }
  body { padding:0 !important; }
  .no-print { display:none !important; }
}
* { box-sizing:border-box; }
body { margin:0; padding:24px; font-family:"Segoe UI","Microsoft YaHei UI",system-ui,sans-serif; background:var(--bg); color:var(--text); line-height:1.5; }
.wrap { max-width:1160px; margin:0 auto; }
.header { display:flex; justify-content:space-between; align-items:flex-end; flex-wrap:wrap; gap:12px; margin-bottom:20px; }
.header h1 { margin:0; font-size:22px; }
.sub { color:var(--muted); font-size:13px; }
.btn-print { padding:7px 14px; border-radius:6px; border:1px solid var(--border); background:var(--card); color:var(--text); cursor:pointer; font-size:13px; }
.grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(170px,1fr)); gap:12px; margin-bottom:18px; }
.kpi { background:var(--card); border:1px solid var(--border); border-radius:10px; padding:14px 16px; }
.kpi .num { font-size:26px; font-weight:700; margin-top:4px; }
.kpi .lbl { font-size:12px; color:var(--muted); }
.card { background:var(--card); border:1px solid var(--border); border-radius:10px; padding:16px 18px; margin-bottom:16px; }
.card h2 { margin:0 0 12px 0; font-size:16px; }
table { width:100%; border-collapse:collapse; font-size:13px; }
th, td { text-align:left; padding:9px 10px; border-bottom:1px solid var(--border); vertical-align:top; }
th { color:var(--muted); font-weight:600; font-size:12px; }
.mono { font-family:Consolas,"Cascadia Mono",monospace; white-space:nowrap; }
.note { color:var(--muted); font-size:12px; max-width:340px; }
.muted { color:var(--muted); }
a { color:var(--accent); text-decoration:none; }
a:hover { text-decoration:underline; }
.badge { display:inline-block; padding:2px 8px; border-radius:999px; font-size:12px; font-weight:600; white-space:nowrap; }
.badge-ok { background:var(--ok-bg); color:var(--ok-fg); }
.badge-warn { background:var(--warn-bg); color:var(--warn-fg); }
.badge-muted { background:var(--mut-bg); color:var(--mut-fg); }
.tag { display:inline-block; padding:2px 8px; border-radius:5px; font-size:12px; font-family:Consolas,monospace; background:var(--mut-bg); color:var(--text); border:1px solid var(--border); margin:2px; }
.pill { display:inline-block; padding:4px 10px; border-radius:6px; background:var(--mut-bg); font-size:12px; margin:3px 6px 3px 0; }
</style>
</head>
<body>
<div class="wrap">
  <div class="header">
    <div>
      <h1>UpdateScan 软件资产与更新体检报告</h1>
      <div class="sub">主机: $hostStr &nbsp;|&nbsp; 引擎版本: v$verStr &nbsp;|&nbsp; 生成时间: $timeStr</div>
    </div>
    <button class="btn-print no-print" onclick="window.print()">打印 / 导出 PDF</button>
  </div>

  <div class="grid">
    <div class="kpi"><div class="lbl">已安装软件总数</div><div class="num">$InstalledTotal</div></div>
    <div class="kpi"><div class="lbl">可自动安全升级</div><div class="num">$autoUpdCount</div></div>
    <div class="kpi"><div class="lbl">等待渠道 / 需确认</div><div class="num">$manualUpdCount</div></div>
    <div class="kpi"><div class="lbl">保护锁已排除</div><div class="num">$excludedUpdCount</div></div>
    <div class="kpi"><div class="lbl">官网实时核实 / 未纳管</div><div class="num">$verifiedCovCount / $unmanagedCovCount</div></div>
    <div class="kpi"><div class="lbl">活动驱动条目</div><div class="num">$DriverTotal</div></div>
  </div>

$hwCardHtml
  <div class="card">
    <h2>工业与科研软件保护锁审计</h2>
    <div style="margin-bottom:10px;font-size:13px;">当前生效排除词：$tokensHtml</div>
    <table>
      <thead><tr><th>专业套件</th><th>领域分类</th><th>本机代表组件</th><th>命中组件数</th><th>保护状态</th></tr></thead>
      <tbody>$($engRowsHtml.ToString())</tbody>
    </table>
  </div>

  <div class="card">
    <h2>待处理更新与双源核实明细（共 $($AppUpdates.Count) 项）</h2>
    <table>
      <thead><tr><th>软件名称</th><th>当前版本</th><th>目标版本</th><th>渠道来源</th><th>动作状态</th><th>核实说明</th></tr></thead>
      <tbody>$($updRowsHtml.ToString())</tbody>
    </table>
  </div>

  <div class="card">
    <h2>官网实时版本源覆盖分布</h2>
    <div>$($covPillsHtml.ToString())</div>
  </div>

  <div class="card">
    <h2>最近扫描历史趋势</h2>
    <table>
      <thead><tr><th>扫描时间</th><th>已装软件</th><th>待升应用</th><th>排除保护</th><th>Windows 更新</th><th>扫描耗时</th></tr></thead>
      <tbody>$($histRowsHtml.ToString())</tbody>
    </table>
  </div>
</div>
</body>
</html>
"@

    $parentDir = Split-Path -Parent $OutputPath
    if ($parentDir -and -not (Test-Path -LiteralPath $parentDir)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($OutputPath, $html, (New-Object System.Text.UTF8Encoding($true)))
    return $OutputPath
}

function Export-USSoftwareBundle {
    <# 导出本机装机软件束：生成 SoftwareBundle.json + 标准 WingetImport.json + 一键恢复脚本 Restore-Bundle.ps1 #>
    [CmdletBinding()]
    param(
        [string]$OutputDirectory = (Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') ('Bundle_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))),
        [object[]]$Installed = $null,
        [string]$DbPath = '',
        [string[]]$ExcludeTokens = @()
    )

    if (-not $DbPath) { $DbPath = Join-Path $script:USSharedRoot 'appdb.json' }
    if ($null -eq $Installed) { $Installed = @(Get-USInstalledSoftware -IncludePathTools) }
    if (-not $ExcludeTokens -or $ExcludeTokens.Count -eq 0) {
        $cfgScript = Join-Path $script:USSharedRoot 'Config.ps1'
        if (Test-Path -LiteralPath $cfgScript) {
            . $cfgScript
            $ExcludeTokens = @(Get-ExcludeTokens -Config (Read-UpdateScanConfig -BaseDir $script:USSharedRoot))
        }
    }

    $dbApps = @()
    if (Test-Path -LiteralPath $DbPath) {
        try { $dbApps = @((Get-Content -LiteralPath $DbPath -Raw -Encoding UTF8 | ConvertFrom-Json).Apps) } catch { }
    }

    $nameToDb = @{}
    foreach ($a in $dbApps) {
        foreach ($m in (@($a.Name) + @($a.Match) | Where-Object { $_ })) {
            $k = Get-USUpdateNameKey ([string]$m)
            if ($k -and -not $nameToDb.ContainsKey($k)) { $nameToDb[$k] = $a }
        }
    }

    $autoPackages = [ordered]@{}
    $protectedApps = New-Object System.Collections.Generic.List[object]
    $manualApps = [ordered]@{}

    foreach ($item in $Installed) {
        if ($item.USSource -eq 'Microsoft Store' -or $item.USKind -in @('系统组件','组件目录','第三方安装包')) { continue }
        $disp = ([string]$item.DisplayName).Trim()
        if (-not $disp) { continue }
        $cleanName = ($disp -replace '\s+v?\d+(?:\.\d+)+.*$','').Trim()
        $nKey = Get-USUpdateNameKey $cleanName
        $dbMatch = if ($nKey -and $nameToDb.ContainsKey($nKey)) { $nameToDb[$nKey] } else { $null }

        $wingetId = ''
        $pkgField = ([string]$item.USPackageName).Trim()
        if ($pkgField -match '^[A-Za-z0-9][A-Za-z0-9_.-]*\.[A-Za-z0-9_.-]+$' -and $pkgField -notlike 'ARP\*') {
            $wingetId = $pkgField
        } elseif ($dbMatch) {
            if ($dbMatch.WingetId) { $wingetId = [string]$dbMatch.WingetId }
            elseif ($dbMatch.Api -and $dbMatch.Api.Kind -eq 'Winget' -and $dbMatch.Api.Id) { $wingetId = [string]$dbMatch.Api.Id }
        }

        $isProtected = Test-UpdateScanExcluded -Name $disp -Id $wingetId -Tokens $ExcludeTokens
        if ($isProtected) {
            $protectedApps.Add([pscustomobject]@{
                Name      = $disp
                Version   = ([string]$item.DisplayVersion).Trim()
                Publisher = ([string]$item.Publisher).Trim()
                WingetId  = $wingetId
                Note      = '许可证/版本敏感型工程软件：仅记录资产台账，重装恢复时需按原厂许可证手工部署'
            })
            continue
        }

        if ($wingetId) {
            if (-not $autoPackages.Contains($wingetId)) {
                $autoPackages[$wingetId] = [pscustomobject]@{
                    Name     = $(if ($dbMatch -and $dbMatch.Name) { [string]$dbMatch.Name } else { $disp })
                    WingetId = $wingetId
                    Version  = ([string]$item.DisplayVersion).Trim()
                }
            }
        } elseif ($dbMatch -and $dbMatch.Download) {
            $mKey = [string]$dbMatch.Name
            if (-not $manualApps.Contains($mKey)) {
                $manualApps[$mKey] = [pscustomobject]@{
                    Name        = $mKey
                    Version     = ([string]$item.DisplayVersion).Trim()
                    DownloadUrl = [string]$dbMatch.Download
                }
            }
        }
    }

    if (-not (Test-Path -LiteralPath $OutputDirectory)) {
        New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
    }

    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    $bundlePath = Join-Path $OutputDirectory 'SoftwareBundle.json'
    $wingetImportPath = Join-Path $OutputDirectory 'WingetImport.json'
    $restoreScriptPath = Join-Path $OutputDirectory 'Restore-Bundle.ps1'

    $autoArr = @($autoPackages.Values)
    $protArr = $protectedApps.ToArray()
    $manArr  = @($manualApps.Values)

    $bundleObj = [ordered]@{
        SchemaVersion        = 1
        UpdateScanVersion    = (Get-UpdateScanVersion)
        ExportedAt           = (Get-Date -Format 'o')
        SourceComputer       = [string]$env:COMPUTERNAME
        ExcludedKeywords     = @($ExcludeTokens)
        Counts               = [ordered]@{
            AutoRestorable       = $autoArr.Count
            ProtectedEngineering = $protArr.Count
            OfficialManualLinks  = $manArr.Count
        }
        AutoRestorableApps   = $autoArr
        ProtectedEngineering = $protArr
        OfficialManualLinks  = $manArr
    }
    [System.IO.File]::WriteAllText($bundlePath, ($bundleObj | ConvertTo-Json -Depth 6), $utf8NoBom)

    $wingetImportObj = [ordered]@{
        '$schema'    = 'https://aka.ms/winget-packages.schema.2.0.json'
        CreationDate = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fff-00:00')
        Sources      = @(
            [ordered]@{
                Packages      = @($autoArr | ForEach-Object { [ordered]@{ PackageIdentifier = $_.WingetId } })
                SourceDetails = [ordered]@{
                    Argument   = 'https://cdn.winget.microsoft.com/cache'
                    Identifier = 'Microsoft.Winget.Source_8wekyb3d8bbwe'
                    Name       = 'winget'
                    Type       = 'Microsoft.PreIndexed.Package'
                }
            }
        )
    }
    [System.IO.File]::WriteAllText($wingetImportPath, ($wingetImportObj | ConvertTo-Json -Depth 7), $utf8NoBom)

    $restoreLines = @(
        '#Requires -Version 5.1',
        '<#',
        '.SYNOPSIS',
        '    UpdateScan 装机软件束一键恢复脚本（仅恢复非保护锁应用，绝不自动覆盖专业工程/科研软件）。',
        '#>',
        '[CmdletBinding()]',
        'param([switch]$WhatIfOnly)',
        '$ErrorActionPreference = ''Continue''',
        '$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }',
        '$bundle = Get-Content -LiteralPath (Join-Path $here ''SoftwareBundle.json'') -Raw -Encoding UTF8 | ConvertFrom-Json',
        'Write-Host ("=== UpdateScan 装机软件束恢复（来源主机: {0}） ===" -f $bundle.SourceComputer) -ForegroundColor Cyan',
        'Write-Host ("可自动安装: {0} 款 | 已跳过保护工程软件: {1} 款 | 附官网直达链接: {2} 款" -f $bundle.Counts.AutoRestorable, $bundle.Counts.ProtectedEngineering, $bundle.Counts.OfficialManualLinks)',
        '$idx = 0',
        'foreach ($pkg in @($bundle.AutoRestorableApps)) {',
        '    $idx++',
        '    Write-Host ("[{0}/{1}] {2} ({3})" -f $idx, $bundle.Counts.AutoRestorable, $pkg.Name, $pkg.WingetId) -ForegroundColor Green',
        '    if (-not $WhatIfOnly) {',
        '        & winget.exe install --id $pkg.WingetId --exact --accept-package-agreements --accept-source-agreements --disable-interactivity',
        '    }',
        '}',
        'if (@($bundle.ProtectedEngineering).Count -gt 0) {',
        '    Write-Host "`n[保护锁提示] 以下专业工程/科研软件已按安全策略跳过，请按原厂许可证手动安装：" -ForegroundColor Yellow',
        '    @($bundle.ProtectedEngineering) | ForEach-Object { Write-Host ("  - {0} ({1})" -f $_.Name, $_.Version) }',
        '}',
        'if (@($bundle.OfficialManualLinks).Count -gt 0) {',
        '    Write-Host "`n[官网下载清单] 以下无 WinGet 包的软件可通过原厂官网下载：" -ForegroundColor Cyan',
        '    @($bundle.OfficialManualLinks) | ForEach-Object { Write-Host ("  - {0}: {1}" -f $_.Name, $_.DownloadUrl) }',
        '}'
    )
    [System.IO.File]::WriteAllText($restoreScriptPath, (($restoreLines -join "`r`n") + "`r`n"), $utf8Bom)

    return [pscustomobject]@{
        OutputDirectory   = $OutputDirectory
        BundlePath        = $bundlePath
        WingetImportPath  = $wingetImportPath
        RestoreScriptPath = $restoreScriptPath
        AutoCount         = $autoArr.Count
        ProtectedCount    = $protArr.Count
        ManualCount       = $manArr.Count
    }
}

function Merge-USFleetReports {
    <# 商业实验室/企业版能力：汇总多台 Windows / macOS / Linux 节点的 ScanReport.json，生成跨系统资产与保护锁合规看板 #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InputDirectory,
        [Parameter(Mandatory)][string]$OutputHtmlPath
    )

    $nodes = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath $InputDirectory -PathType Container) {
        foreach ($jf in @(Get-ChildItem -LiteralPath $InputDirectory -Filter '*.json' -File -Recurse -ErrorAction SilentlyContinue)) {
            if ($jf.Name -in @('FleetSummary.json','WingetImport.json','SoftwareBundle.json','appdb.json')) { continue }
            try {
                $obj = Get-Content -LiteralPath $jf.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($obj -and $obj.SchemaVersion -eq 1 -and $obj.ComputerName -and $obj.Counts) {
                    $nodes.Add($obj)
                }
            } catch { }
        }
    }

    $osCounts = [ordered]@{ Windows = 0; macOS = 0; Linux = 0 }
    $totalReadyUpdates = 0
    $unlockedHosts = New-Object System.Collections.Generic.List[string]
    $rowsSb = New-Object System.Text.StringBuilder

    foreach ($n in $nodes) {
        $hostName = [string]$n.ComputerName
        $platRaw = ([string]$n.Platform + ' ' + [string]$n.OSRelease).ToLowerInvariant()
        $osLabel = if ($platRaw -match 'darwin|macos|mac') { 'macOS' }
                   elseif ($platRaw -match 'linux|ubuntu|debian|fedora|arch') { 'Linux' }
                   else { 'Windows' }
        $osCounts[$osLabel] = [int]$osCounts[$osLabel] + 1

        $c = $n.Counts
        $readyCnt = [int]$c.AutoUpgradable + $(if ($c.PSObject.Properties['DirectInstall']) { [int]$c.DirectInstall } else { 0 })
        $manCnt   = [int]$c.ManualOrConfirm
        $exclCnt  = [int]$c.Excluded
        $unprot   = if ($c.PSObject.Properties['EngineeringSuitesUnprotected']) { [int]$c.EngineeringSuitesUnprotected }
                    elseif ($n.PSObject.Properties['EngineeringSuites']) { @($n.EngineeringSuites | Where-Object { -not $_.AlreadyProtected }).Count }
                    else { 0 }

        $totalReadyUpdates += $readyCnt
        if ($unprot -gt 0) { $unlockedHosts.Add($hostName) }

        $badge = if ($unprot -gt 0) { '<span class="badge badge-warn">' + $unprot + ' 款工程软件未加锁</span>' }
                 elseif ($readyCnt -eq 0) { '<span class="badge badge-ok">合规最新</span>' }
                 else { '<span class="badge badge-warn">' + $readyCnt + ' 项待更新</span>' }

        [void]$rowsSb.AppendLine(('<tr><td><strong>{0}</strong></td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td><td>{5}</td><td class="mono">{6}</td><td>{7}</td></tr>' -f
            (ConvertTo-USHtmlSafe $hostName),
            (ConvertTo-USHtmlSafe $osLabel),
            [int]$c.InstalledTotal,
            $readyCnt,
            $manCnt,
            $exclCnt,
            (ConvertTo-USHtmlSafe ([string]$n.Timestamp)),
            $badge))
    }

    if ($nodes.Count -eq 0) {
        [void]$rowsSb.AppendLine('<tr><td colspan="8" class="muted">目录中尚未发现任何节点的 ScanReport.json 报告。</td></tr>')
    }

    $outDir = Split-Path -Parent $OutputHtmlPath
    if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
    $summaryPath = Join-Path $(if ($outDir) { $outDir } else { '.' }) 'FleetSummary.json'
    $summaryObj = [ordered]@{
        SchemaVersion                   = 1
        GeneratedAt                     = (Get-Date -Format 'o')
        TotalNodes                      = $nodes.Count
        OSBreakdown                     = $osCounts
        TotalAutoUpgradableAcrossFleet  = $totalReadyUpdates
        UnlockedEngineeringHosts        = $unlockedHosts.ToArray()
    }
    [System.IO.File]::WriteAllText($summaryPath, ($summaryObj | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))

    $fleetHtml = @"
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<title>UpdateScan 跨平台多机资产与保护锁合规看板</title>
<style>
:root{--bg:#f4f6f9;--card:#fff;--fg:#1e293b;--muted:#64748b;--bd:#e2e8f0;--ok-bg:#dcfce7;--ok-fg:#166534;--wn-bg:#fef3c7;--wn-fg:#92400e}
@media(prefers-color-scheme:dark){:root{--bg:#0f172a;--card:#1e293b;--fg:#f1f5f9;--muted:#94a3b8;--bd:#334155;--ok-bg:#064e3b;--ok-fg:#a7f3d0;--wn-bg:#78350f;--wn-fg:#fde68a}}
*{box-sizing:border-box}body{margin:0;padding:24px;font-family:"Segoe UI","Microsoft YaHei UI",sans-serif;background:var(--bg);color:var(--fg)}
.wrap{max-width:1160px;margin:0 auto}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:12px;margin:16px 0}
.kpi,.card{background:var(--card);border:1px solid var(--bd);border-radius:10px;padding:16px}.kpi .n{font-size:26px;font-weight:700;margin-top:4px}.kpi .l{font-size:12px;color:var(--muted)}
table{width:100%;border-collapse:collapse;font-size:13px}th,td{text-align:left;padding:9px 10px;border-bottom:1px solid var(--bd)}
.badge{display:inline-block;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600}.badge-ok{background:var(--ok-bg);color:var(--ok-fg)}.badge-warn{background:var(--wn-bg);color:var(--wn-fg)}
.mono{font-family:Consolas,monospace}.muted{color:var(--muted)}
</style>
</head>
<body>
<div class="wrap">
  <h1 style="margin:0 0 4px 0;font-size:22px;">UpdateScan 跨平台多机合规总览看板（Windows · macOS · Linux）</h1>
  <div class="muted" style="font-size:13px;">生成时间: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') &nbsp;|&nbsp; Windows: $($osCounts['Windows']) 台 · macOS: $($osCounts['macOS']) 台 · Linux: $($osCounts['Linux']) 台</div>
  <div class="grid">
    <div class="kpi"><div class="l">纳管终端总数</div><div class="n">$($nodes.Count)</div></div>
    <div class="kpi"><div class="l">全网待自动更新总数</div><div class="n">$totalReadyUpdates</div></div>
    <div class="kpi"><div class="l">存在未加锁科研/CAD软件主机</div><div class="n">$($unlockedHosts.Count)</div></div>
  </div>
  <div class="card">
    <h2 style="margin:0 0 12px 0;font-size:16px;">终端节点明细与工程保护锁态势</h2>
    <table>
      <thead><tr><th>主机名</th><th>操作系统</th><th>已装软件</th><th>可升级</th><th>需确认/灰度</th><th>已保护排除</th><th>上报时间</th><th>合规态势</th></tr></thead>
      <tbody>$($rowsSb.ToString())</tbody>
    </table>
  </div>
</div>
</body>
</html>
"@
    [System.IO.File]::WriteAllText($OutputHtmlPath, $fleetHtml, (New-Object System.Text.UTF8Encoding($true)))
    return [pscustomobject]@{
        TotalNodes        = $nodes.Count
        OSBreakdown       = $osCounts
        UnlockedHostCount = $unlockedHosts.Count
        SummaryJsonPath   = $summaryPath
        DashboardHtmlPath = $OutputHtmlPath
    }
}
