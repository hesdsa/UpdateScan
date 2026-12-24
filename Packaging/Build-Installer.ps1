#Requires -Version 5.1
<#
.SYNOPSIS
    UpdateScan 商业级自动化发行构建脚本（原生 EXE 编译 + 自检 + 便携 ZIP 包 + Inno Setup 安装包 + 可选代码签名）。
#>
[CmdletBinding()]
param(
    [switch]$SkipTests,
    [string]$SignThumbprint = '',
    [string]$TimestampServer = 'http://timestamp.digicert.com'
)

$ErrorActionPreference = 'Stop'
$pkgDir  = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$rootDir = Split-Path -Parent $pkgDir
$distDir = Join-Path $rootDir 'dist'
if (-not (Test-Path -LiteralPath $distDir)) { New-Item -ItemType Directory -Path $distDir -Force | Out-Null }

Import-Module (Join-Path $rootDir 'UpdateScan.Shared.psm1') -Force -DisableNameChecking
$version = Get-UpdateScanVersion
Write-Host ("=== Building UpdateScan v{0} ===" -f $version) -ForegroundColor Cyan

# 1. Compile UpdateScan.exe
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { throw "csc.exe not found at $csc" }
$sma = ([System.Management.Automation.PSObject].Assembly).Location
$exeOut = Join-Path $rootDir 'UpdateScan.exe'
& $csc /nologo /optimize+ /target:winexe /platform:anycpu `
    ("/win32icon:" + (Join-Path $rootDir 'UpdateScan.ico')) `
    ("/r:" + $sma) `
    /r:System.Windows.Forms.dll `
    ("/out:" + $exeOut) `
    (Join-Path $rootDir 'UpdateScan.Host.cs')
if ($LASTEXITCODE -ne 0) { throw "csc.exe failed with exit code $LASTEXITCODE" }

# 2. Verify GUI Self-Test
$selfProc = Start-Process -FilePath $exeOut -ArgumentList '--self-test' -Wait -PassThru -NoNewWindow
if ($selfProc.ExitCode -ne 0) { throw "UpdateScan.exe --self-test failed with exit code $($selfProc.ExitCode)" }
Write-Host "  [OK] UpdateScan.exe compiled and passed --self-test" -ForegroundColor Green

# 3. Run Regression Suite unless skipped
if (-not $SkipTests) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $rootDir 'Test-UpdateScan.ps1') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Test-UpdateScan.ps1 failed!" }
    Write-Host "  [OK] Regression test suite passed" -ForegroundColor Green
}

# 4. Optional Authenticode Signing (EXE + PS1/PSM1)
if ($SignThumbprint) {
    $cert = Get-ChildItem Cert:\CurrentUser\My, Cert:\LocalMachine\My -ErrorAction SilentlyContinue |
        Where-Object { $_.Thumbprint -eq $SignThumbprint } | Select-Object -First 1
    if (-not $cert) { throw "Code signing certificate not found: $SignThumbprint" }
    $signTargets = @($exeOut) +
        @(Get-ChildItem -LiteralPath $rootDir -Filter '*.ps*' -File | ForEach-Object { $_.FullName }) +
        @(Get-ChildItem -LiteralPath (Join-Path $rootDir 'Modules') -Filter '*.ps1' -File | ForEach-Object { $_.FullName })
    foreach ($f in $signTargets) {
        $sig = Set-AuthenticodeSignature -FilePath $f -Certificate $cert -TimestampServer $TimestampServer
        if ($sig.Status -ne 'Valid') { throw "Failed to sign $f : $($sig.StatusMessage)" }
    }
    Write-Host ("  [OK] Signed {0} binaries/scripts" -f $signTargets.Count) -ForegroundColor Green
}

# 5. Stage & Build Clean Portable ZIP
$stageDir = Join-Path $env:TEMP ('UpdateScan_Stage_' + [guid]::NewGuid().ToString('N'))
$stageApp = Join-Path $stageDir 'UpdateScan'
$stageMod = Join-Path $stageApp 'Modules'
New-Item -ItemType Directory -Path $stageMod -Force | Out-Null
$runtimeFiles = @(
    'UpdateScan.exe','UpdateScan.Host.cs','UpdateScanGUI.ps1','UpdateScan.Shared.psm1',
    'UpdateScan.Mcp.ps1','UpdateScan.Resources.ps1','UpdateScan.PaviseUpdate.ps1',
    'UpdateScan.ElevatedInstall.ps1','Check-Updates.ps1','Config.ps1','Menu.ps1',
    'PCTools.ps1','PCTools.vbs','UpdateScan.vbs','Run-DailyScan.vbs','Register-DailyTask.ps1','Repair-UpdateTask.ps1',
    'appdb.json','UpdateScan.ico','PCTools.ico','UpdateScan.Dragon.png',
    'UpdateScan.WhiteDragon.gif','UpdateScan.WhiteDragon.LICENSE.txt','README.md','优化记录.md'
)
try {
    foreach ($rf in $runtimeFiles) {
        $srcFile = Join-Path $rootDir $rf
        if (Test-Path -LiteralPath $srcFile) {
            Copy-Item -LiteralPath $srcFile -Destination (Join-Path $stageApp $rf) -Force
        }
    }
    Copy-Item -Path (Join-Path $rootDir 'Modules\*.ps1') -Destination $stageMod -Force

    $zipPath = Join-Path $distDir ("UpdateScan-v{0}-Portable.zip" -f $version)
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::CreateFromDirectory($stageApp, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    Write-Host ("  [OK] Portable package created: {0}" -f $zipPath) -ForegroundColor Green
} finally {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 6. Build Inno Setup Installer EXE if ISCC.exe is installed
$isccCandidates = @(
    (Get-Command 'ISCC.exe' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -ErrorAction SilentlyContinue),
    (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
    (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'),
    (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe')
) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
$iscc = @($isccCandidates)[0]
$issPath = Join-Path $pkgDir 'UpdateScan.iss'
# Inno Setup 官方安装包不含简体中文语言包（属非官方翻译）：构建时尽力从官方仓库获取，失败则回退英文界面
$cnIsl = Join-Path $pkgDir 'Languages\ChineseSimplified.isl'
if ($iscc -and -not (Test-Path -LiteralPath $cnIsl)) {
    try {
        New-Item -ItemType Directory -Path (Split-Path -Parent $cnIsl) -Force | Out-Null
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/jrsoftware/issrc/main/Files/Languages/Unofficial/ChineseSimplified.isl' -OutFile $cnIsl -TimeoutSec 30
    } catch {
        Remove-Item -LiteralPath $cnIsl -Force -ErrorAction SilentlyContinue
        Write-Host '  [INFO] 未能获取简体中文语言包，安装向导将使用英文界面。' -ForegroundColor Yellow
    }
}
if ($iscc) {
    & $iscc "/DMyAppVersion=$version" $issPath
    if ($LASTEXITCODE -ne 0) { throw "ISCC.exe failed with exit code $LASTEXITCODE" }
    $setupExe = Join-Path $distDir ("UpdateScan-Setup-v{0}.exe" -f $version)
    Write-Host ("  [OK] Inno Setup installer created: {0}" -f $setupExe) -ForegroundColor Green
} else {
    Write-Host "  [INFO] Inno Setup 6 (ISCC.exe) not installed on this machine; skipped Setup.exe compilation (Portable ZIP ready; install Inno Setup via `winget install JRSoftware.InnoSetup` to build Setup.exe)." -ForegroundColor Yellow
}
