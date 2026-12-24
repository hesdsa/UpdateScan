#Requires -Version 5.1
# UpdateScan 子模块 1/4：软件清单枚举、WinGet/Store/官网并发版本源查询、本地发布清单嗅探与双源合并
$script:WingetJsonUnsupported = $true
# ---------------- 版本 ----------------
function Get-UpdateScanVersion { return '3.27' }

function Resolve-USAppDbCachePath {
    param([string]$DbPath)
    $defaultCache = $DbPath -replace '\.json$', '.cache.json'
    if ([string]::IsNullOrWhiteSpace($DbPath)) { return $defaultCache }
    $dir = Split-Path -Parent $DbPath
    if ($dir -and ($dir -match '(?i)\\(Program Files( \(x86\))?|WindowsApps)(\\|$)')) {
        $appData = if ($env:UPDATESCAN_APPDATA_DIR) { $env:UPDATESCAN_APPDATA_DIR }
                   elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'UpdateScan' }
                   else { Join-Path $env:USERPROFILE 'UpdateScan' }
        if (-not (Test-Path -LiteralPath $appData)) {
            try { New-Item -ItemType Directory -Path $appData -Force | Out-Null } catch { }
        }
        return (Join-Path $appData ([System.IO.Path]::GetFileName($defaultCache)))
    }
    return $defaultCache
}

# ---------------- 带超时的 winget 调用（治网络挂起导致整体卡死） ----------------
function Stop-USProcessTree {
    <# 终止超时进程及其子进程。winget、MSI 和自解压安装器常由外壳进程启动子进程，
       只结束父进程会让安装在后台继续跑，界面随后误报失败。
       返回确认结果，避免 taskkill 报错后仍把安装描述成“已终止”。 #>
    param(
        [int]$RootProcessId,
        [int]$WaitMilliseconds = 3000
    )
    $result = [pscustomobject]@{
        RootProcessId       = $RootProcessId
        Stopped             = $false
        Unconfirmed         = $false
        RemainingProcessIds = @()
        KnownProcessIds     = @()
    }
    if ($RootProcessId -le 0) {
        $result.Stopped = $true
        return $result
    }
    if ($RootProcessId -eq $PID) {
        $result.Unconfirmed = $true
        $result.RemainingProcessIds = @($PID)
        return $result
    }

    # 先记录当前进程树。即使外壳父进程在 taskkill 前退出，仍可继续检查已知子进程。
    $known = New-Object 'System.Collections.Generic.HashSet[int]'
    $queue = New-Object 'System.Collections.Generic.Queue[int]'
    $treeEnumerationConfirmed = $true
    [void]$known.Add($RootProcessId)
    $queue.Enqueue($RootProcessId)
    try {
        while ($queue.Count -gt 0) {
            $processId = $queue.Dequeue()
            try {
                $children = @(Get-CimInstance Win32_Process -Filter ("ParentProcessId=$processId") -ErrorAction Stop)
            } catch {
                # 看不到完整子进程树时不能把“已知 PID 都已退出”当成确认成功。
                $treeEnumerationConfirmed = $false
                $children = @()
            }
            foreach ($child in $children) {
                $childId = [int]$child.ProcessId
                if ($childId -gt 0 -and $known.Add($childId)) {
                    $queue.Enqueue($childId)
                }
            }
        }
    } catch {
        $treeEnumerationConfirmed = $false
    }
    $result.KnownProcessIds = @($known | Sort-Object)

    $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    $taskkillSucceeded = $false
    if (Test-Path -LiteralPath $taskkill) {
        try {
            & $taskkill /PID $RootProcessId /T /F 2>$null | Out-Null
            $taskkillSucceeded = ($LASTEXITCODE -eq 0)
        } catch { }
    }

    # taskkill 在权限不足或部分子进程已退出时可能返回失败。对已知进程再兜底一次。
    if (-not $taskkillSucceeded) {
        try {
            foreach ($processId in @($known | Sort-Object -Descending)) {
                try { Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue } catch { }
            }
        } catch { }
    }

    # 等待系统回收进程，并捕获终止过程中刚出现的子进程。
    $deadline = [DateTime]::UtcNow.AddMilliseconds([Math]::Max(0, $WaitMilliseconds))
    do {
        if (-not $taskkillSucceeded) {
            try {
                foreach ($parentId in @($known)) {
                    try {
                        $children = @(Get-CimInstance Win32_Process -Filter ("ParentProcessId=$parentId") -ErrorAction Stop)
                    } catch {
                        $treeEnumerationConfirmed = $false
                        $children = @()
                    }
                    foreach ($child in $children) {
                        $childId = [int]$child.ProcessId
                        if ($childId -gt 0 -and $known.Add($childId)) {
                            try { Stop-Process -Id $childId -Force -ErrorAction SilentlyContinue } catch { }
                        }
                    }
                }
            } catch {
                $treeEnumerationConfirmed = $false
            }
        }

        $remaining = New-Object 'System.Collections.Generic.HashSet[int]'
        foreach ($processId in @($known)) {
            if (Get-Process -Id $processId -ErrorAction SilentlyContinue) {
                [void]$remaining.Add($processId)
            }
        }
        if ($remaining.Count -eq 0) { break }
        if ([DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
    } while ([DateTime]::UtcNow -lt $deadline)

    $finalRemaining = @(
        $known |
            Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue } |
            Sort-Object -Unique
    )
    $result.KnownProcessIds = @($known | Sort-Object)
    $result.RemainingProcessIds = @($finalRemaining)
    $result.Stopped = ($finalRemaining.Count -eq 0 -and $treeEnumerationConfirmed)
    $result.Unconfirmed = -not $result.Stopped
    return $result
}

function ConvertTo-USNativeArguments {
    param([string[]]$Arguments)
    (@($Arguments | ForEach-Object {
        $argument = [string]$_
        if ($argument -match '[\s"]' -or $argument.Length -eq 0) {
            '"' + [regex]::Replace([regex]::Replace($argument, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1') + '"'
        } else { $argument }
    }) -join ' ')
}

function Invoke-WingetWithTimeout {
    param(
        [string[]]$Arguments,
        [int]$TimeoutSec = 60,
        [string]$LogPath,
        [scriptblock]$OnLine,
        [hashtable]$StopState
    )
    $result = @{
        Ok=$false; TimedOut=$false; ExitCode=-1; Output=@(); Error=''; PeerStopped=$false
        ProcessTreeStopped=$null; TerminationUnconfirmed=$false; RemainingProcessIds=@()
    }
    $p = $null
    $started = $false
    $completed = $false
    $log = $null
    $stdout = [System.Collections.Generic.List[string]]::new()
    $stderr = [System.Collections.Generic.List[string]]::new()
    try {
        if ($StopState -and $StopState.Stop) {
            $result.PeerStopped = $true
            return $result
        }
        $command=Get-Command winget.exe -ErrorAction SilentlyContinue
        $exe=if($command){$command.Source}else{Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'}
        if(-not (Test-Path -LiteralPath $exe -ErrorAction SilentlyContinue)){throw '无法访问 Windows 程序包管理器。请检查“应用安装程序”和当前 Windows 用户的权限。'}
        if($Arguments[0] -in @('upgrade','show','search','list','download') -and $Arguments -notcontains '--disable-interactivity'){
            $Arguments += '--disable-interactivity'
        }
        $psi=New-Object Diagnostics.ProcessStartInfo
        $psi.FileName=$exe
        $psi.Arguments = ConvertTo-USNativeArguments $Arguments
        $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
        $psi.RedirectStandardOutput=$true; $psi.RedirectStandardError=$true
        $psi.StandardOutputEncoding=[Text.Encoding]::UTF8; $psi.StandardErrorEncoding=[Text.Encoding]::UTF8
        if ($LogPath) {
            $log = [IO.StreamWriter]::new($LogPath, $false, [Text.Encoding]::UTF8)
            $log.AutoFlush = $true
        }
        $p = [Diagnostics.Process]::new()
        $p.StartInfo = $psi
        [void]$p.Start()
        $started = $true
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $streams = @(
            @{ Reader=$p.StandardOutput; Lines=$stdout; Next=$p.StandardOutput.ReadLineAsync() }
            @{ Reader=$p.StandardError; Lines=$stderr; Next=$p.StandardError.ReadLineAsync() }
        )
        while ($true) {
            $readLine = $false
            foreach ($stream in $streams) {
                if ($null -eq $stream.Next -or -not $stream.Next.IsCompleted) { continue }
                $line = $stream.Next.GetAwaiter().GetResult()
                if ($null -eq $line) {
                    $stream.Next = $null
                    continue
                }
                $stream.Next = $stream.Reader.ReadLineAsync()
                $stream.Lines.Add($line)
                if ($log) { $log.WriteLine($line) }
                if ($OnLine) { & $OnLine $line | Out-Null }
                $readLine = $true
            }
            if ($p.HasExited -and $null -eq $streams[0].Next -and $null -eq $streams[1].Next) {
                $completed = $true
                $result.ExitCode = $p.ExitCode
                $result.Ok = $p.ExitCode -eq 0
                break
            }
            $result.PeerStopped = [bool]($StopState -and $StopState.Stop)
            $result.TimedOut = $clock.Elapsed.TotalSeconds -ge $TimeoutSec
            if ($result.PeerStopped -or $result.TimedOut) {
                $result.Error = if ($result.PeerStopped) { '后续安装已暂停。' } else { "winget 超时（$TimeoutSec 秒）。" }
                break
            }
            if (-not $readLine) { Start-Sleep -Milliseconds 40 }
        }
    } catch {
        $result.Error = $_.Exception.Message
    } finally {
        if ($started -and -not $completed) {
            $result.TerminationUnconfirmed = $true
            $result.RemainingProcessIds = @($p.Id)
            try {
                $stop = Stop-USProcessTree -RootProcessId $p.Id
                $result.ProcessTreeStopped = [bool]$stop.Stopped
                $result.TerminationUnconfirmed = [bool]$stop.Unconfirmed
                $result.RemainingProcessIds = @($stop.RemainingProcessIds)
            } catch { }
        }
        if ($p) { $p.Dispose() }
        if ($log) { $log.Dispose() }
    }
    $result.Output = $stdout.ToArray()
    $errorLines = ($stderr -join [Environment]::NewLine).Trim()
    if ($errorLines) { $result.Error = (@($result.Error, $errorLines) -ne '' -join [Environment]::NewLine) }
    return $result
}

# ---------------- 共享 UI 绘制（两个 GUI 共用的圆角/卡片基础） ----------------
function New-USRoundedPath {
    param([int]$W, [int]$H, [int]$R)
    if ($W -lt 1) { $W = 1 }
    if ($H -lt 1) { $H = 1 }
    if ($R * 2 -gt $W) { $R = [int]($W / 2) }
    if ($R * 2 -gt $H) { $R = [int]($H / 2) }
    if ($R -lt 1) { $R = 1 }
    $d = $R * 2
    $p = [System.Drawing.Drawing2D.GraphicsPath]::new()
    $p.AddArc(0, 0, $d, $d, 180, 90)
    $p.AddArc($W - $d, 0, $d, $d, 270, 90)
    $p.AddArc($W - $d, $H - $d, $d, $d, 0, 90)
    $p.AddArc(0, $H - $d, $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

function Set-USRound {
    param($Control, [int]$Radius = 8)
    $path = New-USRoundedPath -W $Control.Width -H $Control.Height -R $Radius
    $Control.Region = [System.Drawing.Region]::new($path)
    $path.Dispose()
}

# ---------------- 统一活动日志（三个界面 / 引擎共用） ----------------
function Write-USActivity {
    <# 把关键操作追加到 %USERPROFILE%\UpdateScan\Activity.log（跨软件统一审计） #>
    param([string]$Action, [string]$Detail = '')
    try {
        $dir = Join-Path $env:USERPROFILE 'UpdateScan'
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $line = '{0} | {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Action, $(if ($Detail) { ' | ' + $Detail } else { '' })
        Add-Content -Path (Join-Path $dir 'Activity.log') -Value $line -Encoding UTF8
    } catch { }
}

# ---------------- 版本体系一致性（防止「构建号 vs 产品版本号」误报） ----------------
function Test-USVersionSchemeMismatch {
    <# 判断两个版本号是否属于不同体系。典型：JetBrains 注册表 DisplayVersion 是构建号
       263.7307.206，而 API 的 version 字段是产品版本号 2026.3 —— 比较毫无意义，
       却会稳定产生「有更新」误报。规则保守：仅当较大首段 >= 1000 且量级差 5 倍以上
       才判不一致，避免误伤 Chrome 156→157、ToDesk 4→5、千问 5→2 等正常跨版本。 #>
    param([string]$A, [string]$B)
    try {
        $ma = [regex]::Match([string]$A, '\d+')
        $mb = [regex]::Match([string]$B, '\d+')
        if (-not $ma.Success -or -not $mb.Success) { return $false }
        $na = [double]$ma.Value; $nb = [double]$mb.Value
        if ($na -le 0 -or $nb -le 0) { return $false }
        $hi = [math]::Max($na, $nb); $lo = [math]::Min($na, $nb)
        return (($hi -ge 1000) -and (($hi / $lo) -gt 5))
    } catch { return $false }
}

# ---------------- 安装结果持久化（可追溯「到底装没装上」） ----------------
function Write-USInstallResult {
    <# 每次应用安装结束追加一行到 %USERPROFILE%\UpdateScan\install-history.csv，
       并写一条 Activity.log 摘要。GUI 关掉后结果也不丢。
       纯追加、不覆盖任何已有数据；写失败静默忽略，不影响安装流程。 #>
    param(
        [string]$Name, [string]$Id, [string]$TargetVersion,
        [bool]$Ok, [string]$Code, [string]$Note, [string]$Source = ''
    )
    try {
        $dir = Join-Path $env:USERPROFILE 'UpdateScan'
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $csv = Join-Path $dir 'install-history.csv'
        if (-not (Test-Path $csv)) {
            $bom = [char]0xFEFF
            $head = '"时间","软件","包ID","目标版本","结果","退出码","来源","说明"' + "`r`n"
            [System.IO.File]::WriteAllText($csv, ($bom + $head), [System.Text.UTF8Encoding]::new($false))
        }
        $vals = @(
            (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Name, $Id, $TargetVersion,
            $(if ($Ok) { '成功' } else { '失败' }), $Code, $Source, $Note
        ) | ForEach-Object { '"' + ([string]$_ -replace '"', '""') + '"' }
        Add-Content -LiteralPath $csv -Value ($vals -join ',') -Encoding UTF8
        Write-USActivity -Action ('应用安装' + $(if ($Ok) { '成功' } else { '失败' })) `
            -Detail (('{0} [{1}] -> {2} 退出码={3}' -f $Name, $Id, $TargetVersion, $Code) + $(if ($Note) { ' | ' + $Note } else { '' }))
    } catch { }
}

function Get-USActivityLog {
    <# 读取活动日志（尾部 N 行）；不存在返回空数组 #>
    param([int]$Tail = 200)
    $log = Join-Path $env:USERPROFILE 'UpdateScan\Activity.log'
    if (-not (Test-Path $log)) { return ,@() }
    return ,@(Get-Content $log -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -Last $Tail)
}

# ---------------- 智能跳过列表（新版不适配本机的应用，30 天内不再重试） ----------------
function Get-UpdateScanAutoSkipMap {
    <# 读取 %USERPROFILE%\UpdateScan\.skipapps，返回 @{ ID = @{ Exp; Reason } }（已过滤过期项） #>
    $file = Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') '.skipapps'
    $map = @{}
    if (-not (Test-Path $file)) { return $map }
    foreach ($line in (Get-Content -LiteralPath $file -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ($line -match '^(.+)\|(\d{4}-\d{2}-\d{2})\|(.*)$') {
            $sid = $Matches[1].Trim(); $exp = $Matches[2]; $rsn = $Matches[3]
            try { if ([datetime]$exp -ge (Get-Date).Date) { $map[$sid] = @{ Exp = $exp; Reason = $rsn } } } catch { }
        }
    }
    return $map
}

function Add-UpdateScanAutoSkip {
    <# 把某个应用加入智能跳过列表（默认 30 天），供 GUI / 引擎复用 #>
    param([string]$Id, [string]$Reason = '新版本不适配本机系统', [int]$Days = 30)
    if (-not $Id) { return }
    try {
        $dir = Join-Path $env:USERPROFILE 'UpdateScan'
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $file = Join-Path $dir '.skipapps'
        $map = Get-UpdateScanAutoSkipMap
        $map[$Id] = @{ Exp = (Get-Date).AddDays([Math]::Max(1, $Days)).ToString('yyyy-MM-dd'); Reason = $Reason }
        $map.GetEnumerator() | Sort-Object Key |
            ForEach-Object { '{0}|{1}|{2}' -f $_.Key, $_.Value.Exp, $_.Value.Reason } |
            Set-Content -Path $file -Encoding UTF8
    } catch { }
}

# ---------------- 后台 Runspace 工厂 ----------------
function New-UpdateScanPowerShell {
    <# 创建已导入本模块的后台 PowerShell 实例（替代旧版"函数源码文本注入"） #>
    $iss = [initialsessionstate]::CreateDefault()
    try { $iss.ImportPSModule((Join-Path $script:USSharedRoot 'UpdateScan.Shared.psm1')) } catch { }
    return [powershell]::Create($iss)
}
function New-UpdateScanRunspacePool {
    <# 创建已导入本模块的 RunspacePool（并发 winget 安装等场景） #>
    param([int]$MaxParallel = 1)
    $iss = [initialsessionstate]::CreateDefault()
    try { $iss.ImportPSModule((Join-Path $script:USSharedRoot 'UpdateScan.Shared.psm1')) } catch { }
    return [runspacefactory]::CreateRunspacePool(1, [Math]::Max(1, $MaxParallel), $iss, $Host)
}

# ---------------- 排除匹配 ----------------
function Test-UpdateScanExcluded {
    <# 名称或包 ID 包含任一关键词（不区分大小写）即排除 #>
    param([string]$Name, [string]$Id, [string[]]$Tokens)
    $n = ([string]$Name).ToLower()
    $i = ([string]$Id).ToLower()
    foreach ($t in $Tokens) {
        if (-not $t) { continue }
        $k = ([string]$t).ToLower()
        if ($n.Contains($k) -or $i.Contains($k)) { return $true }
    }
    return $false
}

# ---------------- winget 退出码翻译 ----------------
function Get-WingetExitCodeNote {
    <# 把 winget / MSIX 的 HRESULT 翻译成人话，未知返回 $null。
       统一按「无符号 32 位十六进制」查表：winget 返回的是负数十进制，
       手算十进制容易错（如 -2147009240 其实是 0x80073D28），这里自动换算。
       码表来源：winget-cli doc/windows/package-manager/winget/returnCodes.md
       与 Microsoft Learn「Troubleshooting packaging, deployment, and query of Windows apps」。 #>
    param([string]$Code)
    $hex = ''
    try { $hex = '0x{0:X8}' -f [uint32]([int64]$Code -band 0xFFFFFFFFL) } catch { }
    $map = [ordered]@{
        '0x8A150001' = 'winget 内部错误（常因多个 winget 同时争抢源数据库或瞬时故障），建议重试'
        '0x8A150005' = '收到取消信号，安装被中断，可重试'
        '0x8A150006' = 'WinGet 报告安装程序失败'
        '0x8A150008' = '安装包下载失败（网络或代理异常），检查网络后重试'
        '0x8A150010' = '没有适配本机的安装程序（架构 / 安装作用域不匹配）'
        '0x8A150011' = '安装包哈希与清单不符，等上游修复或稍后重试'
        '0x8A150019' = '该命令需要管理员权限，请以管理员身份运行更新管家'
        '0x8A15001B' = 'Microsoft Store 客户端被系统策略阻止'
        '0x8A15004F' = '安装被用户或系统中止，可重试'
        '0x8A150109' = '已安装相同或更高版本，无需更新'
        '0x80073D28' = 'MSIX 包声明了系统服务，必须管理员权限才能安装打包服务（请以管理员身份运行）'
        '0x80073D02' = '应用正在运行或文件被占用，关闭该应用后重试'
        '0x80073CF3' = '包依赖 / 冲突校验失败，需等上游修复'
        '0x80070005' = '拒绝访问，需要管理员权限'
        '0x80070666' = '已安装另一版本，请先卸载旧版再装新版'
        '0x00000652' = 'Windows Installer 1618：另一个安装正在进行中，稍后自动重试'
        '0x80070652' = 'Windows Installer 正在执行另一项安装，稍后自动重试'
        '0x80070BC9' = '系统正在处理另一项安装，稍后重试'
        '-1978335189' = 'winget 拒绝升级（本机版本为 Unknown 无法比对，或新版不适配本机），保持现版本是正确行为'
        '-1978335090' = '安装技术变更，需先卸载旧版再装新版'
    }
    if ($hex -and $map[$hex]) { return $map[$hex] }
    if ($map[[string]$Code]) { return $map[[string]$Code] }
    return $null
}

function Test-USTransientWingetCode {
    <# 判断退出码是否为「可自动重试」的瞬时故障（并发冲突 / 下载失败 / 安装排队）。
       这些码微软定义为通用或瞬态错误，重试一次通常即可成功。 #>
    param([string]$Code)
    $hex = ''
    try { $hex = '0x{0:X8}' -f [uint32]([int64]$Code -band 0xFFFFFFFFL) } catch { }
    return (@('0x8A150001', '0x8A150008', '0x8A150005', '0x80070BC9', '0x8A15004F',
        '0x00000652', '0x80070652') -contains $hex)
}

function Test-USAdminRequiredWingetCode {
    <# 判断退出码是否为「必须管理员权限」——这类失败重试没有意义，应明确提示而不是标成普通失败。 #>
    param([string]$Code)
    $hex = ''
    try { $hex = '0x{0:X8}' -f [uint32]([int64]$Code -band 0xFFFFFFFFL) } catch { }
    return (@('0x80073D28', '0x8A150019', '0x80070005') -contains $hex)
}

# ---------------- CJK 表格按显示列切分 ----------------
function Get-DisplayExpanded {
    # 把一行文本按“终端显示宽度”展开：CJK/全角字符占 2 列。
    # 返回展开后的纯文本 + 每个原始字符的起始显示列，用于按列位置切分表格。
    param([string]$Line)
    $chars  = $Line.ToCharArray()
    $sb     = New-Object System.Text.StringBuilder
    $starts = New-Object 'System.Collections.Generic.List[int]'
    $col = 0
    for ($i = 0; $i -lt $chars.Length; $i++) {
        $c = [int]$chars[$i]
        if ($c -ge 0xD800 -and $c -le 0xDBFF) {
            # 代理对（emoji 等）：整体占 2 列
            $starts.Add($col); $starts.Add($col)
            [void]$sb.Append('..'); $col += 2; $i++; continue
        }
        $starts.Add($col)
        $isWide = ($c -ge 0x1100 -and $c -le 0x115F) -or ($c -ge 0x2E80 -and $c -le 0xA4CF) -or
                  ($c -ge 0xAC00 -and $c -le 0xD7A3) -or ($c -ge 0xF900 -and $c -le 0xFAFF) -or
                  ($c -ge 0xFE30 -and $c -le 0xFE4F) -or ($c -ge 0xFF00 -and $c -le 0xFF60) -or
                  ($c -ge 0xFFE0 -and $c -le 0xFFE6)
        if ($isWide) { [void]$sb.Append('..'); $col += 2 }
        else         { [void]$sb.Append($chars[$i]); $col += 1 }
    }
    [pscustomobject]@{ Text = $sb.ToString(); Starts = $starts; Chars = $chars }
}

function Get-ColumnsByPosition {
    # 按表头各列的起始显示列，从一行中切出每列的原始文本
    param([string]$Line, [int[]]$ColStarts)
    $exp    = Get-DisplayExpanded -Line $Line
    $result = @()
    for ($k = 0; $k -lt $ColStarts.Count; $k++) {
        $s = $ColStarts[$k]
        $e = if ($k -lt $ColStarts.Count - 1) { $ColStarts[$k + 1] } else { [int]::MaxValue }
        $piece = ''
        for ($i = 0; $i -lt $exp.Chars.Length; $i++) {
            if ($exp.Starts[$i] -ge $s -and $exp.Starts[$i] -lt $e) { $piece += $exp.Chars[$i] }
        }
        $result += $piece.Trim()
    }
    return ,$result
}

# ---------------- winget 升级列表 ----------------
function Get-USStoreUpgradeList {
    param([int]$TimeoutSec = 30)
    $script:USLastStoreScan = [pscustomobject]@{Status='未能核实'; Count=0; Detail=''}
    $result = Invoke-WingetWithTimeout -Arguments @('list','--upgrade-available','--source','msstore','--accept-source-agreements') -TimeoutSec $TimeoutSec
    if (-not $result.Ok) {
        $script:USLastStoreScan.Detail = [string]$result.Error
        if (-not $script:USLastStoreScan.Detail) { $script:USLastStoreScan.Detail = (($result.Output | Select-Object -Last 2) -join ' ') }
        return
    }
    $inTable = $false
    $previousLine = ''
    $updates = @(foreach ($line in $result.Output) {
        if ($line -match '^\s*[-─]{5,}\s*$' -and $previousLine -match '\bID\b') {
            $inTable = $true
        } elseif ($inTable -and $line -match '^\s*(.+?)\s+([A-Z0-9]{12})\s+(\d+(?:\.\d+)+)\s+(\d+(?:\.\d+)+)(?:\s+msstore)?\s*$') {
            $name,$id,$current,$available = $Matches[1],$Matches[2],$Matches[3],$Matches[4]
            if ((Compare-Version -A $available -B $current) -eq 1) {
                [pscustomobject]@{Name=$name; Id=$id; CurrentVersion=$current; AvailableVersion=$available; Source='msstore'}
            }
        }
        $previousLine = $line
    })
    $script:USLastStoreScan.Count = $updates.Count
    $script:USLastStoreScan.Status = if ($updates) { '发现可升级项' } else { 'WinGet 未返回可核实的商店更新' }
    return $updates
}

function Get-USLastStoreScan { return $script:USLastStoreScan }

function Get-USStoreLink {
    param([string]$ProductId, [string]$PackageFamilyName)
    if ($ProductId -match '^[A-Z0-9]{12}$') { return ('ms-windows-store://pdp/?ProductId=' + $ProductId) }
    if ($PackageFamilyName -match '^[A-Z0-9.-]+_[A-Z0-9]{13}$') {
        return ('ms-windows-store://pdp/?PFN=' + [Uri]::EscapeDataString($PackageFamilyName))
    }
    return 'ms-windows-store://downloadsandupdates'
}

function Get-WingetUpgradeList {
    <# winget upgrade 列表：JSON 输出优先（winget 1.6+），失败再退回文本表格解析。
       两次调用均带超时（默认 240 秒），网络挂起不再卡死整个扫描。
       注意剥离 BOM：TrimStart 不剥 \uFEFF，不处理会导致明明支持 JSON 的 winget 走慢速二次解析。 #>
    param([int]$TimeoutSec = 60)
    $script:USLastWingetError='' 

    $items = @()

    try {
        # 有些 winget 版本（如 1.29.x）不支持 upgrade --format json，首次探测到后记住，后续直接走文本解析，
        # 避免每次扫描都白启动一次 winget.exe（约节省 0.5~1 秒）。
        if (-not $script:WingetJsonUnsupported) {
            $r = Invoke-WingetWithTimeout -Arguments @('list', '--upgrade-available', '--include-unknown', '--accept-source-agreements', '--format', 'json') -TimeoutSec $TimeoutSec
            if ($r.Ok) {
                $json = ($r.Output -join "`n") -replace '^\uFEFF', ''
                if ($json -and $json.TrimStart().StartsWith('[')) {
                    foreach ($p in ($json | ConvertFrom-Json)) {
                        if ($p.PackageIdentifier) {
                            $cur = if ($p.InstalledVersion) { $p.InstalledVersion } else { $p.Version }
                            $items += [pscustomobject]@{
                                Name             = $p.PackageName
                                Id               = $p.PackageIdentifier
                                CurrentVersion   = $cur
                                AvailableVersion = $p.AvailableVersion
                                 Source           = if ($p.Source) { [string]$p.Source } else { 'winget' }
                            }
                        }
                    }
                }
            } elseif ((@($r.Output) + @($r.Error) -join ' ') -match '(无法识别|unrecognized|未知).*(--format|参数名称)') {
                $script:WingetJsonUnsupported = $true
            }
        }
    } catch {
        $items = @()
    }

    if (-not $items) {
        # 回退：解析文本表格。winget 的列间隔可能只有 1 个空格，软件名也可能自带双空格，
        # 因此按“表头的显示列位置”切分，而不是按空格数切分（中文按 2 列宽度展开计算）。
        try {
            $r2 = Invoke-WingetWithTimeout -Arguments @('list', '--upgrade-available', '--include-unknown', '--accept-source-agreements') -TimeoutSec $TimeoutSec
            if (-not $r2.Ok -and $r2.ExitCode -ne -1978335189) {
                $script:USLastWingetError = if ($r2.Error) { $r2.Error }
                    elseif ($r2.Output) { ($r2.Output | Select-Object -Last 2) -join ' ' }
                    else { "WinGet 退出码 $($r2.ExitCode)" }
            }
            $text = ($r2.Output -join "`n")
            $lines = @($text -split "`n" | ForEach-Object { $_.TrimEnd("`r").TrimEnd() })

            # 锚定真正的表头行（含 名称/Name 与 ID，且紧邻下方是横线分隔行）。
            # 不能只找"第一条横线"——winget 的进度条/横幅里也会出现横线，导致切错表、Id 解析成 "ID"。
            $sepIdx = -1
            for ($i = 0; $i -lt ($lines.Count - 1); $i++) {
                if ($lines[$i] -match '(名称|Name)\s{2,}.*(ID|Id)' -and $lines[$i + 1] -match '^\s*-{5,}(\s+-{5,})*\s*$') {
                    $sepIdx = $i + 1
                    break
                }
            }

            if ($sepIdx -ge 1) {
                $expHeader = Get-DisplayExpanded -Line $lines[$sepIdx - 1]
                $colStarts = @([regex]::Matches($expHeader.Text, '\S+') | ForEach-Object { $_.Index })

                for ($i = $sepIdx + 1; $i -lt $lines.Count; $i++) {
                    $line = $lines[$i]
                    if ($line -notmatch '\S') { break }
                    # 汇总行（如 “N 升级可用。/ N upgrades available.”）标志表格结束
                    if ($line -match '^\s*\d+\s+(升级可用|upgrades? available)') { break }
                    # 优先从右锚定：源 | 可用 | 当前 | ID，左侧剩余全部归名称。
                    # winget 中文表格在软件名较长时不再按列宽对齐（列间仅单空格），
                    # 按“表头列位置”切分会整体错位、解析出空项，导致明明有更新却显示 0 项。
                    $parts = @($line -split '\s+' | Where-Object { $_ })
                    if ($parts.Count -ge 5) {
                        $src = $parts[$parts.Count - 1]
                        $avail = $parts[$parts.Count - 2]
                        $cur = $parts[$parts.Count - 3]
                        $id = $parts[$parts.Count - 4]
                        $nm = (@($parts[0..($parts.Count - 5)]) -join ' ')
                        # 校验 ID 形态：包标识不含空格，通常为字母/数字/点/连字符；防止把横幅或汇总误当数据
                        if ($id -match '^[A-Za-z0-9][A-Za-z0-9._-]*$' -and $nm) {
                            $items += [pscustomobject]@{
                                Name             = $nm
                                Id               = $id
                                CurrentVersion   = $cur
                                AvailableVersion = $avail
                                Source           = $src
                            }
                            continue
                        }
                    }
                    # 兜底：按表头列位置切分（少数仍对齐的情况）
                    if ($colStarts.Count -lt 4) { continue }
                    $expLine = Get-DisplayExpanded -Line $line
                    if ($expLine.Text -notmatch '\s{2,}') { break }
                    $vals = Get-ColumnsByPosition -Line $line -ColStarts $colStarts
                    if ($vals.Count -ge 4 -and $vals[0]) {
                        $items += [pscustomobject]@{
                            Name             = $vals[0]
                            Id               = $vals[1]
                            CurrentVersion   = $vals[2]
                            AvailableVersion = $vals[3]
                            Source           = if ($vals.Count -ge 5) { $vals[4] } else { '' }
                        }
                    }
                }
            }
        } catch {
            $script:USLastWingetError = $_.Exception.Message
        }
    }
    $storeUpdates = @(Get-USStoreUpgradeList -TimeoutSec ([Math]::Min(30,$TimeoutSec)))
    $storeIds = @{}
    foreach ($entry in $storeUpdates) { $storeIds[[string]$entry.Id] = $true }
    return @($items | Where-Object { $_.Source -notin @('msstore','Microsoft Store') -or -not $storeIds.ContainsKey([string]$_.Id) }) + $storeUpdates
}

function Get-USPackageManagerUpgradeList {
    <# 通用包管理器层：winget 必有；Chocolatey / Scoop 只在使用该电脑时才启用。
       两者返回统一结构，交给 Get-USMergedUpdates 按普通包处理，不进 appdb 白名单。 #>
    param([int]$TimeoutSec = 90)
    $items = @()
    try {
        if (Get-Command choco.exe -ErrorAction SilentlyContinue) {
            $chocoExe = (Get-Command choco.exe -ErrorAction Stop).Source
            $psi = New-Object Diagnostics.ProcessStartInfo
            $psi.FileName = $chocoExe
            $psi.Arguments = 'outdated --local-only --limit-output --no-color'
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
            $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
            $proc = New-Object Diagnostics.Process
            $proc.StartInfo = $psi
            [void]$proc.Start()
            $stdout = $proc.StandardOutput.ReadToEndAsync()
            $stderr = $proc.StandardError.ReadToEndAsync()
            if ($proc.WaitForExit($TimeoutSec * 1000)) {
                [void]$stdout.GetAwaiter().GetResult()
                [void]$stderr.GetAwaiter().GetResult()
                $r = [pscustomobject]@{ TimedOut = $false; Output = @($stdout.Result -split "`r?`n") }
            } else {
                $stop = Stop-USProcessTree -RootProcessId $proc.Id
                $r = [pscustomobject]@{ TimedOut = $true; Output = @(); TerminationUnconfirmed = [bool]$stop.Unconfirmed }
            }
            $proc.Dispose()
            if (-not $r.TimedOut) {
                foreach ($line in @($r.Output)) {
                    $s = ([string]$line).Trim()
                    if ($s -notmatch '^([^|]+)\|([^|]+)\|([^|]+)\|') { continue }
                    $id = $Matches[1].Trim()
                    $cur = $Matches[2].Trim()
                    $avail = $Matches[3].Trim()
                    if (-not $id -or $avail -in @('', 'unknown')) { continue }
                    $items += [pscustomobject]@{
                        Name = $id; Id = "choco:$id"; CurrentVersion = $cur
                        AvailableVersion = $avail; Source = 'Chocolatey'
                    }
                }
            }
        }
    } catch { }
    try {
        $scoop = Join-Path $env:USERPROFILE 'scoop\shims\scoop.ps1'
        if (Test-Path -LiteralPath $scoop) {
            $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scoop status 2>$null
            foreach ($line in @($output)) {
                if ([string]$line -notmatch '^\s*([A-Za-z0-9._-]+)\s+(\S+)\s+->\s+(\S+)') { continue }
                $items += [pscustomobject]@{
                    Name = $Matches[1]; Id = "scoop:$($Matches[1])"
                    CurrentVersion = $Matches[2]; AvailableVersion = $Matches[3]
                    Source = 'Scoop'
                }
            }
        }
    } catch { }
    return $items
}

# ---------------- winget 升级列表（磁盘缓存，加速重复扫描） ----------------
function Get-WingetUpgradeListCached {
    <# 带磁盘缓存的升级列表：TTL 内重复扫描直接读缓存（winget 枚举整机升级是最慢的一步，通常几秒到十几秒）。
       缓存文件 %USERPROFILE%\UpdateScan\winget-upgrades.json；-Force 忽略缓存强制实时扫描。
       仅在扫描成功且非空时写缓存——网络抖动导致空结果时不掩盖，下次继续重试。
       TTL 由 30 分钟缩到 10 分钟：源索引刷新、软件刚更新或版本库改动后，重复扫描能更快看到新结果，
       避免用户「刚改完再扫还是旧列表」。#>
    param([int]$TtlSeconds = 60, [switch]$Force)
    $cachePath = Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') 'winget-upgrades.json'
    if (-not $Force -and (Test-Path $cachePath)) {
        try {
            $o = Get-Content $cachePath -Raw -Encoding UTF8 | ConvertFrom-Json
            $t = [datetime]$o.Time
            if (((Get-Date) - $t).TotalSeconds -lt $TtlSeconds) {
                $cached = @($o.Items | Where-Object { $_ -and $_.Id } | ForEach-Object {
                    [pscustomobject]@{ Name = $_.Name; Id = $_.Id; CurrentVersion = $_.CurrentVersion; AvailableVersion = $_.AvailableVersion; Source = $_.Source }
                })
                if ($cached.Count -gt 0) { return $cached }
            }
        } catch { }
    }
    $items = @(Get-WingetUpgradeList)
    if ($items.Count -gt 0) {
        try {
            $dir = Join-Path $env:USERPROFILE 'UpdateScan'
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            @{ Time = (Get-Date -Format 'o'); Items = @($items) } | ConvertTo-Json -Depth 4 | Set-Content -Path $cachePath -Encoding UTF8
        } catch { }
    } else {
        # 全部装完后实时列表为空，但磁盘缓存仍是「非空旧快照」：旧版只在非空时写缓存，
        # 于是 TTL 内一直显示已经装好的幽灵更新项 —— 用户会以为「装了又出现 / 装不上」。
        # 删缓存而不是写空文件：下次扫描仍会实时重查，不会掩盖网络抖动造成的假空结果。
        try { Remove-Item -LiteralPath $cachePath -Force -ErrorAction SilentlyContinue } catch { }
    }
    return $items
}

# ---------------- winget 目录版本查询（单包） ----------------
function Get-WingetCatalogVersion {
    # 从 winget 目录查询某个包 ID 的最新版本号（查不到返回 $null，绝不猜版本）；带 90 秒超时
    param([string]$Id, [int]$TimeoutSec = 20)
    try {
        # 优先 JSON 输出（winget 1.9+），避免输出语言 / 格式变化导致解析失败。
        # winget 1.29 不支持 --format；与 Get-WingetUpgradeList 共用「不支持」标记，
        # 否则每次刷新版本库（几十个包）都会白启动一次 winget 并写一条错误日志。
        if (-not $script:WingetJsonUnsupported) {
            $r = Invoke-WingetWithTimeout -Arguments @('show', '--id', $Id, '--exact', '--accept-source-agreements', '--format', 'json') -TimeoutSec $TimeoutSec
            if (-not $r.TimedOut) {
                $j = ($r.Output -join "`n") -replace '^\uFEFF', ''
                if ($j -and $j.TrimStart().StartsWith('{')) {
                    $o = $j | ConvertFrom-Json
                    if ($o.Version) { return [string]$o.Version }
                    if ($o.PSObject.Properties['versions'] -and @($o.versions).Count -gt 0) { return [string]$o.versions[-1] }
                } elseif ($j -match '(无法识别|unrecognized|未知).*(--format|参数名称)') {
                    $script:WingetJsonUnsupported = $true
                }
            }
        }
    } catch { }
    try {
        $r2 = Invoke-WingetWithTimeout -Arguments @('show', '--id', $Id, '--exact', '--accept-source-agreements') -TimeoutSec $TimeoutSec
        if (-not $r2.TimedOut) {
            foreach ($line in $r2.Output) {
                if ($line -match '^\s*(版本|Version)\s*[:：]\s*(\S+)') { return $Matches[2] }
            }
        }
    } catch { }
    return $null
}

# ---------------- 安装后回验：读取 winget 认定的本机实际版本 ----------------
function Get-USInstalledWingetVersion {
    <# 安装结束后查一次 winget list，拿「本机实际版本」用于判定是否真的装上了。
       winget 存在「返回 0 但 MSIX 部署失败」的假成功（如 0x80073D02 应用占用），
       也存在「部署报了错但新版本其实已注册」的部分成功；只看退出码都不准。
       解析时从右往左锚定「源 | 版本 | ID」，避免中文名称含空格导致错位。
       查不到返回 $null（不猜版本）。 #>
    param([string]$Id, [int]$TimeoutSec = 45, [switch]$Store)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $null }
    try {
        $listArgs = @('list', '--id', $Id, '--exact', '--accept-source-agreements', '--disable-interactivity')
        if ($Store) { $listArgs += @('--source','msstore') }
        $r = Invoke-WingetWithTimeout -Arguments $listArgs -TimeoutSec $TimeoutSec
        if ($r.TimedOut -or ($Store -and -not $r.Ok)) { return $null }
        foreach ($line in @($r.Output)) {
            if ($line -notmatch '\S') { continue }
            if ($line -match '^\s*-{5,}') { continue }
            if ($line -match '(名称|Name)\s{2,}.*(ID|Id)') { continue }
            $parts = @($line -split '\s+' | Where-Object { $_ })
            if ($parts.Count -lt $(if ($Store) { 3 } else { 4 })) { continue }
            # 列数不固定：无更新时是「名称 ID 版本 源」4 列，有可用更新时会多出「可用」列变 5 列，
            # 且中文软件名本身可能含空格。因此先定位 ID 所在列，再取右侧紧邻列作为本机版本。
            $idx = -1
            for ($i = 0; $i -lt $parts.Count; $i++) {
                if ($parts[$i] -ieq $Id) { $idx = $i; break }
            }
            if ($idx -ge 0 -and ($idx + 1) -lt $parts.Count) { return [string]$parts[$idx + 1] }
        }
    } catch { }
    return $null
}

# ---------------- winget 目录版本批量解析（缓存 + 并发） ----------------
function Get-CachedCatalogVersions {
    <# 批量解析 winget 目录版本：.catalog 文件缓存（默认 12 小时）+ RunspacePool 并发查询。
       只缓存查到的版本，失败的包下次运行重试。返回 hashtable：Id -> 版本字符串或 $null。#>
    param(
        [string[]]$Ids,
        [string]$CachePath,
        [int]$MaxParallel = 4,
        [double]$TtlHours = 12
    )
    $result  = @{}
    $pending = @()

    # 读缓存
    $cache = @{}
    if ($CachePath -and (Test-Path $CachePath)) {
        foreach ($line in (Get-Content $CachePath -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($line -match '^([^|]+)\|([^|]+)\|(\d{12})$') {
                $cache[$Matches[1]] = @{ Version = $Matches[2]; Stamp = $Matches[3] }
            }
        }
    }

    foreach ($id in @($Ids | Where-Object { $_ })) {
        if ($result.ContainsKey($id)) { continue }
        $hit = $cache[$id]
        if ($hit) {
            try {
                if ([datetime]::ParseExact($hit.Stamp, 'yyyyMMddHHmm', $null) -gt (Get-Date).AddHours(-$TtlHours)) {
                    $result[$id] = $hit.Version
                    continue
                }
            } catch { }
        }
        $pending += $id
    }

    if ($pending.Count -gt 0) {
        $iss  = [initialsessionstate]::CreateDefault()
        try { $iss.ImportPSModule((Join-Path $script:USSharedRoot 'UpdateScan.Shared.psm1')) } catch { }
        $pool = [runspacefactory]::CreateRunspacePool(1, [Math]::Max(1, $MaxParallel), $iss, $Host)
        $pool.Open()
        $jobs = @()
        foreach ($id in $pending) {
            $ps = [powershell]::Create(); $ps.RunspacePool = $pool
            [void]$ps.AddScript('param($Id) Get-WingetCatalogVersion -Id $Id').AddArgument($id)
            $emptyIn = New-Object System.Management.Automation.PSDataCollection[psobject]
            $out     = New-Object System.Management.Automation.PSDataCollection[psobject]
            $jobs += @{ Pipe = $ps; Handle = $ps.BeginInvoke($emptyIn, $out); Id = $id; Out = $out; Done = $false; Started = (Get-Date) }
        }
        # 等待全部完成，单包查询 90 秒超时（winget show 正常几秒内返回）
        while (@($jobs | Where-Object { -not $_.Done }).Count -gt 0) {
            Start-Sleep -Milliseconds 300
            foreach ($j in @($jobs | Where-Object { -not $_.Done })) {
                if ($j.Handle.IsCompleted) {
                    $j.Done = $true
                    try {
                        $v = @($j.Out)[0]
                        if ($v) { $result[$j.Id] = [string]$v }
                    } catch { }
                    try { [void]$j.Pipe.EndInvoke($j.Handle) } catch { }
                    $j.Pipe.Dispose()
                } elseif (((Get-Date) - $j.Started).TotalSeconds -gt 90) {
                    $j.Done = $true
                    try { $j.Pipe.Stop() } catch { }
                    try { $j.Pipe.Dispose() } catch { }
                }
            }
        }
        $pool.Close(); $pool.Dispose()

        # 写缓存（只记录查到的版本）
        if ($CachePath) {
            try {
                $all = @{}
                foreach ($line in (Get-Content $CachePath -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                    if ($line -match '^([^|]+)\|([^|]+)\|(\d{12})$') { $all[$Matches[1]] = $line }
                }
                foreach ($k in $result.Keys) {
                    if ($result[$k]) { $all[$k] = ('{0}|{1}|{2}' -f $k, $result[$k], (Get-Date -Format 'yyyyMMddHHmm')) }
                }
                $all.Values | Sort-Object | Set-Content -Path $CachePath -Encoding UTF8
            } catch { }
        }
    }
    return $result
}

# ---------------- 版本号比较 ----------------
function Compare-Version {
    <# 数字段比较两个版本字符串：返回 -1（A<B）、0（相等）、1（A>B），无法比较返回 $null。
       兼容 4.2.0.13 / 12.1.0.29690 / 1.4.1 / 250901 / 2025.10 等格式；非数字段（alpha/beta/rc）忽略。 #>
    param([string]$A, [string]$B)
    if ([string]::IsNullOrWhiteSpace($A) -or [string]::IsNullOrWhiteSpace($B)) { return $null }
    if ($A -eq $B) { return 0 }
    $sa = $A.Trim().TrimStart('v', 'V')
    $sb = $B.Trim().TrimStart('v', 'V')
    $coreA = ($sa -split '\+', 2)[0]
    $coreB = ($sb -split '\+', 2)[0]
    $preA = ''
    $preB = ''
    if ($coreA -match '^(.*?)-(.*)$') { $coreA = $Matches[1]; $preA = $Matches[2] }
    if ($coreB -match '^(.*?)-(.*)$') { $coreB = $Matches[1]; $preB = $Matches[2] }
    $pa = @($coreA -split '[^0-9]+' | Where-Object { $_ -ne '' })
    $pb = @($coreB -split '[^0-9]+' | Where-Object { $_ -ne '' })
    if ($pa.Count -eq 0 -or $pb.Count -eq 0) { return $null }
    $n = [Math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $va = if ($i -lt $pa.Count) { [long]$pa[$i] } else { 0 }
        $vb = if ($i -lt $pb.Count) { [long]$pb[$i] } else { 0 }
        if ($va -lt $vb) { return -1 }
        if ($va -gt $vb) { return 1 }
    }
    # 核心版本相同时，稳定版高于预发布版；两个预发布版按标识段比较。
    if ([string]::IsNullOrWhiteSpace($preA) -and [string]::IsNullOrWhiteSpace($preB)) { return 0 }
    if ([string]::IsNullOrWhiteSpace($preA)) { return 1 }
    if ([string]::IsNullOrWhiteSpace($preB)) { return -1 }
    $qa = @($preA -split '[\.-]')
    $qb = @($preB -split '[\.-]')
    $qn = [Math]::Max($qa.Count, $qb.Count)
    for ($i = 0; $i -lt $qn; $i++) {
        $xa = if ($i -lt $qa.Count) { [string]$qa[$i] } else { '' }
        $xb = if ($i -lt $qb.Count) { [string]$qb[$i] } else { '' }
        if ($xa -eq $xb) { continue }
        $na = 0L; $nb = 0L
        $aNumeric = [long]::TryParse($xa, [ref]$na)
        $bNumeric = [long]::TryParse($xb, [ref]$nb)
        if ($aNumeric -and $bNumeric) {
            if ($na -lt $nb) { return -1 }
            if ($na -gt $nb) { return 1 }
            continue
        }
        if ($aNumeric) { return -1 }
        if ($bNumeric) { return 1 }
        $sc = [string]::Compare($xa, $xb, [StringComparison]::OrdinalIgnoreCase)
        if ($sc -lt 0) { return -1 }
        if ($sc -gt 0) { return 1 }
    }
    return 0
}

# ---------------- 国内软件版本库在线刷新（官网接口） ----------------
$script:USAppDbCacheHours = 1     # 在线版本缓存有效期（小时）
$script:USAppDbRefreshJob  = $null # 后台刷新作业句柄（防重复启动）

function Invoke-UpdateScanWeb {
    <# 抓取网页/接口原始文本；失败返回 $null。PS5.1 需显式启用 TLS1.2。对瞬时网络/TLS 抖动自动重试 1 次。 #>
    param([string]$Url, [hashtable]$Headers, [int]$TimeoutSec = 12, [string]$UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 UpdateScan/3.27', [switch]$HeadRedirect, [switch]$HeadMetadata, [int]$MaxAttempts = 2)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $attempts = [Math]::Max(1, $MaxAttempts)
    for ($try = 1; $try -le $attempts; $try++) {
        try {
            if ($HeadRedirect) {
                $uri = [uri]$Url
                if ($uri.Scheme -ne 'https') { return $null }
                $request = [Net.HttpWebRequest][Net.WebRequest]::Create($uri)
                $request.Method = 'HEAD'
                $request.UserAgent = $UserAgent
                $request.AllowAutoRedirect = $false
                $request.Timeout = $TimeoutSec * 1000
                $response = $request.GetResponse()
                try {
                    if ([int]$response.StatusCode -in 301,302,303,307,308) {
                        return [string]$response.Headers['Location']
                    }
                    return $null
                } finally {
                    $response.Dispose()
                }
            }
            if ($HeadMetadata) {
                if (([uri]$Url).Scheme -ne 'https') { return $null }
                $r = Invoke-WebRequest -Uri $Url -Method Head -MaximumRedirection 0 -Headers $Headers -UserAgent $UserAgent -UseBasicParsing -TimeoutSec $TimeoutSec
                return (@{ETag=([string]($r.Headers['ETag'] -join '')).Trim('"'); Length=([string]($r.Headers['Content-Length'] -join ''))} | ConvertTo-Json -Compress)
            }
            $r = Invoke-WebRequest -Uri $Url -Headers $Headers -UserAgent $UserAgent -UseBasicParsing -TimeoutSec $TimeoutSec
            if ($r.Content -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($r.Content) }
            return [string]$r.Content
        } catch {
            $statusCode = 0
            try {
                if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
                    $statusCode = [int]$_.Exception.Response.StatusCode
                }
            } catch { }
            if ($statusCode -in 400,401,403,404,410) { return $null }
            if ($try -lt $attempts) { Start-Sleep -Milliseconds 450 }
        }
    }
    return $null
}

function Get-USDotNetReleaseComponent {
    param($Manifest, [string]$PackageId)
    if ($PackageId -notmatch '^Microsoft\.DotNet\.(Runtime|DesktopRuntime|AspNetCore|SDK)\.(\d+)$') { return }
    $product = $Matches[1]
    $major = $Matches[2]
    if ($Manifest.'channel-version' -ne "$major.0") { return }
    $section = @{
        Runtime='runtime'; DesktopRuntime='windowsdesktop'; AspNetCore='aspnetcore-runtime'; SDK='sdk'
    }[$product]
    $best = $null
    $component = $null
    foreach ($release in $Manifest.releases) {
        $products = @($release.$section)
        if ($product -eq 'SDK') { $products += @($release.sdks) }
        foreach ($entry in $products) {
            $version = [string]$entry.version
            if ($version -notmatch ('^' + [regex]::Escape($major) + '\.0\.\d+$')) { continue }
            $parsed = $null
            if (-not [version]::TryParse($version, [ref]$parsed)) { continue }
            if (-not $best -or $parsed -gt $best) { $best = $parsed; $component = $entry }
        }
    }
    return $component
}

function Get-USDotNetReleaseVersion {
    param($Manifest, [string]$PackageId)
    $component = Get-USDotNetReleaseComponent -Manifest $Manifest -PackageId $PackageId
    if ($component) { return [string]$component.version }
}

function Get-USDotNetReleaseManifest {
    param([int]$Major)
    $download = Invoke-UpdateScanWeb -Url "https://builds.dotnet.microsoft.com/dotnet/release-metadata/$Major.0/releases.json" -TimeoutSec 8
    try { $download | ConvertFrom-Json -ErrorAction Stop } catch { }
}

function Get-USDotNetComponentVersions {
    param([string[]]$PackageIds)
    $versions = @{}
    $manifests = @{}
    foreach ($id in $PackageIds) {
        if ($id -notmatch '^Microsoft\.DotNet\.(Runtime|DesktopRuntime|AspNetCore|SDK)\.(\d+)$') { continue }
        $channel = $Matches[2]
        if (-not $manifests.ContainsKey($channel)) {
            $manifests[$channel] = Get-USDotNetReleaseManifest -Major ([int]$channel)
        }
        $version = Get-USDotNetReleaseVersion -Manifest $manifests[$channel] -PackageId $id
        if ($version) { $versions[$id] = $version }
    }
    return $versions
}

function Resolve-AppDbVersion {
    <# 按 Api 配置从官方返回内容解析版本号。
       JsonField：按字段链逐级取值（如 channels.Stable.version）；Edge：微软 Edge 专用结构；Regex：正则捕获组 1，可选 TakeMax 取最大。 #>
    param($Api, [string]$Content)
    if ([string]::IsNullOrWhiteSpace($Content)) { return $null }
    try {
        switch ([string]$Api.Kind) {
            'NodeRelease' {
                if ([string]$Api.Major -notmatch '^[1-9]\d*$') { return }
                $best = $null
                foreach ($release in ($Content | ConvertFrom-Json)) {
                    if ($release.version -notmatch '^v(\d+)\.\d+\.\d+$' -or $Matches[1] -ne [string]$Api.Major) { continue }
                    if (-not ($release.files -match '^win-(x64|x86|arm64)-msi$')) { continue }
                    $candidate = $release.version.Substring(1)
                    if (-not $best -or (Compare-Version -A $candidate -B $best) -eq 1) { $best = $candidate }
                }
                return $best
            }
            'VerifiedPackageRelease' {
                $metadata = $Content | ConvertFrom-Json
                if ($Api.ETag -and $metadata.ETag -ceq $Api.ETag -and [string]$metadata.Length -eq [string]$Api.Length) {
                    return [string]$Api.Version
                }
                return $null
            }
            'JsonField' {
                if (-not $Api.Fields) { return $null }
                $cur = $Content | ConvertFrom-Json
                foreach ($f in @($Api.Fields)) {
                    $sf = [string]$f
                    # 支持数组下标字段（如 PyCharm 的 Fields=["PCP","0","version"] 取 reply 数组首元素）
                    if ($cur -is [System.Array]) {
                        $idx = -1
                        if ([int]::TryParse($sf, [ref]$idx) -and $idx -ge 0 -and $idx -lt $cur.Count) {
                            $cur = $cur[$idx]; continue
                        }
                        return $null
                    }
                    $p = $cur.PSObject.Properties[$sf]
                    if (-not $p) { return $null }
                    $cur = $p.Value
                }
                if ($cur -is [System.Array]) {
                    if ($cur.Count -eq 0) { return $null }
                    if ($Api.NumericVersionParts) {
                        if (@($cur | Where-Object { [string]$_ -notmatch '^\d+$' }).Count -gt 0) { return $null }
                        return ($cur -join '.')
                    }
                    $cur = $cur[0]
                }
                return ([string]$cur -replace '^v(?=\d)', '')
            }
            'Edge' {
                $arr = $Content | ConvertFrom-Json
                $prod = @($arr | Where-Object { $_.Product -eq 'Stable' })[0]
                if (-not $prod) { return $null }
                $win = @($prod.Releases | Where-Object { $_.Platform -eq 'Windows' -and $_.Architecture -eq 'x64' })
                if ($win.Count -eq 0) { $win = @($prod.Releases | Where-Object { $_.Platform -eq 'Windows' }) }
                if ($win.Count -eq 0) { return $null }
                return [string]$win[0].ProductVersion
            }
            'Regex' {
                if (-not $Api.Regex) { return $null }
                $ms = [regex]::Matches($Content, [string]$Api.Regex)
                if ($ms.Count -eq 0) { return $null }
                if ($Api.TakeMax) {
                    $best = $null
                    foreach ($m in $ms) {
                        $cand = if ($m.Groups.Count -gt 1) { $m.Groups[1].Value } else { $m.Value }
                        if ([string]::IsNullOrWhiteSpace($cand)) { continue }
                        $cand = $cand -replace '^v(?=\d)', ''
                        if (-not $best -or (Compare-Version -A $cand -B $best) -eq 1) { $best = $cand }
                    }
                    return $best
                }
                return ([string]$ms[0].Groups[1].Value -replace '^v(?=\d)', '')
            }
        }
    } catch { return $null }
    return $null
}

function Invoke-AppDbRefresh {
    # 并发查询已安装软件的版本源。PublisherOnly 仅返回本次核实的官网版本。
    param(
        [string]$DbPath,
        [int]$MaxParallel = 8,
        [int]$OverallTimeoutSec = 40,
        [switch]$PublisherOnly,
        [object[]]$Installed,
        [ref]$StatusRef
    )
    $status = [pscustomobject]@{
        Ok                  = $false
        Requested           = 0
        Succeeded           = 0
        Failed              = 0
        FailedNames         = @()
        PackageChangedNames = @()
        Error               = ''
    }
    if ($StatusRef) { $StatusRef.Value = $status }
    if ([string]::IsNullOrWhiteSpace($DbPath)) { $DbPath = Join-Path $script:USSharedRoot 'appdb.json' }
    if (-not (Test-Path $DbPath)) {
        $status.Error = '版本库文件不存在'
        $status.Failed = 1
        if ($PublisherOnly) { return @{} }
        return $false
    }
    try {
        $db = Get-Content $DbPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        $status.Error = $_.Exception.Message
        $status.Failed = 1
        if ($PublisherOnly) { return @{} }
        return $false
    }

    if ($null -eq $Installed) { $Installed = @(Get-USInstalledSoftware) }
    $installedNames = @($installed | ForEach-Object {[string]$_.DisplayName; [string]$_.USFriendlyName; [string]$_.InstallLocation; [string]$_.DisplayIcon})
    $db.Apps = @(Get-USEffectiveAppDefinitions -Apps @($db.Apps) -Installed $Installed -PublisherOnly:$PublisherOnly)
    # 汇总工作项（把 Api 序列化成 JSON 字符串传递，避免跨 runspace 的对象序列化坑）
    $work = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($app in @($db.Apps)) {
        if ($app.NativeUpdate -eq 'Magpie' -and -not ($installed | Where-Object {
            Get-USRegisteredMagpiePath -Item $_
        } | Select-Object -First 1)) { continue }
        $present=$false
        $candidateNames = if ($app.MatchNameRegex -or $app.MatchPublisherRegex) {
            @($installed | Where-Object { -not $app.MatchPublisherRegex -or [string]$_.Publisher -match [string]$app.MatchPublisherRegex } |
                ForEach-Object {[string]$_.DisplayName; [string]$_.USFriendlyName} |
                Where-Object { -not $app.MatchNameRegex -or $_ -match [string]$app.MatchNameRegex })
        } else { $installedNames }
        foreach ($kw in @($app.Match)) {
            if ($kw -and ($candidateNames | Where-Object { $_ -match [regex]::Escape([string]$kw) } | Select-Object -First 1)) {
                $present = $true
                break
            }
        }
        if(-not $present){continue}
        $api = $app.Api
        if (-not $api) { continue }
        if ($PublisherOnly -and ($api.Kind -eq 'Winget' -or $api.Url -notlike 'https://*')) { continue }
        if ([string]$api.Kind -eq 'Winget') {
            if ([string]::IsNullOrWhiteSpace([string]$api.Id)) { continue }
        } elseif ([string]::IsNullOrWhiteSpace([string]$api.Url)) { continue }
        $work.Add(@{ Name = [string]$app.Name; ApiJson = ($api | ConvertTo-Json -Compress -Depth 5); Wid = $(if (-not $PublisherOnly) { [string]$app.WingetId } else { '' }) })
    }
    $status.Requested = $work.Count
    if ($work.Count -eq 0) {
        $status.Ok = $true
        if ($PublisherOnly) { return @{} }
        return $false
    }

    $versions = @{}
    $packageChanged = @{}
    $worker = {
        param($Name, $ApiJson, $Wid)
        $ProgressPreference = 'SilentlyContinue'
        try { $api = $ApiJson | ConvertFrom-Json } catch { return $null }
        if ([string]$api.Kind -eq 'Winget') {
            $v = Get-WingetCatalogVersion -Id ([string]$api.Id) -TimeoutSec 20
            if (-not [string]::IsNullOrWhiteSpace($v)) { return @{ Name = $Name; Version = $v } }
            return $null
        }
        # GitHub API 对匿名用户限流，且限流后没有任何本机控制手段。
        # 发布页 /releases/latest 会重定向到同版本标签，og:url 中包含实际 tag；
        # 因此 GitHub API 源优先改用官方 HTML 发布页，API 只作为解析失败后的后备。
        $originalApi = $api
        $usesReleasePage = -not $api.PreferApi -and [string]$api.Url -match '^https://api\.github\.com/repos/([^/]+)/([^/]+)/releases/latest(?:[?#].*)?$'
        if ($usesReleasePage) {
            $owner = [string]$Matches[1]
            $repo = [string]$Matches[2]
            $api = [pscustomobject]@{
                Kind = 'Regex'
                Url = ('https://github.com/{0}/{1}/releases/latest' -f $owner, $repo)
                Regex = '<meta\s+property="og:url"\s+content="[^"]+/releases/tag/([^"\s]+)"'
            }
        }
        $headers = @{}
        if ($api.Headers) {
            foreach ($p in $api.Headers.PSObject.Properties) { $headers[[string]$p.Name] = [string]$p.Value }
        }
        $fetchArgs = @{ Url = [string]$api.Url; Headers = $headers }
        if ($api.HeadRedirect) { $fetchArgs.HeadRedirect = $true }
        if ($api.Kind -eq 'VerifiedPackageRelease') { $fetchArgs.HeadMetadata = $true }
        $content = Invoke-UpdateScanWeb @fetchArgs
        $v = Resolve-AppDbVersion -Api $api -Content $content
        if ([string]::IsNullOrWhiteSpace($v) -and $api.Kind -eq 'VerifiedPackageRelease' -and -not [string]::IsNullOrWhiteSpace($content)) {
            return @{ Name = $Name; Version = ''; PackageChanged = $true }
        }
        # 发布页偶尔滞后。仅用已核验的同一发行包补充，不能覆盖更新的实时版本。
        $reviewed = $originalApi.ReviewedPackage
        if ($reviewed.Kind -eq 'VerifiedPackageRelease' -and $reviewed.Url -like 'https://*' -and
            (!$v -or (Compare-Version -A $reviewed.Version -B $v) -eq 1)) {
            $metadata = Invoke-UpdateScanWeb -Url $reviewed.Url -HeadMetadata -TimeoutSec 6
            $verified = Resolve-AppDbVersion -Api $reviewed -Content $metadata
            if ($verified) { $v = $verified }
        }
        if ([string]::IsNullOrWhiteSpace($v) -and $usesReleasePage) {
            $apiHeaders = @{ 'Accept' = 'application/vnd.github+json' }
            if ($originalApi.Headers) {
                foreach ($p in $originalApi.Headers.PSObject.Properties) { $apiHeaders[[string]$p.Name] = [string]$p.Value }
            }
            $apiContent = Invoke-UpdateScanWeb -Url ([string]$originalApi.Url) -Headers $apiHeaders
            $v = Resolve-AppDbVersion -Api $originalApi -Content $apiContent
        }
        # 主源（多为 GitHub API）偶发失败（未鉴权限流 / 网络抖动）会静默漏报更新。
        # 若该软件另有 winget 包标识，则回退到 winget 目录版本（更稳定、不限流），避免漏检。
        if ([string]::IsNullOrWhiteSpace($v) -and -not [string]::IsNullOrWhiteSpace($Wid)) {
            $v = Get-WingetCatalogVersion -Id $Wid -TimeoutSec 20
        }
        if ([string]::IsNullOrWhiteSpace($v)) { return $null }
        return @{ Name = $Name; Version = $v }
    }

    $pool = $null
    $handles = [System.Collections.Generic.List[hashtable]]::new()
    $deadlineUtc = [DateTime]::UtcNow.AddSeconds([Math]::Max(5, $OverallTimeoutSec))
    try {
        $pool = New-UpdateScanRunspacePool -MaxParallel $MaxParallel
        $pool.Open()
        foreach ($w in $work) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($worker).AddArgument($w.Name).AddArgument($w.ApiJson).AddArgument($w.Wid)
            $h = @{ Ps = $ps; Async = $null; Name = $w.Name; Stop = $null }
            $handles.Add($h)
            $h.Async = $ps.BeginInvoke()
        }
        foreach ($h in $handles) {
            $remainingMs = [int][Math]::Max(0, ($deadlineUtc - [DateTime]::UtcNow).TotalMilliseconds)
            $finished = $h.Async.IsCompleted
            if (-not $finished -and $remainingMs -gt 0) {
                try { $finished = $h.Async.AsyncWaitHandle.WaitOne($remainingMs) } catch { $finished = $false }
            }
            if (-not $finished) { continue }
            try {
                $out = $h.Ps.EndInvoke($h.Async)
                foreach ($o in @($out)) {
                    if (-not $o) { continue }
                    # 双重防护：返回值必须属于本句柄提交的那个软件，且版本号形态合法。
                    # 并发环境下任何串名都会立刻被发现并丢弃，绝不写进缓存。
                    if ([string]$o.Name -ne [string]$h.Name) { continue }
                    if ($o.PackageChanged) {
                        $packageChanged[[string]$o.Name] = $true
                        continue
                    }
                    $vv = [string]$o.Version
                    if ($vv -notmatch '^v?\d[\d\.]*[0-9A-Za-z\-\+\.]*$') { continue }
                    $versions[[string]$o.Name] = $vv
                }
            } catch { }
        }
    } catch {
        $status.Error = $_.Exception.Message
    } finally {
        # 先同时取消未完成查询，再回收，避免逐个等待慢请求。
        foreach ($h in $handles) {
            if ($h.Async -and -not $h.Async.IsCompleted) {
                try { $h.Stop = $h.Ps.BeginStop($null, $null) } catch { }
            }
        }
        foreach ($h in $handles) {
            if ($h.Stop) { try { $h.Ps.EndStop($h.Stop) } catch { } }
            try { $h.Ps.Dispose() } catch { }
        }
        if ($pool) { try { $pool.Close() } catch { }; try { $pool.Dispose() } catch { } }
    }

    $packageChangedNames = @($packageChanged.Keys | Sort-Object -Unique)
    $failedNames = @(
        $work |
            Where-Object { -not $versions.ContainsKey([string]$_.Name) -and -not $packageChanged.ContainsKey([string]$_.Name) } |
            ForEach-Object { [string]$_.Name } |
            Sort-Object -Unique
    )
    $status.Succeeded = $versions.Count
    $status.FailedNames = @($failedNames)
    $status.PackageChangedNames = @($packageChangedNames)
    $status.Failed = @($failedNames).Count
    $status.Ok = ($status.Failed -eq 0 -and [string]::IsNullOrWhiteSpace([string]$status.Error))
    if ($PublisherOnly) { return $versions }
    $cachePath = Resolve-USAppDbCachePath -DbPath $DbPath
    try {
        [ordered]@{ SchemaVersion=2; Updated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Versions = $versions; Failed=$failedNames } |
                        ConvertTo-Json -Compress -Depth 6 | ForEach-Object {
                $tempCache=$cachePath+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
                [IO.File]::WriteAllText($tempCache,$_,(New-Object Text.UTF8Encoding($true)))
                Move-Item -LiteralPath $tempCache -Destination $cachePath -Force
            }
    } catch { return $false }
    return $true
}

function Start-AppDbRefreshJob {
    <# 后台（独立进程）刷新版本库，防重复启动。完成后写缓存，下一次扫描自动生效，不阻塞界面。 #>
    param([string]$DbPath)
    if ([string]::IsNullOrWhiteSpace($DbPath)) { $DbPath = Join-Path $script:USSharedRoot 'appdb.json' }
    if ($script:USAppDbRefreshJob) {
        $st = (Get-Job -Id $script:USAppDbRefreshJob.Id -ErrorAction SilentlyContinue).State
        if ($st -eq 'Running') { return }
    }
    $psm1 = Join-Path $script:USSharedRoot 'UpdateScan.Shared.psm1'
    $script:USAppDbRefreshJob = Start-Job -ScriptBlock {
        param($Mod, $Db)
        Import-Module $Mod -Force
        Invoke-AppDbRefresh -DbPath $Db
    } -ArgumentList $psm1, $DbPath
}

# ---------------- 统一已安装软件枚举（修复「扫描不全」） ----------------
function Test-USOneDrivePhotosHelperEntry {
    <# 微软 OneDrive 会注册名为「照片」的局部卸载项，实际不是 Microsoft Store 照片应用。
       只按卸载命令的专用参数识别并隐藏，保留真正的 Microsoft.Windows.Photos 商店应用。 #>
    param($Item)
    if ($null -eq $Item) { return $false }
    $name = [string]$Item.DisplayName
    $uninstall = [string]$Item.UninstallString
    $icon = [string]$Item.DisplayIcon
    return (
        $name -in @('照片', 'Photos') -and
        $uninstall -match '(?i)OneDriveSetup\.exe.*partialodphotosremoval' -and
        $icon -match '(?i)Microsoft OneDrive\\OneDrive\.App\.exe'
    )
}

function Read-USSteamKeyValues {
    param([string]$Path)
    try { $content = [IO.File]::ReadAllText($Path) } catch { return }
    $stack = New-Object 'System.Collections.Generic.Stack[hashtable]'
    $root = @{}
    $stack.Push($root)
    $key = $null
    foreach ($token in [regex]::Matches($content, '//[^\r\n]*|"(?<value>(?:\\.|[^"\\])*)"|[{}]')) {
        switch ($token.Value) {
            '{' {
                if (-not $key) { return }
                $child = @{}
                $stack.Peek()[$key] = $child
                $stack.Push($child)
                $key = $null
            }
            '}' {
                if ($key -or $stack.Count -lt 2) { return }
                [void]$stack.Pop()
            }
            default {
                if (-not $token.Groups['value'].Success) { continue }
                $value = $token.Groups['value'].Value.Replace('\\', '\').Replace('\"', '"')
                if ($null -eq $key) { $key = $value }
                else { $stack.Peek()[$key] = $value; $key = $null }
            }
        }
    }
    if ($stack.Count -eq 1 -and $null -eq $key) { return $root }
}

function Get-USSteamRoot {
    foreach ($probe in @(
        @{Key='HKCU:\Software\Valve\Steam'; Property='SteamPath'}
        @{Key='HKLM:\Software\WOW6432Node\Valve\Steam'; Property='InstallPath'}
        @{Key='HKLM:\Software\Valve\Steam'; Property='InstallPath'}
    )) {
        $entry = Get-ItemProperty -LiteralPath $probe.Key -ErrorAction SilentlyContinue
        $path = [string]$entry.($probe.Property)
        if ($path -notmatch '^[A-Za-z]:[\\/]') { continue }
        try { $path = [IO.Path]::GetFullPath($path) } catch { continue }
        if (Test-Path -LiteralPath (Join-Path $path 'steam.exe') -PathType Leaf) { return $path }
    }
}

function Get-USExecutableMachine {
    param([string]$Path)
    try {
        $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
        try {
            $reader = New-Object IO.BinaryReader($stream)
            if ($reader.ReadUInt16() -ne 0x5A4D) { return }
            $stream.Position = 0x3c
            $stream.Position = $reader.ReadUInt32()
            if ($reader.ReadUInt32() -ne 0x4550) { return }
            return $reader.ReadUInt16()
        } finally { $stream.Dispose() }
    } catch { }
}

function Get-USSteamClientPlatform {
    param([string]$Root)
    switch (Get-USExecutableMachine -Path (Join-Path $Root 'steam.exe')) {
        0x014c { return 'win32' }
        0x8664 { return 'win64' }
    }
}

function Get-USSteamLibraryFolders {
    param([string]$Root)
    if (-not $Root) { return }
    $steamApps = Join-Path $Root 'steamapps'
    $libraries = Read-USSteamKeyValues -Path (Join-Path $steamApps 'libraryfolders.vdf')
    $folders = [ordered]@{}
    $folders[[IO.Path]::GetFullPath($steamApps).TrimEnd('\')] = $steamApps
    if ($libraries -and $libraries.libraryfolders -is [hashtable]) {
        foreach ($key in ($libraries.libraryfolders.Keys | Where-Object { $_ -match '^\d{1,9}$' } | Sort-Object {[int]$_})) {
            $library = $libraries.libraryfolders[$key]
            $path = if ($library -is [hashtable]) { [string]$library.path } else { [string]$library }
            if ($path -notmatch '^[A-Za-z]:[\\/]') { continue }
            try {
                $folder = [IO.Path]::GetFullPath((Join-Path $path 'steamapps')).TrimEnd('\')
                $folders[$folder] = $folder
            } catch { }
        }
    }
    return $folders.Values
}

function Get-USSteamInventory {
    param([string]$Root = (Get-USSteamRoot), [string]$AppId)
    if (-not $Root) { return }
    if (-not $AppId -or $AppId -eq 'client') {
        $platform = Get-USSteamClientPlatform -Root $Root
        $current = ''
        if ($platform) {
            $installedManifest = Read-USSteamKeyValues -Path (Join-Path $Root "package\steam_client_$platform.manifest")
            if ($installedManifest -and [string]$installedManifest[$platform].version -match '^[1-9]\d{8,11}$') {
                $current = [string]$installedManifest[$platform].version
            }
        }
        [pscustomobject]@{
            DisplayName='Steam'; DisplayVersion=$current; Publisher='Valve'; InstallLocation=$Root
            USSource='Steam'; USKey='steam:client'; USSteamAppId='client'; USKind='应用'
            USSteamPlatform=$platform; USSteamBeta=(Test-Path -LiteralPath (Join-Path $Root 'package\beta') -PathType Leaf)
        }
        if ($AppId -eq 'client') { return }
    }
    $apps = [ordered]@{}
    $filter = if ($AppId) { "appmanifest_$AppId.acf" } else { 'appmanifest_*.acf' }
    foreach ($folder in (Get-USSteamLibraryFolders -Root $Root)) {
        foreach ($file in (Get-ChildItem -LiteralPath $folder -Filter $filter -File -ErrorAction SilentlyContinue)) {
            if ($file.Name -notmatch '^appmanifest_([1-9]\d{0,9})\.acf$') { continue }
            $id = $Matches[1]
            if ($AppId -and $id -ne $AppId) { continue }
            $manifest = Read-USSteamKeyValues -Path $file.FullName
            if (-not $manifest) { continue }
            $state = $manifest.AppState
            $leaf = [string]$state.installdir
            if ([string]$state.appid -ne $id -or [string]$state.buildid -notmatch '^[1-9]\d{0,11}$' -or
                -not $leaf -or $leaf -in '.', '..' -or $leaf.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) { continue }
            $gamePath = Join-Path (Join-Path $folder 'common') $leaf
            if (-not (Test-Path -LiteralPath $gamePath -PathType Container)) { continue }
            if ($apps.Contains($id)) { $apps[$id].USSteamAmbiguous = $true; continue }
            $flags = 0L
            if (-not [long]::TryParse([string]$state.StateFlags, [ref]$flags) -or $flags -lt 0) { $flags = 0L }
            if ($flags -band (1 -bor 2048)) { continue } # Uninstalled / Uninstalling
            $updateRequired = [bool]($flags -band 2)
            # Update running, paused, started, preallocating, downloading, staging, committing or stopping.
            $updateInProgress = [bool]($flags -band (256+512+1024+524288+1048576+2097152+4194304+8388608))
            $target = [string]$state.TargetBuildID
            if (-not ($updateRequired -or $updateInProgress) -or $target -notmatch '^[1-9]\d{0,11}$' -or
                $target -eq [string]$state.buildid) { $target = '' }
            $name = if ($state.name) { [string]$state.name } else { "Steam App $id" }
            $apps[$id] = [pscustomobject]@{
                DisplayName=$name; DisplayVersion=[string]$state.buildid; Publisher=''; InstallLocation=$gamePath
                USSource='Steam'; USKey="steam:$id"; USKind=$(if ($id -eq '228980') { '系统组件' } else { '应用' })
                USSteamAppId=$id; USSteamTarget=$target; USSteamPending=$updateRequired
                USSteamInProgress=$updateInProgress
                USSteamAmbiguous=$false
            }
        }
    }
    $apps.Values
}

function Get-USSteamScan {
    param([object[]]$Installed)
    $client = $Installed | Where-Object USSteamAppId -eq 'client' | Select-Object -First 1
    $scan = [pscustomobject]@{ Client=$client; Queried=$false; Latest=''; VersionUrl=''; Updates=@() }
    if (-not $client) { return $scan }
    $ready = New-Object 'System.Collections.Generic.List[object]'
    if (-not $client.USSteamBeta -and $client.USSteamPlatform -in 'win32','win64') {
        $platform = [string]$client.USSteamPlatform
        $scan.Queried = $true
        $scan.VersionUrl = "https://client-update.akamai.steamstatic.com/steam_client_$platform"
        $release = Invoke-UpdateScanWeb -Url $scan.VersionUrl -TimeoutSec 6
        if ($release -match ('^\s*"' + $platform + '"\s*\{\s*"version"\s*"([1-9]\d{8,11})"')) {
            $scan.Latest = $Matches[1]
        }
        if ((Compare-Version -A $scan.Latest -B ([string]$client.DisplayVersion)) -eq 1) {
            $ready.Add([pscustomobject]@{
                Name='Steam'; Id='steam:client'; CurrentVersion=$client.DisplayVersion; AvailableVersion=$scan.Latest
                Note='由 Valve 客户端检查并应用更新。'
            })
        }
    }
    foreach ($app in $Installed) {
        if ([string]$app.USSteamAppId -notmatch '^[1-9]\d{0,9}$' -or $app.USKind -eq '系统组件' -or
            $app.USSteamAmbiguous -or -not ($app.USSteamPending -or $app.USSteamInProgress)) { continue }
        $ready.Add([pscustomobject]@{
            Name=$app.DisplayName; Id=$app.USKey; CurrentVersion=$app.DisplayVersion; AvailableVersion=$app.USSteamTarget
            Note='Steam 已发现或正在下载更新。勾选后打开 Steam 下载管理，按 Steam 的下载设置处理。'
        })
    }
    $scan.Updates = @(foreach ($item in $ready) {
        [pscustomobject]@{
            Name=$item.Name; Id=$item.Id; WingetId=''; CatalogSource=''; PublisherCatalogMatch=$false; InstallVersion=''
            CurrentVersion=$item.CurrentVersion; AvailableVersion=$item.AvailableVersion
            Source='Steam'; Action='Steam 更新'; Url='steam://open/downloads'; Launch=''; Note=$item.Note; Excluded='否'; ManualOnly=$false
        }
    })
    return $scan
}

function Start-USSteamNativeUpdate {
    param([string]$Root, [switch]$Client)
    $exe = Join-Path $Root 'steam.exe'
    $signature = Get-AuthenticodeSignature -LiteralPath $exe
    if ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) -notin 'Valve Corp.', 'Valve Corporation') {
        throw 'Steam.exe 的 Valve 签名无法核实。'
    }
    $command = if ($Client) { 'steam://checkforupdates' } else { 'steam://open/downloads' }
    Start-Process -FilePath $exe -WorkingDirectory $Root -ArgumentList @('-silent', $command) -ErrorAction Stop
}

function Invoke-USSteamUpdate {
    param($Item, [switch]$UserAuthorized, [ValidateRange(0,60)][int]$WaitSeconds = 12)
    $result = [pscustomobject]@{ Ok=$false; Pending=$false; ExitCode=-1; Msg=''; Origin='Steam' }
    if (-not $UserAuthorized -or $Item.Action -ne 'Steam 更新' -or $Item.Excluded -eq '是' -or
        [string]$Item.Id -notmatch '^steam:(client|[1-9]\d{0,9})$') {
        $result.Msg = 'Steam 更新需要勾选有效的本机项目。'
        return $result
    }
    $id = $Matches[1]
    try {
        $root = Get-USSteamRoot
        if (-not $root) { throw '找不到本机 Steam 客户端。' }
        $before = Get-USSteamInventory -Root $root -AppId $id
        if (-not $before -or $before.USSteamAmbiguous) { throw '无法唯一定位 Steam 项目，请重新扫描。' }
        $isClient = $id -eq 'client'
        $target = [string]$Item.AvailableVersion
        if ($isClient) {
            $official = Get-USSteamScan -Installed @($before)
            if (-not $official.Latest -or $official.Latest -ne $target) { throw 'Valve 已发布新清单或暂时无法核实，请重新扫描。' }
            if ((Compare-Version -A $before.DisplayVersion -B $target) -ge 0 -and $before.DisplayVersion) {
                $result.Ok = $true; $result.ExitCode = 0
                $result.Msg = "Steam 客户端已回验到 $($before.DisplayVersion)。"
                return $result
            }
        } else {
            if ($before.USKind -eq '系统组件') { throw '此 Steam 组件由客户端统一维护。' }
            if ($target -and $before.DisplayVersion -eq $target -and -not ($before.USSteamPending -or $before.USSteamInProgress)) {
                $result.Ok = $true; $result.ExitCode = 0
                $result.Msg = "Steam 游戏已回验到 Build $target。"
                return $result
            }
            if (-not ($before.USSteamPending -or $before.USSteamInProgress) -or
                ($target -and $before.USSteamTarget -ne $target)) { throw 'Steam 游戏队列已变化，请重新扫描。' }
        }
        Start-USSteamNativeUpdate -Root $root -Client:$isClient
        $deadline = [datetime]::UtcNow.AddSeconds($WaitSeconds)
        do {
            $after = Get-USSteamInventory -Root $root -AppId $id
            $build = [string]$after.DisplayVersion
            if ($build -and -not $after.USSteamAmbiguous) {
                $verified = if ($isClient) {
                    $after.USSteamPlatform -eq $before.USSteamPlatform -and -not $after.USSteamBeta -and
                        (Compare-Version -A $build -B $target) -ge 0
                } else {
                    -not ($after.USSteamPending -or $after.USSteamInProgress) -and
                        $(if ($target) { $build -eq $target } else { $build -ne $before.DisplayVersion })
                }
                if ($verified) {
                    $result.Ok = $true; $result.ExitCode = 0
                    $result.Msg = "Steam 已回验到 $build。"
                    return $result
                }
            }
            if ([datetime]::UtcNow -ge $deadline) { break }
            Start-Sleep -Seconds 1
        } while ($true)
        $result.Pending = $true; $result.ExitCode = 0
        $result.Msg = if ($isClient) { '已启动 Valve 更新检查，等待 Steam 应用更新。' }
            else { '已打开 Steam 下载管理。游戏更新按 Steam 登录状态、队列和下载设置继续。' }
    } catch { $result.Msg = $_.Exception.Message }
    return $result
}

function Get-USPathPowerShell {
    param([object[]]$Installed)

    $packageRoots = @(foreach ($item in $Installed) {
        if ($item.USPackageName -and $item.InstallLocation) {
            ([string]$item.InstallLocation).TrimEnd('\','/') + '\'
        }
    })
    foreach ($command in @(Get-Command pwsh.exe -CommandType Application -All -ErrorAction SilentlyContinue)) {
        $path = ([string]$command.Source).Replace('/','\')
        if (-not $path -or $path -match '\\(?:WindowsApps|ModifiableWindowsApps)\\') { continue }
        if ($packageRoots | Where-Object { $path.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }) { continue }

        $file = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        $info = $file.VersionInfo
        if ($info.ProductName -eq 'PowerShell' -and $info.CompanyName -eq 'Microsoft Corporation' -and
            $info.ProductVersion -match '^(7\.\d+\.\d+)(?:\.0)?(?:\s|\+|$)') {
            return [pscustomobject]@{
                DisplayName='PowerShell 7'; DisplayVersion=$Matches[1]; Publisher='Microsoft Corporation'
                USSource='便携/PATH'; USKey=$path; USKind='独立软件'
                DisplayIcon=$path; InstallLocation=(Split-Path -Parent $path)
            }
        }
    }
}

function Get-USInstalledSoftware {
    <# 供 GUI「软件清单」与 Get-DomesticUpgrades 共用的完整枚举。
       覆盖 4 个注册表卸载项视图（HKLM/HKCU x 64/32）、Microsoft Store 应用，
       以及未被注册表记录的便携版目录候选。
       旧版只读 3 个路径，既漏 HKCU\WOW6432Node，也漏全部 Store 应用；
       Sort-Object DisplayName -Unique 还会把同名不同版本的条目合并掉。
       返回对象保留 DisplayName / DisplayVersion / Publisher / InstallLocation /
       UninstallString / DisplayIcon / EstimatedSize / InstallDate 等原始属性，
       并附加 USSource（来源）、USKey（键或包名），兼容 Resolve-AppLaunchPath。
       只读：不写注册表、不删除文件、不改动系统组件。 #>
    param(
        [switch]$NoStoreApps,
        [switch]$NoPortable,
        [switch]$IncludePathTools
    )

    $views = @(
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*';                Label = 'HKLM 64位' },
        @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'; Label = 'HKLM 32位' },
        @{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*';                Label = 'HKCU 64位' },
        @{ Path = 'HKCU:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'; Label = 'HKCU 32位' }
    )

    $out = New-Object System.Collections.Generic.List[object]
    foreach ($v in $views) {
        foreach ($it in @(Get-ItemProperty -Path $v.Path -ErrorAction SilentlyContinue)) {
            if (-not $it.DisplayName) { continue }
            if (Test-USOneDrivePhotosHelperEntry -Item $it) { continue }
            try { $it | Add-Member -NotePropertyName USSource -NotePropertyValue $v.Label -Force } catch { }
            try { $it | Add-Member -NotePropertyName USKey -NotePropertyValue ([string]$it.PSPath) -Force } catch { }
            $out.Add($it)
        }
    }

    # Store / UWP 应用完全不写卸载项注册表，必须单独取。
    # Get-AppxPackage 的 Name 是包名（Microsoft.WindowsCalculator、1527c705-… 这类 GUID），
    # 直接当软件名显示会让清单里塞满技术 ID。用开始菜单的显示名做映射（有界面应用才有），
    # 剩下的多为系统 UWP 组件（BrokerPlugin / WinAppRuntime / AccountsControl…），标为「系统组件」，
    # 不再混作应用软件；包名保留在 USPackageName / DisplayName，避免破坏既有匹配。
    if (-not $NoStoreApps) {
        $friendlyMap = @{}
        foreach ($s in @(Get-StartApps -ErrorAction SilentlyContinue)) {
            if ($s.AppID -match '^([^!]+)!') {
                $pf = $Matches[1]
                if (-not $friendlyMap.ContainsKey($pf)) { $friendlyMap[$pf] = [string]$s.Name }
            }
        }
        foreach ($a in @(Get-AppxPackage -ErrorAction SilentlyContinue)) {
            if ($a.IsFramework) { continue }
            $pkg = [string]$a.Name
            $pf  = [string]$a.PackageFamilyName
            $friendly = if ($friendlyMap.ContainsKey($pf)) { $friendlyMap[$pf] } else { '' }
            $kind = if ($friendly) { '应用' } else { '系统组件' }
            $out.Add([pscustomobject]@{
                DisplayName     = $pkg
                DisplayVersion  = [string]$a.Version
                Publisher       = [string]$a.Publisher
                InstallLocation = [string]$a.InstallLocation
                EstimatedSize   = $null
                InstallDate     = ''
                UninstallString = ''
                DisplayIcon     = ''
                USSource        = 'Microsoft Store'
                USKey           = [string]$a.PackageFullName
                USFriendlyName  = $friendly
                USPackageName   = $pkg
                USPackageFamilyName = $pf
                USKind          = $kind
            })
        }
    }

    # 便携 / 绿色软件：不写卸载项，只能从常见安装目录反推（仅供参考）
    if (-not $NoPortable) {
        $roots = New-Object System.Collections.Generic.List[string]
        if ($env:ProgramFiles -and (Test-Path -LiteralPath $env:ProgramFiles)) { $roots.Add($env:ProgramFiles) }
        $pf86 = ${env:ProgramFiles(x86)}
        if ($pf86 -and (Test-Path -LiteralPath $pf86) -and (-not $roots.Contains($pf86))) { $roots.Add($pf86) }
        $localProgs = Join-Path $env:LOCALAPPDATA 'Programs'
        if (Test-Path -LiteralPath $localProgs) { $roots.Add($localProgs) }

        $knownPaths = @($out | Where-Object { $_.InstallLocation -and ([string]$_.InstallLocation).Length -gt 20 } |
            ForEach-Object { (([string]$_.InstallLocation) -replace '"','').TrimEnd('\').ToLower() } | Sort-Object -Unique)
        $skipPattern = '^(Common Files|Windows|Microsoft\.NET|MSBuild|dotnet|Reference Assemblies|Package Cache|InstallShield|WindowsApps|Internet Explorer|Windows Media Player|Windows NT|Uninstall Information|WindowsPowerShell|Windows Kits|ModifiableWindowsApps|Microsoft Update Health Tools|Desktop Layer)'

        foreach ($root in $roots) {
            foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)) {
                if ($dir.Name -match $skipPattern) { continue }
                $p = $dir.FullName.ToLower().TrimEnd('\')
                $known = $false
                foreach ($kp in $knownPaths) {
                    if ($kp -and ($p.StartsWith($kp) -or $kp.StartsWith($p + '\'))) { $known = $true; break }
                }
                if ($known) { continue }
                $exes = @()
                $exes += @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.exe' -File -Force -ErrorAction SilentlyContinue)
                if ($exes.Count -eq 0) {
                    foreach ($sub in @(Get-ChildItem -LiteralPath $dir.FullName -Directory -Force -ErrorAction SilentlyContinue | Select-Object -First 10)) {
                        $exes += @(Get-ChildItem -LiteralPath $sub.FullName -Filter '*.exe' -File -Force -ErrorAction SilentlyContinue | Select-Object -First 2)
                    }
                }
                if ($exes.Count -eq 0) { continue }
                # 绿色软件没有卸载项，版本只能从 exe 的版本资源读取。
                # 目录里常混有主程序 / 卸载器 / 更新器 / 第三方安装包，Get-ChildItem 顺序不稳定，
                # 旧逻辑直接取第一个 exe 会拿到卸载器的旧版本（WXWork 5.0.12.1001）、
                # 无版本资源的辅助程序（ldplayer9box），甚至把别家安装包当成该软件（Clash.Verge → Bandicam）。
                # 这里按「版本资源完整度 + 主程序特征 + 文件体积」打分，选最可信的那个 exe。
                $cands = New-Object System.Collections.Generic.List[object]
                foreach ($exe in $exes) {
                    $pn = ''; $pver = ''; $fver = ''; $comp = ''
                    try {
                        $vi = $exe.VersionInfo
                        $pn   = ([string]$vi.ProductName).Trim()
                        $pver = ([string]$vi.ProductVersion).Trim()
                        $fver = ([string]$vi.FileVersion).Trim()
                        $comp = ([string]$vi.CompanyName).Trim()
                    } catch { }
                    if ([string]::IsNullOrWhiteSpace($pver)) { $pver = $fver }
                    $score = 0
                    if ($pver) { $score += 100 }
                    if ($pn)   { $score += 40 }
                    if ($comp) { $score += 20 }
                    $low = $exe.Name.ToLowerInvariant()
                    if ($low -match 'uninstall|setup|installer|update|updater|crashpad|卸载|修复') { $score -= 60 }
                    $score += [math]::Min([int]($exe.Length / 1MB), 60)
                    $cands.Add([pscustomobject]@{
                        Exe = $exe; ProductName = $pn; Version = $pver
                        Company = $comp; Score = $score
                    })
                }
                $best = @($cands | Sort-Object Score -Descending | Select-Object -First 1)[0]
                if (-not $best) { continue }
                $pv  = [string]$best.Version
                $pub = [string]$best.Company
                $prodName = [string]$best.ProductName
                # 目录名常不是产品名（Clash.Verge → Bandicam、Google → Google Updater、
                # Kingsoft → WPS Office）。保留目录名以兼容既有匹配，同时给每条便携候选分级：
                # 独立软件（产品名与目录一致）/ 组件目录（别的软件的内部组件）/ 第三方安装包。
                # 旧版把 11 个目录全部当独立软件列出，其中 9 个其实是组件或安装包，属于清单失真。
                $dirNorm  = (([string]$dir.Name) -replace '[\s_\-\.]+','').ToLowerInvariant()
                $prodNorm = ($prodName -replace '[\s_\-\.]+','').ToLowerInvariant()
                $exeLow   = ([string]$best.Exe.Name).ToLowerInvariant()
                $isHelper = $prodNorm -match 'updater|update|setup|install|service|component|runtime|sdk|shell|menu|sync|helper'
                $isSetup  = $exeLow -match 'setup|installer|bdcamsetup'
                if ($prodName -and -not $isHelper -and
                    ($dirNorm -eq $prodNorm -or $prodNorm.Contains($dirNorm) -or $dirNorm.Contains($prodNorm))) {
                    $pKind = '独立软件'; $pFriendly = $prodName
                } elseif ($isSetup -or $prodNorm -match 'setup|install') {
                    $pKind = '第三方安装包'; $pFriendly = ''
                } else {
                    $pKind = '组件目录'; $pFriendly = $prodName
                }
                $out.Add([pscustomobject]@{
                    DisplayName     = [string]$dir.Name
                    DisplayVersion  = $pv
                    Publisher       = $pub
                    InstallLocation = [string]$dir.FullName
                    EstimatedSize   = $null
                    InstallDate     = ''
                    UninstallString = ''
                    DisplayIcon     = [string]$best.Exe.FullName
                    USSource        = '便携/未注册(候选)'
                    USKey           = [string]$dir.FullName
                    USProductName   = $prodName
                    USExeName       = [string]$best.Exe.Name
                    USFriendlyName  = $pFriendly
                    USPackageName   = ''
                    USKind          = $pKind
                })
            }
        }
    }

    if (-not $NoPortable) {
        foreach ($item in @(Get-USDesktopSoftware -Known $out.ToArray())) { $out.Add($item) }
        if ($IncludePathTools -and -not ($out | Where-Object {
            $_.DisplayName -match '^(?:Microsoft\s+)?PowerShell 7(?:$|[.\s-])' -or $_.USPackageName -eq 'Microsoft.PowerShell'
        } | Select-Object -First 1)) {
            $pathPowerShell = Get-USPathPowerShell -Installed $out.ToArray()
            if ($pathPowerShell) { $out.Add($pathPowerShell) }
        }
    }

    foreach ($steam in @(Get-USSteamInventory)) {
        $key = if ($steam.USSteamAppId -eq 'client') { 'Steam' } else { "Steam App $($steam.USSteamAppId)" }
        $arp = $out | Where-Object PSChildName -eq $key | Select-Object -First 1
        if ($arp) {
            $arp | Add-Member -NotePropertyName USRegistrySource -NotePropertyValue $arp.USSource -Force
            foreach ($prop in $steam.PSObject.Properties) {
                if ($prop.Name -eq 'Publisher' -and -not $prop.Value) { continue }
                $arp | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
            }
        } else { $out.Add($steam) }
    }

    # 去重：名称 + 版本 + 发布者相同视为同一软件；保留同名不同版本 / 不同架构的条目
    $seen = @{}
    $result = New-Object System.Collections.Generic.List[object]
    foreach ($it in $out) {
        $k = if ($it.USSteamAppId) { [string]$it.USKey } else { ("{0}|{1}|{2}" -f $it.DisplayName, $it.DisplayVersion, $it.Publisher).ToLower() }
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        $result.Add($it)
    }
    # 归一名称：剥离尾部版本号、架构后缀与标点，供统计去重 / 版本库匹配使用；
    # 不动 DisplayName，避免破坏既有匹配与右键卸载逻辑。
    # 例：Clash Verge 与 Clash.Verge → clashverge；OCS Desktop 与 OCS Desktop 2.9.24 → ocsdesktop。
    foreach ($it in $result) {
        $k = ([string]$it.DisplayName).ToLowerInvariant()
        $k = $k -replace '\(x64\)|\(x86\)|\(user\)|\(machine\)|（x64）|（x86）', ''
        $k = $k -replace '64位|32位', ''
        $k = $k -replace '版本', ''
        $k = $k -replace '[\s_\-\.]+', ''
        $k = $k -replace 'v?\d[\d\.\+]*$', ''
        $it | Add-Member -NotePropertyName USNormName -NotePropertyValue $k.Trim() -Force
        if (-not $it.PSObject.Properties['USProductName']) {
            $it | Add-Member -NotePropertyName USProductName -NotePropertyValue '' -Force
            $it | Add-Member -NotePropertyName USExeName    -NotePropertyValue '' -Force
        }
        # 注册表项没有 Store / 便携专属字段，统一补齐，保证导出与 GUI 取字段时不缺列
        if (-not $it.PSObject.Properties['USFriendlyName']) { $it | Add-Member -NotePropertyName USFriendlyName -NotePropertyValue '' -Force }
        if (-not $it.PSObject.Properties['USPackageName'])  { $it | Add-Member -NotePropertyName USPackageName  -NotePropertyValue '' -Force }
        if (-not $it.PSObject.Properties['USKind'])         { $it | Add-Member -NotePropertyName USKind         -NotePropertyValue '应用' -Force }
        # 显示用归一版本：逗号版号（12,1,0,29690）、v 前缀、+build / -rc 后缀统一；
        # 不改 DisplayVersion 原值，避免影响版本库匹配与 Compare-Version。
        $vn = ([string]$it.DisplayVersion).Trim()
        $vn = $vn -replace '^[vV](?=\d)', ''
        $vn = $vn -replace ',', '.'
        $vn = $vn -replace '[+-].*$', ''
        $vn = $vn -replace '\s+', ''
        $it | Add-Member -NotePropertyName USVersionNormalized -NotePropertyValue $vn -Force
    }
    return $result.ToArray()
}

# ---------------- 国内常用软件更新检测（版本库比对） ----------------
function Get-USMagpieVersion {
    param([string]$Path)
    if (-not $Path -or [IO.Path]::GetFileName($Path) -notmatch '^magpie(?:-windows-(?:amd64|arm64)(?:\(\d+\))?)?\.exe$') { return }
    try {
        $info = (Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo
        if ($info.ProductName -eq 'magpie' -and $info.CompanyName -eq 'magpie' -and
            $info.ProductVersion -match '^0\.1\.\d+$') { return [string]$info.ProductVersion }
    } catch { }
}

function Get-USRegisteredMagpiePath {
    param($Item)
    if ($Item.PSChildName -notin 'magpie','ai.usemagpie.magpie' -or $Item.DisplayName -ne 'Magpie') { return }
    $uninstall = [regex]::Match([string]$Item.UninstallString, '^"([^"]+\.exe)"\s+uninstall(?:\s|$)', 'IgnoreCase')
    $path = if ($uninstall.Success) { $uninstall.Groups[1].Value } else {
        ([string]$Item.DisplayIcon -replace ',\s*-?\d+\s*$', '').Trim().Trim('"')
    }
    if ($path -notmatch '^[A-Za-z]:\\' -or -not (Get-USMagpieVersion -Path $path)) { return }
    if ($Item.InstallLocation -and
        (Resolve-USPhysicalDirectory -Path (Split-Path -Parent $path)) -ne
        (Resolve-USPhysicalDirectory -Path $Item.InstallLocation)) { return }
    return $path
}

function Get-USVerifiedLocalRelease {
    param($Item, $Release)
    if (-not $Release.Version -or -not $Release.RegistryKey -or $Item.PSChildName -ne $Release.RegistryKey) { return }
    $files = @($Release.Files | Where-Object { $_ })
    $directory = Resolve-USInstallDirectoryFromItem -Item $Item
    if ($files.Count -eq 0 -or -not $directory) { return }
    foreach ($file in $files) {
        $relative = [string]$file.Path
        if ($relative -notmatch '^[\w .\\-]+$' -or $relative.StartsWith('\') -or
            $relative -match '(^|\\)\.{1,2}(\\|$)' -or $file.Sha256 -notmatch '^[0-9a-f]{64}$') { return }
        $hash = Get-USFileHash -LiteralPath (Join-Path $directory $relative) -ErrorAction SilentlyContinue
        if ($hash -ne $file.Sha256) { return }
    }
    return [string]$Release.Version
}

function Get-USLocalVersion {
    param($Item, $Definition)
    if ($Definition.NativeUpdate -eq 'Magpie' -and $Item.PSChildName -in 'magpie','ai.usemagpie.magpie') {
        return (Get-USMagpieVersion -Path (Get-USRegisteredMagpiePath -Item $Item))
    }
    if ($Definition.VerifiedLocalRelease) {
        $verified = Get-USVerifiedLocalRelease -Item $Item -Release $Definition.VerifiedLocalRelease
        if ($verified) { return $verified }
    }
    if ($Definition.VersionFromName -and $Definition.MatchNameRegex) {
        $versionMatch = [regex]::Match([string]$Item.DisplayName, [string]$Definition.MatchNameRegex)
        if ($versionMatch.Success -and $versionMatch.Groups.Count -gt 1) {
            return $versionMatch.Groups[1].Value
        }
    }
    if ($Item.PSChildName -eq 'Git_is1' -and $Item.InstallLocation) {
        try {
            $gitRoot = ([string]$Item.InstallLocation).Trim().Trim('"').Trim()
            $gitExe = if ($gitRoot) { Join-Path $gitRoot 'cmd\git.exe' } else { '' }
            if ($gitExe -and [IO.File]::Exists($gitExe)) {
                $version = (Get-Item -LiteralPath $gitExe -ErrorAction Stop).VersionInfo.ProductVersion
                if ($version -match '^\d+\.\d+\.\d+\.windows\.\d+$') { return $version }
            }
        } catch { }
    }
    $displayVer = ([string]$Item.DisplayVersion).Trim()
    if ($displayVer -match '^(\d+)(?:\.\d+){1,3}$') {
        $regMajor = [int]$Matches[1]
        try {
            $installDir = ([string](Resolve-USInstallDirectoryFromItem -Item $Item)).Trim().Trim('"')
            if ($installDir -and (Test-Path -LiteralPath $installDir -PathType Container -ErrorAction SilentlyContinue)) {
                $versionsRoot = [IO.Path]::Combine($installDir, 'versions')
                if (Test-Path -LiteralPath $versionsRoot -PathType Container -ErrorAction SilentlyContinue) {
                    $bestDirVer = $displayVer
                    foreach ($vDir in @(Get-ChildItem -LiteralPath $versionsRoot -Directory -ErrorAction SilentlyContinue)) {
                        if ($vDir.Name -match '^(\d+)(?:\.\d+){1,3}$' -and [int]$Matches[1] -eq $regMajor) {
                            $hasExe = @(Get-ChildItem -LiteralPath $vDir.FullName -Filter '*.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1).Count -gt 0
                            if ($hasExe) {
                                $cmp = Compare-Version -A $vDir.Name -B $bestDirVer
                                if ($null -ne $cmp -and $cmp -gt 0) { $bestDirVer = $vDir.Name }
                            }
                        }
                    }
                    return $bestDirVer
                }
            }
        } catch { }
    }
    return $displayVer
}

function Get-DomesticUpgrades {
    <# 基于内置版本库（appdb.json）检测国内外常用软件更新。
       winget 对微信/WPS/网易云等国产软件、以及部分国外软件覆盖不全或版本滞后，这里用“注册表 DisplayName 匹配 + 版本号比较”补齐。
       返回结构与 winget 列表一致：Name / Id / CurrentVersion / AvailableVersion / Source（'官方'）。
       带 Api 的软件优先用官网在线版本（24 小时缓存，后台刷新不阻塞），无 Api 或抓取失败用内置 Latest。
       Id 用 domestic:<名称> 与 winget 条目区分，避免误触发 winget 安装。 #>
    param([string]$DbPath, [hashtable]$PublisherVersions, [object[]]$Installed)
    if ([string]::IsNullOrWhiteSpace($DbPath)) { $DbPath = Join-Path $script:USSharedRoot 'appdb.json' }
    if (-not (Test-Path $DbPath)) { return @() }

    $db = $null
    try { $db = Get-Content $DbPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return @() }
    $publisherOnly = $null -ne $PublisherVersions
    if ($null -eq $Installed) { $Installed = @(Get-USInstalledSoftware) }
    $apps = @(Get-USEffectiveAppDefinitions -Apps @($db.Apps) -Installed $Installed -PublisherOnly:$publisherOnly)
    if ($apps.Count -eq 0) { return @() }

    # 在线版本缓存优先（24 小时内有效）；缓存过期则后台触发一次刷新，本次先用内置版本
    $cachePath = Resolve-USAppDbCachePath -DbPath $DbPath
    $overlay = @{}
    $cacheFresh = $false
    if ($publisherOnly) { $overlay = $PublisherVersions }
    elseif (Test-Path $cachePath) {
        try {
            $c = Get-Content $cachePath -Raw -Encoding UTF8 | ConvertFrom-Json
            $upd = [datetime]$c.Updated
            if (((Get-Date) - $upd).TotalHours -lt $script:USAppDbCacheHours) {
                $cacheFresh = $true
                if ($c.Versions) {
                    foreach ($p in $c.Versions.PSObject.Properties) { $overlay[[string]$p.Name] = [string]$p.Value }
                }
            }
        } catch { }
    }
    if (-not $publisherOnly -and -not $cacheFresh) { Start-AppDbRefreshJob -DbPath $DbPath }

    # 统一枚举 4 个注册表视图 + 便携候选（Clash Verge 等绿色软件只在目录里，没有卸载项）。
    # 不纳入 Store 应用：系统包无标准版本号，交给 winget / 系统更新通道。
    foreach($store in @($installed|Where-Object {$_.USSource -eq 'Microsoft Store' -and $_.USFriendlyName})){
        $store.DisplayName=[string]$store.USFriendlyName
    }

    # 按关键词「具体度」降序排列：关键词越长越具体（如「微信输入法」>「微信」、「夸克网盘」>「夸克」），
    # 让具体软件先认领对应的已安装项，避免短关键词把另一款同名/相关产品（输入法、网盘）误认走。
    $apps = @($apps | Sort-Object -Descending -Property {
        $m = ($_.Match | Where-Object { $_ } | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
        if ($null -eq $m) { 0 } else { $m }
    })
    # 已认领的已安装项：每个已装软件只归一个版本库条目，杜绝跨产品串名
    # （CJK 子串匹配天然会命中更长的产品名，如「微信」命中「微信输入法」、「夸克」命中「夸克网盘」）
    $claimed = @{}

    $items = @()
    # .skipapps 只应阻止「自动安装」，不应吞掉检测：被判定新版不适配本机、加进跳过名单的应用，
    # 仍要出现在报告里标注（与 winget 路径一致 —— Check-Updates.ps1 注释「仍出现在报告中并标注」）。
    # 仅记录 $appSkip 标记、不 continue，正常走识别流程；产出时清掉 WingetId 使其退化为「手动下载」，
    # 既不漏报、也不会被后台自动安装。
    $skipMap = Get-UpdateScanAutoSkipMap
    foreach ($app in $apps) {
        if ($publisherOnly -and -not $overlay.ContainsKey([string]$app.Name)) { continue }
        $kws = @($app.Match | Where-Object { $_ })
        if ($kws.Count -eq 0) { continue }
        $packageId = if ($app.WingetId) { [string]$app.WingetId } elseif ($app.Api) { [string]$app.Api.Id } else { '' }
        $appSkip = $packageId -and $skipMap.ContainsKey($packageId)
        # 同名软件常有多个条目（32/64 位、旧版残留、便携副本），但要先排掉「别的软件」：
        # 中文短关键词会子串命中更长的复合名，例如 Match=["微信"] 同时命中「微信」4.2.0.13
        # 与「企业微信」5.0.13.6005；旧逻辑把所有命中混在一起取最高版本，等于拿企业微信的
        # 版本冒充微信的本机版本，微信真出了新版也会被掩盖 —— 「有更新却扫不出来」的根因之一。
        # 另外 DisplayName 常把版本号直接贴在名称后（"ATK HUB3.2.32"），纯 ASCII 关键词的
        # \b 边界在字母与数字之间不成立，会让整款软件完全匹配不上。
        $hits = New-Object System.Collections.Generic.List[object]
        foreach ($it in $installed) {
            if ($it.USSteamAppId -or $it.USKind -in '组件目录','第三方安装包') { continue }
            if ($app.NativeUpdate -eq 'Magpie' -and -not (Get-USRegisteredMagpiePath -Item $it)) { continue }
            $claimKey = if ($it.PSPath) { [string]$it.PSPath } elseif ($it.USKey) { [string]$it.USKey } else { [string]$it.DisplayName }
            if ($claimed.ContainsKey($claimKey)) { continue }
            $dn = [string]$it.DisplayName
            if ($app.MatchNameRegex -and $dn -notmatch [string]$app.MatchNameRegex) { continue }
            if ($app.MatchPublisherRegex -and [string]$it.Publisher -notmatch [string]$app.MatchPublisherRegex) { continue }
            # 归一化：剥离尾部紧贴的版本号，仅用于边界匹配，不改变原始名称
            $dnNorm = $dn -replace '(?<=\S)\s*\d[\d\.]*\s*$', ''
            if ([string]::IsNullOrWhiteSpace($dnNorm)) { $dnNorm = $dn }
            foreach ($kw in $kws) {
                $k = [string]$kw
                $ok = $false
                if ($k -match '^[\x00-\x7F]+$') {
                    # 纯 ASCII 关键词按单词边界匹配，避免 "TIM" 误命中 "Runtime"、"QQ" 误命中 "QQ音乐"
                    $rx = '(?i)\b' + [regex]::Escape($k) + '\b'
                    $ok = ($dn -match $rx) -or ($dnNorm -match $rx)
                } else {
                    # 含中文等非 ASCII 关键词按子串匹配
                    $ok = $dn.Contains($k)
                }
                if ($ok) {
                    # 匹配质量：0=名称与关键词完全相同，1=剥离尾部版本号后相同，2=其余（多为复合名）
                    $quality = 2
                    if ([string]::Equals($dn.Trim(), $k.Trim(), [StringComparison]::OrdinalIgnoreCase)) { $quality = 0 }
                    elseif ([string]::Equals($dnNorm.Trim(), $k.Trim(), [StringComparison]::OrdinalIgnoreCase)) { $quality = 1 }
                    $hits.Add([pscustomobject]@{ Item = $it; Quality = $quality; NameLen = $dn.Length })
                    $claimed[$claimKey] = $true
                    break
                }
            }
        }
        if ($hits.Count -eq 0) { continue }
        # 只在「名称最贴合关键词」的一组里比较版本：先按质量、再按名称长度收敛，
        # 最后在真正的同款软件多条目之间取最高版本（消除旧版残留造成的误报）。
        $bestQ = ($hits | Measure-Object -Property Quality -Minimum).Minimum
        $eligible = @($hits | Where-Object { $_.Quality -eq $bestQ })
        $minLen = ($eligible | Measure-Object -Property NameLen -Minimum).Minimum
        $eligible = @($eligible | Where-Object { $_.NameLen -eq $minLen })
        $hit = $eligible[0].Item
        if ($eligible.Count -gt 1) {
            foreach ($e in $eligible) {
                $c = Compare-Version -A ([string]$e.Item.DisplayVersion) -B ([string]$hit.DisplayVersion)
                if ($null -ne $c -and $c -gt 0) { $hit = $e.Item }
            }
        }
        $localVer = Get-USLocalVersion -Item $hit -Definition $app
        if ([string]::IsNullOrWhiteSpace($localVer)) {
            # 文件版本兜底：注册表版本为空（游戏/部分软件只把版本写进 exe）时，从主程序读 ProductVersion
            $exe = Resolve-AppLaunchPath -Item $hit
            if ($exe) {
                try {
                    $vi = (Get-Item -LiteralPath $exe).VersionInfo
                    $localVer = ([string]$vi.ProductVersion).Trim()
                    if ([string]::IsNullOrWhiteSpace($localVer)) { $localVer = ([string]$vi.FileVersion).Trim() }
                } catch { }
            }
        }
        $latest = [string]$app.Latest
        if ($overlay.ContainsKey([string]$app.Name)) {
            $online = $overlay[[string]$app.Name]
            # 在线源（尤其 winget 目录）可能比库内人工维护的 Latest 滞后。
            # 取两者中较新的版本，避免「本机版本 > 滞后的在线版本」被误判为无更新。
            if (-not [string]::IsNullOrWhiteSpace($online)) {
                $c = Compare-Version -A $online -B $latest
                if ($null -ne $c -and $c -gt 0) { $latest = $online }
            }
        }
        if ($publisherOnly) { $latest = [string]$overlay[[string]$app.Name] }
        elseif ([string]::IsNullOrWhiteSpace($latest)) { $latest = [string]$app.Latest }
        if ([string]::IsNullOrWhiteSpace($localVer) -or ($app.LocalVersionRegex -and $localVer -notmatch $app.LocalVersionRegex)) { continue }
        # 版本体系不一致（如构建号 vs 产品版本号）时比较无意义，跳过以免稳定误报
        if (Test-USVersionSchemeMismatch -A $localVer -B $latest) { continue }
        $cmp = Compare-Version -A $localVer -B $latest
        if ($cmp -ne $null -and $cmp -lt 0) {
            # 版本库自己发现更新时，同时给出「怎么装」的两条线索：
            # WingetId（有则能交给 winget 自动升级）、Download（无则打开官网手动更新）。
            # 旧版只返回 domestic:名称 这种假 ID，安装环节一律跳过 —— 这是「报了更新却装不上」的根因。
            $wid = $null
            if (-not $appSkip) {
                if ($app.Api -and [string]$app.Api.Kind -eq 'Winget' -and $app.Api.Id) { $wid = [string]$app.Api.Id }
                elseif ($app.WingetId) { $wid = [string]$app.WingetId }
            }
            $storeChannel=([string]$hit.USSource -eq 'Microsoft Store')
            if($storeChannel){$wid=$null}
            $manualOnly = [bool]$app.ManualOnly
            $skipNote = [string]$app.ManualNote
            $launch = if ($app.NativeUpdate -eq 'Magpie') { Get-USRegisteredMagpiePath -Item $hit }
                else { try { Resolve-AppLaunchPath -Item $hit } catch { $null } }
            if($storeChannel){$skipNote='其他发布渠道有较新版本；商店版本需在 Microsoft Store 核实，不自动安装桌面版。'}
            if ($appSkip) {
                $sid = $packageId
                $skipNote = ('已跳过自动安装（' + $skipMap[$sid].Reason + '，至 ' + $skipMap[$sid].Exp + '）')
            }
            $items += [pscustomobject]@{
                Name             = [string]$app.Name
                Id               = $(if ($storeChannel) { 'store:'+$hit.USPackageName } elseif ($wid) { $wid } else { 'domestic:' + [string]$app.Name })
                CurrentVersion   = $localVer
                AvailableVersion = $latest
                Source           = $(if ($storeChannel) { '商店（待核实）' } else { '官方' })
                WingetId         = $wid
                ManualOnly       = $storeChannel -or $appSkip -or $manualOnly
                Url              = $(if ($storeChannel) { Get-USStoreLink -PackageFamilyName $hit.USPackageFamilyName } else { [string]$app.Download })
                # 国产软件多在启动时自查更新：拿不到安装包时，启动程序本身就是最有效的更新动作
                Launch           = $launch
                Note             = $skipNote
            }
        }
    }
    return $items
}

# ---------------- 双源合并：winget ∪ 内置版本库 ----------------
function Get-USUpdateNameKey {
    <# 生成用于跨源去重的软件名归一键：小写、去空白、去版本后缀、去括号注释与标点。
       "WPS Office (12.1.0.29690)" / "WPS Office" → wpsoffice；
       "UU加速器 6.10.0.620" / "网易UU加速器" → 后者不同键（靠别名表补）。 #>
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    $s = $Name.Trim().ToLowerInvariant()
    $s = $s -replace '（[^）]*）|\([^\)]*\)', ''          # 括号注释（多为版本号）
    $s = $s -replace '\s*v?\d[\d\.]*\s*$', ''            # 尾部版本号
    $s = $s -replace '[\s\-_·:：,，\.、/\\]+', ''         # 空白与标点
    return $s
}

function Resolve-USPhysicalDirectory {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $clean = $Path.Trim().Trim('"').Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return '' }
    if (-not [IO.Directory]::Exists($clean) -and -not [IO.File]::Exists($clean)) {
        return $clean.TrimEnd('\')
    }
    try {
        $item = Get-Item -LiteralPath $clean -Force -ErrorAction Stop
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $item.Target) {
            $target = [IO.Path]::GetFullPath([string]($item.Target | Select-Object -First 1))
            if (Test-Path -LiteralPath $target -PathType Container) { return $target.TrimEnd('\') }
        }
        return $item.FullName.TrimEnd('\')
    } catch { return $clean.TrimEnd('\') }
}

function Resolve-USInstallDirectoryFromItem {
    param([object]$Item)
    $uninstall = [string]$Item.UninstallString
    if ($uninstall -match '(?i)^"([^"]+\.exe)"\s+/(?:currentuser|allusers)\s*$') {
        return Resolve-USPhysicalDirectory -Path (Split-Path -Parent $Matches[1])
    }
    $installLocation = [string]$Item.InstallLocation
    if (-not [string]::IsNullOrWhiteSpace($installLocation)) {
        return Resolve-USPhysicalDirectory -Path $installLocation
    }
    $icon = [string]$Item.DisplayIcon
    if ($icon -and $icon -notmatch '^[{]') {
        return Resolve-USPhysicalDirectory -Path (Split-Path -Parent (($icon -split ',')[0]).Trim().Trim('"'))
    }
    return ''
}

function Get-USInstallScopeFromItem {
    param([object]$Item)
    $uninstall = [string]$Item.UninstallString
    if ($uninstall -match '(?i)\s/(allusers|currentuser)\b') { return $Matches[1].ToLowerInvariant() }
    if ([string]$Item.USKey -match 'HKEY_LOCAL_MACHINE') { return 'allusers' }
    return 'currentuser'
}

function Get-USChromeRolloutUpdate {
    param([object[]]$Installed, [hashtable]$PublisherVersions)
    if (-not $PublisherVersions -or -not $PublisherVersions['Google Chrome']) { return }
    $full = [string]$PublisherVersions['Google Chrome']
    $stable = @($Installed | Where-Object { $_.DisplayName -eq 'Google Chrome' -and $_.Publisher -match '^Google(?: LLC| Inc\.?)?$' })
    if ($stable.Count -ne 1) { return }
    $local = [string]$stable[0].DisplayVersion
    if ($local -notmatch '^\d+(?:\.\d+){3}$' -or (Compare-Version -A $full -B $local) -ne 0) { return }
    $exe = Resolve-AppLaunchPath -Item $stable[0]
    if (-not $exe) {
        foreach ($root in 'HKCU:\SOFTWARE','HKLM:\SOFTWARE','HKLM:\SOFTWARE\WOW6432Node') {
            $key = Get-Item -LiteralPath "$root\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe" -ErrorAction SilentlyContinue
            if (-not $key) { continue }
            $candidate = [string]$key.GetValue('')
            if (-not $candidate) { continue }
            $candidate = $candidate.Trim('"')
            $info = (Get-Item -LiteralPath $candidate -ErrorAction SilentlyContinue).VersionInfo
            if ($info.ProductName -eq 'Google Chrome' -and $info.ProductVersion -eq $local) { $exe = $candidate; break }
        }
    }
    if (-not $exe -or (Get-USExecutableMachine -Path $exe) -ne 0x8664) { return }

    $url = 'https://versionhistory.googleapis.com/v1/chrome/platforms/win64/channels/stable/versions/all/releases?filter=endtime%3Dnone%2Cfraction%3E0%2Cfraction%3C1&order_by=version%20desc&page_size=20'
    try { $data = Invoke-UpdateScanWeb -Url $url -TimeoutSec 5 | ConvertFrom-Json -ErrorAction Stop } catch { return }
    $latest = ''
    foreach ($release in $data.releases) {
        $version = [string]$release.version
        if ($release.fraction -le 0 -or $release.fraction -ge 1 -or $version -notmatch '^\d+(?:\.\d+){3}$' -or
            (Compare-Version -A $version -B $local) -ne 1) { continue }
        if (-not $latest -or (Compare-Version -A $version -B $latest) -eq 1) { $latest = $version }
    }
    if ($latest) {
        [pscustomobject]@{
            Name='Google Chrome'; Id='rollout:Google.Chrome'; WingetId=''; CatalogVersion=''; InstallVersion=''
            CurrentVersion=$local; AvailableVersion=$latest; Source='Google 官方 · 分阶段推送'; Action='等待自动更新'
            Url='https://support.google.com/chrome/answer/95414?hl=zh-Hans'; Launch=$exe
            Note="官方已开始分阶段推送 $latest，当前全量版本为 $full。等待 Chrome 自带更新器为本机推送。"
            Excluded='否'; ManualOnly=$true
        }
    }
}

function Select-USPublisherUpdateRoutes {
    param($Rows, $Catalog, $PublisherRows, $Definitions, [hashtable]$PublisherVersions)

    $byName = @{}
    $byPackage = @{}
    foreach ($definition in @($Definitions)) {
        foreach ($name in @($definition.Name) + @($definition.Match)) {
            $key = Get-USUpdateNameKey ([string]$name)
            if ($key -and -not $byName.ContainsKey($key)) { $byName[$key] = $definition }
        }
        $catalogId = if ($definition.WingetId) { $definition.WingetId } elseif ($definition.Api.Kind -eq 'Winget') { $definition.Api.Id }
        if ($catalogId) { $byPackage[[string]$catalogId] = $definition }
    }
    foreach ($row in $Rows) {
        $isStore = $row.Id -like 'store:*'
        $key = Get-USUpdateNameKey ([string]$row.Name)
        $definition = if ($row.WingetId -and $byPackage.ContainsKey([string]$row.WingetId)) { $byPackage[[string]$row.WingetId] } else { $byName[$key] }
        $publisherName = if ($definition) { [string]$definition.Name } else { [string]$row.Name }
        $official = [string]$PublisherVersions[$publisherName]
        $publisherRow = $PublisherRows | Where-Object {
            $_.Name -eq $publisherName -and (($_.Id -like 'store:*') -eq $isStore)
        } | Select-Object -First 1
        if (-not $official -and $isStore -and $row.Action -eq '商店更新' -and -not $definition.Api.Url) {
            $row
            continue
        }
        $catalogVersion = [string]$row.CatalogVersion
        $local = if ($publisherRow) { [string]$publisherRow.CurrentVersion } else { [string]$row.CurrentVersion }
        $comparison = Compare-Version -A $official -B $local
        $conflictingCatalog = $row.WingetId -and $row.WingetId -eq $definition.ConflictingCatalogId
        if ($conflictingCatalog -and (-not $publisherRow -or -not $official)) { continue }
        if ($null -ne $comparison -and $comparison -le 0) {
            if ($conflictingCatalog -or (Compare-Version -A $catalogVersion -B $local) -ne 1) { continue }
            $row.CurrentVersion = $local
            $row.AvailableVersion = ''
            $row.InstallVersion = ''
            $row.PublisherCatalogMatch = $false
            $row.ManualOnly = $true
            $row.Action = '官网待核实'
            $row.Note = "目录提示 $catalogVersion，官网公开版本为 $official，等待核实发布渠道或版本。"
            $row
            continue
        }
        if ($conflictingCatalog) {
            $row.Id = [string]$publisherRow.Id
            $row.WingetId = ''
            $row.CatalogVersion = ''
            $row.CatalogSource = ''
            $row.InstallVersion = ''
            $row.PublisherCatalogMatch = $false
            $row.Source = [string]$publisherRow.Source
            $row.Launch = [string]$publisherRow.Launch
            $row.Url = [string]$publisherRow.Url
            $row.ManualOnly = [bool]$publisherRow.ManualOnly
        }
        $row.CurrentVersion = $local
        $row.AvailableVersion = $official
        if (-not $official) {
            $row.Action = '官网待核实'
            $row.Note = if ($catalogVersion) { "目录提示 $catalogVersion，等待官网核实" } else { '等待官网核实版本' }
        } elseif ($isStore) {
            if ($row.Action -ne '商店更新' -or (Compare-Version -A $official -B $catalogVersion) -ne 0) {
                $row.Action = '等待自动更新'
                $row.Note = "官网目标 $official，等待 Microsoft Store 提供同版本"
            } else { $row.InstallVersion = $catalogVersion }
        } elseif ($definition.ReferenceOnly) {
            $row.Action = '等待自动更新'
            $row.Note = [string]$definition.ManualNote
        } elseif ($null -eq $comparison -or ($definition.LocalVersionRegex -and $local -notmatch $definition.LocalVersionRegex) -or
            (Test-USVersionSchemeMismatch -A $local -B $official)) {
            $row.Action = '等待自动更新'
            $row.Note = '官网版本已核实，等待确认本机版本'
        } elseif ($publisherRow -and $definition.Installer.Mode -eq 'Interactive') {
            $row.Action = '交互安装'
            $row.Note = '自动下载官网安装包，原厂窗口确认后回验'
        } elseif ($publisherRow -and -not $publisherRow.ManualOnly -and
            ($definition.Installer -or $definition.NativeUpdate -in @('Pavise','Magpie'))) {
            $row.Action = '自动安装'
            $row.ManualOnly = $false
            $row.Source = switch ($definition.NativeUpdate) {
                'Pavise' { 'Pavise 原厂更新器' }
                'Magpie' {
                    if ([IO.Path]::GetFileName([string]$publisherRow.Launch) -eq 'magpie.exe') { 'Magpie 原厂更新器' }
                    else { 'Magpie 官网直连' }
                }
                default { '官方' }
            }
            $row.Note = '按官网目标自动更新，安装后回验'
        } else {
            $packageId = [string]$row.WingetId
            $officialSegments = @(([string]$official).Trim() -split '\.' | Where-Object { $_ -ne '' })
            $canPrefixMatch = ($officialSegments.Count -ge 2 -and $officialSegments.Count -le 3 -and ([string]$official).Trim() -match '^\d+(?:\.\d+){1,2}$')
            $matchingCatalog = $Catalog | Where-Object {
                $catAvail = ([string]$_.AvailableVersion).Trim()
                $exactVerMatch = (Compare-Version -A $catAvail -B $official) -eq 0
                $prefixVerMatch = $canPrefixMatch -and $catAvail.StartsWith(([string]$official).Trim() + '.', [StringComparison]::OrdinalIgnoreCase) -and (Compare-Version -A $local -B $official) -eq -1
                $packageId -and ($byPackage[$packageId] -or $publisherRow.WingetId -eq $packageId) -and
                $_.Id -eq $packageId -and $_.Source -eq 'winget' -and
                ($exactVerMatch -or $prefixVerMatch) -and
                (Compare-Version -A ([string]$_.CurrentVersion) -B $local) -eq 0
            } | Select-Object -First 1
            if ($matchingCatalog -and $publisherRow -and (-not $row.ManualOnly -or $row.PublisherCatalogMatch)) {
                $row.Id = $packageId
                $row.Action = '自动升级'
                $row.PublisherCatalogMatch = $true
                $row.InstallVersion = [string]$matchingCatalog.AvailableVersion
                $row.Note = 'WinGet 安装版本与官网目标一致'
            } else {
                $row.Action = '等待自动更新'
                $row.Note = if ($definition.UpdateChannel -and $definition.ManualNote) { [string]$definition.ManualNote }
                    else { "官网目标 $official，等待该安装渠道的自动更新包" }
            }
        }
        $row
    }
}

function Get-USMergedUpdates {
    <# 把 winget 可升级清单与内置版本库结果合并成一张表，回答两个问题：
       ① 有哪些更新（两源任一发现即算，去重后不再漏报）；
       ② 每条怎么装（winget 能装的走自动升级，只有官网源的走手动下载）。
       历史教训：每日任务只跑 winget，版本库 6 项更新从未出现在报告里，
       而 winget 那 2 项又都被「不适配」跳过 —— 用户看到的就是「明明有新版却扫不出来」。 #>
    param($WingetList, $DomesticList, [string]$DbPath, [switch]$NoInstallerProbe, [hashtable]$PublisherVersions, $SteamScan, $ResourceScan)
    # 只有资源页实际生成候选才去重。仅登记、查询失败的运行库仍显示目录提示。
    $runtimePackageIds = @($ResourceScan.Updates | ForEach-Object { $_.WingetId } | Where-Object { $_ } | Select-Object -Unique)
    if ($runtimePackageIds.Count) {
        $WingetList = @($WingetList | Where-Object { $_.Id -notin $runtimePackageIds -or $_.Source -ne 'winget' })
    }

    $rows = New-Object System.Collections.Generic.List[object]
    $byKey = @{}
    $dbForActions=$null
    try{
        $actionDbPath=if($DbPath){$DbPath}else{Join-Path $script:USSharedRoot 'appdb.json'}
        $dbForActions=Get-Content -LiteralPath $actionDbPath -Raw -Encoding UTF8|ConvertFrom-Json
    }catch{}

    foreach ($w in @($WingetList)) {
        if (-not $w) { continue }
        if ($SteamScan.Client -and $w.Id -match '^(?:Valve\.Steam|(?:ARP\\.*\\)?Steam App \d+)$') { continue }
        $k = Get-USUpdateNameKey ([string]$w.Name)
        if ([string]::IsNullOrWhiteSpace($k)) { $k = [string]$w.Id }
        # 本机版本读不到时 winget 一定会报「有新版」（它拿 Unknown 和目录比），
        # 实测 Magpie 本机已是 0.6.6 仍被报可升级 —— 这类条目不能直接自动装，要标成待确认。
        $curVer = [string]$w.CurrentVersion
        $curUnknown = ([string]::IsNullOrWhiteSpace($curVer) -or $curVer -eq 'Unknown')
        $packageSource = [string]$w.Source
        $isStoreSource = $packageSource -in @('msstore', 'Microsoft Store')
        $manualOnly = [bool]$w.ManualOnly
        $row = [pscustomobject]@{
            Name             = [string]$w.Name
            Id               = $(if ($isStoreSource) { 'store:' + [string]$w.Id } else { [string]$w.Id })
            WingetId         = [string]$w.Id
            CurrentVersion   = $curVer
            AvailableVersion = [string]$w.AvailableVersion
            CatalogVersion   = [string]$w.AvailableVersion
            InstallVersion   = ''
            Source           = 'winget'
            CatalogSource    = $packageSource
            PublisherCatalogMatch = $false
            Action           = $(if ($manualOnly -or $curUnknown) { '需确认' } else { '自动升级' })
            Url              = ''
            Launch           = ''
            Note             = $(if ($manualOnly) {
                '该软件要求使用客户端内或发布方确认的更新渠道'
            } elseif ($curUnknown) {
                '本机版本读不到，无法确认是否真需升级'
            } else {
                ''
            })
            Excluded         = [string]$w.Excluded
            ManualOnly       = $manualOnly
        }
        $dbEntry = $null
        if(-not $row.Url -and $row.WingetId){
            foreach($a in @($dbForActions.Apps)){
                $aid=if($a.WingetId){[string]$a.WingetId}elseif($a.Api -and $a.Api.Kind -eq 'Winget'){[string]$a.Api.Id}else{''}
                if($aid -eq $row.WingetId){
                    $dbEntry=$a
                    if($a.Download){$row.Url=[string]$a.Download}
                    break
                }
            }
        }
        if($dbEntry -and [bool]$dbEntry.ManualOnly){
            $row.ManualOnly=$true
            $row.Action='需确认'
            $row.Note=$(if($dbEntry.ManualNote){[string]$dbEntry.ManualNote}else{'该软件使用客户端内或人工确认更新，禁止绕过保护自动升级。'})
        }
        if($row.Id -like 'store:*'){
            $row.WingetId='';$row.Action='需确认';$row.Source='商店（待核实）';$row.ManualOnly=$true
            $row.Note='其他发布渠道有较新版本；请在 Microsoft Store 核实更新。'
            $row.Url='ms-windows-store://downloadsandupdates'
            if ($isStoreSource) {
                $row.Source='Microsoft Store'
                if ([string]$w.Id -match '^[A-Z0-9]{12}$') {
                    $row.Url = Get-USStoreLink -ProductId $w.Id
                    if (-not $manualOnly -and $curVer -match '^\d+(?:\.\d+)+$' -and
                        [string]$row.AvailableVersion -match '^\d+(?:\.\d+)+$' -and
                        (Compare-Version -A $row.AvailableVersion -B $curVer) -eq 1) {
                        $row.Action = '商店更新'
                        $row.ManualOnly = $false
                        $row.Note = '通过 Microsoft Store 更新此应用，安装后核对版本。'
                    }
                }
            }
        }
        $rows.Add($row)
        if (-not $byKey.ContainsKey($k)) { $byKey[$k] = $row }
    }

    foreach ($d in @($DomesticList)) {
        if (-not $d) { continue }
        $k = Get-USUpdateNameKey ([string]$d.Name)
        $hit = $null
        if ($null -ne $PublisherVersions -and $d.Id -like 'store:*') {
            $storeDefinition = $dbForActions.Apps | Where-Object Name -eq $d.Name | Select-Object -First 1
            if ($storeDefinition.StoreProductId) {
                $hit = $rows | Where-Object Id -eq ('store:' + $storeDefinition.StoreProductId) | Select-Object -First 1
            }
        }
        $domesticPackage = [string]$d.WingetId
        if (-not $domesticPackage -and $d.Id -notlike 'store:*') {
            $definition = $dbForActions.Apps | Where-Object Name -eq $d.Name | Select-Object -First 1
            $domesticPackage = [string]$definition.WingetId
        }
        if ($domesticPackage) {
            $hit = $rows | Where-Object WingetId -eq $domesticPackage | Select-Object -First 1
        }
        if (-not $hit -and $k -and $byKey.ContainsKey($k)) {
            $candidate = $byKey[$k]
            if (-not $domesticPackage -or $candidate.WingetId -eq $domesticPackage -or
                (-not $candidate.WingetId -and $candidate.Id -notlike 'store:*')) {
                $hit = $candidate
            }
        }

        if ($hit) {
            if ($hit.Id -like 'store:*' -and $hit.Source -eq 'Microsoft Store') { continue }
            # 两源都发现同一软件：保留 winget 的 ID（可自动升级），版本号取较高者
            $c = Compare-Version -A ([string]$d.AvailableVersion) -B ([string]$hit.AvailableVersion)
            $storeChannel = (([string]$d.Id) -like 'store:*' -or ([string]$d.Source) -match 'Store|商店')
            $publisherEntry = $null
            if ($hit.WingetId) {
                foreach ($a in @($dbForActions.Apps)) {
                    $aid = if ($a.WingetId) { [string]$a.WingetId } elseif ($a.Api -and $a.Api.Kind -eq 'Winget') { [string]$a.Api.Id } else { '' }
                    if ($aid -eq [string]$hit.WingetId) { $publisherEntry = $a; break }
                }
            }
            if (-not $publisherEntry -and $k) {
                foreach ($a in @($dbForActions.Apps)) {
                    if ((Get-USUpdateNameKey ([string]$a.Name)) -eq $k) { $publisherEntry = $a; break }
                }
            }
            $hit.Source = 'winget+官方'
            if (-not $storeChannel -and $publisherEntry.AllowCatalogUpgrade -and
                $hit.CatalogSource -eq 'winget' -and $hit.WingetId -and
                $publisherEntry.WingetId -eq $hit.WingetId -and $d.WingetId -eq $hit.WingetId -and
                $d.Source -eq '官方' -and $hit.Excluded -ne '是' -and
                $c -eq 0 -and
                (Compare-Version -A ([string]$d.CurrentVersion) -B ([string]$hit.CurrentVersion)) -eq 0 -and
                (Compare-Version -A ([string]$hit.AvailableVersion) -B ([string]$hit.CurrentVersion)) -eq 1) {
                $hit.Action = '自动升级'
                $hit.ManualOnly = $false
                $hit.PublisherCatalogMatch = $true
                $hit.Note = '官网已核对本机版本和升级目标，可通过厂商静默安装包升级。'
                continue
            }
            if ($null -ne $c -and $c -gt 0) {
                if (-not $storeChannel -and $publisherEntry -and $publisherEntry.Installer -and
                    -not [bool]$d.ManualOnly -and -not [bool]$hit.ManualOnly) {
                    # winget 目录落后时，不能拿旧版本安装包硬升。官网明确给出更高版本，
                    # 且版本库配置了官方安装器时，直接走发布会版本并回验。
                    $wingetTarget = [string]$hit.AvailableVersion
                    $hit.AvailableVersion = [string]$d.AvailableVersion
                    $hit.Id = $(if ($d.Id) { [string]$d.Id } else { [string]$hit.Id })
                    $hit.Action = '自动安装'
                    $hit.Source = 'winget+官方（官网优先）'
                    $hit.Note = ('winget 目录仍为 {0}，改用官方 {1} 安装包' -f $wingetTarget, $d.AvailableVersion)
                } else {
                $hit.Note = ('官方源报告版本 '+$d.AvailableVersion+'；当前 winget 可安装版本为 '+$hit.AvailableVersion)
                }
            }
            # 版本库能在本机读到真实版本时，用它补上 winget 的 Unknown，把「需确认」变成可自动处理
            if ($hit.Action -eq '需确认' -and -not [bool]$hit.ManualOnly -and -not [string]::IsNullOrWhiteSpace([string]$d.CurrentVersion)) {
                $hit.CurrentVersion = ([string]$d.CurrentVersion).Trim()
                $hit.Action = '自动升级'
                $hit.Note = ''
            }
            if ($hit.Excluded -eq '是') { $hit.Note = '已按关键词排除' }
            if ($storeChannel) {
                $hit.Id = [string]$d.Id
                $hit.WingetId = ''
                $hit.Action = '需确认'
                $hit.Source = '商店（待核实）'
                $hit.ManualOnly = $true
                $hit.Note = '其他发布渠道有较新版本；请在 Microsoft Store 核实更新。'
                $hit.Url = if ([string]$d.Url -like 'ms-windows-store://*') { [string]$d.Url } else { Get-USStoreLink }
            } elseif ([bool]$d.ManualOnly -or $hit.ManualOnly) {
                $hit.ManualOnly = $true
                $hit.Action = '需确认'
                $hit.Note = $(if($d.Note){[string]$d.Note}elseif($hit.Note){[string]$hit.Note}else{'默认建议通过发布方渠道更新；可在界面勾选后授权自动更新。'})
            }
            continue
        }

        $wid = [string]$d.WingetId
        # 不把包交给 winget upgrade：它的升级清单里没有这些包，实测 WPS 在 ARP 里的真实 ID 是
        # ARP\User\X64\Kingsoft Office、迅雷是 ARP\Machine\X86\thunder_is1，都不是 winget 包；
        # `winget list --id Kingsoft.WPSOffice --exact` 打印的「可用 12.2.0.23196」只是按名称匹配的假信号。
        # 改为自己拿官方安装包（Resolve-USInstallerSpec），能拿到就自动装，拿不到才退回手动。
        $action = '手动下载'
        $note = $(if ($wid) {
            '不在 winget 升级清单内（仅名称匹配），软件自带更新器或需手动安装；已附官网下载页'
        } elseif ($d.Url) {
            '仅官网源，需手动更新（报告内可点开下载页）'
        } else {
            '仅官网源且未配置下载页'
        })
        if (-not [string]::IsNullOrWhiteSpace([string]$d.Note)) { $note = [string]$d.Note }
        $row = [pscustomobject]@{
            Name             = [string]$d.Name
            Id               = [string]$d.Id
            WingetId         = $wid
            PublisherCatalogMatch = $false
            CurrentVersion   = ([string]$d.CurrentVersion).Trim()
            AvailableVersion = [string]$d.AvailableVersion
            CatalogVersion   = ''
            InstallVersion   = ''
            Source           = [string]$d.Source
            Action           = $action
            Url              = [string]$d.Url
            Launch           = [string]$d.Launch
            Note             = $note
            Excluded         = '否'
            ManualOnly       = [bool]$d.ManualOnly
        }

        $entry=@($dbForActions.Apps|Where-Object {$_.Name -eq $d.Name}|Select-Object -First 1)
        if(-not $d.ManualOnly -and ($wid -or ($entry.Count -gt 0 -and ($entry[0].Installer -or $entry[0].NativeUpdate -in @('Pavise','Magpie'))))){
            $row.Action='自动安装'; $row.Note='安装时实时解析官方安装包；下载后校验签名并回验版本'
        }
        if ($entry.Count -gt 0 -and $entry[0].NativeUpdate -eq 'Pavise' -and $row.Action -eq '自动安装') {
            $row.Source = 'Pavise 原厂更新器'
            $row.Note = '调用客户端内更新，完成后回验主程序与开机启动副本。'
        }
        if([bool]$d.ManualOnly){ $row.Note = [string]$d.ManualNote }
        if ($false) {
            $spec = $null
            try { $spec = Resolve-USInstallerSpec -Item $row -DbPath $DbPath } catch { $spec = $null }
            if ($spec) {
                $row.Action = '自动安装'
                $row.Url    = [string]$spec.Url
                $row.Note   = ('已定位{0}，可自动下载并静默安装' -f $spec.Origin)
            }
        }

        if(-not $row.Url -and $row.WingetId){
            foreach($a in @($dbForActions.Apps)){
                $aid=if($a.WingetId){[string]$a.WingetId}elseif($a.Api -and $a.Api.Kind -eq 'Winget'){[string]$a.Api.Id}else{''}
                if($aid -eq $row.WingetId -and $a.Download){$row.Url=[string]$a.Download;break}
            }
        }
        if($row.Id -like 'store:*'){
            $row.WingetId='';$row.Action='需确认';$row.Source='商店（待核实）';$row.ManualOnly=$true
            $row.Note='其他发布渠道有较新版本；请在 Microsoft Store 核实更新。'
        }
        $rows.Add($row)
        if ($k) { $byKey[$k] = $row }
    }

    # ManualOnly 是默认渠道建议。winget 可自动升级的条目保留 WingetId，
    # 用户勾选后仍按来源与版本回验执行。
    foreach ($row in $rows) {
        $publisherRoute = $dbForActions.Apps | Where-Object {
            $_.Name -eq $row.Name -and ($_.UpdateChannel -eq '原渠道更新' -or $_.Installer.Mode -eq 'Interactive')
        } | Select-Object -First 1
        if ($publisherRoute -and $row.Id -notmatch '^(store|choco|scoop):') {
            if ($row.PublisherCatalogMatch) { continue }
            $row.Action = if ($publisherRoute.Installer.Mode -eq 'Interactive') { '交互安装' } else { '原渠道更新' }
            $row.Source = '官方'
            $row.ManualOnly = $true
            $row.WingetId = ''
            $row.Note = [string]$publisherRoute.ManualNote
            $row.Url = [string]$publisherRoute.Download
            continue
        }
        if ($row.Id -match '^(choco|scoop):') {
            $row.Source = if ($Matches[1] -eq 'choco') { 'Chocolatey' } else { 'Scoop' }
            $row.WingetId = ''
            $row.ManualOnly = $true
            $row.Note = '由原包管理器更新'
        }
        if (-not [bool]$row.ManualOnly) { continue }
        $row.Action = '需确认'
        $source = [string]$row.Source
        if ([string]::IsNullOrWhiteSpace($source)) {
            $row.Source = '需确认'
        } elseif ($source -notmatch '(?i)store|商店|需确认') {
            $row.Source = $source + '（需确认）'
        }
    }

    $results = if ($null -ne $PublisherVersions) {
        @(Select-USPublisherUpdateRoutes -Rows $rows -Catalog @($WingetList) -PublisherRows @($DomesticList) -Definitions @($dbForActions.Apps) -PublisherVersions $PublisherVersions)
    } else { $rows }
    if ($SteamScan.Client) { $results = @($results | ForEach-Object { $_ }) + @($SteamScan.Updates) }
    if ($ResourceScan.Updates) { $results = @($results | ForEach-Object { $_ }) + @($ResourceScan.Updates) }
    $sorted = @($results | Sort-Object @{ Expression = {
        switch ($_.Action) {
            '自动升级' { 0 }
            '自动安装' { 1 }
            '手动下载' { 3 }
            default    { 2 }
        }
    } }, Name)
    # Sort-Object 只返回 1 项时会退化成单个对象（没有 ToArray 方法），必须用 @() 包装
    return [object[]]@($sorted)
}


function Get-USAppPathIndex {
    $index = @{}
    foreach ($root in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths'
    )) {
        foreach ($key in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) {
            try { $value = [string]$key.GetValue('') } catch { continue }
            if ($value -notmatch '\.exe$') { continue }
            $name = [IO.Path]::GetFileNameWithoutExtension($key.PSChildName)
            if (-not $name) { continue }
            if (-not $index.ContainsKey($name)) { $index[$name] = [System.Collections.Generic.List[string]]::new() }
            $index[$name].Add($value.Trim('"'))
        }
    }
    return $index
}

function Get-USSoftwareListRows {
    param([object[]]$Installed)
    $appPathIndex = Get-USAppPathIndex
    $verifiedDefinitions = @{}
    try {
        $db = Get-Content -LiteralPath (Join-Path $script:USSharedRoot 'appdb.json') -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($definition in $db.Apps | Where-Object { $_.VerifiedLocalRelease -or $_.NativeUpdate -eq 'Magpie' }) {
            $verifiedDefinitions[[string]$definition.Name] = $definition
        }
    } catch { }
    $Installed | ForEach-Object {
        $date = ''
        if ("$($_.InstallDate)" -match '^\d{6}$') {
            try { $date = [datetime]::ParseExact($_.InstallDate, 'yyMMdd', $null).ToString('yyyy-MM-dd') } catch { }
        }
        $definition = $verifiedDefinitions[[string]$_.DisplayName]
        $version = [string]$_.DisplayVersion
        $versionNorm = [string]$_.USVersionNormalized
        if ($definition) {
            $resolved = Get-USLocalVersion -Item $_ -Definition $definition
            if ($resolved -and $resolved -ne $version) { $version = $resolved; $versionNorm = $resolved }
        }
        $friendly = [string]$_.USFriendlyName
        $launch = if ($definition.NativeUpdate -eq 'Magpie' -and $_.PSChildName -in 'magpie','ai.usemagpie.magpie') {
            Get-USRegisteredMagpiePath -Item $_
        } elseif ($definition.NativeUpdate -eq 'Magpie' -and $_.USSource -like '便携*' -and
            (Get-USMagpieVersion -Path ([string]$_.DisplayIcon))) {
            $friendly = 'Magpie（独立副本）'
            [string]$_.DisplayIcon
        } else { Resolve-AppLaunchPath -Item $_ -AppPathIndex $appPathIndex }
        @{
            Name=[string]$_.DisplayName; Version=$version; Publisher=[string]$_.Publisher
            SizeMB=$(if ($_.EstimatedSize) { [math]::Round($_.EstimatedSize / 1024, 1) }); InstallDate=$date
            Launch=$launch; Source=[string]$_.USSource
            RegistrySource=[string]$_.USRegistrySource; Friendly=$friendly
            PackageName=[string]$_.USPackageName; PackageFamily=[string]$_.USPackageFamilyName
            ItemKind=[string]$_.USKind; VersionNorm=$versionNorm
        }
    } | Sort-Object Name
}

function Resolve-AppLaunchPath {
    # 从注册表卸载项解析出可启动的主程序路径，用于「启动软件触发自带检查更新」。
    # 只接受主程序候选；卸载器、更新器、服务和辅助程序一律排除。
    param([object]$Item, [hashtable]$AppPathIndex)
    if ($Item.USSteamAppId -eq 'client') { return (Join-Path $Item.InstallLocation 'steam.exe') }
    if ($Item.USSteamAppId) { return }
    $icon = [string]$Item.DisplayIcon
    $loc  = [string]$Item.InstallLocation
    $uninstall = [string]$Item.UninstallString
    $displayName = [string]$Item.DisplayName
    $publisher = [string]$Item.Publisher
    # 组件目录里常混着宿主程序内部 EXE。例如 Edge WebView2 的
    # cookie_exporter.exe 看着像普通进程，却没有可启动的产品主程序。
    if ([string]$Item.USKind -eq '组件目录') { return $null }
    if (-not [string]::IsNullOrWhiteSpace($displayName)) {
        if ($displayName -match '(?i)WebView2|Edge\s*Update|Crashpad' -or
            $displayName -match '(?i)(?:^|[\s(（-])(?:Proxy|Notification|Identity)(?:$|[\s)）-])') {
            return $null
        }
    }
    $toolName = $displayName -match '(?i)uninstaller|卸载工具'
    $badName = if ($toolName) {
        '(?i)(unins\d|unwise|setup|update|updater|repair|crash|report|service|helper|watcher|elevat|maintenance|remove|remote|backend|health|manager|checker|statistics|streamer|psexec|adb|7za|aria2|ffmpeg|proxy|notification|identity|webview|卸载程序|修复)'
    } else {
        '(?i)(unins|uninstall|unwise|setup|installer|update|updater|repair|crash|report|service|helper|watcher|elevat|maintenance|remove|remote|backend|health|manager|checker|statistics|streamer|psexec|adb|7za|aria2|ffmpeg|proxy|notification|identity|webview|卸载|修复)'
    }
    $candidates = New-Object System.Collections.Generic.List[string]
    $directories = New-Object System.Collections.Generic.List[string]
    if ($icon -and $icon -notmatch '^[{]') {
        $cand = [string](($icon -split ',')[0]).Trim().Trim('"')
        if ($cand) { $directories.Add((Split-Path -Parent $cand)) }
        if ($cand -match '\.exe$' -and (Test-Path -LiteralPath $cand) -and (Split-Path -Leaf $cand) -notmatch $badName) {
            $candidates.Add($cand)
        }
    }
    if ($uninstall) {
        $uninstallExe = ''
        $match = [regex]::Match($uninstall, '"([^"]+\.exe)"')
        if ($match.Success) { $uninstallExe = $match.Groups[1].Value }
        else {
            $match = [regex]::Match($uninstall, '([A-Za-z]:\\[^\s"]+\.exe)')
            if ($match.Success) { $uninstallExe = $match.Groups[1].Value }
        }
        if ($uninstallExe) { $directories.Add((Split-Path -Parent $uninstallExe)) }
    }
    if ($loc) {
        $loc = $loc.Trim().Trim('"').TrimEnd('\')
        $directories.Add($loc)
    }
    # 通用 App Paths 与运行进程路径。不同电脑的系统盘、软件盘和安装目录都会变化。
    $candidateNames = @()
    if ($displayName) { $candidateNames += ($displayName -replace '\s+v?\d[\d.]*.*$', '').Trim() }
    if ($icon) { $candidateNames += [IO.Path]::GetFileNameWithoutExtension((($icon -split ',')[0]).Trim().Trim('"')) }
    if ($null -eq $AppPathIndex) { $AppPathIndex = Get-USAppPathIndex }
    foreach ($candidateName in $candidateNames) {
        if ($candidateName -and $AppPathIndex.ContainsKey($candidateName)) {
            $candidates.AddRange($AppPathIndex[$candidateName])
        }
    }
    try {
        $processName = if ($icon) { [IO.Path]::GetFileNameWithoutExtension((($icon -split ',')[0]).Trim().Trim('"')) } else { '' }
        if ($processName) {
            foreach ($p in @(Get-Process -Name $processName -ErrorAction SilentlyContinue)) {
                if ($p.Path -and (Split-Path -Leaf $p.Path) -notmatch $badName) { $candidates.Add($p.Path) }
            }
        }
    } catch { }
    foreach ($directory in @($directories | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } | Select-Object -Unique)) {
        $scanDirectories = New-Object System.Collections.Generic.List[string]
        $scanDirectories.Add($directory)
        # 一级子目录对多数启动器架构通用，限制数量避免昂贵递归扫描。
        foreach ($sub in @(Get-ChildItem -LiteralPath $directory -Directory -ErrorAction SilentlyContinue | Select-Object -First 20)) {
            $scanDirectories.Add($sub.FullName)
        }
        foreach ($scanDir in $scanDirectories) {
            foreach ($e in @(Get-ChildItem -LiteralPath $scanDir -Filter '*.exe' -File -ErrorAction SilentlyContinue)) {
                if ($e.Name -notmatch $badName) { $candidates.Add($e.FullName) }
            }
        }
    }
    $ranked = @()
    foreach ($candidate in @($candidates | Select-Object -Unique)) {
        try {
            $file = Get-Item -LiteralPath $candidate -ErrorAction Stop
            $info = $file.VersionInfo
            $score = 0
            $product = [string]$info.ProductName
            $description = [string]$info.FileDescription
            $company = [string]$info.CompanyName
            $base = [IO.Path]::GetFileNameWithoutExtension($file.Name)
            if ($displayName -and $product -and ($displayName.IndexOf($product, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $product.IndexOf($displayName, [StringComparison]::OrdinalIgnoreCase) -ge 0)) { $score += 8 }
            if ($displayName -and $description -and ($displayName.IndexOf($description, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $description.IndexOf($displayName, [StringComparison]::OrdinalIgnoreCase) -ge 0)) { $score += 5 }
            if ($displayName -and $base -and $displayName.IndexOf($base, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $score += 5 }
            if ($publisher -and $company -and ($publisher.IndexOf($company, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $company.IndexOf($publisher, [StringComparison]::OrdinalIgnoreCase) -ge 0)) { $score += 3 }
            if ($info.FileDescription -match '(?i)main|client|player|application') { $score += 1 }
            $ranked += [pscustomobject]@{ Path = $candidate; Score = $score; NameLength = $file.Name.Length }
        } catch { }
    }
    $best = @($ranked | Sort-Object @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'NameLength'; Ascending = $true } | Select-Object -First 1)
    if ($best.Count -gt 0 -and [int]$best[0].Score -gt 0) { return [string]$best[0].Path }
    return $null
}

function Get-USDesktopSoftware {
    param([object[]]$Known)
    $desktop = [Environment]::GetFolderPath('DesktopDirectory')
    if (-not $desktop -or -not (Test-Path -LiteralPath $desktop -PathType Container)) { return }
    try { $shell = New-Object -ComObject WScript.Shell -ErrorAction Stop } catch { return }
    $knownNames = @{}
    $knownExecutables = @{}
    foreach ($item in $Known) {
        if ($item.USKind -in '组件目录','第三方安装包') { continue }
        $key = Get-USUpdateNameKey ([string]$item.DisplayName)
        if ($key) { $knownNames[$key] = $true }
        $icon = (([string]$item.DisplayIcon) -replace ',\s*-?\d+\s*$', '').Trim().Trim('"')
        if ($icon) { $knownExecutables[$icon] = $true }
    }
    $seenPaths = @{}
    try {
        foreach ($link in Get-ChildItem -LiteralPath $desktop -Filter '*.lnk' -File -ErrorAction SilentlyContinue) {
            try {
                $path = [string]$shell.CreateShortcut($link.FullName).TargetPath
                if ($path -notmatch '^[A-Za-z]:\\.+\.exe$' -or $seenPaths.ContainsKey($path) -or $knownExecutables.ContainsKey($path)) { continue }
                if ($path.StartsWith($env:WINDIR.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { continue }
                $file = Get-Item -LiteralPath $path -ErrorAction Stop
                if ($file.Name -match 'setup|installer|unins|updater|crashpad') { continue }
                $info = $file.VersionInfo
                $name = ([string]$info.ProductName).Trim()
                $version = ([string]$info.ProductVersion).Trim()
                if (-not $name -or $version -notmatch '^\d+(?:[.,]\d+)+') { continue }
                $key = Get-USUpdateNameKey $name
                if (-not $key -or $knownNames.ContainsKey($key)) { continue }
                $seenPaths[$path] = $true
                [pscustomobject]@{
                    DisplayName = $name; DisplayVersion = $version; Publisher = $info.CompanyName
                    InstallLocation = $file.DirectoryName; DisplayIcon = $file.FullName
                    USSource = '便携/桌面快捷方式'; USKey = $file.FullName; USKind = '独立软件'
                    USProductName = $name; USExeName = $file.Name; USFriendlyName = $name
                }
            } catch { continue }
        }
    } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
}
function Get-USEffectiveAppDefinitions {
    param($Apps, [object[]]$Installed, [switch]$PublisherOnly)
    $all=New-Object System.Collections.Generic.List[object]
    foreach ($app in @($Apps)) {
        if ($app.Api.Kind -eq 'NodeRelease') {
            $majors = @($Installed | Where-Object {
                $_.DisplayName -eq 'Node.js' -and $_.Publisher -match $app.MatchPublisherRegex -and
                $_.DisplayVersion -match '^\d+\.\d+\.\d+$'
            } | ForEach-Object { $_.DisplayVersion.Split('.')[0] } | Sort-Object -Unique)
            if ($majors.Count -ne 1) { continue }
            $app.Api | Add-Member -NotePropertyName Major -NotePropertyValue $majors[0] -Force
        }
        if ($app.NativeUpdate -eq 'Magpie') {
            try {
                $settingsPath = Join-Path $env:USERPROFILE '.config\magpie\settings.json'
                $channel = (Get-Content -LiteralPath $settingsPath -Raw -ErrorAction Stop | ConvertFrom-Json).updateChannel
                if ($channel -in @('stable','daily')) { $app.Api.Url = "https://usemagpie.ai/api/latest?channel=$channel" }
            } catch { }
        }
        $all.Add($app)
    }
    $knownSources = if ($PublisherOnly) { @($Apps | Where-Object { $_.Api.Kind -ne 'Winget' }) } else { $Apps }
    foreach($found in @(Get-USDiscoveredAppSources -KnownApps $knownSources -Installed $Installed)){
        $key=Get-USUpdateNameKey ([string]$found.Name)
        $existing=@($all|Where-Object {
            $candidate=$_
            @(@($candidate.Name)+@($candidate.Match)|Where-Object {(Get-USUpdateNameKey ([string]$_)) -eq $key}).Count -gt 0
        }|Select-Object -First 1)
        if($existing.Count -gt 0){
            $entry = $existing[0]
            if ($PublisherOnly -and $entry.Api.Kind -eq 'Winget' -and -not $entry.WingetId) {
                $entry | Add-Member -NotePropertyName WingetId -NotePropertyValue ([string]$entry.Api.Id) -Force
            }
            if (-not $entry.Api -or ($PublisherOnly -and $entry.Api.Kind -eq 'Winget')) {
                $entry | Add-Member -NotePropertyName Api -NotePropertyValue $found.Api -Force
            }
            if(-not $existing[0].Download){$existing[0]|Add-Member -NotePropertyName Download -NotePropertyValue $found.Download -Force}
        }else{$all.Add($found)}
    }
    return $all.ToArray()
}
function Get-USDiscoveredAppSources {
    param($KnownApps, [object[]]$Installed)
    $known=@{}
    foreach($a in @($KnownApps|Where-Object {$_.Api})){foreach($n in @($a.Name)+@($a.Match)){$known[(Get-USUpdateNameKey ([string]$n))]=$true}}
    $placeholderUrl = '^https://(example\.(?:com|org|net)/|localhost[:/])'
    $seen=@{}
    if ($null -eq $Installed) { $Installed = @(Get-USInstalledSoftware -NoStoreApps) }
    foreach($it in $Installed){
        if ($it.USSteamAppId -or $it.USSource -eq 'Microsoft Store' -or $it.USKind -in '组件目录','第三方安装包') { continue }
        $name=([string]$it.DisplayName -replace '\s+v?\d[\d.]*.*$','').Trim()
        $key=Get-USUpdateNameKey $name
        if(-not $key -or $known.ContainsKey($key)){continue}
        $dirs=@()
        if($it.InstallLocation){$dirs += ([string]$it.InstallLocation).Trim('"')}
        $exe=Resolve-AppLaunchPath -Item $it
        if($exe){$dirs += Split-Path -Parent $exe}
        $searchRoots=@()
        foreach($dir in @($dirs|Select-Object -Unique)){
            if(-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)){continue}
            $searchRoots += $dir
            $resources=Join-Path $dir 'resources'
            if(Test-Path -LiteralPath $resources -PathType Container){$searchRoots += $resources}
            $updates=Join-Path $dir 'packages'
            if(Test-Path -LiteralPath $updates -PathType Container){$searchRoots += $updates}
        }
        # Squirrel.Windows 客户端的标准布局：packages/<包名>-<版本>/RELEASES。
        # 内容形如 "SHA256 nupkg 版本号"；这里只取发布源，不执行包内文件。
        $releaseFiles=@()
        foreach($root in @($searchRoots|Select-Object -Unique)){
            if($root -match '[\\/]packages[\\/][^\\/]+-[\d.]+$'){
                $candidate=Join-Path $root 'RELEASES'
                if(Test-Path -LiteralPath $candidate -PathType Leaf){$releaseFiles += Get-Item -LiteralPath $candidate}
            }
        }
        foreach($releaseFile in @($releaseFiles|Select-Object -Unique FullName)){
            if($seen.ContainsKey($releaseFile.FullName)){continue}
            $seen[$releaseFile.FullName]=$true
            $lines=@(Get-Content -LiteralPath $releaseFile.FullName -ErrorAction SilentlyContinue |
                Where-Object {$_ -match '^\s*[A-Fa-f0-9]{64}\s+\S+\s+(\d+(?:\.\d+){1,})\s*$'} |
                ForEach-Object {$Matches[1]})
            $releaseVersion=$null
            foreach($candidateVersion in @($lines)){
                if(-not $releaseVersion -or (Compare-Version -A $candidateVersion -B $releaseVersion) -gt 0){$releaseVersion=$candidateVersion}
            }
            if(-not $releaseVersion){continue}
            # 无法从本机清单确认官方 feed 根地址时不伪造源；保留版本发现，标为需确认。
            $known[$key]=$true
            [pscustomobject]@{
                Name=$name;Match=@($name);Latest=$releaseVersion;Download=''
                Desc='从本机 Squirrel RELEASES 清单发现版本'
                UpdateChannel='客户端内更新'
                ManualNote='本机 Squirrel 更新清单确认了版本；请在软件内检查更新。'
            }
            break
        }
        $feedFiles=@()
        foreach($root in @($searchRoots|Select-Object -Unique)){
            $feedFiles += @(Get-ChildItem -LiteralPath $root -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -in @('app-update.yml','app-update.yaml','latest.yml','latest.yaml','beta.yml') })
        }
        foreach($file in @($feedFiles|Select-Object -Unique FullName)){
            if($seen.ContainsKey($file.FullName)){continue}
            $seen[$file.FullName]=$true
            $yaml=Get-Content -LiteralPath $file.FullName -Raw -ErrorAction SilentlyContinue
            if(-not $yaml){continue}
            $fields=@{}
            foreach($line in ($yaml -split "`n")){
                if($line -match '^([A-Za-z]+):\s*["'']?([^\r\n"'']+?)["'']?\s*$'){$fields[$Matches[1]]=$Matches[2].Trim()}
            }
            $api=$null; $download=''
            if($fields.provider -eq 'github' -and $fields.owner -match '^[A-Za-z0-9_.-]+$' -and $fields.repo -match '^[A-Za-z0-9_.-]+$'){
                $download='https://github.com/'+$fields.owner+'/'+$fields.repo+'/releases/latest'
                $api=[pscustomobject]@{Kind='JsonField';Url=('https://api.github.com/repos/'+$fields.owner+'/'+$fields.repo+'/releases/latest');Fields=@('tag_name')}
            }elseif($fields.provider -eq 'generic' -and $fields.url -match '^https://'){
                $base=$fields.url.TrimEnd('/')
                $channel=if($fields.channel -match '^[A-Za-z0-9_-]+$'){$fields.channel}else{'latest'}
                $api=[pscustomobject]@{Kind='Regex';Url=($base+'/'+$channel+'.yml');Regex='(?m)^version:\s*["'']?v?(\d[0-9A-Za-z.+-]*)'}
                $download=$base+'/'
            }
            if($fields.url -match $placeholderUrl){
                continue
            }
            if($api){
                $known[$key]=$true
                [pscustomobject]@{Name=$name;Match=@($name);Latest='';Api=$api;Download=$download;Desc='从本机软件更新配置发现的发布源'}
                break
            }
        }
    }
}
function Test-USManifestHash {
    param([string]$Path,$Spec)
    if ($Spec.Origin -eq '发布方更新清单' -and $Spec.Sha512 -match '^[a-f0-9]{128}$' -and $Spec.Url -match '^https://') {
        try { return ((Get-USFileHash -LiteralPath $Path -Algorithm SHA512 -ErrorAction Stop) -eq $Spec.Sha512) } catch { return $false }
    }
    if (-not $Spec -or [string]$Spec.Origin -notin @('winget 目录安装包','发布方 GitHub 安装包')) { return $false }
    if([string]$Spec.Sha256 -notmatch '^[0-9a-fA-F]{64}$' -or [string]$Spec.Url -notmatch '^https://'){return $false}
    try{return ((Get-USFileHash -LiteralPath $Path -ErrorAction Stop) -eq [string]$Spec.Sha256)}catch{return $false}
}
function Get-USFileHash {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LiteralPath,
        [ValidateSet('SHA256','SHA512')][string]$Algorithm = 'SHA256'
    )
    try {
        $stream = [IO.File]::OpenRead($LiteralPath)
        try {
            $hash = if ($Algorithm -eq 'SHA512') { [Security.Cryptography.SHA512]::Create() }
                else { [Security.Cryptography.SHA256]::Create() }
            try { return [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','') }
            finally { $hash.Dispose() }
        } finally { $stream.Dispose() }
    } catch { $PSCmdlet.WriteError($_) }
}

function Get-USLastWingetError { return [string]$script:USLastWingetError }

function Get-USSensitiveEngineeringPresets {
    return @(
        [pscustomobject]@{ Suite='Zemax OpticStudio'; Category='光学仿真'; Regex='(?i)\b(Zemax|OpticStudio)\b'; Token='zemax' }
        [pscustomobject]@{ Suite='Autodesk / AutoCAD'; Category='工业/建筑 CAD'; Regex='(?i)\b(AutoCAD|Autodesk|Revit|Inventor|3ds\s*Max|Maya)\b'; Token='autodesk' }
        [pscustomobject]@{ Suite='Ansys / Lumerical'; Category='CAE/多物理场仿真'; Regex='(?i)\b(Ansys|Lumerical|HFSS|Fluent)\b'; Token='ansys' }
        [pscustomobject]@{ Suite='COMSOL Multiphysics'; Category='多物理场仿真'; Regex='(?i)\bCOMSOL\b'; Token='comsol' }
        [pscustomobject]@{ Suite='Synopsys CODE V / LightTools'; Category='光学设计'; Regex='(?i)\b(CODE\s*V|LightTools|Synopsys)\b'; Token='synopsys' }
        [pscustomobject]@{ Suite='SOLIDWORKS'; Category='机械 CAD'; Regex='(?i)\bSolidWorks\b'; Token='solidworks' }
        [pscustomobject]@{ Suite='Dassault CATIA / Abaqus'; Category='机械 CAD/CAE'; Regex='(?i)\b(CATIA|Abaqus|SIMULIA)\b'; Token='catia' }
        [pscustomobject]@{ Suite='Siemens NX / Simcenter'; Category='机械 CAD/PLM'; Regex='(?i)\b(Siemens\s+NX|Simcenter|TIA\s+Portal)\b'; Token='siemens' }
        [pscustomobject]@{ Suite='PTC Creo / Mathcad'; Category='机械 CAD'; Regex='(?i)\b(PTC\s+Creo|Creo\s+Parametric|Mathcad)\b'; Token='creo' }
        [pscustomobject]@{ Suite='NI LabVIEW / Multisim'; Category='测控与电路仿真'; Regex='(?i)\b(LabVIEW|Multisim|National\s+Instruments|NI\s+Package\s+Manager)\b'; Token='labview' }
        [pscustomobject]@{ Suite='MathWorks MATLAB'; Category='科学计算'; Regex='(?i)\b(MATLAB|Simulink)\b'; Token='matlab' }
        [pscustomobject]@{ Suite='Altium Designer'; Category='PCB / EDA'; Regex='(?i)\bAltium\s+Designer\b'; Token='altium' }
        [pscustomobject]@{ Suite='AMD Xilinx Vivado / Vitis'; Category='FPGA / EDA'; Regex='(?i)\b(Vivado|Vitis)\b'; Token='vivado' }
        [pscustomobject]@{ Suite='Intel Quartus Prime'; Category='FPGA / EDA'; Regex='(?i)\bQuartus\b'; Token='quartus' }
        [pscustomobject]@{ Suite='Arm Keil MDK'; Category='嵌入式开发'; Regex='(?i)\b(Keil|uVision)\b'; Token='keil' }
        [pscustomobject]@{ Suite='OriginLab Origin'; Category='科研绘图'; Regex='(?i)\bOrigin(Pro|\s+20\d{2})\b'; Token='origin' }
    )
}

function Find-USSensitiveEngineeringSoftware {
    <# 扫描本机已安装的对版本/许可证敏感的专业科研与工业软件，并核对当前排除保护锁覆盖状态 #>
    param(
        [object[]]$Installed,
        [string[]]$ExcludeTokens = @()
    )
    if ($null -eq $Installed) {
        $Installed = @(Get-USInstalledSoftware -NoStoreApps)
    }
    $presets = @(Get-USSensitiveEngineeringPresets)
    $foundSuites = [ordered]@{}

    foreach ($item in $Installed) {
        $dispName = ([string]$item.DisplayName).Trim()
        $pubName  = ([string]$item.Publisher).Trim()
        if (-not $dispName) { continue }
        $hay = "$dispName $pubName"
        foreach ($p in $presets) {
            if ($hay -match $p.Regex) {
                $isLocked = Test-UpdateScanExcluded -Name $dispName -Id ([string]$item.USPackageName) -Tokens $ExcludeTokens
                if (-not $isLocked -and $ExcludeTokens) {
                    foreach ($tk in $ExcludeTokens) {
                        if ($tk -and ([string]$p.Token).Equals([string]$tk, [System.StringComparison]::OrdinalIgnoreCase)) {
                            $isLocked = $true; break
                        }
                    }
                }
                if (-not $foundSuites.Contains($p.Suite)) {
                    $foundSuites[$p.Suite] = [pscustomobject]@{
                        Suite            = [string]$p.Suite
                        Category         = [string]$p.Category
                        SampleApp        = $dispName
                        Version          = ([string]$item.DisplayVersion).Trim()
                        RecommendedToken = [string]$p.Token
                        AlreadyProtected = [bool]$isLocked
                        MatchedCount     = 1
                    }
                } else {
                    $entry = $foundSuites[$p.Suite]
                    $entry.MatchedCount++
                    if (-not $isLocked) {
                        $entry.AlreadyProtected = $false
                        $entry.SampleApp = $dispName
                    }
                }
            }
        }
    }
    return @($foundSuites.Values)
}
