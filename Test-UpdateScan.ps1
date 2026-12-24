$ErrorActionPreference='Stop'
$root=$PSScriptRoot
$work=Join-Path $env:TEMP ('UpdateScanTests_'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($work)
$work=[IO.Path]::GetFullPath($work)
$script:passed=0
function Assert($Condition,[string]$Message){if(-not $Condition){throw ('FAIL: '+$Message)};$script:passed++;Write-Output ('PASS: '+$Message)}
$psCheckDirs = @($root, (Join-Path $root 'Modules'), (Join-Path $root 'Packaging')) | Where-Object { Test-Path -LiteralPath $_ }
foreach($dir in $psCheckDirs){
    foreach($file in @(Get-ChildItem -LiteralPath $dir -File|Where-Object {$_.Extension -in @('.ps1','.psm1')})){
        $t=$null;$e=$null;[void][Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$t,[ref]$e)
        Assert ($e.Count -eq 0) ('PowerShell syntax: '+$file.Name)
    }
}
$sharedParts = @((Get-Content -LiteralPath (Join-Path $root 'UpdateScan.Shared.psm1') -Raw))
$modSubDir = Join-Path $root 'Modules'
if (Test-Path -LiteralPath $modSubDir) {
    foreach ($mf in @(Get-ChildItem -LiteralPath $modSubDir -Filter '*.ps1' -File | Sort-Object Name)) {
        $sharedParts += (Get-Content -LiteralPath $mf.FullName -Raw)
    }
}
$sharedText = $sharedParts -join "`n"
$guiText=Get-Content -LiteralPath (Join-Path $root 'UpdateScanGUI.ps1') -Raw
$sourceText=$sharedText+"`n"+$guiText
Assert ($sourceText -notmatch 'C:\\Riot Games|D:\\atk|D:\\软件安装|E:\\wm') 'No machine-specific install paths remain in source'
Assert ($sourceText -notmatch 'OCS Desktop \(Test\)') 'No test-signing exception contains a product name'
Assert ($sourceText -match 'function Resolve-USPhysicalDirectory') 'Shared module has generic physical directory resolution'
Assert ($sourceText -match 'function Resolve-USInstallDirectoryFromItem') 'Shared module has generic install directory resolution'
Assert ($sourceText -match 'function Get-USInstallScopeFromItem') 'Shared module has generic install scope detection'
Assert ($sharedText -match '\[switch\]\$UserAuthorized') 'Direct installer accepts explicit user authorization'
Assert ($guiText -match '-UserAuthorized') 'GUI passes explicit user authorization for confirmed applications'
Assert ($sharedText -match 'Get-USInstalledSoftware -NoStoreApps -NoPortable') 'Install directory fallback reads local installed-software metadata'
Assert ($sharedText -match 'app-update\.yml.*latest\.yml') 'Local feed discovery covers generic Electron and latest.yml manifests'
Assert ($sharedText -match 'RELEASES') 'Local feed discovery covers Squirrel RELEASES manifests'
Assert ($sharedText -match '安装程序\s*\(URL|网址\)|Installer\s+Url') 'winget manifest parser reads InstallerUrl/InstallerType fields'

Import-Module (Join-Path $root 'UpdateScan.Shared.psm1') -Force -DisableNameChecking
$mod=Get-Module UpdateScan.Shared
$pathPowerShell = & $mod {
    function Get-Command {
        param($Name,$CommandType,[switch]$All,$ErrorAction)
        [pscustomobject]@{Source='D:\WindowsApps\Vendor.Runtime\tools\pwsh.exe'}
        [pscustomobject]@{Source='D:\Packages\Vendor.Runtime\tools\pwsh.exe'}
        [pscustomobject]@{Source='D:\Packages\Vendor.Runtime.Standalone\pwsh.exe'}
    }
    function Get-Item {
        param($LiteralPath,$ErrorAction)
        if ($LiteralPath -notlike '*Runtime.Standalone*') { throw 'A packaged executable was inspected as standalone' }
        [pscustomobject]@{VersionInfo=[pscustomobject]@{
            ProductName='PowerShell'; CompanyName='Microsoft Corporation'; ProductVersion='7.6.9 SHA: fixture'
        }}
    }
    Get-USPathPowerShell -Installed @([pscustomobject]@{
        USPackageName='Vendor.Runtime'; InstallLocation='D:\Packages\Vendor.Runtime'
    })
}
Assert ($pathPowerShell.USKey -eq 'D:\Packages\Vendor.Runtime.Standalone\pwsh.exe' -and $pathPowerShell.DisplayVersion -eq '7.6.9') 'PowerShell PATH discovery skips package dependencies and finds standalone PowerShell'
$batchDb = Join-Path $work 'publisher-deadline.json'
$batchApps = @('Slow Publisher Fixture','Fast Publisher Fixture')
@{Apps=@($batchApps | ForEach-Object {
    @{Name=$_; Match=@($_); Api=@{Kind='JsonField'; Url=('https://example.invalid/' + ($_ -split ' ')[0]); Fields=@('version')}}
})} | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath $batchDb -Encoding UTF8
$batch = & $mod {
    param($DbPath,$Names)
    function New-UpdateScanRunspacePool {
        param($MaxParallel)
        $iss = [initialsessionstate]::CreateDefault()
        $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new('Invoke-UpdateScanWeb', @'
param($Url,$Headers)
if ($Url -like '*/Slow') { Start-Sleep -Seconds 20 }
'{"version":"2.0"}'
'@))
        $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new('Resolve-AppDbVersion',
            'param($Api,$Content) (ConvertFrom-Json -InputObject $Content).version'))
        [runspacefactory]::CreateRunspacePool(1,$MaxParallel,$iss,$Host)
    }
    $installed = @($Names | ForEach-Object {[pscustomobject]@{DisplayName=$_; DisplayVersion='1.0'; USKind='应用'}})
    $status = $null
    $versions = Invoke-AppDbRefresh -DbPath $DbPath -Installed $installed -PublisherOnly -MaxParallel 2 -OverallTimeoutSec 5 -StatusRef ([ref]$status)
    @{Versions=$versions; Status=$status}
} $batchDb $batchApps
Assert ($batch.Versions[$batchApps[1]] -eq '2.0' -and $batch.Status.Failed -eq 1 -and
    $batch.Status.FailedNames[0] -eq $batchApps[0]) 'Publisher batch retains finished sources after the deadline'
$uac = & $mod {
    param($Path)
    function Test-USIsElevated { $false }
    function Test-USInstallerNeedsElevation { param($Path) $false }
    function Start-Process {
        param($FilePath,[switch]$PassThru,$ErrorAction,$WindowStyle,$Verb)
        if ($Verb -ne 'RunAs') { throw 'Win32 error 740: requires elevation' }
        $p = [pscustomobject]@{ ExitCode=1618 }
        $p | Add-Member ScriptMethod WaitForExit { param($Timeout) $true }
        $p
    }
    Invoke-USSilentInstall -Path $Path -Type 'exe' -AllowElevation
} $batchDb
Assert ($uac.Elevated -and -not $uac.Ok -and $uac.ExitCode -eq 1618) 'UAC retry preserves a real installer exit failure'
$partialWindowsSearch = & $mod {
    function New-Object {
        param([string]$ComObject)
        $session = [pscustomobject]@{}
        $session | Add-Member -MemberType ScriptMethod -Name CreateUpdateSearcher -Value {
            $searcher = [pscustomobject]@{}
            $searcher | Add-Member -MemberType ScriptMethod -Name Search -Value {
                [pscustomobject]@{ResultCode=3; Updates=@(); Warnings=@([pscustomobject]@{HResult=-2145107921})}
            }
            return $searcher
        }
        return $session
    }
    try { Invoke-WindowsUpdateScan } catch { $_.Exception.Message }
}
Assert ($partialWindowsSearch -match '结果码 3.*0x[0-9A-F]{8}') 'Incomplete Windows Update searches report their result and warning instead of zero updates'
Assert ((Get-UpdateScanVersion) -eq '3.27') 'Version is 3.27'
Assert ((Compare-Version -A '1.2.3-rc.1' -B '1.2.3-rc.2') -eq -1) 'Pre-release identifiers compare numerically'
Assert ((Compare-Version -A '1.2.3-beta.2' -B '1.2.3-beta.11') -eq -1) 'Multi-digit pre-release identifiers compare numerically'
Assert ((Compare-Version -A '1.2.3' -B '1.2.3-rc.1') -eq 1) 'Stable version sorts after its pre-release'
Assert ((Compare-Version -A '1.2.3+build.99' -B '1.2.3+build.1') -eq 0) 'Build metadata does not affect precedence'
$numericVersionApi = @{Kind='JsonField'; Fields=@('full','host_version'); NumericVersionParts=$true}
Assert ((Resolve-AppDbVersion -Api $numericVersionApi -Content '{"full":{"host_version":[1,0,9270]}}') -eq '1.0.9270') 'Publisher numeric version arrays retain all segments'
$guiPath=Join-Path $root 'UpdateScanGUI.ps1'
$guiText=Get-Content -LiteralPath $guiPath -Raw
Assert ($guiText -notmatch 'appsBody\s*\.\s*BeginInvoke\s*\(') 'Install click does not directly BeginInvoke the apps worker body'
Assert ($guiText -notmatch '\$p\.Kill\s*\(\s*\)') 'GUI contains no unconfirmed $p.Kill() cleanup'
$wuStartIndex=$guiText.IndexOf('$script:WuHandle = $pw.BeginInvoke()')
$wuDoneIndex=$guiText.IndexOf("'wu-done'",$wuStartIndex)
$appsWorkerMatch=[regex]::Match($guiText,'Start-USAppsWorker\s+-Items\s+\$script:PendingApps')
Assert ($wuStartIndex -ge 0 -and $appsWorkerMatch.Success) 'GUI contains the Windows-update start and delayed apps-worker call'
Assert ($wuStartIndex -lt $wuDoneIndex -and $wuDoneIndex -lt $appsWorkerMatch.Index) 'GUI orders wu-start before wu-done before the apps worker'
$guiAppsBodyMatch=[regex]::Match($guiText,'(?s)\$appsBody\s*=\s*\{(?<body>.*?)\n\}\s*\nfunction Start-USAppsWorker')
Assert ($guiAppsBodyMatch.Success) 'GUI apps worker body is statically inspectable'
$guiAppsBodyText=$guiAppsBodyMatch.Groups['body'].Value
Assert ($guiAppsBodyText -match 'Invoke-WingetWithTimeout .*-LogPath .*-OnLine' -and $guiAppsBodyText -notmatch 'run\.cmd|cmd\.exe') 'GUI streams native winget output without a command shell'
$guiRetryMarkerIndex=$guiText.IndexOf("status='瞬时故障，3 秒后自动重试…'")
$guiRetryCallIndex=$guiText.IndexOf('$r = Invoke-USOneUpgrade',$guiRetryMarkerIndex)
$guiRetryUnconfirmedIndex=$guiText.IndexOf('if ($r.TerminationUnconfirmed -or $r.PeerStopped)',$guiRetryCallIndex)
$guiRetryGuardText=$(if($guiRetryUnconfirmedIndex -ge 0){$guiText.Substring($guiRetryUnconfirmedIndex,[Math]::Min(1000,$guiText.Length-$guiRetryUnconfirmedIndex))}else{''})
Assert ($guiRetryMarkerIndex -ge 0 -and $guiRetryCallIndex -gt $guiRetryMarkerIndex -and
    $guiRetryUnconfirmedIndex -gt $guiRetryCallIndex -and $guiRetryGuardText -match '\$StopState\.Stop\s*=\s*\$true' -and
    $guiRetryGuardText -match '\breturn\b') 'GUI checks termination confirmation again after the winget retry'
$guiWuTerminationIndex=$guiText.IndexOf('if ($m.terminationUnconfirmed)',$wuDoneIndex)
$guiWuBranchElseIndex=$guiText.IndexOf('} else {',$guiWuTerminationIndex)
$guiWuBlockedText=$(if($guiWuTerminationIndex -ge 0 -and $guiWuBranchElseIndex -gt $guiWuTerminationIndex){$guiText.Substring($guiWuTerminationIndex,$guiWuBranchElseIndex-$guiWuTerminationIndex)}else{''})
Assert ($guiWuBlockedText -match '\$script:AppsWorkerLaunched\s*=\s*\$true' -and
    $guiWuBlockedText -match '\$script:PendingApps\s*=\s*@\(\)' -and
    $guiWuBlockedText -match "kind='apps-done'" -and $guiWuBlockedText -notmatch 'Start-USAppsWorker') 'Unconfirmed Windows/update termination blocks every pending app install'
$guiAppsFinallyIndex=$guiAppsBodyText.LastIndexOf('finally')
$guiAppsFinallyText=$(if($guiAppsFinallyIndex -ge 0){$guiAppsBodyText.Substring($guiAppsFinallyIndex)}else{''})
Assert ($guiAppsFinallyText -match "kind='apps-done'") 'Apps worker has a top-level finally that always completes the GUI wait'
Assert ($guiAppsBodyText -match 'New-UpdateScanRunspacePool\s+-MaxParallel\s+(?:1|\(\[Math\]::Min\(1,\s*\$MaxParallel\)\))(?:\s|\))') 'GUI winget worker forces MaxParallel=1'
$cliPath=Join-Path $root 'Check-Updates.ps1'
$cliText=Get-Content -LiteralPath $cliPath -Raw
Assert ($cliText -match 'function Test-AppInstallSucceeded' -and
    $cliText -match '\$appInstallOk\s*=\s*@\(\$appResults\s*\|\s*Where-Object\s*\{\s*Test-AppInstallSucceeded\s+-Result\s+\$_' -and
    $cliText -match '\$succeeded\s*=\s*Test-AppInstallSucceeded\s+-Result\s+\$_') 'CLI success statistics use result Ok instead of installer exit code'
$cliDirectStart=$cliText.IndexOf('$directItems = @(')
$cliDirectEnd=$cliText.IndexOf('# 常见 winget 失败码',$cliDirectStart)
$cliDirectText=$(if($cliDirectStart -ge 0 -and $cliDirectEnd -gt $cliDirectStart){$cliText.Substring($cliDirectStart,$cliDirectEnd-$cliDirectStart)}else{''})
Assert ($cliDirectText -match 'Ok\s*=\s*\[bool\]\$dr\.Ok' -and
    $cliDirectText -match '\$directExitCode\s*=\s*if\s*\(\[string\]\$dr\.ExitCode' -and
    $cliDirectText -match '(?s)Ok\s*=\s*\[bool\]\$dr\.Ok.*?ExitCode\s*=\s*\$directExitCode' -and
    $cliDirectText -notmatch 'ExitCode\s*=\s*\$\(if\s*\(\$dr\.Ok\)') 'CLI direct results keep Ok and preserve a non-zero installer exit code'
$cliDirectGuardMatch=[regex]::Match($cliDirectText,'(?is)if\s*\(\s*\$appInstallBlocked\s*\)\s*\{\s*\$appResults\s*\+=.*?\bcontinue\b')
$cliDirectStopMatch=[regex]::Match($cliDirectText,'(?is)\$dr\.TerminationUnconfirmed.*?(?:\$[A-Za-z0-9_:]*(?:Block|Stop|Halt|Abort)[A-Za-z0-9_:]*\s*=\s*\$true)')
Assert ($cliDirectGuardMatch.Success -and $cliDirectStopMatch.Success) 'CLI direct-installer termination uncertainty blocks later applications'
$cliWingetQueueStart=$cliText.IndexOf('$jobs = @()',$cliText.IndexOf('$upgradeBlock'))
$cliWingetQueueEnd=$cliText.IndexOf('$pool.Close(); $pool.Dispose()',$cliWingetQueueStart)
$cliWingetQueueText=$(if($cliWingetQueueStart -ge 0 -and $cliWingetQueueEnd -gt $cliWingetQueueStart){$cliText.Substring($cliWingetQueueStart,$cliWingetQueueEnd-$cliWingetQueueStart)}else{''})
Assert ($cliWingetQueueText -match '(?is)if\s*\(\s*-not\s+\$appInstallBlocked.*?BeginInvoke' -and
    $cliWingetQueueText -match '(?is)\$j\.Result\.TerminationUnconfirmed.*?\$appInstallBlocked\s*=\s*\$true' -and
    $cliWingetQueueText -match '(?is)if\s*\(\$appInstallBlocked\)\s*\{\s*break\s*\}') 'CLI never launches another winget application after termination uncertainty'
Assert ($cliText -match '\$failedUrls\s*=\s*@\(\)' -and
    $cliText -match 'FailedUrls\s*=\s*@\(\$failedUrls\)' -and
    $cliText -match '(?s)Invoke-USDirectUpdate.*?-ExcludeUrls\s+@\(\$r\.FailedUrls\)') 'CLI fallback excludes the URL that just failed instead of downloading it again'
$cliFallbackStart=$cliText.IndexOf('# 常见 winget 失败码')
$cliFallbackEnd=$cliText.IndexOf('# 持久化跳过列表',$cliFallbackStart)
$cliFallbackText=$(if($cliFallbackStart -ge 0 -and $cliFallbackEnd -gt $cliFallbackStart){$cliText.Substring($cliFallbackStart,$cliFallbackEnd-$cliFallbackStart)}else{''})
Assert ($cliFallbackText -match '原始退出码\s*\{0\}；回退退出码\s*\{1\}' -and
    $cliFallbackText -match '\$originalExitCode' -and
    $cliFallbackText -match '\$fallbackExitCode') 'CLI records original and fallback installer exit codes separately'
$cliComponentStart=$cliText.IndexOf('$upgradable = @($components')
$cliComponentEnd=$cliText.IndexOf('# ---------------- 附加任务',$cliComponentStart)
$cliComponentText=$(if($cliComponentStart -ge 0 -and $cliComponentEnd -gt $cliComponentStart){$cliText.Substring($cliComponentStart,$cliComponentEnd-$cliComponentStart)}else{''})
Assert ($cliComponentText -match 'Invoke-WingetWithTimeout' -and
    $cliComponentText -notmatch '&\s*winget\.exe' -and
    $cliComponentText -match 'Get-USInstalledWingetVersion' -and
    $cliComponentText -match 'Compare-Version' -and
    $cliComponentText -match 'TerminationUnconfirmed') 'CLI component upgrades use timeout, version verification, and termination blocking'
$registerTaskText=Get-Content -LiteralPath (Join-Path $root 'Register-DailyTask.ps1') -Raw
Assert ($registerTaskText -match '(?s)if\s*\(\$Install\s*\)\s*\{\s*''管理员权限，扫描后自动安装更新''' -and
    $registerTaskText -match '(?s)else\s*\{\s*''管理员权限，仅扫描，不自动安装''' -and
    $registerTaskText -match 'if\s*\(\$Install\s*-and\s*-not\s+\$isAdmin\)') 'Daily-task registration labels scan-only and auto-install modes separately'
$onedrivePhotosHelper=[pscustomobject]@{
    DisplayName='照片'
    UninstallString='"C:\Program Files\Microsoft OneDrive\26.212.1029.0006_1\OneDriveSetup.exe" /uninstall /partialodphotosremoval /allusers'
    DisplayIcon='C:\Program Files\Microsoft OneDrive\OneDrive.App.exe'
}
Assert ((Test-USOneDrivePhotosHelperEntry -Item $onedrivePhotosHelper)) 'OneDrive photos helper entry is identified'
$realPhotosStore=[pscustomobject]@{DisplayName='Microsoft.Windows.Photos';UninstallString='';DisplayIcon=''}
Assert (-not (Test-USOneDrivePhotosHelperEntry -Item $realPhotosStore)) 'Real Microsoft Store Photos app is not hidden'
$githubReleaseApi=[pscustomobject]@{
    Kind='Regex'
    Regex='<meta\s+property="og:url"\s+content="[^"]+/releases/tag/([^"\s]+)"'
}
$githubReleaseHtml='<meta property="og:url" content="/owner/repo/releases/tag/v2.56.1.windows.1" />'
Assert ((Resolve-AppDbVersion -Api $githubReleaseApi -Content $githubReleaseHtml) -eq '2.56.1.windows.1') 'GitHub official release page avoids unauthenticated API rate limits'
$db=Get-Content -LiteralPath (Join-Path $root 'appdb.json') -Raw -Encoding UTF8|ConvertFrom-Json
Assert (@($db.Apps | Group-Object Name | Where-Object Count -gt 1).Count -eq 0) 'Application database has unique software names'
$steamRoot = Join-Path $work 'Steam fixture'
$otherLibrary = Join-Path $work '另一块盘 Steam 库'
$steamApps = Join-Path $steamRoot 'steamapps'
$otherApps = Join-Path $otherLibrary 'steamapps'
foreach ($directory in (Join-Path $steamRoot 'package'), (Join-Path $steamApps 'common\Fresh'),
    (Join-Path $otherApps 'common\Queued'), (Join-Path $steamApps 'common\Steamworks Shared')) {
    [void][IO.Directory]::CreateDirectory($directory)
}
$steamExe = New-Object byte[] 128
$steamExe[0] = 0x4D; $steamExe[1] = 0x5A; $steamExe[0x3c] = 0x40
$steamExe[0x40] = 0x50; $steamExe[0x41] = 0x45; $steamExe[0x44] = 0x64; $steamExe[0x45] = 0x86
[IO.File]::WriteAllBytes((Join-Path $steamRoot 'steam.exe'), $steamExe)
[IO.File]::WriteAllText((Join-Path $steamRoot 'package\steam_client_win64.manifest'), '"win64" { "version" "1780000000" }')
[IO.File]::WriteAllText((Join-Path $steamRoot 'package\steam_client_win64'), '"win64" { "version" "1790000000" }')
$escapedLibrary = $otherLibrary.Replace('\', '\\')
$libraryFile = Join-Path $steamApps 'libraryfolders.vdf'
[IO.File]::WriteAllText($libraryFile, ('"libraryfolders" { "1" { "apps" { "920030" "100" } "path" "' + $escapedLibrary + '" } }'))
$queuedManifest = Join-Path $otherApps 'appmanifest_920030.acf'
[IO.File]::WriteAllText($queuedManifest, '"AppState" { "appid" "920030" "name" "Queued \"Game\"" "StateFlags" "6" "installdir" "Queued" "buildid" "10" "TargetBuildID" "20" "UserConfig" { "BetaKey" "saved-branch" } }')
[IO.File]::WriteAllText((Join-Path $steamApps 'appmanifest_920031.acf'), '"AppState" { "appid" "920031" "name" "Fresh" "StateFlags" "4" "installdir" "Fresh" "buildid" "30" "TargetBuildID" "40" }')
[IO.File]::WriteAllText((Join-Path $steamApps 'appmanifest_228980.acf'), '"AppState" { "appid" "228980" "StateFlags" "6" "installdir" "Steamworks Shared" "buildid" "4" }')
[IO.File]::WriteAllText((Join-Path $steamApps 'appmanifest_920032.acf'), '"AppState" { "appid" "920099" "name" "Wrong ID" "installdir" "Fresh" "buildid" "30" }')
$steamInventory = @(& $mod {param($path) Get-USSteamInventory -Root $path} $steamRoot)
$fixtureGame = $steamInventory | Where-Object USSteamAppId -eq '920030'
Assert ($steamInventory.Count -eq 4 -and $fixtureGame.DisplayName -eq 'Queued "Game"' -and
    $fixtureGame.USSteamTarget -eq '20' -and $fixtureGame.USSteamPending -and
    ($steamInventory | Where-Object USSteamAppId -eq '920031').USSteamTarget -eq '') 'Steam inventory discovers secondary libraries and ignores stale targets and mismatched AppIDs'
[IO.File]::WriteAllText($libraryFile, ('"LibraryFolders" { "1" "' + $escapedLibrary + '" }'))
$steamLegacy = @(& $mod {param($path) Get-USSteamInventory -Root $path} $steamRoot)
Assert (($steamLegacy | Where-Object USSteamAppId -eq '920030').InstallLocation -eq (Join-Path $otherApps 'common\Queued')) 'Steam inventory supports legacy string library paths'
$steamScan = & $mod {
    param($inventory)
    function Invoke-UpdateScanWeb {
        param([string]$Url)
        if ($Url -eq 'https://client-update.akamai.steamstatic.com/steam_client_win64') { '"win64" { "version" "1790000000" }' }
    }
    Get-USSteamScan -Installed $inventory
} $steamInventory
Assert ($steamScan.Latest -eq '1790000000' -and $steamScan.Client.DisplayVersion -eq '1780000000' -and $steamScan.Updates.Count -eq 2) 'Steam checks the applicable official client manifest and only offers pending games'
$steamCatalog = [pscustomobject]@{Name='Steam';Id='Valve.Steam';CurrentVersion='2.0';AvailableVersion='3.0';Source='winget'}
$steamMerged = @(Get-USMergedUpdates -WingetList @($steamCatalog) -PublisherVersions @{} -SteamScan $steamScan)
Assert ($steamMerged.Count -eq 2 -and @($steamMerged | Where-Object Action -eq 'Steam 更新').Count -eq 2) 'Steam updates stay on the native route and suppress the replacement installer'
$steamCoverage = Get-USUpdateCoverage -PublisherVersions @{} -Installed $steamInventory -SteamScan $steamScan
Assert ($steamCoverage.Summary.Verified -eq 1 -and $steamCoverage.Summary.ChannelManaged -eq 2 -and
    ($steamCoverage.Rows | Where-Object Name -eq 'Fresh').Status -eq 'Steam 未报告更新') 'Offline Steam inventory does not present a game as verified current'
$steamLaunchResults = & $mod {
    param($fixtureRoot, $manifestPath, $pendingGame)
    $calls = New-Object 'System.Collections.Generic.List[string]'
    $mode = @{Complete=$false}
    function Get-USSteamRoot { return $fixtureRoot }
    function Start-USSteamNativeUpdate {
        param($Root, [switch]$Client)
        $calls.Add("$Root|$Client")
        if ($mode.Complete) {
            [IO.File]::WriteAllText($manifestPath, '"AppState" { "appid" "920030" "StateFlags" "4" "installdir" "Queued" "buildid" "20" }')
        }
    }
    $unauthorized = Invoke-USSteamUpdate -Item $pendingGame -WaitSeconds 0
    $invalid = Invoke-USSteamUpdate -Item ([pscustomobject]@{Id='steam:920039';Action='Steam 更新'}) -UserAuthorized -WaitSeconds 0
    $pending = Invoke-USSteamUpdate -Item $pendingGame -UserAuthorized -WaitSeconds 0
    $mode.Complete = $true
    $complete = Invoke-USSteamUpdate -Item $pendingGame -UserAuthorized -WaitSeconds 0
    [pscustomobject]@{ Unauthorized=$unauthorized; Invalid=$invalid; Pending=$pending; Complete=$complete; Calls=$calls.ToArray() }
} $steamRoot $queuedManifest ($steamMerged | Where-Object Id -eq 'steam:920030')
Assert ($steamLaunchResults.Calls.Count -eq 2 -and -not $steamLaunchResults.Unauthorized.Ok -and -not $steamLaunchResults.Invalid.Ok -and
    $steamLaunchResults.Pending.Pending -and -not $steamLaunchResults.Pending.Ok -and
    $steamLaunchResults.Complete.Ok -and -not $steamLaunchResults.Complete.Pending) 'Steam handoff requires selection and a real local game, and success waits for the target build'
$workshopDir = Join-Path $otherApps 'workshop'
[void][IO.Directory]::CreateDirectory((Join-Path $workshopDir 'content\920030\80001'))
[void][IO.Directory]::CreateDirectory((Join-Path $workshopDir 'content\920030\80002'))
$workshopPath = Join-Path $workshopDir 'appworkshop_920030.acf'
$workshopText = '"AppWorkshop" { "appid" "920030" "NeedsUpdate" "1" "WorkshopItemsInstalled" { "80001" { "manifest" "11" } "80002" { "manifest" "12" } "80003" { "manifest" "13" } } "WorkshopItemDetails" { "80001" { "latest_manifest" "21" } "80003" { "latest_manifest" "23" } } }'
[IO.File]::WriteAllText($workshopPath, $workshopText)
$modelsRoot = Join-Path $work 'Ollama fixture'
$officialDirectory = Join-Path $modelsRoot 'manifests\registry.ollama.ai\library\fixture'
$localDirectory = Join-Path $modelsRoot 'manifests\registry.ollama.ai\library\local-model'
$blobsDir = Join-Path $modelsRoot 'blobs'
foreach ($directory in $officialDirectory, $localDirectory, $blobsDir) { [void][IO.Directory]::CreateDirectory($directory) }
$oldPayload = [ordered]@{schemaVersion=2;config=@{digest=('sha256:' + ('a' * 64))};layers=@(@{mediaType='application/vnd.ollama.image.model';digest=('sha256:' + ('b' * 64))})}
$newPayload = [ordered]@{schemaVersion=2;config=$oldPayload.config;layers=@(@{mediaType='application/vnd.ollama.image.model';digest=('sha256:' + ('c' * 64))})}
$receipt = Join-Path $modelsRoot 'original.json'
[IO.File]::WriteAllText($receipt, ($oldPayload | ConvertTo-Json -Depth 6 -Compress))
$oldDigest = (Get-FileHash -LiteralPath $receipt).Hash.ToLowerInvariant()
Copy-Item -LiteralPath $receipt -Destination (Join-Path $blobsDir "sha256-$oldDigest")
$localModel = $oldPayload | ConvertTo-Json -Depth 6 | ConvertFrom-Json
$localModel.layers += [pscustomobject]@{mediaType='application/vnd.docker.distribution.manifest.v2+json';digest="sha256:$oldDigest"}
$officialFile = Join-Path $officialDirectory '4b'
[IO.File]::WriteAllText($officialFile, ($localModel | ConvertTo-Json -Depth 6 -Compress))
[IO.File]::WriteAllText((Join-Path $localDirectory 'private-tag'), ($newPayload | ConvertTo-Json -Depth 6 -Compress))
$resourceFixture = & $mod {
    param($fixtureRoot,$inventory,$steam,$remote,$nativeManifest,$modelPath,$workshopManifest,$stateText)
    function Get-FileHash { throw 'Get-FileHash is unavailable in this host' }
    $resourceTestTrace = @{RemoteCalls=0; SteamHandoffs=0; Copies=0; Pulls=0; BackupName=''; UpdateBuild=$false}
    $officialTarget = Get-USOllamaManifestVersion -Manifest ($remote | ConvertFrom-Json)
    function Get-USOllamaModelsRoot { return $fixtureRoot }
    function Get-USSteamRoot { return $steam.Client.InstallLocation }
    function Get-USOllamaOfficialVersion {
        param($Url)
        $resourceTestTrace.RemoteCalls++
        if ($Url -eq 'https://registry.ollama.ai/v2/library/fixture/manifests/4b') { return $officialTarget }
    }
    function Start-USSteamNativeUpdate { param($Root) $resourceTestTrace.SteamHandoffs++ }
    function Get-USLocalOllamaTags { Invoke-USLocalOllama -Endpoint tags }
    function Invoke-USLocalOllama {
        param($Endpoint,$Body,$TimeoutSec)
        switch ($Endpoint) {
            'tags' {
                $list = @([pscustomobject]@{name='fixture:4b';digest=$nativeManifest})
                if ($resourceTestTrace.BackupName) {
                    $list += [pscustomobject]@{name=$resourceTestTrace.BackupName;digest=$nativeManifest}
                }
                return [pscustomobject]@{models=$list}
            }
            'copy' {
                if ($Body.source -ne 'fixture:4b') { throw 'Unexpected source model' }
                $resourceTestTrace.Copies++
                $resourceTestTrace.BackupName = $Body.destination
            }
            'pull' {
                if (-not $resourceTestTrace.BackupName -or $Body.model -ne 'fixture:4b') { throw 'Missing backup or changed tag' }
                $resourceTestTrace.Pulls++
                if ($resourceTestTrace.UpdateBuild) { [IO.File]::WriteAllText($modelPath,$remote) }
            }
        }
    }
    function Get-USRuntimeResourceRows { }
    $scan = Get-USAppResourceScan -SteamScan $steam -Installed $inventory
    $model = $scan.Updates | Where-Object Id -like 'resource:ollama:*'
    $item = $scan.Updates | Where-Object Id -like 'resource:workshop:*'
    $noAuth = Invoke-USAppResourceUpdate -Item $model
    $badPull = Invoke-USAppResourceUpdate -Item $model -UserAuthorized
    $resourceTestTrace.UpdateBuild = $true
    $goodPull = Invoke-USAppResourceUpdate -Item $model -UserAuthorized
    $handedOff = Invoke-USAppResourceUpdate -Item $item -UserAuthorized
    [IO.File]::WriteAllText($workshopManifest, $stateText.Replace('"manifest" "11"', '"manifest" "21"'))
    $verified = Invoke-USAppResourceUpdate -Item $item -UserAuthorized
    [pscustomobject]@{Scan=$scan;Trace=$resourceTestTrace;NoAuth=$noAuth;BadPull=$badPull;GoodPull=$goodPull;HandedOff=$handedOff;Verified=$verified}
} $modelsRoot $steamInventory $steamScan ($newPayload | ConvertTo-Json -Depth 6 -Compress) (Get-FileHash -LiteralPath $officialFile).Hash $officialFile $workshopPath $workshopText
Assert ($resourceFixture.Scan.Rows.Count -eq 4 -and $resourceFixture.Scan.Updates.Count -eq 2 -and
    ($resourceFixture.Scan.Updates | Where-Object Source -eq 'Steam 创意工坊').AvailableVersion -eq '21') 'Resource scan uses Workshop item manifests from other libraries and retains only locally installed items'
Assert ($resourceFixture.Trace.RemoteCalls -eq 3 -and $resourceFixture.Trace.Copies -eq 1 -and $resourceFixture.Trace.Pulls -eq 2 -and
    -not $resourceFixture.NoAuth.Ok -and -not $resourceFixture.BadPull.Ok -and $resourceFixture.GoodPull.Ok) 'Ollama protects custom models, keeps the old tag and verifies the exact downloaded payload'
Assert ($resourceFixture.Trace.SteamHandoffs -eq 1 -and $resourceFixture.HandedOff.Pending -and -not $resourceFixture.HandedOff.Ok -and $resourceFixture.Verified.Ok) 'Workshop handoff stays pending until its own target manifest is verified'
$resourceRows = @(Get-USMergedUpdates -PublisherVersions @{} -ResourceScan $resourceFixture.Scan)
Assert ($resourceRows.Count -eq 2 -and @($resourceRows | Where-Object Action -eq '资源更新').Count -eq 2) 'Resource updates keep stable identities in the normal update list'
$resourcePartial = & $mod {
    function Get-USSteamWorkshopResources {
        param($Root,$GameNames)
        [pscustomobject]@{Id='resource:workshop:920030:80001';Name='Fixture workshop';Source='Steam';CanUpdate=$true;AvailableVersion='21'}
    }
    function Get-USOllamaResources { throw 'Fixture Ollama provider failure' }
    function Get-USRuntimeResourceRows { }
    Get-USAppResourceScan
}
Assert ($resourcePartial.Updates.Count -eq 1 -and $resourcePartial.Errors.Count -eq 1 -and
    $resourcePartial.Errors[0] -match 'Ollama') 'A resource provider failure preserves updates from other providers'
$workBuddyApi = ($db.Apps | Where-Object Name -eq 'WorkBuddy').Api
Assert ((Resolve-AppDbVersion -Api $workBuddyApi -Content '<h2 id="release">5.12.1 版本发布 [灰度中]</h2><p>9.7.0 版本发布</p>') -eq '5.12.1') 'WorkBuddy uses official release headings and ignores version mentions in body text'
$traeCnApi = ($db.Apps | Where-Object Name -eq 'TRAE CN').Api
$traeGlobalApi = ($db.Apps | Where-Object Name -eq 'TRAE').Api
Assert ((Resolve-AppDbVersion -Api $traeCnApi -Content '<p>TRAE v3.4.19 ～ 3.4.20 版本正式发布。</p><p>TRAE v3.4.21 版本正式发布。</p>') -eq '3.4.21' -and
    (Resolve-AppDbVersion -Api $traeCnApi -Content 'TRAE v3.4.19 ~ 3.4.20 版本正式发布。') -eq '3.4.20' -and
    (Resolve-AppDbVersion -Api $traeGlobalApi -Content '{"insert":"TRAE v3.6.13 "},{"insert":"TRAE v3.6.12 "}') -eq '3.6.13') 'TRAE regional changelogs parse independently and handle version ranges'
$regionalApps = @(
    [pscustomobject]@{DisplayName='WorkBuddy AI';DisplayVersion='4.0.0';USKey='GlobalWorkBuddy'}
    [pscustomobject]@{DisplayName='WorkBuddy 5.12.0';DisplayVersion='5.12.0';USKey='DomesticWorkBuddy'}
    [pscustomobject]@{DisplayName='TRAE CN (User)';DisplayVersion='3.4.25';USKey='TraeCN'}
    [pscustomobject]@{DisplayName='TRAE (User)';DisplayVersion='3.6.12';USKey='TraeGlobal'}
)
$regionalUpdates = @(Get-DomesticUpgrades -Installed $regionalApps -PublisherVersions @{
    'WorkBuddy'='5.12.1'; 'TRAE CN'='3.4.21'; 'TRAE'='3.6.13'
})
Assert ($regionalUpdates.Count -eq 2 -and ($regionalUpdates | Where-Object Name -eq 'WorkBuddy').CurrentVersion -eq '5.12.0' -and
    ($regionalUpdates | Where-Object Name -eq 'TRAE').CurrentVersion -eq '3.6.12') 'Publisher changelogs neither mix regional editions nor downgrade a newer install'
$cpuZApi = ($db.Apps | Where-Object Name -eq 'CPUID CPU-Z').Api
Assert ((Resolve-AppDbVersion -Api $cpuZApi -Content 'cpu-z_3.01-en.exe cpu-z_3.02-en.exe cpu-z_3.03-beta-en.exe cpu-z_3.04-cn.exe') -eq '3.02') 'CPUID CPU-Z selects the highest stable standard installer version'
$fanApi = ($db.Apps | Where-Object Name -eq 'Fan Control').Api
Assert ((Resolve-AppDbVersion -Api $fanApi -Content '{"tag_name":"V287"}') -eq '287') 'Fan Control release tags accept uppercase version prefixes'
$cpuZInstalled = @(
    [pscustomobject]@{DisplayName='CPUID CPU-Z';DisplayVersion='3.01';Publisher='CPUID';USKey='CPUZ'}
    [pscustomobject]@{DisplayName='CPUID CPU-Z MSI Gaming';DisplayVersion='2.90';Publisher='CPUID';USKey='CPUZOEM'}
    [pscustomobject]@{DisplayName='CPU-Z';DisplayVersion='2.92';Publisher='Other';USKey='OtherCPUZ'}
)
$cpuZOfficial = @{'CPUID CPU-Z'='3.02'}
$cpuZUpdate = @(Get-DomesticUpgrades -Installed $cpuZInstalled -PublisherVersions $cpuZOfficial)
$cpuZCatalog = [pscustomobject]@{Name='CPUID CPU-Z';Id='CPUID.CPU-Z';CurrentVersion='3.01';AvailableVersion='3.02';Source='winget'}
$cpuZRows = @(Get-USMergedUpdates -WingetList @($cpuZCatalog) -DomesticList $cpuZUpdate -PublisherVersions $cpuZOfficial)
Assert ($cpuZUpdate.Count -eq 1 -and $cpuZUpdate[0].CurrentVersion -eq '3.01' -and
    $cpuZRows.Count -eq 1 -and $cpuZRows[0].PublisherCatalogMatch -and $cpuZRows[0].InstallVersion -eq '3.02') 'CPU-Z only authorizes a matched standard catalog package'
$dotNetFixture = @{
    'channel-version'='8.0'
    releases=@(
        @{runtime=@{version='8.0.9'};windowsdesktop=@{version='8.0.8'};'aspnetcore-runtime'=@{version='8.0.7'}
          sdk=@{version='8.0.401'};sdks=@(@{version='8.0.402'},@{version='8.0.999-preview.1'})}
        @{runtime=@{version='8.0.12'};windowsdesktop=@{version='8.0.11'};'aspnetcore-runtime'=@{version='8.0.10'}
          sdk=@{version='9.0.100'}}
    )
}
$dotNetTargets = & $mod {
    param($manifest)
    foreach ($product in 'Runtime','DesktopRuntime','AspNetCore','SDK') {
        Get-USDotNetReleaseVersion -Manifest $manifest -PackageId "Microsoft.DotNet.$product.8"
    }
} $dotNetFixture
Assert (($dotNetTargets -join ',') -eq '8.0.12,8.0.11,8.0.10,8.0.402' -and
    -not (& $mod {param($manifest) Get-USDotNetReleaseVersion -Manifest $manifest -PackageId 'Microsoft.DotNet.SDK.9'} $dotNetFixture)) 'Microsoft .NET release matching keeps component families and major versions separate and ignores previews'
$runtimeFixture = & $mod {
    param($Manifest,$Folder)
    $state = @{ Version='8.0.11'; Downloads=0; Installs=0; BadHash=$true }
    $content = [byte[]]::new(1024)
    [void][IO.Directory]::CreateDirectory($Folder)
    $sample = Join-Path $Folder 'sample.exe'
    [IO.File]::WriteAllBytes($sample,$content)
    $sha = Get-USFileHash -LiteralPath $sample -Algorithm SHA512
    $Manifest.releases[1].runtime.files = @(
        @{rid='win-x64'; name='dotnet-runtime-win-x64.exe'; url='https://builds.dotnet.microsoft.com/dotnet/Runtime/8.0.12/dotnet-runtime-8.0.12-win-x64.exe'; hash=$sha},
        @{rid='win-x86'; name='dotnet-runtime-win-x86.exe'; url='https://builds.dotnet.microsoft.com/dotnet/Runtime/8.0.12/dotnet-runtime-8.0.12-win-x86.exe'; hash=$sha}
    )
    function Get-USInstalledRuntimeResources {
        [pscustomobject]@{Id='resource:dotnet:Runtime:8:x86'; Name='.NET Runtime 8 (x86)'; CurrentVersion=$state.Version;
            Source='Microsoft .NET'; Architecture='x86'; PackageId='Microsoft.DotNet.Runtime.8'}
        [pscustomobject]@{Id='resource:dotnet:Runtime:8:x64'; Name='.NET Runtime 8 (x64)'; CurrentVersion='8.0.12';
            Source='Microsoft .NET'; Architecture='x64'; PackageId='Microsoft.DotNet.Runtime.8'}
    }
    function Get-USDotNetReleaseManifest { param($Major) if ($Major -eq 8) { $Manifest } }
    function Get-USInstallerDownloadDirectory { $Folder }
    function Invoke-USDownloadFile {
        param($Url,$OutFile,$OnProgress,[switch]$PublisherHashRequired)
        if ($Url -notlike '*-win-x86.exe' -or -not $PublisherHashRequired) { throw 'Wrong runtime asset' }
        $state.Downloads++
        $bytes = if ($state.BadHash) { [byte[]]::new(2048) } else { $content }
        [IO.File]::WriteAllBytes($OutFile,$bytes)
        @{ Ok=$true; Path=$OutFile }
    }
    function Test-USInstallerPackage { param($Path) @{ Ok=$true; SignerName='.NET'; Signer='CN=.NET, O=Microsoft Corporation, C=US' } }
    function Invoke-USSilentInstall {
        param($Path,$Type,$Arguments,[switch]$AllowElevation)
        $state.Installs++
        $state.Version='8.0.12'
        @{ExitCode=0;TimedOut=$false;TerminationUnconfirmed=$false}
    }
    function Get-USSteamWorkshopResources { }
    function Get-USOllamaResources { }
    $scan = Get-USAppResourceScan
    $item = $scan.Updates | Select-Object -First 1
    $denied = Invoke-USAppResourceUpdate -Item $item
    $wrongHash = Invoke-USAppResourceUpdate -Item $item -UserAuthorized
    $state.BadHash=$false
    $verified = Invoke-USAppResourceUpdate -Item $item -UserAuthorized
    @{ Scan=$scan; Denied=$denied; Invalid=$wrongHash; Verified=$verified; State=$state }
} $dotNetFixture (Join-Path $work 'runtime')
Assert ($runtimeFixture.Scan.Rows.Count -eq 2 -and $runtimeFixture.Scan.Updates.Count -eq 1 -and
    $runtimeFixture.Scan.Updates[0].Id -eq 'resource:dotnet:Runtime:8:x86') 'Runtime scan keeps x64 and x86 independent and only queues the older architecture'
Assert (-not $runtimeFixture.Denied.Ok -and -not $runtimeFixture.Invalid.Ok -and $runtimeFixture.Invalid.Msg -match 'SHA512' -and
    $runtimeFixture.Verified.Ok -and $runtimeFixture.State.Downloads -eq 2 -and $runtimeFixture.State.Installs -eq 1) 'Runtime update requires selection, rejects a changed package and verifies the same architecture'
$inkscapeApi = ($db.Apps | Where-Object Name -eq 'Inkscape').Api
Assert ((Resolve-AppDbVersion -Api $inkscapeApi -Content '<title>Inkscape 1.4.4 - Windows : ARM64 | Inkscape</title>') -eq '1.4.4' -and
    (Resolve-AppDbVersion -Api $inkscapeApi -Content '<title>Download Inkscape 1.4.4 | Inkscape</title>') -eq '1.4.4') 'Inkscape versions parse from both platform redirects and generic release pages'
$weComSource = ($db.Apps | Where-Object Name -eq '企业微信').Api
$toDesk = $db.Apps | Where-Object Name -eq 'ToDesk'
$toDeskPage = 'win_link:k}("https:\u002F\u002Fdl.todesk.com\u002Firrigation\u002FToDesk_5.4.1.0.exe")'
$toDeskLink = [regex]::Match($toDeskPage.Replace('\u002F','/'), $toDesk.Installer.LinkRegex.Replace('{version}', '5\.4\.1\.0'))
Assert ((Resolve-AppDbVersion -Api $toDesk.Api -Content $toDeskPage) -eq '5.4.1.0' -and
    (Resolve-AppDbVersion -Api $toDesk.Api -Content 'win_link:"https://dl.todesk.com/windows/ToDesk_5.4.0.0.exe"') -eq '5.4.0.0' -and
    -not (Resolve-AppDbVersion -Api $toDesk.Api -Content '"https://example.invalid/windows/ToDesk_9.9.9.9.exe"') -and
    $toDeskLink.Groups[1].Value -eq 'https://dl.todesk.com/irrigation/ToDesk_5.4.1.0.exe' -and
    -not [regex]::IsMatch($toDeskPage.Replace('\u002F','/'), $toDesk.Installer.LinkRegex.Replace('{version}', '5\.4\.0\.0'))) 'ToDesk recognizes escaped official Windows URLs and resolves only the selected release'
Assert ($weComSource.HeadRedirect -and
    (Resolve-AppDbVersion -Api $weComSource -Content 'https://dldir1.qq.com/wework/work_weixin/WeCom_5.0.13.8035.exe') -eq '5.0.13.8035' -and
    -not (Resolve-AppDbVersion -Api $weComSource -Content 'https://example.invalid/wework/work_weixin/WeCom_5.0.13.8035.exe')) 'WeCom parses only its official Windows download redirect'
Assert (@($db.Apps|Where-Object{$_.Name -in @('网易UU加速器','Pavise Auto','Counter-Strike 2','Wallpaper Engine','Riot Client','Riot Vanguard','Windows Application Compatibility Fix Database')}).Count -eq 7) 'Previously missing local applications have coverage records'
$sogouApp = $db.Apps | Where-Object Name -eq '搜狗输入法'
Assert ((Resolve-AppDbVersion -Api $sogouApp.Api -Content '<version>16.11.0.6387</version><a href="sogou_pinyin_16.12.exe">Download</a>') -eq '16.11.0.6387') 'Sogou catalog corroboration uses the complete published build'
Assert ('搜狗输入法 16.11.0正式版' -match $sogouApp.MatchNameRegex -and
    '搜狗输入法工具 16.11.0' -notmatch $sogouApp.MatchNameRegex) 'Sogou publisher matching recognizes the installed stable display name'
$python13 = $db.Apps | Where-Object Name -eq 'Python 3.13'
$pythonPage = '<a href="https://www.python.org/ftp/python/3.13.11/python-3.13.11-amd64.exe">installer</a> <a href="https://www.python.org/ftp/python/3.13.99/Python-3.13.99.tgz">source only</a> <a href="https://www.python.org/ftp/python/3.14.5/python-3.14.5-amd64.exe">other branch</a>'
Assert ((Resolve-AppDbVersion -Api $python13.Api -Content $pythonPage) -eq '3.13.11') 'Python release matching requires a Windows installer in the installed branch'
$rtkInstalled = @(
    [pscustomobject]@{DisplayName='rtk'; DisplayVersion='0.1.0'; Publisher='Other project'; USKey='OtherRtk'}
    [pscustomobject]@{DisplayName='rtk'; DisplayVersion='1.2.0'; Publisher='rtk-ai'; USKey='OfficialRtk'}
)
$rtkUpdates = @(Get-DomesticUpgrades -Installed $rtkInstalled -PublisherVersions @{rtk='1.2.1'})
Assert ($rtkUpdates.Count -eq 1 -and $rtkUpdates[0].CurrentVersion -eq '1.2.0') 'RTK coverage uses the expected publisher when display names collide'
$bilibiliApp = $db.Apps | Where-Object Name -eq '哔哩哔哩'
Assert ((Resolve-AppDbVersion -Api $bilibiliApp.Api -Content "version: 1.21.0`r`nfiles:`r`n") -eq '1.21.0') 'Bilibili reads the desktop client update feed'
$peripheralFixture = @(
    [pscustomobject]@{DisplayName='ATK HUB3.2.33';DisplayVersion='3.2.33';Publisher='ATK';USKey='AtkFixture'},
    [pscustomobject]@{DisplayName='MCHOSE HUB';DisplayVersion='1.0.0';Publisher='迈从科技有限公司';USKey='MchoseFixture'},
    [pscustomobject]@{DisplayName='Lertaro';DisplayVersion='6.1.0';Publisher='Lertaro developer';USKey='LertaroFixture'}
)
$perkVersions = @{'ATK HUB'='3.2.34'; 'MCHOSE HUB'='2.0.0'; Lertaro='5.14.1'}
$perkRows = @(Get-USMergedUpdates -DomesticList @(Get-DomesticUpgrades -Installed $peripheralFixture -PublisherVersions $perkVersions) -PublisherVersions $perkVersions)
Assert (@($perkRows | Where-Object {$_.Name -eq 'ATK HUB' -and $_.AvailableVersion -eq '3.2.34' -and $_.Action -eq '自动安装'}).Count -eq 1) 'ATK desktop API upgrades an installation whose display name includes the current version'
Assert (@($perkRows | Where-Object {$_.Name -eq 'Lertaro'}).Count -eq 0) 'The public Lertaro release does not downgrade a newer installation'
$mchoseApi = ($db.Apps | Where-Object Name -eq 'MCHOSE HUB').Api
$checkedPackage = @{ETag=$mchoseApi.ETag;Length=$mchoseApi.Length} | ConvertTo-Json -Compress
Assert ((Resolve-AppDbVersion -Api $mchoseApi -Content $checkedPackage) -eq '2.0.0' -and
    -not (Resolve-AppDbVersion -Api $mchoseApi -Content '{"ETag":"different","Length":160910506}') -and
    @($perkRows | Where-Object {$_.Name -eq 'MCHOSE HUB' -and $_.Action -eq '等待自动更新'}).Count -eq 1) 'MCHOSE release label requires the reviewed artifact and is kept separate from the registry version'
$localBuild = Join-Path $work 'verified-release'
[void][IO.Directory]::CreateDirectory($localBuild)
$mainFile = Join-Path $localBuild 'app.exe'
$resourceFile = Join-Path $localBuild 'app.asar'
[IO.File]::WriteAllText($mainFile,'verified executable fixture')
[IO.File]::WriteAllText($resourceFile,'verified resource fixture')
$localItem = [pscustomobject]@{ PSChildName='FixtureKey'; DisplayVersion='1.0.0'; InstallLocation=$localBuild }
$localDefinition = @{VerifiedLocalRelease=@{RegistryKey='FixtureKey'; Version='2.0.0'; Files=@(
    @{Path='app.exe';Sha256=(Get-USFileHash -LiteralPath $mainFile)}
    @{Path='app.asar';Sha256=(Get-USFileHash -LiteralPath $resourceFile)}
)}}
$verifiedVersion = & $mod {param($Item,$Def) Get-USLocalVersion -Item $Item -Definition $Def} $localItem $localDefinition
[IO.File]::WriteAllText($resourceFile,'different build')
$reportedVersion = & $mod {param($Item,$Def) Get-USLocalVersion -Item $Item -Definition $Def} $localItem $localDefinition
Assert ($verifiedVersion -eq '2.0.0' -and $reportedVersion -eq '1.0.0') 'The official release label requires all reviewed local files to match'
$magpieFixture = & $mod {
    param($Root)
    $registered = Join-Path $Root 'magpie-windows-amd64(1).exe'
    $other = Join-Path $Root 'magpie-windows-amd64.exe'
    $item = [pscustomobject]@{DisplayName='Magpie';PSChildName='magpie';USKey='FixtureMagpie';InstallLocation=$Root;
        UninstallString=('"'+$registered+'" uninstall --window');DisplayIcon=($other+',0')}
    function Get-USMagpieVersion {
        param($Path)
        if ($Path -eq $registered) { '0.1.3841' } elseif ($Path -eq $other) { '0.1.1322' }
    }
    $collision = [pscustomobject]@{Name='Magpie';Id='newdee.Magpie';Source='winget';CurrentVersion='Unknown';AvailableVersion='0.6.12'}
    $versions = @{Magpie='0.1.5311'}
    $publisher = @(Get-DomesticUpgrades -Installed @($item) -PublisherVersions $versions)
    $item.PSChildName='ai.usemagpie.magpie'
    $newRegistration = @(Get-DomesticUpgrades -Installed @($item) -PublisherVersions $versions)
    if ($newRegistration.Count -ne 1 -or $newRegistration[0].CurrentVersion -ne '0.1.3841') { throw 'New Magpie registration lost' }
    @{Rows=@(Get-USMergedUpdates -WingetList @($collision) -DomesticList $publisher -PublisherVersions $versions);
        FailedSource=@(Get-USMergedUpdates -WingetList @($collision) -PublisherVersions @{});
        Registered=$registered}
} $work
$nodeVersion = & (Get-Module UpdateScan.Shared) {
    Resolve-AppDbVersion -Api @{Kind='NodeRelease';Major='26'} -Content '[{"version":"v28.1.0","files":["win-x64-msi"]},{"version":"v26.15.0","files":["win-x64-msi"]},{"version":"v26.16.0","files":["linux-x64"]},{"version":"v26.14.9","files":["win-x64-msi"]}]'
}
Assert ($nodeVersion -eq '26.15.0') 'Node checks the installed major and Windows releases only'
$releaseFixture = @(
    @{Name='Filee';Id='KnifeLemon.Filee';CurrentVersion='2.5.0';AvailableVersion='2.6.0';Source='winget'}
    @{Name='抖音';Id='ByteDance.Douyin';CurrentVersion='8.8.0';AvailableVersion='8.8.1';Source='winget'}
)
$releaseVersions = @{'Filee'='2.6.0';'抖音'='8.8.1'}
$localFixture = @($releaseFixture | ForEach-Object { @{DisplayName=$_.Name;DisplayVersion=$_.CurrentVersion} })
$releaseDomestic = @(Get-DomesticUpgrades -Installed $localFixture -PublisherVersions $releaseVersions)
$releaseRows = @(Get-USMergedUpdates -WingetList $releaseFixture -DomesticList $releaseDomestic -PublisherVersions $releaseVersions)
Assert (@($releaseRows | Where-Object { $_.Action -eq '自动升级' -and $_.InstallVersion -eq $releaseVersions[$_.Name] }).Count -eq 2) 'Filee and Douyin match official and catalog versions'
$wv = @{Name='Microsoft Edge WebView2 Runtime';Id='Microsoft.EdgeWebView2Runtime';CurrentVersion='158.0';AvailableVersion='159.0';Source='winget'}
$wvScan = @{Rows=@(@{PackageId=$wv.Id});Updates=@()}
$wvHint = @(Get-USMergedUpdates -WingetList @($wv) -ResourceScan $wvScan -PublisherVersions @{'Microsoft Edge'='160.0'})
Assert ($wvHint.Count -eq 1 -and $wvHint[0].CatalogVersion -eq '159.0' -and $wvHint[0].Action -eq '官网待核实') 'Unverified WebView2 still shows catalog hint without borrowing Edge version'
$wvScan.Updates = @(@{Id='resource:webview2:machine';WingetId=$wv.Id;Name='WebView2'})
$wvMerged = @(Get-USMergedUpdates -WingetList @($wv) -ResourceScan $wvScan -PublisherVersions @{})
Assert ($wvMerged.Count -eq 1 -and $wvMerged[0].Id -eq 'resource:webview2:machine') 'Verified resource update replaces duplicate catalog hint'
Assert ($magpieFixture.Rows.Count -eq 1 -and $magpieFixture.Rows[0].CurrentVersion -eq '0.1.3841' -and
    $magpieFixture.Rows[0].AvailableVersion -eq '0.1.5311' -and $magpieFixture.Rows[0].Launch -eq $magpieFixture.Registered -and
    $magpieFixture.Rows[0].Action -eq '自动安装' -and $magpieFixture.Rows[0].Source -eq 'Magpie 官网直连' -and
    -not $magpieFixture.Rows[0].ManualOnly -and -not $magpieFixture.Rows[0].CatalogVersion -and
    $magpieFixture.FailedSource.Count -eq 0) 'Magpie uses the registered publisher executable and discards its incompatible catalog namesake'
$officialRoutes = & $mod {
    function Get-USRegisteredInstallerIdentity { param($Definition) @{ Architecture='arm64' } }
    function Get-USRegisteredInstallerExecutable { param($Definition) 'C:\fixture\git-bash.exe' }
    function Get-USExecutableArchitecture { param($Path) 'x64' }
    function Invoke-UpdateScanWeb {
        param($Url)
        if ($Url -eq 'https://antigravity.google/download') {
            return '<a href="https://storage.googleapis.com/antigravity-public/antigravity-hub/2.37.0-11/windows-x64/Antigravity-x64.exe">x64</a><a href="https://storage.googleapis.com/antigravity-public/antigravity-hub/2.37.0-22/windows-arm/Antigravity-arm64.exe">arm</a>'
        }
        $name='Git-2.56.1.2-64-bit.exe'
        $asset=@{name=$name;browser_download_url="https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/$name";digest=('sha256:'+('a'*64))}
        @{tag_name='v2.56.1.windows.2'; assets=@($asset)} | ConvertTo-Json -Depth 4 -Compress
    }
    @{
        Antigravity=(Resolve-USInstallerSpec -Item @{Name='Antigravity';AvailableVersion='2.37.0'})
        OldAntigravity=(Resolve-USInstallerSpec -Item @{Name='Antigravity';AvailableVersion='2.36.0'})
        Git=(Resolve-USInstallerSpec -Item @{Name='Git';AvailableVersion='2.56.1.windows.2'})
    }
}
Assert ($officialRoutes.Antigravity.Url -like '*windows-arm/Antigravity-arm64.exe' -and -not $officialRoutes.OldAntigravity) 'Antigravity selects an exact-version official asset for the installed architecture'
Assert ($officialRoutes.Git.Url -like '*/v2.56.1.windows.2/Git-2.56.1.2-64-bit.exe' -and
    $officialRoutes.Git.Sha256 -eq ('a'*64)) 'Git for Windows uses its official release digest and Windows revision'
$paviseFixture = [pscustomobject]@{Name='Pavise Auto'; Id='domestic:Pavise Auto'; Source='官方'; CurrentVersion='3.3.1.3'; AvailableVersion='3.3.1.6'}
$paviseRows = @(Get-USMergedUpdates -DomesticList @($paviseFixture))
Assert ($paviseRows.Count -eq 1 -and $paviseRows[0].Action -eq '自动安装' -and
    $paviseRows[0].Source -eq 'Pavise 原厂更新器' -and -not $paviseRows[0].WingetId) 'Pavise update routes through the native updater'
$paviseVerification = Invoke-USDirectUpdate -Item $paviseRows[0] -VerifyOnly
Assert (-not $paviseVerification.Ok -and $paviseVerification.Origin -eq 'Pavise 原厂更新器' -and
    -not $paviseVerification.TerminationUnconfirmed) 'Pavise verify-only never starts the native updater'
$pavisePreflight = & $mod {
    param($item)
    function Get-USPaviseInstallState {
        param([switch]$RequireVerifiedTask)
        if (-not $RequireVerifiedTask) { throw 'The preflight must verify the startup task' }
        [pscustomobject]@{ Version=[version]'3.3.1.7'; StartupVersion=[version]'3.3.1.7' }
    }
    function Test-USIsElevated { throw 'Already-current Pavise should not check elevation' }
    function Start-Process { throw 'Already-current Pavise should not start a process' }
    Invoke-USDirectUpdate -Item $item -DeferHistory
} $paviseRows[0]
Assert ($pavisePreflight.Ok -and $pavisePreflight.NewVersion -eq '3.3.1.7' -and
    $pavisePreflight.Stage -eq '已回验') 'Pavise preflight verifies both copies and skips native control actions'
$paviseHelper = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'UpdateScan.PaviseUpdate.ps1'),[ref]$null,[ref]$null)
$paviseWindowFunctions = $paviseHelper.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in 'Find-PaviseMainWindow','Find-PaviseMainControl','Find-PaviseUpdateWindow'
},$false)
& {
    foreach ($definition in $paviseWindowFunctions) { . ([scriptblock]::Create($definition.Extent.Text)) }
    function Find-PaviseProcessWindow($Desktop,[int]$ProcessId) {
        if ($Desktop.Window.Owner -eq $ProcessId) { $Desktop.Window }
    }
    function Find-PaviseControl($Root,[string]$Property,[string[]]$Values) {
        foreach ($value in $Values) { if ($Root.Controls.ContainsKey($value)) { $Root.Controls[$value] } }
    }
    $navigation = @{Controls=@{Settings='Settings control'}}
    $identity = @{Name='PAVISE AUTO'; ClassName='WindowsForms10.Window.8.fixture'}
    $oldWindow = @{Owner=123;Current=$identity;Controls=@{MainNavigation=$navigation}}
    $desktop = @{Window=$oldWindow}
    $state = Find-PaviseMainWindow $desktop 123
    $settings = Find-PaviseMainControl $desktop 123 Name 'Settings' -InNavigation
    Assert ($state.ProcessId -eq 123 -and $state.Window -eq $oldWindow -and
        $settings.Control -eq 'Settings control' -and $settings.Window -eq $oldWindow) 'Pavise actions retain the top-level window when Settings is nested in navigation'
    $newWindow = @{Owner=123;Current=$identity;Controls=@{Navigation=$navigation;About='Recreated About control'}}
    $desktop.Window = $newWindow
    $about = Find-PaviseMainControl $desktop 123 Id 'SettingsCategory3' -FallbackNames 'About'
    Assert ($about.Control -eq 'Recreated About control' -and $about.Window -eq $newWindow -and
        -not (Find-PaviseMainControl $desktop 456 Id 'SettingsCategory3')) 'Pavise refreshes a recreated window and ignores other processes'
    $settingsByName = Find-PaviseMainControl $desktop 123 Name 'Settings' -InNavigation
    Assert ($settingsByName.Control -eq 'Settings control' -and $settingsByName.Window -eq $newWindow) 'Pavise can find Settings by the navigation accessibility name when its ID is absent'
    $settingsTab = @{Current=@{ControlType=@{ProgrammaticName='ControlType.TabItem'}}}
    $desktop.Window = @{Owner=123;Current=$identity;Controls=@{Settings=$settingsTab}}
    $settingsWithoutNavigation = Find-PaviseMainControl $desktop 123 Name 'Settings' -InNavigation
    Assert ($settingsWithoutNavigation.Control -eq $settingsTab) 'Pavise can locate the Settings tab without the navigation container'
    function Find-PaviseLegacyControl($Window,[string[]]$Names,[int]$Role) {
        if ($Window.Owner -eq 123 -and $Names -contains 'Settings' -and $Role -eq 37) { 'Legacy Settings tab' }
    }
    $desktop.Window = @{Owner=123;Current=$identity;Controls=@{}}
    $legacySettings = Find-PaviseMainControl $desktop 123 Name 'Settings' -InNavigation -LegacyRole 37
    Assert ($legacySettings.Control -eq 'Legacy Settings tab' -and $legacySettings.Window -eq $desktop.Window) 'Pavise uses the custom accessibility tab when UI Automation has no Settings element'
    $updateWindow = @{Current=@{
        Name='Pavise 软件更新'; AutomationId=''; ProcessId=123; NativeWindowHandle=42; IsEnabled=$true
        ControlType=@{ProgrammaticName='ControlType.Window'}
    }}
    $desktop.Window.Controls['Pavise 软件更新'] = @($updateWindow, $updateWindow)
    $foundWindows = @(Find-PaviseUpdateWindow $desktop 123)
    Assert ($foundWindows.Count -eq 1 -and $foundWindows[0] -eq $updateWindow) 'Owned Pavise update windows can be identified by title without an automation ID and are deduplicated'
}
$gpuApps = @(
    [pscustomobject]@{DisplayName='NVIDIA App 11.0.9.585';DisplayVersion='11.0.9.585';USKind='应用'}
    [pscustomobject]@{DisplayName='NVIDIA App driver settings';DisplayVersion='11.0.9.585';USKind='应用'}
)
$gpuCoverage = Get-USUpdateCoverage -Installed $gpuApps -PublisherVersions @{'NVIDIA App'='11.0.9.585'}
Assert (@($gpuCoverage.Rows | Where-Object {$_.Name -like 'NVIDIA App 11*' -and $_.Status -eq '已核实'}).Count -eq 1 -and
    @($gpuCoverage.Rows | Where-Object {$_.Name -eq 'NVIDIA App driver settings' -and $_.Status -eq '系统组件'}).Count -eq 1) 'Standalone NVIDIA App participates in publisher checks without reclassifying its helpers'
$variantInventory = @(
    [pscustomobject]@{DisplayName='Microsoft Visual Studio Code (User)';DisplayVersion='1.90.0';USKind='应用'}
    [pscustomobject]@{DisplayName='Microsoft Visual Studio Code Insiders (User)';DisplayVersion='1.89.0';USKind='应用'}
    [pscustomobject]@{DisplayName='PowerShell 7-preview-x64';DisplayVersion='7.2.0';USKind='应用'}
    [pscustomobject]@{DisplayName='QQ Browser';DisplayVersion='8.1.0';USKind='应用'}
)
$stableResults = @(Get-DomesticUpgrades -Installed $variantInventory -PublisherVersions @{
    'Visual Studio Code'='1.99.0'; 'PowerShell 7'='7.3.0'; 'QQ'='9.9.37'
})
Assert ($stableResults.Count -eq 1 -and $stableResults[0].Name -eq 'Visual Studio Code' -and
    $stableResults[0].CurrentVersion -eq '1.90.0') 'Publisher rules distinguish stable SKUs from preview and sibling products'
$hashFile=Join-Path $work 'hash-fixture.bin'
[IO.File]::WriteAllBytes($hashFile,(New-Object byte[] 1024))
$manifestSpec=[pscustomobject]@{Origin='winget 目录安装包';Url='https://example.invalid/installer.exe';Sha256=(Get-FileHash -LiteralPath $hashFile -Algorithm SHA256).Hash}
Assert (& $mod {param($Path,$Spec) Test-USManifestHash -Path $Path -Spec $Spec} $hashFile $manifestSpec) 'Unsigned installer requires an exact manifest hash'
$manifestSpec.Sha256='A'*64
Assert (-not (& $mod {param($Path,$Spec) Test-USManifestHash -Path $Path -Spec $Spec} $hashFile $manifestSpec)) 'Wrong manifest hash is rejected'
$manifestSpec.Sha256=(Get-FileHash -LiteralPath $hashFile -Algorithm SHA256).Hash
$manifestSpec.Origin='Untrusted web page'
Assert (-not (& $mod {param($Path,$Spec) Test-USManifestHash -Path $Path -Spec $Spec} $hashFile $manifestSpec)) 'A hash from an arbitrary page does not authorize execution'
$native=[pscustomobject]@{Name='Native Name 1.0';Id='Publisher.Test';CurrentVersion='1.0';AvailableVersion='2.0';Source='winget'}
$dom=[pscustomobject]@{Name='Friendly Name';Id='Publisher.Test';WingetId='Publisher.Test';CurrentVersion='1.0';AvailableVersion='3.0';Note='';Url='https://example.invalid/'}
$rows=@(Get-USMergedUpdates -WingetList @($native) -DomesticList @($dom))
Assert ($rows.Count -eq 1) 'Package identity deduplicates different display names'
Assert ($rows[0].AvailableVersion -eq '2.0') 'Target stays at version installable by its selected channel'
Assert ($rows[0].Note -match '3.0') 'Newer publisher version remains visible'
$publisherPriorityDb=[ordered]@{Apps=@([ordered]@{
    Name='Friendly Name';Match=@('Friendly Name');WingetId='Publisher.Test'
    Installer=[ordered]@{Url='https://example.invalid/friendly-{version}.exe';Type='nullsoft';Args='/S'}
})}
$publisherPriorityDbPath=Join-Path $work 'publisher-priority.json'
[IO.File]::WriteAllText($publisherPriorityDbPath,($publisherPriorityDb|ConvertTo-Json -Depth 6),[Text.Encoding]::UTF8)
$rows=@(Get-USMergedUpdates -WingetList @($native) -DomesticList @($dom) -DbPath $publisherPriorityDbPath)
Assert ($rows.Count -eq 1 -and $rows[0].AvailableVersion -eq '3.0' -and
    $rows[0].Action -eq '自动安装' -and $rows[0].Source -match '官网优先' -and
    $rows[0].Note -match 'winget 目录仍为 2.0') 'Newer publisher version with a verified installer takes the direct-install channel'
& $mod {function script:Resolve-USInstallerSpec {throw 'Scanning must not probe installers'}}
$rows=@(Get-USMergedUpdates -WingetList @() -DomesticList @($dom))
Assert ($rows.Count -eq 1 -and $rows[0].Action -eq '自动安装') 'Scanning defers installer resolution'
Assert ([string]::IsNullOrEmpty((Get-USSilentArgs -Type 'exe' -Framework 'unknown'))) 'Unknown EXE arguments are not guessed'
Assert ((Get-USSilentArgs -Type 'nullsoft' -Framework 'nsis') -eq '/S') 'NSIS silent arguments'
Assert ((Get-USSilentArgs -Type 'inno') -match '/VERYSILENT') 'Inno silent arguments'
Assert ((Get-USSilentArgs -Type 'exe' -Override '/custom') -eq '/custom') 'Explicit verified override preserved'

$source=@'
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
public class NativeFixture {
 public static int Main(string[] args) {
  if (args.Length == 1 && args[0] == "--tree-child") {
    Thread.Sleep(120000);
    return 0;
  }
  if (args.Length == 2 && args[0] == "--tree-parent") {
    var start = new ProcessStartInfo(typeof(NativeFixture).Assembly.Location, "--tree-child");
    start.UseShellExecute = false;
    start.CreateNoWindow = true;
    using (Process child = Process.Start(start)) {
      File.WriteAllText(args[1], child.Id.ToString());
      Thread.Sleep(120000);
    }
    return 0;
  }
  string output=null,url="";
  for(int i=0;i<args.Length-1;i++){if(args[i]=="--output")output=args[i+1];if(args[i]=="--url")url=args[i+1];}
  if(output==null){
   if(Array.IndexOf(args,"--sleep")>=0){Thread.Sleep(6000);return 0;}
   Console.OutputEncoding=System.Text.Encoding.UTF8;
   Console.WriteLine(string.Join("|",args));Console.Error.Write(new string('e',131072));return 0;
  }
  if(url.Contains("forbidden")){Console.Error.WriteLine("HTTP 403 Forbidden");return 22;}
  if(url.Contains("certificate")){
    File.AppendAllText(output+".attempts","x");Console.Error.WriteLine("certificate verification failed");return url.Contains("tls35")?35:60;
  }
  if(url.Contains("tls-reset")){
    bool first=!File.Exists(output+".attempts");
    File.AppendAllText(output+".attempts","x");
    if(first || url.Contains("persistent")){Console.Error.WriteLine("Send failure: Connection was reset");return 35;}
  }
  if(url.Contains("retry") && !File.Exists(output+".tried")){
    File.WriteAllBytes(output,new byte[1024]);File.WriteAllText(output+".tried","yes");Console.Error.WriteLine("connection interrupted");return 18;
  }
  if(url.Contains("no-range") && Array.IndexOf(args,"--continue-at")>=0){Console.Error.WriteLine("range unsupported");return 33;}
  if(url.Contains("complete-range")){
    File.AppendAllText(output+".attempts","x");
    if(Array.IndexOf(args,"--continue-at")>=0){Console.Write("416");return 22;}
  }
  if(Array.IndexOf(args,"--continue-at")>=0 && url.Contains("resume")){
    File.WriteAllText(output+".resumed","yes");
  }
  File.WriteAllBytes(output,new byte[2048]);return 0;
 }
}
'@
$fake=Join-Path $work 'native-fixture.exe'
$sourceFile=Join-Path $work 'native-fixture.cs'
[IO.File]::WriteAllText($sourceFile,$source,[Text.Encoding]::UTF8)
$csc=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
& $csc /nologo /out:$fake $sourceFile | Out-Null
if ($LASTEXITCODE -ne 0) { throw ('Native fixture compile failed: '+$LASTEXITCODE) }
& $mod {
    param($Fake)
    $script:NativeFixture=$Fake
    function script:Get-Command {
        param([string]$Name)
        if($Name -in @('curl.exe','winget.exe')){return [pscustomobject]@{Source=$script:NativeFixture}}
        Microsoft.PowerShell.Core\Get-Command $Name
    }
} $fake
$d=Invoke-USDownloadFile -Url 'https://example.invalid/success' -OutFile (Join-Path $work 'success.exe')
Assert ($d.Ok -and $d.Bytes -eq 2048) 'Small complete downloads succeed; not rejected by 1 MB threshold'
$d=Invoke-USDownloadFile -Url 'https://example.invalid/retry' -OutFile (Join-Path $work 'retry.exe')
Assert ($d.Ok) 'Interrupted download retries successfully'
$file=Join-Path $work 'resume.exe'
[IO.File]::WriteAllBytes($file+'.part',(New-Object byte[] 1024));[IO.File]::WriteAllText($file+'.part.url','https://example.invalid/resume')
$d=Invoke-USDownloadFile -Url 'https://example.invalid/resume' -OutFile $file
Assert ($d.Ok -and (Test-Path ($file+'.part.resumed'))) 'Retry preserves and resumes the matching URL'
$file=Join-Path $work 'norange.exe'
[IO.File]::WriteAllBytes($file+'.part',(New-Object byte[] 1024));[IO.File]::WriteAllText($file+'.part.url','https://example.invalid/no-range')
$d=Invoke-USDownloadFile -Url 'https://example.invalid/no-range' -OutFile $file
Assert ($d.Ok) 'Servers without range support restart cleanly'
$file=Join-Path $work 'complete.exe'
[IO.File]::WriteAllBytes($file+'.part',[byte[]]::new(1024));[IO.File]::WriteAllText($file+'.part.url','https://example.invalid/complete-range')
$hash=(Get-FileHash -LiteralPath ($file+'.part')).Hash
$d=Invoke-USDownloadFile -Url 'https://example.invalid/complete-range' -OutFile $file -ExpectedSha256 $hash
Assert ($d.Ok -and $d.Bytes -eq 1024 -and [IO.File]::ReadAllText($file+'.part.attempts') -eq 'x') 'HTTP 416 reuses the entire verified partial file without downloading it again'
$d=Invoke-USDownloadFile -Url 'https://example.invalid/forbidden' -OutFile (Join-Path $work '403.exe')
Assert (-not $d.Ok -and $d.Error -match '403') '403 is surfaced as failed download'
$d=Invoke-USDownloadFile -Url 'https://example.invalid/certificate' -OutFile (Join-Path $work 'tls.exe')
Assert (-not $d.Ok -and $d.Error -match 'certificate verification failed' -and
    [IO.File]::ReadAllText((Join-Path $work 'tls.exe.part.attempts')) -eq 'x') 'Permanent certificate failure avoids retries and keeps TLS verification'
$file=Join-Path $work 'tls35.exe'
$d=Invoke-USDownloadFile -Url 'https://example.invalid/tls35-certificate' -OutFile $file
Assert (-not $d.Ok -and $d.Error -match 'certificate verification failed' -and
    [IO.File]::ReadAllText($file+'.part.attempts') -eq 'x') 'TLS error 35 without a connection reset stays terminal'
$file=Join-Path $work 'reset.exe'
$d=Invoke-USDownloadFile -Url 'https://example.invalid/tls-reset' -OutFile $file
Assert ($d.Ok -and [IO.File]::ReadAllText($file+'.part.attempts') -eq 'xx') 'TLS error 35 with a connection reset is retried'
$file=Join-Path $work 'persistent-reset.exe'
$d=Invoke-USDownloadFile -Url 'https://example.invalid/tls-reset-persistent' -OutFile $file
Assert (-not $d.Ok -and $d.Error -notmatch '断点' -and
    [IO.File]::ReadAllText($file+'.part.attempts') -eq 'xxx') 'Persistent TLS resets stop after three attempts without claiming a missing partial file'
$d=Invoke-USDownloadFile -Url 'http://example.invalid/insecure' -OutFile (Join-Path $work 'http.exe')
Assert (-not $d.Ok -and $d.Error -match 'HTTPS') 'Insecure download refused'
$r=Invoke-WingetWithTimeout -Arguments @('show','--name','测试 Name','--location','C:\With space\') -TimeoutSec 5
Assert ($r.Ok -and ($r.Output -join '') -match '测试 Name\|--location\|C:\\With space\\\|--disable-interactivity') 'Native invocation preserves Unicode and quoted trailing backslashes'
Assert ($r.Error.Length -eq 131072) 'Both output streams drain without deadlock'
$wingetLog = Join-Path $work 'winget-native.log'
$seenLines = [System.Collections.Generic.List[string]]::new()
$readLine = { param($Line) $seenLines.Add($Line) }.GetNewClosure()
$specialArg = 'C:\测试 %TEMP% & (项目)!\'
$r = Invoke-WingetWithTimeout -Arguments @('show', '--location', $specialArg) -LogPath $wingetLog -OnLine $readLine -TimeoutSec 5
Assert ($r.Ok -and $seenLines.Count -eq 2 -and ($seenLines -join '').Contains($specialArg) -and
    ([IO.File]::ReadAllText($wingetLog)).Contains($specialArg)) 'Streaming and logs preserve shell metacharacters and Unicode verbatim'
$r = Invoke-WingetWithTimeout -Arguments @('--sleep') -StopState @{ Stop=$true } -TimeoutSec 1
Assert ($r.PeerStopped -and -not $r.TimedOut -and -not $r.Ok) 'Stopped install batch does not launch another native command'
$r=Invoke-WingetWithTimeout -Arguments @('--sleep') -TimeoutSec 1
Assert ($r.TimedOut) 'Hung native query times out'
Import-Module (Join-Path $root 'UpdateScan.Shared.psm1') -Force -DisableNameChecking
$mod=Get-Module UpdateScan.Shared
$treeChildPidFile=Join-Path $work 'process-tree-child.pid'
$treeParent=Start-Process -FilePath $fake -ArgumentList ('--tree-parent "{0}"' -f $treeChildPidFile) -WindowStyle Hidden -PassThru
$treeChildId=$null
try {
    for($i=0;$i -lt 50 -and -not (Test-Path -LiteralPath $treeChildPidFile);$i++){Start-Sleep -Milliseconds 100}
    Assert (Test-Path -LiteralPath $treeChildPidFile) 'Process-tree fixture starts a child process'
    $treeChildId=[int](Get-Content -LiteralPath $treeChildPidFile -Raw).Trim()
    $treeResult=Stop-USProcessTree -RootProcessId $treeParent.Id -WaitMilliseconds 5000
    Assert ($treeResult.Stopped -and -not $treeResult.Unconfirmed -and
        @($treeResult.KnownProcessIds) -contains $treeParent.Id -and @($treeResult.KnownProcessIds) -contains $treeChildId -and
        @($treeResult.RemainingProcessIds).Count -eq 0) 'Process-tree termination records confirmed parent and child result'
    Start-Sleep -Milliseconds 300
    Assert (-not (Get-Process -Id $treeParent.Id -ErrorAction SilentlyContinue) -and
        -not (Get-Process -Id $treeChildId -ErrorAction SilentlyContinue)) 'Process-tree termination leaves no parent or child'
} finally {
    foreach($processId in @($treeParent.Id,$treeChildId)|Where-Object{$_}){try{Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue}catch{}}
}
& $mod {
    param($Work)
    $script:FixtureWork=$Work
    function script:Get-USInstallerCacheFile {Join-Path $script:FixtureWork 'manifest-cache.json'}
    function script:Invoke-WingetWithTimeout {
        return @{Ok=$true;TimedOut=$false;Output=@('Version: 2.0.0','Release notes: https://other.invalid/wrong.exe','Installer Type: nullsoft','Installer Url: https://example.invalid/correct.exe',('Installer SHA256: '+('A'*64)))}
    }
} $work
$manifest=Get-USInstallerManifest -Id 'Publisher.Test' -Force
Assert ($manifest.Url -eq 'https://example.invalid/correct.exe') 'Manifest uses labelled installer URL instead of release note links'
Assert ($manifest.Sha256 -eq ('A'*64)) 'Official SHA256 retained'
$matchItem = [pscustomobject]@{ Name='Fixture App'; Id='Publisher.Test'; WingetId='Publisher.Test'; AvailableVersion='2.0.0' }
$resolved = Resolve-USInstallerSpec -Item $matchItem -RequireExactVersion
Assert ($resolved.Url -eq $manifest.Url) 'Publisher-confirmed target resolves to its exact catalog package'
$matchItem.AvailableVersion = '2.0.1'
Assert (-not (Resolve-USInstallerSpec -Item $matchItem -RequireExactVersion)) 'Older catalog package cannot replace a confirmed publisher target'

& $mod {function script:Invoke-WingetWithTimeout {return @{Ok=$false;TimedOut=$true;Output=@();Error='Fixture source unavailable'}}}
$empty=@(Get-WingetUpgradeList)
Assert ($empty.Count -eq 0 -and (Get-USLastWingetError) -match 'Fixture source unavailable') 'Failed scan retains error instead of claiming software is current'

# Exercise pnputil parsing without invoking pnputil or installing a driver.
$pnputilEnglish=@(
    'Published Name: oem10.inf'
    'Original Name: elghd.inf'
    'Provider Name: Intel Corporation'
    'Class Name: System'
    'Driver Version: 06/21/2024 10.1.2.3'
    'Signer Name: Microsoft Windows Hardware Compatibility Publisher'
    ''
)
$pnputilChinese=@(
    '发布名称： oem20.inf'
    '原始名称： rtkvga.inf'
    '提供程序名称： Realtek Semiconductor Corp.'
    '类名称： 显示适配器'
    '驱动程序版本： 2023/05/04 9.8.7.6'
    '签名者名称： Microsoft Windows Hardware Compatibility Publisher'
    ''
)
$driverStoreRows=@(ConvertFrom-USPnputilDriverOutput -Lines @($pnputilEnglish+$pnputilChinese))
Assert ($driverStoreRows.Count -eq 2) 'pnputil English and Chinese fixtures both parse'
Assert ($driverStoreRows[0].PublishedName -eq 'oem10.inf' -and $driverStoreRows[0].Vendor -eq 'Intel' -and $driverStoreRows[0].Date -eq '2024-06-21') 'pnputil English fields and date parse'
Assert ($driverStoreRows[1].PublishedName -eq 'oem20.inf' -and $driverStoreRows[1].Vendor -eq 'Realtek' -and $driverStoreRows[1].Version -eq '9.8.7.6') 'pnputil Chinese fields and date parse'
$activeDriverRows=@([pscustomobject]@{
    Kind='硬件驱动';DateValid=$true;AgeDays=10;Virtual=$false;Signed=$true;Vendor='Intel';Instances=2;ConfigManagerErrorCode=0
})
$driverHealth=Get-USDriverHealth -Rows @($activeDriverRows+$driverStoreRows[0]) -StoreRows $driverStoreRows
Assert ($driverHealth.Total -eq 1 -and $driverHealth.Instances -eq 2 -and $driverHealth.StorePackages -eq 3) 'Driver health keeps StorePackages separate from active instances'
$liveDriverInventory=@(Get-USDriverInventory)
$liveDriverStore=@(Get-USDriverStoreInventory)
$liveDriverHealth=Get-USDriverHealth -Rows $liveDriverInventory -StoreRows $liveDriverStore
$liveDriverInstanceSum=($liveDriverInventory|Measure-Object -Property Instances -Sum).Sum
Assert ($liveDriverInventory.Count -gt 0 -and $liveDriverHealth.Instances -eq $liveDriverInstanceSum) 'Live driver inventory is non-empty and health instances equal the active-instance sum'
Assert ($liveDriverHealth.StorePackages -eq $liveDriverStore.Count) 'Live StorePackages equals the parsed pnputil rows'

# Exercise publisher-feed discovery with a local fake installed application.
$appDir=Join-Path $work 'ElectronApp'
[void][IO.Directory]::CreateDirectory((Join-Path $appDir 'resources'))
[IO.File]::WriteAllText((Join-Path $appDir 'resources\latest.yml'),"provider: generic`nurl: https://publisher.example.invalid/updates/`n",[Text.Encoding]::UTF8)
& $mod {
    param($AppDir)
    $script:FixtureApp=$AppDir
    function script:Get-USInstalledSoftware {param([switch]$NoStoreApps,[switch]$NoPortable);[pscustomobject]@{DisplayName='Fixture Electron 1.0';InstallLocation=$script:FixtureApp}}
    function script:Resolve-AppLaunchPath {param($Item);return $null}
} $appDir
$discovered=@(& $mod {Get-USDiscoveredAppSources -KnownApps @()})
Assert ($discovered.Count -eq 1 -and $discovered[0].Api.Url -eq 'https://publisher.example.invalid/updates/latest.yml') 'Previously unmanaged resources/latest.yml app discovers its configured feed'
Assert ((Resolve-AppDbVersion -Api $discovered[0].Api -Content "version: 2.3.4`nfiles:") -eq '2.3.4') 'Generic publisher feed version parses'
$baseline=[pscustomobject]@{Name='Fixture Electron';Match=@('Fixture Electron');Latest='1.0'}
$baselineFound=@(& $mod {param($Known) Get-USDiscoveredAppSources -KnownApps @($Known)} $baseline)
Assert ($baselineFound.Count -eq 1) 'A baseline entry without an online source does not block feed discovery'
$effective=@(& $mod {param($Known) Get-USEffectiveAppDefinitions -Apps @($Known)} $baseline)
Assert ($effective.Count -eq 1 -and $effective[0].Api) 'Discovered feed upgrades the existing baseline without duplicate ownership'

Import-Module (Join-Path $root 'UpdateScan.Shared.psm1') -Force -DisableNameChecking
$mod=Get-Module UpdateScan.Shared
& $mod {
    function script:Get-USInstalledSoftware {
        param([switch]$NoStoreApps,[switch]$NoPortable)
        if($NoStoreApps){return}
        [pscustomobject]@{DisplayName='TelegramMessengerLLP.TelegramDesktop';DisplayVersion='7.3.3.0';USFriendlyName='Telegram';USSource='Microsoft Store';USPackageName='TelegramMessengerLLP.TelegramDesktop';USKey='FixtureStore';USKind='应用'}
    }
    function script:Resolve-AppLaunchPath {param($Item);return $null}
    function script:Get-UpdateScanAutoSkipMap {return @{}}
}
$fixtureDb=Join-Path $work 'store-db.json'
@{Apps=@(@{Name='Telegram';Match=@('Telegram');Latest='7.4.1';Api=@{Kind='JsonField';Url='https://example.invalid/releases';Fields=@('tag_name')};Download='https://desktop.telegram.org/'})}|ConvertTo-Json -Depth 6|Set-Content -LiteralPath $fixtureDb -Encoding UTF8
@{Updated=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss');Versions=@{Telegram='7.4.1'}}|ConvertTo-Json|Set-Content -LiteralPath ($fixtureDb -replace '\.json$','.cache.json') -Encoding UTF8
$noPublisherUpdates = @(Get-DomesticUpgrades -DbPath $fixtureDb -PublisherVersions @{})
Assert ($noPublisherUpdates.Count -eq 0) 'Live publisher scan never substitutes an older cached result'
$failedPublisherCoverage = Get-USUpdateCoverage -DbPath $fixtureDb -PublisherVersions @{}
Assert ($failedPublisherCoverage.Summary.Verified -eq 0) 'Empty live publisher scan cannot mark a package as verified'
$storeUpdates=@(Get-DomesticUpgrades -DbPath $fixtureDb)
Assert ($storeUpdates.Count -eq 1 -and $storeUpdates[0].Id -like 'store:*') 'Store application friendly names participate in publisher comparison'
$storeMerged=@(Get-USMergedUpdates -WingetList @() -DomesticList $storeUpdates -DbPath $fixtureDb)
Assert ($storeMerged.Count -eq 1 -and $storeMerged[0].Action -eq '需确认' -and -not $storeMerged[0].WingetId) 'Store app never silently installs the classic desktop package'
$telegramOfficial = @{Telegram='7.4.7'}
$telegramStore = [pscustomobject]@{Name='Telegram Desktop';Id='9NZTWSQNTD0S';Source='msstore';CurrentVersion='7.3.3.0';AvailableVersion='7.4.6.0'}
$telegramPublisherRow = Get-DomesticUpgrades -PublisherVersions $telegramOfficial
$telegramPending = @(Get-USMergedUpdates -WingetList @($telegramStore) -DomesticList $telegramPublisherRow -PublisherVersions $telegramOfficial)
Assert ($telegramPending.Count -eq 1 -and $telegramPending[0].Action -eq '等待自动更新' -and
    $telegramPending[0].AvailableVersion -eq '7.4.7') 'Telegram Store displays the official version and waits for the matching Store package'
$telegramStore.AvailableVersion = '7.4.7.0'
$telegramMatched = @(Get-USMergedUpdates -WingetList @($telegramStore) -DomesticList $telegramPublisherRow -PublisherVersions $telegramOfficial)
Assert ($telegramMatched.Count -eq 1 -and $telegramMatched[0].Action -eq '商店更新' -and
    $telegramMatched[0].InstallVersion -eq '7.4.7.0' -and -not $telegramMatched[0].WingetId) 'A matching Telegram Store package uses the exact Store version without crossing channels'
$catalogCandidate = [pscustomobject]@{Name='Fixture Catalog';Id='Fixture.Catalog';Source='winget';CurrentVersion='1.0';AvailableVersion='3.0'}
$catalogUnverified = @(Get-USMergedUpdates -WingetList @($catalogCandidate) -PublisherVersions @{})
Assert ($catalogUnverified.Count -eq 1 -and $catalogUnverified[0].Action -eq '官网待核实' -and
    -not $catalogUnverified[0].AvailableVersion) 'A catalog listing alone cannot provide the update target'
$catalogMismatch = @(Get-USMergedUpdates -WingetList @($catalogCandidate) -PublisherVersions @{'Fixture Catalog'='2.0'})
Assert ($catalogMismatch.Count -eq 1 -and $catalogMismatch[0].Action -eq '等待自动更新' -and
    $catalogMismatch[0].AvailableVersion -eq '2.0') 'A later WinGet package does not replace the verified publisher target'
$catalogAhead = @(Get-USMergedUpdates -WingetList @($catalogCandidate) -PublisherVersions @{'Fixture Catalog'='1.0'})
Assert ($catalogAhead.Count -eq 1 -and $catalogAhead[0].CatalogVersion -eq '3.0' -and
    $catalogAhead[0].Action -eq '官网待核实' -and -not $catalogAhead[0].AvailableVersion -and
    -not $catalogAhead[0].InstallVersion) 'A newer catalog version stays visible when the publisher still reports the installed version'
$chromeRollout = & $mod {
    function Resolve-AppLaunchPath { param($Item) 'fixture-chrome.exe' }
    function Get-USExecutableMachine { param($Path) 0x8664 }
    function Invoke-UpdateScanWeb {
        param($Url,$TimeoutSec)
        '{"releases":[{"version":"159.0.8154.34","fraction":0},{"version":"159.0.8154.33","fraction":0.01},{"version":"158.0.8127.90","fraction":0.01},{"version":"158.0.8127.89","fraction":1}]}'
    }
    $chrome=[pscustomobject]@{DisplayName='Google Chrome';Publisher='Google LLC';DisplayVersion='158.0.8127.89'}
    Get-USChromeRolloutUpdate -Installed @($chrome) -PublisherVersions @{'Google Chrome'='158.0.8127.89'}
}
Assert ($chromeRollout.AvailableVersion -eq '159.0.8154.33' -and $chromeRollout.Action -eq '等待自动更新' -and
    -not $chromeRollout.WingetId -and -not $chromeRollout.InstallVersion) 'Chrome phased releases are visible and cannot become the direct install target'
$manualDb=Join-Path $work 'manual-source-db.json'
@{Apps=@(
    @{Name='Manual Winget App';Match=@('Manual Winget App');Latest='2.0';WingetId='Vendor.Manual';ManualOnly=$true;ManualNote='客户端内更新'}
)}|ConvertTo-Json -Depth 5|Set-Content -LiteralPath $manualDb -Encoding UTF8
$manualWinget=[pscustomobject]@{Name='Manual Winget App';Id='Vendor.Manual';CurrentVersion='1.0';AvailableVersion='2.0';Source='winget'}
$manualWingetMerged=@(Get-USMergedUpdates -WingetList @($manualWinget) -DomesticList @() -DbPath $manualDb)
Assert ($manualWingetMerged.Count -eq 1 -and $manualWingetMerged[0].ManualOnly -and
    $manualWingetMerged[0].Action -eq '需确认' -and $manualWingetMerged[0].WingetId -eq 'Vendor.Manual') 'ManualOnly defaults to confirmation and keeps winget package identity'
$storeWinget=[pscustomobject]@{Name='Telegram';Id='Telegram.TelegramDesktop';CurrentVersion='7.3.3.0';AvailableVersion='7.4.0';Source='winget'}
$storeChannel=[pscustomobject]@{Name='Telegram';Id='store:TelegramMessengerLLP.TelegramDesktop';WingetId='Telegram.TelegramDesktop';CurrentVersion='7.3.3.0';AvailableVersion='7.4.1';Source='Microsoft Store';ManualOnly=$true;Note='Store channel'}
$storeDualDb=Join-Path $work 'empty-store-db.json'
@{Apps=@()}|ConvertTo-Json|Set-Content -LiteralPath $storeDualDb -Encoding UTF8
$storeDual=@(Get-USMergedUpdates -WingetList @($storeWinget) -DomesticList @($storeChannel) -DbPath $storeDualDb)
Assert ($storeDual.Count -eq 1 -and $storeDual[0].ManualOnly -and $storeDual[0].Action -eq '需确认' -and
    $storeDual[0].Id -eq $storeChannel.Id -and [string]::IsNullOrWhiteSpace([string]$storeDual[0].WingetId)) 'Store dual-source merge cannot fall back to winget'
$storeCatalog = [pscustomobject]@{Name='Store Test';Id='9ABCDEFGHIJK';Source='msstore';CurrentVersion='1.0';AvailableVersion='2.0'}
$desktopRelease = [pscustomobject]@{Name='Store Test';Id='domestic:Store Test';Source='官方';CurrentVersion='1.0';AvailableVersion='3.0'}
$storeOnly = @(Get-USMergedUpdates -WingetList @($storeCatalog) -DomesticList @($desktopRelease) -DbPath $storeDualDb)
Assert ($storeOnly.Count -eq 1 -and $storeOnly[0].Id -eq 'store:9ABCDEFGHIJK' -and $storeOnly[0].AvailableVersion -eq '2.0' -and
    $storeOnly[0].Action -eq '商店更新' -and -not $storeOnly[0].WingetId -and
    $storeOnly[0].Url -eq 'ms-windows-store://pdp/?ProductId=9ABCDEFGHIJK') 'Store catalog update keeps its channel and version when a desktop release also exists'
Assert ((Get-USStoreLink -PackageFamilyName 'Microsoft.WindowsCalculator_8wekyb3d8bbwe') -eq
    'ms-windows-store://pdp/?PFN=Microsoft.WindowsCalculator_8wekyb3d8bbwe') 'Package family can open an individual Store page without a catalog match'
& $mod {
    $script:StoreCalls = [System.Collections.Generic.List[object]]::new()
    $script:StoreFixtureVersion = '1.0'
    $script:StoreFixtureUpgradeChangesVersion = $true
    function script:Invoke-WingetWithTimeout {
        param([string[]]$Arguments,[int]$TimeoutSec)
        $script:StoreCalls.Add($Arguments)
        if ($Arguments -contains '--upgrade-available') {
            return @{Ok=$true;Output=@('名称                 ID           版本 可用','----------------------------------------------',
                'Store Test          9ABCDEFGHIJK 1.0 2.0','Unknown Store App   9BCDEFGHIJKL Unknown 2.0')}
        }
        if ($Arguments[0] -eq 'upgrade' -and $script:StoreFixtureUpgradeChangesVersion) { $script:StoreFixtureVersion = '2.0' }
        return @{Ok=$true;ExitCode=0;Output=@("Store Test 9ABCDEFGHIJK $script:StoreFixtureVersion")}
    }
}
$storeScanItems = @(& $mod {Get-USStoreUpgradeList})
$storeScanArgs = & $mod { $script:StoreCalls[0] -join ' ' }
Assert ($storeScanItems.Count -eq 1 -and $storeScanItems[0].Id -eq '9ABCDEFGHIJK' -and
    $storeScanArgs -eq 'list --upgrade-available --source msstore --accept-source-agreements') 'Store discovery uses the read-only source query and skips unknown installed versions'
$deniedStore = Invoke-USDirectUpdate -Item $storeOnly[0] -DeferHistory
Assert (-not $deniedStore.Ok -and (& $mod { $script:StoreCalls.Count }) -eq 1) 'Store update requires explicit authorization before any command'
$verifiedStore = Invoke-USDirectUpdate -Item $storeOnly[0] -UserAuthorized -DeferHistory
$storeInstallArgs = & $mod { $script:StoreCalls[2] -join ' ' }
Assert ($verifiedStore.Ok -and $verifiedStore.NewVersion -eq '2.0' -and
    $storeInstallArgs -match '^upgrade --id 9ABCDEFGHIJK --exact --source msstore --version 2\.0 ' -and
    (& $mod { @($script:StoreCalls | Where-Object {$_ -notcontains 'msstore'}).Count }) -eq 0) 'Store update and version verification stay on the same exact Store product'
& $mod { $script:StoreFixtureVersion = '1.0'; $script:StoreFixtureUpgradeChangesVersion = $false }
$unverifiedStore = Invoke-USDirectUpdate -Item $storeOnly[0] -UserAuthorized -DeferHistory
Assert (-not $unverifiedStore.Ok -and $unverifiedStore.NewVersion -eq '1.0') 'Store installer exit zero cannot hide an unchanged installed version'
$manualDualDomestic=[pscustomobject]@{Name='Protected App';Id='domestic:Protected App';WingetId='Vendor.Protected';CurrentVersion='1.0';AvailableVersion='2.0';Source='官方';ManualOnly=$true;Note='发布方人工确认'}
$manualDualWinget=[pscustomobject]@{Name='Protected App';Id='Vendor.Protected';CurrentVersion='1.0';AvailableVersion='2.0';Source='winget'}
$manualDual=@(Get-USMergedUpdates -WingetList @($manualDualWinget) -DomesticList @($manualDualDomestic) -DbPath $manualDb)
Assert ($manualDual.Count -eq 1 -and $manualDual[0].ManualOnly -and $manualDual[0].Action -eq '需确认' -and
    $manualDual[0].WingetId -eq 'Vendor.Protected') 'Dual-source merge keeps ManualOnly confirmation and package identity'
$catalogDb = Join-Path $work 'catalog-native-channel-db.json'
$weComInstalled = @([pscustomobject]@{DisplayName='企业微信'; DisplayVersion='5.0.13.6005'; USKey='WeComFixture'; USKind='应用'})
$weComUpdates = @(Get-DomesticUpgrades -Installed $weComInstalled -PublisherVersions @{'微信'='4.2.1'; '企业微信'='5.0.13.8035'})
Assert ($weComUpdates.Count -eq 1 -and $weComUpdates[0].Name -eq '企业微信') 'WeChat cannot claim the WeCom installation even when both publisher versions are present'
@{Apps=@(@{Name='Protected App'; WingetId='Vendor.Protected'; ManualOnly=$true; UpdateChannel='原渠道更新'; AllowCatalogUpgrade=$true})} |
    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $catalogDb -Encoding UTF8
$catalogMatch = @(Get-USMergedUpdates -WingetList @($manualDualWinget) -DomesticList @($manualDualDomestic) -DbPath $catalogDb)
Assert ($catalogMatch.Count -eq 1 -and $catalogMatch[0].Action -eq '自动升级' -and
    -not $catalogMatch[0].ManualOnly -and $catalogMatch[0].WingetId -eq 'Vendor.Protected') 'Opted-in native channel can upgrade an exact publisher and installed-version match'
$manualDualDomestic.AvailableVersion = '2.1'
$catalogMismatch = @(Get-USMergedUpdates -WingetList @($manualDualWinget) -DomesticList @($manualDualDomestic) -DbPath $catalogDb)
Assert ($catalogMismatch[0].Action -eq '原渠道更新' -and -not $catalogMismatch[0].WingetId) 'Native channel refuses a stale catalog target'
$manualDualDomestic.AvailableVersion = '2.0'
$manualDualDomestic.CurrentVersion = '1.1'
$catalogIdentityMismatch = @(Get-USMergedUpdates -WingetList @($manualDualWinget) -DomesticList @($manualDualDomestic) -DbPath $catalogDb)
Assert ($catalogIdentityMismatch[0].Action -eq '原渠道更新') 'Native channel refuses a different installed version'
$pythonInstalled = @(
    [pscustomobject]@{DisplayName='Python 3.13.1 (64-bit)'; DisplayVersion='3.13.1150.0'; USKey='FixturePython13'}
    [pscustomobject]@{DisplayName='Python 3.14.1 (64-bit)'; DisplayVersion='3.14.1150.0'; USKey='FixturePython14'}
)
$pythonUpdates = @(Get-DomesticUpgrades -Installed $pythonInstalled -PublisherVersions @{'Python 3.13'='3.13.11';'Python 3.14'='3.14.5'})
$pythonCatalog = @(
    [pscustomobject]@{Name='Python 3.14'; Id='Python.Python.3.14'; Source='winget'; CurrentVersion='3.14.1'; AvailableVersion='3.14.5'}
    [pscustomobject]@{Name='Python 3.13'; Id='Python.Python.3.13'; Source='winget'; CurrentVersion='3.13.1'; AvailableVersion='3.13.11'}
)
$pythonRows = @(Get-USMergedUpdates -WingetList $pythonCatalog -DomesticList $pythonUpdates)
Assert ($pythonRows.Count -eq 2 -and @($pythonRows | Where-Object PublisherCatalogMatch).Count -eq 2 -and
    @($pythonRows | Where-Object {$_.AvailableVersion -notlike ($_.Name.Replace('Python ','') + '.*')}).Count -eq 0) 'Parallel Python branches use exact package identity and the actual interpreter version'
$pythonOtherBranch = @(Get-USMergedUpdates -WingetList @($pythonCatalog[0]) -DomesticList @($pythonUpdates | Where-Object Name -eq 'Python 3.13'))
Assert ($pythonOtherBranch.Count -eq 2 -and ($pythonOtherBranch | Where-Object Name -eq 'Python 3.13').Action -eq '原渠道更新') 'Python does not borrow the upgrade of a different installed branch'
$coverage=Get-USUpdateCoverage -DbPath $fixtureDb
Assert (@($coverage.Rows|Where-Object {$_.Status -eq '商店内检查'}).Count -eq 1) 'Store coverage is visible instead of silently omitted'
& $mod {
    function script:Get-USInstalledSoftware {
        param([switch]$NoStoreApps,[switch]$NoPortable)
        [pscustomobject]@{DisplayName='Telegram';DisplayVersion='';USSource='HKCU 64位';USKey='FixtureUnknown'}
    }
}
$coverage=Get-USUpdateCoverage -DbPath $fixtureDb
Assert (@($coverage.Rows|Where-Object {$_.Status -eq '本机版本未知'}).Count -eq 1 -and $coverage.Summary.Verified -eq 0) 'Unreadable installed version is not falsely marked as verified'

# Windows Update selection and download semantics, using COM-shaped fixtures only.
function New-FixtureWindowsUpdate {
    param([string]$Title,[string]$Kb,[bool]$Downloaded=$false,[bool]$Driver=$false)
    [pscustomobject]@{
        Title=$Title
        KBArticleIDs=@($Kb)
        Categories=@([pscustomobject]@{Name=$(if($Driver){'驱动程序'}else{'Security Updates'})})
        IsDownloaded=$Downloaded
        EulaAccepted=$true
        InstallationBehavior=[pscustomobject]@{CanRequestUserInput=$false;RebootBehavior=0}
        MaxDownloadSize=1024
        DriverClass=$(if($Driver){'Display'}else{''})
        DriverProvider=$(if($Driver){'Fixture Vendor'}else{''})
        DriverModel=$(if($Driver){'Fixture Device'}else{''})
        DownloadContents=@()
    }
}
Import-Module (Join-Path $root 'UpdateScan.Shared.psm1') -Force -DisableNameChecking
$mod=Get-Module UpdateScan.Shared
& $mod {
    function script:New-Object {
        param([string]$TypeName,[string]$ComObject,[object[]]$ArgumentList)
        if($ComObject -eq 'Microsoft.Update.UpdateColl'){
            $list=[System.Collections.ArrayList]::new()
            $collection=[pscustomobject]@{Items=$list}
            $collection|Add-Member ScriptProperty Count { $this.Items.Count }
            $collection|Add-Member ScriptMethod Add { param($Update) [void]$this.Items.Add($Update); return 0 }
            $collection|Add-Member ScriptMethod Item { param([int]$Index) return $this.Items[$Index] }
            return $collection
        }
        if($TypeName){
            if($ArgumentList){return Microsoft.PowerShell.Utility\New-Object -TypeName $TypeName -ArgumentList $ArgumentList}
            return Microsoft.PowerShell.Utility\New-Object -TypeName $TypeName
        }
        throw 'Unsupported New-Object fixture call'
    }
}
$windowsQueue=[System.Collections.Queue]::new()
$zeroSearch=[pscustomobject]@{Updates=@()}
$zeroFilter=@([pscustomobject]@{Title='Missing update';Kb='KB000000'})
$zeroInstall=Install-WindowsUpdatesFromResult -Session $null -SearchResult $zeroSearch -Queue $windowsQueue -FilterItems $zeroFilter
Assert (-not $zeroInstall.Ok -and $zeroInstall.HadErrors -and $zeroInstall.Total -eq 0) 'Windows Update zero-match selection cannot report success'
$matchedUpdate=New-FixtureWindowsUpdate -Title 'Matched system update' -Kb 'KB100001' -Downloaded $true
$installResult=[pscustomobject]@{ResultCode=2}
$installResult|Add-Member ScriptMethod GetUpdateResult {param([int]$Index)return [pscustomobject]@{ResultCode=2}}
$fakeInstaller=[pscustomobject]@{Updates=$null;InstallResult=$installResult}
$fakeInstaller|Add-Member ScriptMethod Install {return $this.InstallResult}
$partialSession=[pscustomobject]@{Installer=$fakeInstaller}
$partialSession|Add-Member ScriptMethod CreateUpdateInstaller {return $this.Installer}
$partialSearch=[pscustomobject]@{Updates=@($matchedUpdate)}
$partialFilter=@(
    [pscustomobject]@{Title='Matched system update';Kb='KB100001'}
    [pscustomobject]@{Title='Missing system update';Kb='KB999999'}
)
$partialQueue=[System.Collections.Queue]::new()
$partialInstall=Install-WindowsUpdatesFromResult -Session $partialSession -SearchResult $partialSearch -Queue $partialQueue -FilterItems $partialFilter
$partialMessages=@($partialQueue.ToArray()|ForEach-Object {[string]$_.text})
Assert (-not $partialInstall.Ok -and $partialInstall.HadErrors -and $partialInstall.Total -eq 1 -and $partialInstall.InstallOk -eq 1 -and
    ($partialMessages -join "`n") -match '部分勾选项未找到') 'Windows Update partial match cannot hide missing selections or report full success'
$failedDownloadUpdate=New-FixtureWindowsUpdate -Title 'Download failure update' -Kb 'KB200001' -Downloaded $false
$singleDownloader=[pscustomobject]@{Updates=$null;ClientApplicationID='';IsForeground=$false;Result=$null}
$singleDownloader|Add-Member ScriptMethod Download {}
$batchDownloader=[pscustomobject]@{Updates=$null;ClientApplicationID='';IsForeground=$false}
$batchDownloader|Add-Member ScriptMethod Download {throw 'fixture download failure'}
$downloadSession=[pscustomobject]@{SingleDownloader=$singleDownloader;BatchDownloader=$batchDownloader;DownloaderCalls=0}
$downloadSession|Add-Member ScriptMethod CreateUpdateDownloader {
    $this.DownloaderCalls++
    if($this.DownloaderCalls -eq 1){return $this.SingleDownloader}
    return $this.BatchDownloader
}
$downloadSearch=[pscustomobject]@{Updates=@($failedDownloadUpdate)}
$downloadFilter=@([pscustomobject]@{Title='Download failure update';Kb='KB200001'})
$downloadQueue=[System.Collections.Queue]::new()
$downloadInstall=Install-WindowsUpdatesFromResult -Session $downloadSession -SearchResult $downloadSearch -Queue $downloadQueue -FilterItems $downloadFilter
$downloadMessages=@($downloadQueue.ToArray()|ForEach-Object {[string]$_.text})
Assert (-not $downloadInstall.Ok -and $downloadInstall.HadErrors -and $downloadInstall.DownloadOk -eq 0 -and
    ($downloadMessages -join "`n") -match '下载失败') 'Windows Update download failure cannot be reported as installed'
$singleDownloader | Add-Member -Force ScriptMethod Download { return $this.Result }
$singleDownloader.Result = $installResult
$downloadSession.DownloaderCalls = 0
$downloadSession | Add-Member ScriptMethod CreateUpdateInstaller { return $this.Installer }
$downloadSession | Add-Member NoteProperty Installer $fakeInstaller
$downloadSuccess = Install-WindowsUpdatesFromResult -Session $downloadSession -SearchResult $downloadSearch -Queue $downloadQueue -FilterItems $downloadFilter
Assert ($downloadSuccess.Ok -and $downloadSuccess.DownloadOk -eq 1 -and $downloadSuccess.InstallOk -eq 1 -and
    $downloadSession.DownloaderCalls -eq 1) 'Windows Update uses the Download return value without retrying a completed update'
$driverEnglish=New-FixtureWindowsUpdate -Title 'Vendor display driver' -Kb 'KB300001' -Driver $true
$driverChinese=New-FixtureWindowsUpdate -Title '中文驱动' -Kb 'KB300002' -Driver $true
$systemUpdate=New-FixtureWindowsUpdate -Title 'Cumulative system update' -Kb 'KB300003' -Driver $false
$driverFallback=[pscustomobject]@{Categories=@();DriverClass='';DriverProvider='';DriverModel='Fixture hardware model'}
Assert ((Test-USWindowsUpdateIsDriver -Update $driverEnglish) -and (Test-USWindowsUpdateIsDriver -Update $driverChinese) -and
    (Test-USWindowsUpdateIsDriver -Update $driverFallback)) 'Windows Update driver classification handles English, Chinese, and driver fields'
Assert (-not (Test-USWindowsUpdateIsDriver -Update $systemUpdate)) 'Windows Update non-driver classification is false'
$nonDriverPnputil=Install-DriverUpdateManually -Update $systemUpdate
Assert (-not $nonDriverPnputil.Ok -and $nonDriverPnputil.Msg -match '不是 Windows 驱动程序') 'pnputil fallback rejects non-driver Windows updates'

# Simulate installer results: never execute a real installer during regression checks.
Import-Module (Join-Path $root 'UpdateScan.Shared.psm1') -Force -DisableNameChecking
$mod=Get-Module UpdateScan.Shared
& $mod {
    param($DownloadDirectory)
    $script:FixtureDownloads=$DownloadDirectory
    $script:InstallerFixture=[pscustomobject]@{Ok=$true;ExitCode=0;TimedOut=$false;Note='';ProcessTreeStopped=$true;TerminationUnconfirmed=$false}
    $script:InstallerSha256=''
    $script:FixtureDownloadCalls=0
    $script:FixturePackageChecks=0
    $script:InstalledVersionFixture='1.5'
    $script:InstallHistoryCalls=[System.Collections.ArrayList]::new()
    function script:Resolve-USInstallerSpec {param($Item,$DbPath);[pscustomobject]@{Url='https://example.invalid/test.exe';Type='nullsoft';Args='/S';Origin='Fixture';Version='2.0';Sha256=$script:InstallerSha256}}
    function script:Get-USInstallerDownloadDirectory { $script:FixtureDownloads }
    function script:Invoke-USDownloadFile {
        param($Url,$OutFile,$TimeoutSec,$OnProgress,$ExpectedSha256)
        $script:FixtureDownloadCalls++
        [IO.File]::WriteAllBytes($OutFile, [byte[]]::new(2048))
        [IO.File]::WriteAllText("$OutFile.part.url", $Url)
        return [pscustomobject]@{Ok=$true;Path=$OutFile}
    }
    function script:Test-USInstallerPackage {param($Path);$script:FixturePackageChecks++;[pscustomobject]@{Ok=$true;Signature='Valid';FileVersion='2.0';Length=2048;Signer='CN=Fixture'}}
    function script:Get-USInstallerFramework {param($Path);[pscustomobject]@{Framework='nsis'}}
    function script:Invoke-USSilentInstall {
        param($Path,$Arguments,$Type,$TimeoutSec,[switch]$AllowElevation,[switch]$Interactive,[switch]$RequireElevation)
        $script:LastInstallerCall = @{ Interactive = [bool]$Interactive; Arguments = $Arguments; RequireElevation=[bool]$RequireElevation }
        if ($Interactive) { $script:InstalledVersionFixture = '2.0' }
        return $script:InstallerFixture
    }
    function script:Get-USInstalledVersionByName {
        param($Name,$RegistryKey)
        $script:LastVerifyKey = $RegistryKey
        return $script:InstalledVersionFixture
    }
    function script:Start-Sleep {param($Seconds,$Milliseconds)}
    function script:Write-USInstallResult {
        param($Name,$Id,$TargetVersion,$Ok,$Code,$Note,$Source)
        [void]$script:InstallHistoryCalls.Add([pscustomobject]@{Name=$Name;Id=$Id;TargetVersion=$TargetVersion;Ok=$Ok;Code=$Code;Note=$Note;Source=$Source})
    }
} (Join-Path $work 'install-cache')
$item=[pscustomobject]@{Name='Regression Fixture';Id='Fixture';CurrentVersion='1.0';AvailableVersion='2.0'}
$cachedInstaller = Join-Path (Join-Path $work 'install-cache') 'Regression Fixture_2.0.exe'
$unrelatedInstaller = Join-Path (Split-Path -Parent $cachedInstaller) 'Other Installer.exe'
$verifiedOnly = Invoke-USDirectUpdate -Item $item -VerifyOnly
Assert ($verifiedOnly.Ok -and (Test-Path -LiteralPath $cachedInstaller) -and -not (Test-Path -LiteralPath "$cachedInstaller.lock")) 'Verify-only retains the package and releases its cache lock'
$expectedHash = (Get-FileHash -LiteralPath $cachedInstaller).Hash
[IO.File]::WriteAllBytes($cachedInstaller, [byte[]]::new(2049))
& $mod {param($Hash) $script:InstallerSha256=$Hash} $expectedHash
$fresh = Invoke-USDirectUpdate -Item $item -VerifyOnly
Assert ($fresh.Ok -and (Get-FileHash -LiteralPath $cachedInstaller).Hash -eq $expectedHash -and
    (& $mod {$script:FixtureDownloadCalls}) -eq 2) 'Changed installer cache is downloaded and verified again in one attempt'
$beforeChecks = & $mod {$script:FixturePackageChecks}
$cached = Invoke-USDirectUpdate -Item $item -VerifyOnly
Assert ($cached.Ok -and (& $mod {$script:FixturePackageChecks}) -eq ($beforeChecks+1) -and
    (& $mod {$script:FixtureDownloadCalls}) -eq 2) 'Verified installer cache is reused with one package check'
& $mod {$script:InstallerSha256=''}
[IO.File]::WriteAllText($unrelatedInstaller, 'different package')
(Get-Item -LiteralPath $unrelatedInstaller).LastWriteTime = (Get-Date).AddDays(-8)
$historyBefore=[int](& $mod {$script:InstallHistoryCalls.Count})
$r=Invoke-USDirectUpdate -Item $item
$historyAfter=[int](& $mod {$script:InstallHistoryCalls.Count})
Assert (-not $r.Ok -and $historyAfter -eq $historyBefore+1) 'Exit 0 without reaching target is false and records one history row'
Assert ((Test-Path -LiteralPath $cachedInstaller) -and (Test-Path -LiteralPath $unrelatedInstaller)) 'Failed version verification retains cached packages for retry'
$historyBefore=$historyAfter
& $mod {
    $script:InstallerFixture=[pscustomobject]@{Ok=$false;ExitCode=87;TimedOut=$false;Note='Incorrect parameters';ProcessTreeStopped=$true;TerminationUnconfirmed=$false}
    $script:InstalledVersionFixture='2.0'
}
$r=Invoke-USDirectUpdate -Item $item
$historyAfter=[int](& $mod {$script:InstallHistoryCalls.Count})
Assert ($r.Ok -and $r.ExitCode -eq '87' -and $historyAfter -eq $historyBefore+1) 'Non-zero installer exit succeeds when target version is reached'
Assert ($r.Msg -match '已清理安装缓存' -and -not (Test-Path -LiteralPath $cachedInstaller) -and
    -not (Test-Path -LiteralPath "$cachedInstaller.part.url") -and (Test-Path -LiteralPath $unrelatedInstaller)) 'Verified install deletes only its package and download sidecars'
$historyBefore=$historyAfter
& $mod {
    $script:InstallerFixture=[pscustomobject]@{Ok=$false;ExitCode=87;TimedOut=$false;Note='Incorrect parameters';ProcessTreeStopped=$true;TerminationUnconfirmed=$false}
    $script:InstalledVersionFixture='1.5'
}
$r=Invoke-USDirectUpdate -Item $item
$historyAfter=[int](& $mod {$script:InstallHistoryCalls.Count})
Assert (-not $r.Ok -and $r.ExitCode -eq '87' -and $historyAfter -eq $historyBefore+1) 'Non-zero installer exit fails when target version is not reached'
$historyBefore=$historyAfter
& $mod {
    $script:InstallerFixture=[pscustomobject]@{Ok=$false;ExitCode=-1;TimedOut=$true;Note='';ProcessTreeStopped=$true;TerminationUnconfirmed=$false}
    $script:InstalledVersionFixture='2.0'
}
$r=Invoke-USDirectUpdate -Item $item
$historyAfter=[int](& $mod {$script:InstallHistoryCalls.Count})
Assert ($r.Ok -and $r.Msg -match '安装超时被终止' -and $historyAfter -eq $historyBefore+1) 'Timeout succeeds only by verified target and keeps the timeout message'
Assert (Test-Path -LiteralPath $cachedInstaller) 'Timed-out installer retains the package even when the target version is recorded'
& $mod { $script:InstallerFixture = [pscustomobject]@{Ok=$true;ExitCode=3010;TimedOut=$false;TerminationUnconfirmed=$false} }
$rebootResult = Invoke-USDirectUpdate -Item $item -DeferHistory
Assert ($rebootResult.Ok -and $rebootResult.Msg -match '需要重启' -and (Test-Path -LiteralPath $cachedInstaller)) 'Pending reboot retains the current installer'
$historyBefore=$historyAfter
& $mod {
    $script:InstallerFixture=[pscustomobject]@{Ok=$true;ExitCode=0;TimedOut=$false;Note='';ProcessTreeStopped=$true;TerminationUnconfirmed=$false}
    $script:InstalledVersionFixture='2.0'
}
$item.CurrentVersion=''
$r=Invoke-USDirectUpdate -Item $item
$historyAfter=[int](& $mod {$script:InstallHistoryCalls.Count})
Assert ($r.Ok -and $historyAfter -eq $historyBefore+1) 'Official fallback can verify target even when original version is unknown'
$item.CurrentVersion='1.0'
$historyBefore=[int](& $mod {$script:InstallHistoryCalls.Count})
$manualItem=[pscustomobject]@{Name='Fixture Manual Channel';Id='Fixture.ManualChannel';CurrentVersion='0.40.16';AvailableVersion='0.40.19';ManualOnly=$true}
$r=Invoke-USDirectUpdate -Item $manualItem
$historyAfter=[int](& $mod {$script:InstallHistoryCalls.Count})
Assert (-not $r.Ok -and $r.Stage -eq '需确认' -and $historyAfter -eq $historyBefore) 'Manual-only channel never auto-installs without user authorization'
$historyBefore=[int](& $mod {$script:InstallHistoryCalls.Count})
$r=Invoke-USDirectUpdate -Item $manualItem -UserAuthorized
$historyAfter=[int](& $mod {$script:InstallHistoryCalls.Count})
Assert ($r.Ok -and $r.Stage -eq '已回验' -and $historyAfter -eq $historyBefore+1) 'User-authorized manual channel performs verified install'
& $mod {
    $script:InstalledVersionFixture = '1.0'
    $script:LastInstallerCall = $null
    $script:InstallerFixture = [pscustomobject]@{Ok=$true;ExitCode=0;TimedOut=$false;TerminationUnconfirmed=$false}
    $script:SignerFixture = 'Wrong Publisher'
    function script:Resolve-USInstallerSpec {
        param($Item,$DbPath)
        [pscustomobject]@{Url='https://example.invalid/test.exe';Type='exe';Mode='Interactive'
            Origin='Fixture';Version='2.0';SignerName='Fixture Publisher';VerifyRegistryKey='FixtureKey'}
    }
    function script:Test-USInstallerPackage {
        param($Path)
        [pscustomobject]@{Ok=$true;Signature='Valid';FileVersion='2.0';Length=2048;SignerName=$script:SignerFixture}
    }
}
$r=Invoke-USDirectUpdate -Item $item
Assert (-not $r.Ok -and $r.Stage -eq '需确认' -and -not (& $mod {$script:LastInstallerCall})) 'Interactive installer requires explicit authorization'
$r=Invoke-USDirectUpdate -Item $item -UserAuthorized
Assert (-not $r.Ok -and -not (& $mod {$script:LastInstallerCall})) 'A valid signature from a different publisher cannot launch an interactive installer'
& $mod {$script:SignerFixture='Fixture Publisher'}
$r=Invoke-USDirectUpdate -Item $item -UserAuthorized
$call=& $mod {$script:LastInstallerCall}
Assert ($r.Ok -and $r.NewVersion -eq '2.0' -and $call.Interactive -and -not $call.Arguments -and
    (& $mod {$script:LastVerifyKey}) -eq 'FixtureKey') 'Authorized vendor window uses no silent switches and verifies the exact registry key'

$registeredChecks = & $mod {
    $identity = @{Name='Regression Fixture';RegistryPath='FixtureKey';Directory='D:\fixture';Executable='D:\fixture\fixture.exe';Architecture='x64'}
    $state = @{Directory='D:\other'; Version='1.0'; Architecture='x64'}
    function Get-ItemProperty { param($LiteralPath,$ErrorAction) @{DisplayName='Regression Fixture'; DisplayVersion='2.0'; InstallLocation=$state.Directory} }
    function Get-Item { param($LiteralPath,$ErrorAction,$Force) @{VersionInfo=@{ProductName='Regression Fixture';FileVersion=$state.Version}} }
    function Resolve-USInstallDirectoryFromItem { param($Item) $Item.InstallLocation }
    function Get-USExecutableArchitecture { param($Path) $state.Architecture }
    $wrongPath = Get-USRegisteredInstallerVersion -Identity $identity -Target '2.0' -SignerName 'Fixture Publisher'
    $state.Directory=$identity.Directory
    $oldFile = Get-USRegisteredInstallerVersion -Identity $identity -Target '2.0' -SignerName 'Fixture Publisher'
    $state.Version='2.0.0'
    $state.Architecture='arm64'
    $wrongArch = Get-USRegisteredInstallerVersion -Identity $identity -Target '2.0' -SignerName 'Fixture Publisher'
    $state.Architecture='x64'
    $valid = Get-USRegisteredInstallerVersion -Identity $identity -Target '2.0' -SignerName 'Fixture Publisher'
    @{WrongPath=$wrongPath;OldFile=$oldFile;WrongArch=$wrongArch;Valid=$valid}
}
Assert (-not $registeredChecks.WrongPath -and -not $registeredChecks.OldFile -and -not $registeredChecks.WrongArch -and
    $registeredChecks.Valid -eq '2.0') 'Registered executable verification requires the original location, version, architecture and publisher'
& $mod {
    $script:RegisteredChecks = 0
    function script:Resolve-USInstallerSpec {
        param($Item,$DbPath)
        [pscustomobject]@{Url='https://example.invalid/test.exe';Type='nullsoft';Args='/S';Origin='Fixture';Version='2.0'
            SignerName='Fixture Publisher';ExactFileVersion=$true
            VerifyIdentity=@{Directory='D:\Custom Apps\Fixture';Scope='allusers'}}
    }
    function script:Get-USRegisteredInstallerVersion {
        param($Identity,$Target,$SignerName)
        $script:RegisteredChecks++
        if ($script:RegisteredChecks -ge 12) { '2.0' }
    }
}
$r=Invoke-USDirectUpdate -Item $item -UserAuthorized -AllowElevation -DeferHistory
$call=& $mod {$script:LastInstallerCall}
Assert ($r.Ok -and (& $mod {$script:RegisteredChecks}) -eq 12 -and $call.RequireElevation -and
    $call.Arguments -ceq '/S /allusers /D=D:\Custom Apps\Fixture') 'Slow registration is rechecked after installer exit while preserving the original install scope and path'

$feedFixture=Join-Path $work 'publisher-feed.yml'
[IO.File]::WriteAllText($feedFixture,"version: 0.5.21`r`nfiles:`r`n",[Text.Encoding]::UTF8)
$feedApi=[pscustomobject]@{Kind='Regex';Regex='(?m)^version:\s*["'']?v?(\d[0-9A-Za-z.+-]*)'}
Assert ((Resolve-AppDbVersion -Api $feedApi -Content ([IO.File]::ReadAllText($feedFixture))) -eq '0.5.21') 'Publisher YAML feeds parse their release version'

$trimmedLocalVer = & $mod {
    Get-USLocalVersion -Item ([pscustomobject]@{DisplayName='Ollama'; DisplayVersion='0.40.21                                           '; InstallLocation=''}) -Definition ([pscustomobject]@{})
}
Assert ($trimmedLocalVer -ceq '0.40.21') 'Local version trims trailing padding whitespace from PE/registry metadata'

$verDirRoot = Join-Path $work 'hotupdate-app'
$verDirOld = Join-Path $verDirRoot 'versions\5.12.1'
$verDirNew = Join-Path $verDirRoot 'versions\5.12.3'
New-Item -ItemType Directory -Path $verDirOld,$verDirNew -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $verDirNew 'app.exe'),'stub',[Text.Encoding]::ASCII)
$hotUpdateVer = & $mod {
    param($dir)
    Get-USLocalVersion -Item ([pscustomobject]@{DisplayName='HotUpdateApp'; DisplayVersion='5.12.1'; InstallLocation=('"' + $dir + '"')}) -Definition ([pscustomobject]@{})
} $verDirRoot
Assert ($hotUpdateVer -ceq '5.12.3') 'Local version detects newer same-major in-place versions/<semver> subdirectory even with quoted InstallLocation'

$pyCharmApp = ((Get-Content (Join-Path $root 'appdb.json') -Raw -Encoding UTF8 | ConvertFrom-Json).Apps | Where-Object { $_.Name -eq 'PyCharm' } | Select-Object -First 1)
Assert ($pyCharmApp -and $pyCharmApp.WingetId -eq 'JetBrains.PyCharm') 'PyCharm uses unified JetBrains.PyCharm winget ID to prevent duplicate rows'

$allApps = (Get-Content (Join-Path $root 'appdb.json') -Raw -Encoding UTF8 | ConvertFrom-Json).Apps
$argusApp = $allApps | Where-Object { $_.Name -eq 'Argus' } | Select-Object -First 1
$pawnApp  = $allApps | Where-Object { $_.Name -eq 'PawnIO' } | Select-Object -First 1
Assert ($argusApp -and $argusApp.Api.Url -eq 'https://api.github.com/repos/Ray-lea/Argus/releases/latest' -and
    'Argus Privileged' -match $argusApp.MatchNameRegex) 'Argus and Argus Privileged are covered via official GitHub Releases'
Assert ($pawnApp -and $pawnApp.Api.Url -eq 'https://api.github.com/repos/namazso/PawnIO.Setup/releases/latest') 'PawnIO is covered via official GitHub Releases'

$cliSource = Get-Content (Join-Path $root 'Check-Updates.ps1') -Raw -Encoding UTF8
Assert ($cliSource -match '\$done\s*=\s*@\(\$jobs\s*\|\s*Where-Object\s*\{\s*\$_\.Done\s*\}\)\.Count') 'CLI serial install progress counts completed jobs rather than unstarted queue items'
Assert ($cliSource -match 'Export-SafeCsv[\s\S]{0,600}IEnumerable') 'Export-SafeCsv flattens enumerable fields instead of writing System.Object[]'
Assert ($cliSource -match '\$wingetPipe\s*=\s*New-UpdateScanPowerShell' -and $cliSource -match 'ScanReport\.json' -and $cliSource -match 'LatestReport\.json') 'CLI overlaps WinGet query with publisher refresh and emits ScanReport.json contract'

Assert ($guiText -match '\$script:DbgEnabled\s*=\s*\(\$env:UPDATESCAN_DEBUG\s*-eq\s*''1''\)') 'GUI debug log is disabled by default in production to avoid UI-thread disk I/O'

. (Join-Path $root 'Config.ps1')
$portableCfgDir = Join-Path $work 'portable-cfg'
$fakeProgramFilesDir = Join-Path $env:ProgramFiles 'UpdateScan_ReadOnly_Fixture_NonExistent'
$redirectedAppData = Join-Path $work 'appdata-cfg'
New-Item -ItemType Directory -Path $portableCfgDir,$redirectedAppData -Force | Out-Null
$prevAppDataEnv = $env:UPDATESCAN_APPDATA_DIR
try {
    $env:UPDATESCAN_APPDATA_DIR = $redirectedAppData
    Assert ((Get-UpdateScanDataDir -BaseDir $portableCfgDir) -eq $portableCfgDir) 'Writable portable directory stays in portable mode'
    Assert ((Get-UpdateScanDataDir -BaseDir $fakeProgramFilesDir) -eq $redirectedAppData) 'Protected Program Files install directory redirects mutable data to AppData'
    $cacheRedirect = & $mod { param($p) Resolve-USAppDbCachePath -DbPath $p } (Join-Path $fakeProgramFilesDir 'appdb.json')
    Assert ($cacheRedirect -eq (Join-Path $redirectedAppData 'appdb.cache.json')) 'Protected Program Files appdb cache redirects to AppData'
} finally {
    $env:UPDATESCAN_APPDATA_DIR = $prevAppDataEnv
}

# End-to-end spawned-process stdio JSON-RPC 2.0 verification for `UpdateScan.exe --mcp`
$mcpFixtureReport = Join-Path $work 'mcp-reports'
$mcpBatchDir = Join-Path $mcpFixtureReport '2026-12-14_020000'
New-Item -ItemType Directory -Path $mcpBatchDir -Force | Out-Null
@(
    [pscustomobject]@{Name='AutoCAD 2025';Version='25.0';Publisher='Autodesk';InstallDate='20261201';SizeMB='100';Kind='应用';Source='HKLM 64位';PackageName='Autodesk.AutoCAD'}
    [pscustomobject]@{Name='Ollama';Version='0.40.22';Publisher='Ollama';InstallDate='20261214';SizeMB='950';Kind='应用';Source='HKCU 64位';PackageName='Ollama.Ollama'}
) | Export-Csv -LiteralPath (Join-Path $mcpBatchDir 'Software.csv') -NoTypeInformation -Encoding UTF8
@(
    [pscustomobject]@{Name='Magpie';Id='domestic:Magpie';WingetId='';CurrentVersion='0.1.6367';AvailableVersion='0.1.6378';CatalogVersion='';InstallVersion='';Source='Magpie 原厂更新器';CatalogSource='';PublisherCatalogMatch='False';Action='自动安装';Url='https://usemagpie.ai/';Launch='';Note='fixture';Excluded='否';ManualOnly='False'}
    [pscustomobject]@{Name='Autodesk Access';Id='Autodesk.AutodeskAccess';WingetId='Autodesk.AutodeskAccess';CurrentVersion='2.24';AvailableVersion='';CatalogVersion='2.26';InstallVersion='';Source='winget';CatalogSource='winget';PublisherCatalogMatch='False';Action='官网待核实';Url='';Launch='';Note='excluded';Excluded='是';ManualOnly='False'}
) | Export-Csv -LiteralPath (Join-Path $mcpBatchDir 'AppUpdates.csv') -NoTypeInformation -Encoding UTF8

$mcpPsi = New-Object System.Diagnostics.ProcessStartInfo
$mcpPsi.FileName = (Join-Path $root 'UpdateScan.exe')
$mcpPsi.Arguments = '--mcp'
$mcpPsi.UseShellExecute = $false
$mcpPsi.RedirectStandardInput = $true
$mcpPsi.RedirectStandardOutput = $true
$mcpPsi.RedirectStandardError = $true
$mcpPsi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
$mcpPsi.EnvironmentVariables['UPDATESCAN_REPORT_ROOT'] = $mcpFixtureReport

$mcpProc = [System.Diagnostics.Process]::Start($mcpPsi)
$mcpWriter = New-Object System.IO.StreamWriter($mcpProc.StandardInput.BaseStream, (New-Object System.Text.UTF8Encoding($false)))
$mcpWriter.NewLine = "`n"
$mcpWriter.AutoFlush = $true
@(
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}'
    '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_update_overview","arguments":{}}}'
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_available_updates","arguments":{"actionFilter":"auto"}}}'
    '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_installed_software","arguments":{"nameContains":"AutoCAD"}}}'
    '{"jsonrpc":"2.0","id":6,"method":"nonexistent/method","params":{}}'
) | ForEach-Object { $mcpWriter.WriteLine($_) }
$mcpWriter.Close()
$mcpStdout = $mcpProc.StandardOutput.ReadToEnd()
$mcpStderr = $mcpProc.StandardError.ReadToEnd()
[void]$mcpProc.WaitForExit(15000)

Add-Type -AssemblyName System.Web.Extensions
$mcpSer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$mcpLines = @($mcpStdout -split "`n" | Where-Object { $_.Trim() })
Assert ($mcpProc.ExitCode -eq 0 -and [string]::IsNullOrEmpty($mcpStderr) -and $mcpLines.Count -eq 6) 'UpdateScan.exe --mcp exits cleanly with zero stderr and keeps notifications silent'
$rInit = $mcpSer.DeserializeObject($mcpLines[0])
Assert ($rInit['result']['protocolVersion'] -eq '2025-03-26' -and $rInit['result']['serverInfo']['name'] -eq 'updatescan' -and $rInit['result']['serverInfo']['version'] -eq '3.27') 'MCP initialize negotiates protocol and reports serverInfo'
$rTools = $mcpSer.DeserializeObject($mcpLines[1])
Assert (@($rTools['result']['tools']).Count -eq 7) 'MCP tools/list exposes all 7 read-only UpdateScan tools'
$rUpdPayload = $mcpSer.DeserializeObject($mcpSer.DeserializeObject($mcpLines[3])['result']['content'][0]['text'])
Assert ($rUpdPayload['matched'] -eq 1 -and $rUpdPayload['updates'][0]['name'] -eq 'Magpie') 'MCP list_available_updates filters out excluded software by default'
$rInstPayload = $mcpSer.DeserializeObject($mcpSer.DeserializeObject($mcpLines[4])['result']['content'][0]['text'])
Assert ($rInstPayload['matched'] -eq 1 -and $rInstPayload['items'][0]['protectedByExclusion'] -eq $true) 'MCP list_installed_software flags protected engineering software (AutoCAD)'
$rUnknown = $mcpSer.DeserializeObject($mcpLines[5])
Assert ($rUnknown['error']['code'] -eq -32601) 'MCP returns JSON-RPC -32601 on unknown methods'

# v3.22 modular split (6 sub-modules including UpdateScan.Profile.ps1)
$facadeLineCount = @(Get-Content -LiteralPath (Join-Path $root 'UpdateScan.Shared.psm1')).Count
$expectedMods = @('UpdateScan.Catalog.ps1','UpdateScan.Installer.ps1','UpdateScan.SystemUpdate.ps1','UpdateScan.PcTools.ps1','UpdateScan.Report.ps1','UpdateScan.Profile.ps1')
$existingMods = @($expectedMods | Where-Object { Test-Path -LiteralPath (Join-Path (Join-Path $root 'Modules') $_) })
Assert ($facadeLineCount -lt 250 -and $existingMods.Count -eq 6) 'Shared module is cleanly split into 6 domain sub-modules behind a lightweight facade'

$engHits = @(Find-USSensitiveEngineeringSoftware -ExcludeTokens @('zemax','autodesk') -Installed @(
    [pscustomobject]@{DisplayName='AutoCAD 2025'; DisplayVersion='25.0'; Publisher='Autodesk, Inc.'; USPackageName='Autodesk.AutoCAD'}
    [pscustomobject]@{DisplayName='Zemax OpticStudio 23'; DisplayVersion='23.2'; Publisher='Ansys Zemax'; USPackageName=''}
    [pscustomobject]@{DisplayName='Ansys Fluent 2024'; DisplayVersion='24.1'; Publisher='ANSYS, Inc.'; USPackageName=''}
    [pscustomobject]@{DisplayName='NI LabVIEW 2024 Q3'; DisplayVersion='24.3'; Publisher='National Instruments'; USPackageName=''}
    [pscustomobject]@{DisplayName='Notepad++'; DisplayVersion='8.7'; Publisher='Don Ho'; USPackageName='Notepad++.Notepad++'}
))
$cadHit = $engHits | Where-Object { $_.Suite -eq 'Autodesk / AutoCAD' } | Select-Object -First 1
$zemaxHit = $engHits | Where-Object { $_.Suite -eq 'Zemax OpticStudio' } | Select-Object -First 1
$ansysHit = $engHits | Where-Object { $_.Suite -eq 'Ansys / Lumerical' } | Select-Object -First 1
$niHit  = $engHits | Where-Object { $_.Suite -eq 'NI LabVIEW / Multisim' } | Select-Object -First 1
Assert ($engHits.Count -eq 4 -and $cadHit.AlreadyProtected -and $zemaxHit.AlreadyProtected -and
    (-not $ansysHit.AlreadyProtected) -and (-not $niHit.AlreadyProtected) -and $niHit.RecommendedToken -eq 'labview') 'Engineering software auto-discovery identifies locked vs unlocked scientific/CAD suites'

$issFile = Join-Path $root 'Packaging\UpdateScan.iss'
$buildFile = Join-Path $root 'Packaging\Build-Installer.ps1'
Assert ((Test-Path -LiteralPath $issFile) -and (Test-Path -LiteralPath $buildFile) -and
    ((Get-Content -LiteralPath $issFile -Raw) -match 'Modules\\\*\.ps1')) 'Packaging directory includes Inno Setup script and automated release builder covering modular layout'

# v3.20 HTML visual report (including XSS/URL sanitization) and Software Bundle export checks
$htmlFixtureOut = Join-Path $work 'fixture-report.html'
$null = Export-USHtmlReport -OutputPath $htmlFixtureOut -ReportRoot $mcpFixtureReport -ExcludeTokens @('zemax','autodesk') `
    -InstalledTotal 42 -DriverTotal 12 -EngineeringSuites $engHits -CoverageRows @(
        [pscustomobject]@{Name='Ollama';LocalVersion='0.40.22';OnlineVersion='0.40.22';Status='已核实'}
    ) -AppUpdates @(
        [pscustomobject]@{Name='Evil<script>alert(1)</script>';CurrentVersion='1.0';AvailableVersion='2.0';CatalogVersion='';Source='winget';Action='自动升级';Excluded='否';Url='javascript:alert(1)';Note='test'}
        [pscustomobject]@{Name='SafeApp';CurrentVersion='1.0';AvailableVersion='1.1';CatalogVersion='';Source='官方';Action='自动安装';Excluded='否';Url='https://example.com/dl';Note='ok'}
    )
$htmlContent = Get-Content -LiteralPath $htmlFixtureOut -Raw -Encoding UTF8
Assert ((Test-Path -LiteralPath $htmlFixtureOut) -and
    ($htmlContent -notmatch '<script>alert\(1\)</script>') -and
    ($htmlContent -match 'Evil&lt;script&gt;alert\(1\)&lt;/script&gt;') -and
    ($htmlContent -notmatch 'href="javascript:') -and
    ($htmlContent -match 'href="https://example\.com/dl"')) 'HTML report renders KPI cards and sanitizes XSS tags and unsafe URI schemes'

$bundleOutDir = Join-Path $work 'fixture-bundle'
$bundleRes = Export-USSoftwareBundle -OutputDirectory $bundleOutDir -ExcludeTokens @('zemax','autodesk') -Installed @(
    [pscustomobject]@{DisplayName='AutoCAD 2025';DisplayVersion='25.0';Publisher='Autodesk';USKind='应用';USSource='HKLM 64位';USPackageName='Autodesk.AutoCAD'}
    [pscustomobject]@{DisplayName='Ollama';DisplayVersion='0.40.22';Publisher='Ollama';USKind='应用';USSource='HKCU 64位';USPackageName='Ollama.Ollama'}
    [pscustomobject]@{DisplayName='Magpie';DisplayVersion='0.1.6378';Publisher='Magpie';USKind='独立软件';USSource='便携/未注册(候选)';USPackageName=''}
)
$wingetImp = Get-Content -LiteralPath $bundleRes.WingetImportPath -Raw -Encoding UTF8 | ConvertFrom-Json
$impIds = @($wingetImp.Sources[0].Packages | ForEach-Object { $_.PackageIdentifier })
$tok=$null;$parseErr=$null;[void][Management.Automation.Language.Parser]::ParseFile($bundleRes.RestoreScriptPath,[ref]$tok,[ref]$parseErr)
Assert ($bundleRes.AutoCount -eq 1 -and $bundleRes.ProtectedCount -eq 1 -and $bundleRes.ManualCount -ge 1 -and
    ($impIds -contains 'Ollama.Ollama') -and ($impIds -notcontains 'Autodesk.AutoCAD') -and $parseErr.Count -eq 0) 'Software bundle exports valid WingetImport.json and Restore-Bundle.ps1 while strictly omitting protected engineering software'

# v3.21 Multi-OS Fleet Dashboard, Cross-Platform Engine, and GitHub Release Privacy Hygiene checks
$fleetInDir = Join-Path $work 'fleet-nodes'
New-Item -ItemType Directory -Path $fleetInDir -Force | Out-Null
@{SchemaVersion=1;Platform='win32';OSRelease='Windows 11';ComputerName='WIN-LAB-01';Timestamp='2026-12-14T10:00:00Z';Counts=@{InstalledTotal=380;AutoUpgradable=2;DirectInstall=1;ManualOrConfirm=4;Excluded=1;EngineeringSuitesUnprotected=0}} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $fleetInDir 'win.json') -Encoding UTF8
@{SchemaVersion=1;Platform='darwin';OSRelease='Darwin 24.1';ComputerName='MAC-STUDIO-02';Timestamp='2026-12-14T10:01:00Z';Counts=@{InstalledTotal=110;AutoUpgradable=1;ManualOrConfirm=0;Excluded=1;EngineeringSuitesUnprotected=1}} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $fleetInDir 'mac.json') -Encoding UTF8
@{SchemaVersion=1;Platform='linux';OSRelease='Linux 6.8';ComputerName='UBUNTU-NODE-03';Timestamp='2026-12-14T10:02:00Z';Counts=@{InstalledTotal=620;AutoUpgradable=0;ManualOrConfirm=0;Excluded=0;EngineeringSuitesUnprotected=0}} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $fleetInDir 'linux.json') -Encoding UTF8
$fleetOutHtml = Join-Path $work 'FleetReport.html'
$fleetMerged = Merge-USFleetReports -InputDirectory $fleetInDir -OutputHtmlPath $fleetOutHtml
Assert ($fleetMerged.TotalNodes -eq 3 -and $fleetMerged.OSBreakdown['Windows'] -eq 1 -and
    $fleetMerged.OSBreakdown['macOS'] -eq 1 -and $fleetMerged.OSBreakdown['Linux'] -eq 1 -and
    $fleetMerged.UnlockedHostCount -eq 1 -and (Test-Path -LiteralPath $fleetOutHtml)) 'Multi-OS Fleet Compliance Dashboard aggregates Windows, macOS, and Linux node reports accurately'

Assert ((Test-Path -LiteralPath (Join-Path $root 'cross-platform\updatescan.py')) -and
    (Test-Path -LiteralPath (Join-Path $root '.github\workflows\ci.yml')) -and
    (Test-Path -LiteralPath (Join-Path $root '.github\workflows\release.yml')) -and
    (Test-Path -LiteralPath (Join-Path $root 'LICENSE')) -and
    (Test-Path -LiteralPath (Join-Path $root '.gitignore'))) 'GitHub multi-OS release workflows, cross-platform engine, and Open-Core governance files are present'

$repairTxt = Get-Content -LiteralPath (Join-Path $root 'Repair-UpdateTask.ps1') -Raw -Encoding UTF8
Assert ($repairTxt -notmatch 'C:\\Users\\\d+') 'No personal user account paths remain in tracked helper scripts'

# v3.22 Hardware Profile, Driver Advisor, GUI Smart Selection, CLI Interactive Mode & Inno Setup Fallback checks
$mockDrivers = @(
    [pscustomobject]@{ Device='NVIDIA GeForce RTX 4060'; Provider='NVIDIA'; Kind='真实硬件'; Version='31.0.15.1000'; Date='2020-01-10'; AgeDays=2100; DateValid=$true; Virtual=$false; HealthStatus='正常'; AgeLabel='过旧 (>5年)' }
    [pscustomobject]@{ Device='Intel Wi-Fi 6E AX211'; Provider='Intel Corporation'; Kind='真实硬件'; Version='23.10.0.8'; Date='2026-06-01'; AgeDays=180; DateValid=$true; Virtual=$false; HealthStatus='正常'; AgeLabel='较新' }
    [pscustomobject]@{ Device='Realtek High Definition Audio'; Provider='Realtek'; Kind='真实硬件'; Version='6.0.9000.1'; Date='2022-05-01'; AgeDays=1400; DateValid=$true; Virtual=$false; HealthStatus='错误 (Code 43)'; AgeLabel='偏旧' }
    [pscustomobject]@{ Device='Microsoft Basic Display Adapter'; Provider='Microsoft'; Kind='真实硬件'; Version='10.0'; Date='2006-06-21'; AgeDays=7000; DateValid=$true; Virtual=$true; HealthStatus='正常'; AgeLabel='正常' }
)
$drvAdv = @(Get-USDriverAdvisor -Drivers $mockDrivers)
$nvAdv = $drvAdv | Where-Object { $_.Vendor -eq 'NVIDIA' } | Select-Object -First 1
$rtAdv = $drvAdv | Where-Object { $_.Vendor -eq 'Realtek' } | Select-Object -First 1
Assert ($drvAdv.Count -eq 3 -and $nvAdv.Priority -eq '建议更新' -and $nvAdv.Url -like 'https://www.nvidia.com/*' -and $rtAdv.Priority -eq '建议更新' -and $rtAdv.Errors -eq 1) 'Driver advisor summarizes real hardware drivers, flags stale/error devices, and maps official vendor channels'

$sysProf = Get-USSystemProfile -Drivers $mockDrivers
$sysTxt = Format-USSystemProfileText -Profile $sysProf
Assert ($sysProf.MemoryGB -gt 0 -and $sysProf.Cpu -ne '-' -and $sysProf.DriverErrors -eq 1 -and ($sysTxt -match '整机：') -and ($sysTxt -match '处理器：')) 'System profile auto-detects hardware configuration and formats readable summary'

$guiTxt = Get-Content -LiteralPath (Join-Path $root 'UpdateScanGUI.ps1') -Raw -Encoding UTF8
$cliTxt = Get-Content -LiteralPath (Join-Path $root 'Check-Updates.ps1') -Raw -Encoding UTF8
$issTxt = Get-Content -LiteralPath (Join-Path $root 'Packaging\UpdateScan.iss') -Raw -Encoding UTF8
Assert (($guiTxt -match '\$btnSelSmart') -and ($cliTxt -match '\[switch\]\$Interactive') -and ($issTxt -match '#if FileExists\(CnIsl\)')) 'v3.22 GUI smart selection, CLI -Interactive selectable updates, and Inno Setup ChineseSimplified.isl guard are wired'

# Download cache audit/pruning and Windows HTML Hardware Profile card checks
$cacheFixture = Join-Path $work 'cache-fixture'
New-Item -ItemType Directory -Path $cacheFixture -Force | Out-Null
$oldFile = Join-Path $cacheFixture 'OldInstaller_1.0.exe'
$newFile = Join-Path $cacheFixture 'FreshInstaller_2.0.exe'
$lockFile = Join-Path $cacheFixture 'Stale.lock'
Set-Content -LiteralPath $oldFile -Value ('X' * 4096) -Encoding Ascii
Set-Content -LiteralPath $newFile -Value ('Y' * 2048) -Encoding Ascii
Set-Content -LiteralPath $lockFile -Value '' -Encoding Ascii
(Get-Item -LiteralPath $oldFile).LastWriteTime = (Get-Date).AddDays(-20)
$cacheSum = Get-USDownloadCacheSummary -CacheDir $cacheFixture -MaxAgeDays 14
$cacheDry = Clear-USStaleDownloadCache -CacheDir $cacheFixture -MaxAgeDays 14 -DryRun
$cacheRun = Clear-USStaleDownloadCache -CacheDir $cacheFixture -MaxAgeDays 14
Assert ($cacheSum.TotalFiles -eq 3 -and $cacheSum.StaleFiles -eq 2 -and $cacheDry.DeletedFiles -eq 2 -and
    $cacheRun.DeletedFiles -eq 2 -and (-not (Test-Path -LiteralPath $oldFile)) -and
    (-not (Test-Path -LiteralPath $lockFile)) -and (Test-Path -LiteralPath $newFile)) 'Stale download cache pruner audits and removes >14d installers and .lock sidecars while preserving fresh packages'
Assert ($htmlContent -match '本机硬件配置与原厂驱动渠道' -and ($guiTxt -match '\$btnCleanCache')) 'Windows HTML report renders Hardware Profile card and GUI Settings exposes download cache cleanup'

# Regression checks for quoted paths, flat PresentVendors, SkipDrivers profile summary, and VerifiedPackageRelease drift
$quotedResolved = & (Get-Module UpdateScan.Shared) { Resolve-USPhysicalDirectory -Path ('"' + $env:WINDIR + '"') }
Assert ($quotedResolved -eq $env:WINDIR.TrimEnd('\')) 'Resolve-USPhysicalDirectory strips quotes without throwing Get-Item errors'

$pcCfgCheck = Get-PcConfig
$hasNestedVendors = @($pcCfgCheck.PresentVendors | Where-Object { $_ -is [System.Array] }).Count -gt 0
Assert (-not $hasNestedVendors) 'Get-PcConfig returns a flat PresentVendors array without nested arrays'

$skipDrvProf = Get-USSystemProfile -SkipDrivers
$skipDrvTxt = Format-USSystemProfileText -Profile $skipDrvProf
Assert ((-not $skipDrvProf.DriversChecked) -and ($skipDrvTxt -notmatch '硬件驱动 0 项') -and ($skipDrvTxt -match '后续驱动扫描阶段')) 'System profile with -SkipDrivers does not falsely report zero hardware drivers'

$mchoseDriftCov = Get-USUpdateCoverage -Installed @(
    [pscustomobject]@{DisplayName='MCHOSE HUB';DisplayVersion='1.0.0';Publisher='迈从科技有限公司';USKind='应用';USSource='HKCU 64位';USKey='MchoseDriftFixture'}
) -PublisherVersions @{}
$mchoseDriftRow = @($mchoseDriftCov.Rows | Where-Object { $_.Name -eq 'MCHOSE HUB' } | Select-Object -First 1)
Assert ($mchoseDriftRow.Count -eq 1 -and $mchoseDriftRow[0].Status -eq '官网包已变更（待复核）' -and $mchoseDriftCov.Summary.SourceFailed -eq 0) 'ReferenceOnly VerifiedPackageRelease CDN drift is reported as pending review instead of SourceFailed'

# v3.25 regressions: Pavise 3.4 branch, GitHub CLI/DeepSeek WingetId mapping, GUI 3-way parallel prefetch, and revocation fallback
$pavise34 = Invoke-USDirectUpdate -Item ([pscustomobject]@{Name='Pavise Auto'; Id='domestic:Pavise Auto'; Action='自动安装'; CurrentVersion='3.3.2.2'; AvailableVersion='3.4.0.1'}) -VerifyOnly -UserAuthorized
Assert ($pavise34.Msg -notmatch '不属于已验证的界面分支') 'Pavise native updater accepts verified 3.4.x branch'

$ghCliDb = $db.Apps | Where-Object { $_.Name -eq 'GitHub CLI' } | Select-Object -First 1
$dsHarnessDb = $db.Apps | Where-Object { $_.Name -eq 'DeepSeek Harness' } | Select-Object -First 1
Assert ($ghCliDb.WingetId -eq 'GitHub.cli' -and $dsHarnessDb.WingetId -eq 'DeepSeek.DeepSeekHarnessDesktop') 'GitHub CLI and DeepSeek Harness map their WingetIds so matched updates become selectable'

Assert ($guiTxt -match '\$prefetchPool\s*=\s*New-UpdateScanRunspacePool\s+-MaxParallel\s+3') 'GUI prefetches direct installers in parallel while keeping installations serial'

$vbsPath = Join-Path $root 'Run-DailyScan.vbs'
$regTaskSrc = Get-Content -LiteralPath (Join-Path $root 'Register-DailyTask.ps1') -Raw -Encoding UTF8
Assert ((Test-Path -LiteralPath $vbsPath) -and ($regTaskSrc -match 'wscript\.exe') -and ($regTaskSrc -match 'Run-DailyScan\.vbs')) 'Daily task uses zero-flash wscript Run-DailyScan.vbs launcher'

# v3.27 regressions: 3-segment official prefix match (WeChat 4.2.2 vs 4.2.2.8), Windows Terminal official GitHub feed, and GUI catalog opt-in toggle
$wcMerged = @(Get-USMergedUpdates -WingetList @(
    [pscustomobject]@{Name='微信'; Id='Tencent.WeChat.Universal'; CurrentVersion='4.2.1.11'; AvailableVersion='4.2.2.8'; Source='winget'}
) -DomesticList @(
    [pscustomobject]@{Name='微信'; Id='Tencent.WeChat.Universal'; WingetId='Tencent.WeChat.Universal'; CurrentVersion='4.2.1.11'; AvailableVersion='4.2.2'; Source='官方'; ManualOnly=$false}
) -PublisherVersions @{'微信'='4.2.2'})
Assert ($wcMerged.Count -eq 1 -and $wcMerged[0].Action -eq '自动升级' -and $wcMerged[0].InstallVersion -eq '4.2.2.8') '3-segment official version prefix-matches 4-segment WinGet build (WeChat)'

$wtDb = $db.Apps | Where-Object { $_.Name -eq 'Windows Terminal' } | Select-Object -First 1
Assert (($wtDb.Match -contains 'Windows 终端') -and $wtDb.WingetId -eq 'Microsoft.WindowsTerminal' -and $wtDb.Api.Url -like 'https://github.com/microsoft/terminal/*') 'Windows Terminal matches localized name and uses official GitHub Releases source'

Assert ($guiTxt -match '\$chkAllowCatalog' -and $guiTxt -match 'AllowCatalogSelect') 'GUI exposes AllowCatalogSelect opt-in toggle for WinGet catalog updates'

Write-Output ('ALL_TESTS_PASSED '+$script:passed)
Write-Output ('FIXTURES '+$work)
