[CmdletBinding()]
param([switch]$TestInTemp, [switch]$DeployDesktop)

$ErrorActionPreference = 'Stop'
$original = if ($DeployDesktop) {
    Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'UpdateScan'
} else {
    Join-Path $env:USERPROFILE 'Scripts\UpdateScan'
}
$allowedFiles = @('Check-Updates.ps1','UpdateScan.Shared.psm1','UpdateScanGUI.ps1','appdb.json','UpdateScan.vbs','UpdateScan.exe')
if ($DeployDesktop) { $allowedFiles = @('UpdateScan.WhiteDragon.gif','UpdateScan.WhiteDragon.LICENSE.txt','UpdateScan.Resources.ps1') + $allowedFiles + @('Test-UpdateScan.ps1','Apply-InPlace.ps1','UpdateScan.PaviseUpdate.ps1') }
$target = $original
$backup = $null
$changed = New-Object 'System.Collections.Generic.List[object]'

function Get-Checksum([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    }
    return ''
}

try {
    if ((Get-Item -LiteralPath $original).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw '原目录是链接，已停止。'
    }
    if ($TestInTemp) {
        $target = Join-Path ([IO.Path]::GetTempPath()) ('UpdateScan-validation-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($target)
        Get-ChildItem -LiteralPath $original -File | Copy-Item -Destination $target
    }
    $manifest = if ($DeployDesktop) {
        foreach ($name in $allowedFiles) {
            $after = Get-Checksum (Join-Path $PSScriptRoot $name)
            if (-not $after) { throw "发布目录缺少文件：$name" }
            [pscustomobject]@{
                Name = $name
                Before = Get-Checksum (Join-Path $target $name)
                After = $after
            }
        }
    } else {
        Get-Content -LiteralPath (Join-Path $PSScriptRoot 'InPlace-Manifest.json') -Raw | ConvertFrom-Json
    }
    $changes = @(foreach ($entry in $manifest) {
        if ($entry.Name -cnotin $allowedFiles) { throw '更新清单包含意外文件。' }
        $source = Join-Path $PSScriptRoot $entry.Name
        $destination = Join-Path $target $entry.Name
        if ((Get-Checksum $source) -ne $entry.After) { throw "更新文件已改变：$($entry.Name)" }
        $current = Get-Checksum $destination
        if ($current -eq $entry.After) { continue }
        $expected = [string]$entry.Before
        if ($current -ne $expected) {
            throw "原文件在制作补丁后有改动，已停止以免覆盖：$($entry.Name)"
        }
        $entry
    })
    if ($changes.Count -gt 0) {
        $backupRoot = if ($TestInTemp) {
            Join-Path ([IO.Path]::GetTempPath()) 'UpdateScan-DeploymentBackups'
        } else {
            Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'UpdateScan\DeploymentBackups'
        }
        $backup = Join-Path $backupRoot ('backup-inplace-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8))
        [void][IO.Directory]::CreateDirectory($backup)
        $changes | Select-Object @{Name='Target';Expression={Join-Path $target $_.Name}},Name,Before,After |
            Export-Csv -LiteralPath (Join-Path $backup 'Deployment.csv') -NoTypeInformation -Encoding UTF8
        foreach ($entry in $changes) {
            if ($entry.Before) {
                Copy-Item -LiteralPath (Join-Path $target $entry.Name) -Destination $backup
            }
        }
        foreach ($entry in $changes) {
            $destination = Join-Path $target $entry.Name
            $stage = Join-Path $target ([guid]::NewGuid().ToString('N') + '.deploy')
            try {
                Copy-Item -LiteralPath (Join-Path $PSScriptRoot $entry.Name) -Destination $stage
                if ((Get-Checksum $destination) -ne [string]$entry.Before) { throw "更新期间文件已改变：$($entry.Name)" }
                if ((Get-Checksum $stage) -ne $entry.After) { throw "暂存文件校验失败：$($entry.Name)" }
                if ($entry.Before) { [IO.File]::Replace($stage, $destination, [NullString]::Value) }
                else { [IO.File]::Move($stage, $destination) }
                $changed.Add($entry)
            } finally {
                if (Test-Path -LiteralPath $stage -PathType Leaf) { Remove-Item -LiteralPath $stage -ErrorAction SilentlyContinue }
            }
        }
    }
    foreach ($entry in $manifest) {
        if ((Get-Checksum (Join-Path $target $entry.Name)) -ne $entry.After) {
            throw "更新后核验失败：$($entry.Name)"
        }
    }
    if ($DeployDesktop -and $changes.Count -gt 0) {
        $exe = Join-Path $target 'UpdateScan.exe'
        $process = Start-Process -FilePath $exe -ArgumentList '--self-test' -WindowStyle Hidden -Wait -PassThru
        if ($process.ExitCode -ne 0) { throw "启动自检失败：$($process.ExitCode)" }
    }
    if ($TestInTemp) {
        Import-Module (Join-Path $target 'UpdateScan.Shared.psm1') -Force -DisableNameChecking
        "测试副本版本：$(Get-UpdateScanVersion)"
        "测试目录：$target"
        if ($backup) { "原文件备份：$backup" }
    } else {
        "原目录更新完成：$target"
        if ($backup) { "原文件备份：$backup" }
    }
} catch {
    $originalError = $_
    for ($i = $changed.Count - 1; $i -ge 0; $i--) {
        $entry = $changed[$i]
        $destination = Join-Path $target $entry.Name
        try {
            if ($entry.Before) {
                Copy-Item -LiteralPath (Join-Path $backup $entry.Name) -Destination $destination -Force
            } else {
                Remove-Item -LiteralPath $destination -ErrorAction Stop
            }
        } catch {
            Write-Warning "自动回退失败，请从备份恢复 $($entry.Name)：$_"
        }
    }
    if ($backup -and (Test-Path -LiteralPath $backup -PathType Container)) { Write-Warning "备份目录：$backup" }
    throw $originalError
}
