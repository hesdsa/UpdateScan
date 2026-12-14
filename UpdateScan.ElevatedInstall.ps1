#Requires -Version 5.1
<#
    UpdateScan 提权安装助手
    由 UpdateScanGUI.ps1 在非管理员进程中被调用（Start-Process -Verb RunAs）。
    职责：重新扫描 Windows Update → 按界面选中的项下载/安装 → 日志逐行写入 LogPath，
    最后把 OK / FAIL 写入 ResultFile。主界面实时读取日志，自身不关闭。
    注意：这里不能用 Start-Transcript——它会独占日志文件，导致主界面无法实时读取。
#>
param(
    [Parameter(Mandatory = $true)][string]$BaseDir,
    [Parameter(Mandatory = $true)][string]$ItemsFile,
    [Parameter(Mandatory = $true)][string]$LogPath,
    [Parameter(Mandatory = $true)][string]$ResultFile
)

$ErrorActionPreference = 'Continue'

# 逐行追加日志（每次打开/关闭文件），保证主界面能同时读取
$enqueue = {
    param($m)
    try {
        if ($m -and $m.text) {
            [System.IO.File]::AppendAllText($LogPath, ([string]$m.text + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        }
    } catch { }
}
$logQueue = New-Object PSObject
$logQueue | Add-Member -MemberType ScriptMethod -Name Enqueue -Value $enqueue.GetNewClosure()

$result = 'FAIL'
try {
    Import-Module (Join-Path $BaseDir 'UpdateScan.Shared.psm1') -Force
    $items = @(Get-Content -LiteralPath $ItemsFile -Raw -Encoding UTF8 | ConvertFrom-Json)
    $sw = Invoke-WindowsUpdateScan
    $r = Install-WindowsUpdatesFromResult -Session $sw.Session -SearchResult $sw.SearchResult -FilterItems $items -Queue $logQueue
    if ($r.Ok -and -not $r.HadErrors) { $result = 'OK' }
    elseif ($r.Ok) {
        $result = 'FAIL'
        $logQueue.Enqueue(@{ kind = 'log'; text = '[结果] 部分项目未完成，主界面不会显示为全部成功。' })
    }
} catch {
    $msg = ('[错误] 提权安装助手异常: ' + $_.Exception.Message)
    Write-Host $msg
    try { $logQueue.Enqueue(@{ kind = 'log'; text = $msg }) } catch { }
} finally {
    try { [System.IO.File]::WriteAllText($ResultFile, $result, (New-Object System.Text.UTF8Encoding($false))) } catch { }
}
