#Requires -Version 5.1
<#
.SYNOPSIS
    注册 / 删除“每日更新扫描”计划任务（配套 Check-Updates.ps1）。
.EXAMPLE
    .\Register-DailyTask.ps1                       # 每天 10:00 自动检查（不安装）
    .\Register-DailyTask.ps1 -Time 12:30 -Install  # 每天 12:30 检查并自动安装（建议管理员运行）
    .\Register-DailyTask.ps1 -Remove               # 删除计划任务
#>
[CmdletBinding()]
param(
    [string]$Time  = '10:00',
    [switch]$Install,
    [switch]$CleanJunk,
    [switch]$Remove,
    [string]$TaskName   = 'Daily-UpdateScan',
    [string]$ScriptPath = ''
)

# $PSScriptRoot 在参数默认值表达式中可能为空（PowerShell 5.1），因此放到脚本主体里解析
$base = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ScriptPath) {
    $ScriptPath = Join-Path $base 'Check-Updates.ps1'
}

# 命令行未显式指定 -Time 时，沿用 config.ini 的设置（统一走 Config.ps1，与菜单 / 图形界面一致）
if (-not $PSBoundParameters.ContainsKey('Time')) {
    $cfgModule = Join-Path $base 'Config.ps1'
    if (Test-Path $cfgModule) {
        . $cfgModule
        $t = [string](Read-UpdateScanConfig -BaseDir $base).Time
        if ($t -match '^([01]?\d|2[0-3]):[0-5]\d$') { $Time = $t }
    } else {
        # 模块缺失时的最小回退
        $cfgPath = Join-Path $base 'config.ini'
        if (Test-Path $cfgPath) {
            foreach ($line in (Get-Content $cfgPath -Encoding UTF8)) {
                if ($line -match '^\s*Time\s*=\s*([01]?\d|2[0-3]):[0-5]\d\s*$') { $Time = $Matches[0].Trim(); break }
            }
        }
    }
}

# 时间合法性兜底：非法时间会导致 Register-ScheduledTask 失败或注册出错误触发器
if ($Time -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') {
    throw ("运行时间格式不正确: '{0}'（应为 24 小时制 HH:mm，如 10:00）。请检查 config.ini 的 Time 键。" -f $Time)
}

if ($Remove) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        try {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
            Write-Host "已删除计划任务: $TaskName" -ForegroundColor Green
        } catch {
            Write-Host ("删除失败（若任务是以管理员身份注册的，请以管理员身份运行后再试）：{0}" -f $_.Exception.Message) -ForegroundColor Red
        }
    } else {
        Write-Host "未找到计划任务: $TaskName"
    }
    return
}

if (-not (Test-Path $ScriptPath)) {
    throw "找不到主脚本: $ScriptPath（请把本文件夹整体复制到固定位置后，在固定位置运行本脚本）"
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($Install -and -not $isAdmin) {
    throw '自动安装计划任务需要以管理员身份注册，请从管理员 PowerShell 运行并显式传入 -Install。'
}

$extra  = ''
if ($Install)   { $extra += ' -Install' }
if ($CleanJunk) { $extra += ' -CleanJunk' }
$vbsLauncher = Join-Path (Split-Path -Parent $ScriptPath) 'Run-DailyScan.vbs'
if (Test-Path -LiteralPath $vbsLauncher) {
    # 通过 wscript.exe + WScript.Shell.Run(..., 0, True) 静默拉起，避免 powershell.exe -WindowStyle Hidden 闪黑窗
    $argStr = "//B //NoLogo `"$vbsLauncher`" -OnceDaily$extra"
    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument $argStr
} else {
    $argStr = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`" -OnceDaily$extra"
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argStr
}
$trigger  = New-ScheduledTaskTrigger -Daily -At $Time
# 备用触发：登录后 10 分钟（应对 10:00 机器睡眠/关机错过的情况；引擎的 -OnceDaily 保证每天最多跑一次）
$logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
try { $logonTrigger.Delay = 'PT10M' } catch { }
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 3) -WakeToRun

$desc = '每日自动扫描本机软件与驱动并检查可用更新（报告位于 %USERPROFILE%\UpdateScan）'
if ($CleanJunk) { $desc += '，并自动清理临时垃圾文件' }

if ($isAdmin) {
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($trigger, $logonTrigger) -Settings $settings -RunLevel Highest -Description $desc -Force | Out-Null
    $mode = if ($Install) { '管理员权限，扫描后自动安装更新' } else { '管理员权限，仅扫描，不自动安装' }
    Write-Host "已注册计划任务: $TaskName（每天 $Time + 登录后10分钟补跑，$mode）" -ForegroundColor Green
} else {
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($trigger, $logonTrigger) -Settings $settings -Description $desc -Force | Out-Null
    Write-Host "已注册计划任务: $TaskName（每天 $Time + 登录后10分钟补跑，普通权限，仅检查不安装）" -ForegroundColor Green
    Write-Host '如需自动安装更新，请以管理员身份打开 PowerShell 后运行: .\Register-DailyTask.ps1 -Install' -ForegroundColor Yellow
}

if (-not $Install) {
    Write-Host '正在试运行一次任务（仅检查，生成一份报告）...'
    Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    $t = Get-ScheduledTask -TaskName $TaskName
    Write-Host ("任务当前状态: {0}" -f $t.State)
} else {
    Write-Host '（自动安装模式注册完成；为避免与手动运行撞车，不做自动试运行）'
}

Write-Host ''
Write-Host ("删除任务命令: Unregister-ScheduledTask -TaskName '{0}' -Confirm:`$false" -f $TaskName)
