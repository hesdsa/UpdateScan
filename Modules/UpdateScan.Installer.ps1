#Requires -Version 5.1
# UpdateScan 子模块 2/4：官方安装包解析、断点续传下载、签名/SHA256 校验、静默/原厂更新回验与覆盖率审计
# ================ 直连安装包：把「手动更新」变成一键完成 ================
# 背景：winget 的 upgrade 清单认不出 WPS / 迅雷 / ToDesk 这类用自家安装器装的软件
# （它们在 ARP 里的真实 ID 是 ARP\User\X64\Kingsoft Office 之类，不是 winget 包），
# 于是这些更新只能「发现」不能「安装」。但只要拿到官方安装包，静默安装是完全可行的。
# 这一段就是补上「拿包 + 装 + 回验」这三步，不依赖 winget 的已安装识别。

function Get-USInstallerCacheFile {
    $dir = Join-Path $env:USERPROFILE 'UpdateScan'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir 'installer-cache.json')
}

function Get-USInstallerManifest {
    <# 从 winget 清单里取「安装包直链 + 安装器类型 + 版本」，用于绕开 winget 的已安装识别。
       winget 1.29 不支持 --format json，只能解析文本：URL 用语言无关的正则抓，
       版本/类型按「冒号后只剩版本号或类型词」的形态匹配，避免依赖中英文标签。
       结果缓存 7 天（清单变动不频繁，避免每次扫描都重启几十次 winget）。 #>
    param([string]$Id, [int]$TimeoutSec = 25, [int]$CacheDays = 1, [switch]$Force, [string]$TargetVersion)

    if ([string]::IsNullOrWhiteSpace($Id)) { return $null }
    $cacheFile = Get-USInstallerCacheFile

    # 读缓存
    $cache = @{}
    if (Test-Path $cacheFile) {
        try {
            $o = Get-Content -LiteralPath $cacheFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $o.PSObject.Properties) { $cache[$p.Name] = $p.Value }
        } catch { }
    }
    $cacheKey = if ($TargetVersion) { "$Id@$TargetVersion" } else { $Id }
    if ($cache.ContainsKey($cacheKey)) {
        $c = $cache[$cacheKey]
        $at = $null
        try { $at = [datetime]$c.At } catch { $at = $null }
        $fresh = ($at -and ((Get-Date) - $at).TotalDays -lt $CacheDays)
        if ($fresh -and -not $Force -and $c.Url -and $c.SchemaVersion -eq 2) {
            return [pscustomobject]@{
                Id = $Id; Version = [string]$c.Version; Type = [string]$c.Type
                Url = [string]$c.Url; Sha256 = [string]$c.Sha256; FromCache = $true
            }
        }
    }

    $ver = ''; $type = ''; $url = ''; $sha = ''; $allUrls = @()
    $savedEnc = $null
    try {
        # winget 输出 UTF-8，但 PowerShell 默认按控制台代码页解码，中文标签会变成乱码；
        # 这里临时切到 UTF-8 解码以保证「安装程序类型」等字段可读，finally 里还原。
        $savedEnc = [Console]::OutputEncoding
        try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
        $showArgs = @('show', '--id', $Id, '--exact', '--source', 'winget', '--accept-source-agreements')
        if ($TargetVersion) { $showArgs += @('--version', $TargetVersion) }
        $r = Invoke-WingetWithTimeout -Arguments $showArgs -TimeoutSec $TimeoutSec
        if (-not $r.TimedOut) {
            foreach ($line in @($r.Output)) {
                $s = ([string]$line).Trim()
                if ([string]::IsNullOrWhiteSpace($s)) { continue }
                if ($s -match '(?i)^(安装程序\s*(URL|网址)|Installer\s*(URL|Url|网址))\s*[:：]') {
                    foreach ($m in [regex]::Matches($s, '(?i)https?://[^\s"'',]+\.(?:exe|msi|zip)(?:\?[^\s"'',]*)?')) {
                        $allUrls += $m.Value
                    }
                }
                if ($s -match '(?i)(?:SHA256|SHA-256)\s*[:：]\s*([a-f0-9]{64})') { $sha=$Matches[1] }
                if (-not $type -and $s -match '[:：]\s*(exe|msi|inno|nullsoft|wix|burn|zip|portable|msix|appx)\s*$') {
                    $type = $Matches[1].ToLowerInvariant()
                }
                if (-not $ver -and $s -match '^(?:版本|Version)\s*[:：]\s*(\S+)\s*$') { $ver = $Matches[1] }
            }
        }
    } finally {
        if ($savedEnc) { try { [Console]::OutputEncoding = $savedEnc } catch { } }
    }

    # Multiple installer URLs can describe different architectures and hashes.
    if ($allUrls.Count -eq 1) { $url = $allUrls[0] }
    $obj = [pscustomobject]@{ Id = $Id; Version = $ver; Type = $type; Url = $url; Sha256 = $sha; FromCache = $false }

    # 写缓存（含「查不到」的空结果，避免每次都重试同一个包）
    try {
        $cache[$cacheKey] = [pscustomobject]@{ SchemaVersion = 2; Version = $ver; Type = $type; Url = $url; Sha256 = $sha; At = (Get-Date).ToString('s') }
        $out = [pscustomobject]@{}
        foreach ($k in @($cache.Keys)) { $out | Add-Member -NotePropertyName ([string]$k) -NotePropertyValue $cache[$k] -Force }
        $out | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cacheFile -Encoding UTF8
    } catch { }

    return $obj
}

function Test-USIsElevated {
    <# 当前进程是否管理员。MSI 全机安装没权限会白下载一百多 MB 再报 1603，先判掉。#>
    try {
        return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Get-USEdgeInstallerUrl {
    <# 从 Edge 官方更新 API 取 Windows x64 的 MSI 直链。
       这条数据源和「查最新版本」用的是同一个 API，等于版本与安装包天然一致，
       不需要猜文件名，也不会出现「知道有新版却下不到对应安装包」。
       注意 API 里 Releases 是「每个平台/架构一条」，必须先按 Platform+Architecture 过滤。 #>
    param([string]$Version)
    try {
        $j = Invoke-RestMethod -Uri 'https://edgeupdates.microsoft.com/api/products?view=enterprise' -TimeoutSec 30 -UserAgent 'Mozilla/5.0 UpdateScan'
        $stable = @($j | Where-Object { $_.Product -eq 'Stable' })[0]
        if (-not $stable) { return $null }
        $win = @($stable.Releases | Where-Object { $_.Platform -eq 'Windows' -and $_.Architecture -eq 'x64' })
        if ($win.Count -eq 0) { return $null }
        $pick = $null
        if (-not [string]::IsNullOrWhiteSpace($Version)) {
            $pick = @($win | Where-Object { [string]$_.ProductVersion -eq $Version })[0]
        }
        if (-not $pick) {
            $pick = @($win | Sort-Object { try { [version]$_.ProductVersion } catch { [version]'0.0' } } -Descending)[0]
        }
        if (-not $pick) { return $null }
        $msi = @($pick.Artifacts | Where-Object { $_.ArtifactName -eq 'msi' })[0]
        if ($msi -and $msi.Location) { return [string]$msi.Location }
    } catch { }
    return $null
}

function Get-USInstallerUrlKey {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    try {
        $uri = [uri]$Url
        if ($uri.Scheme -ine 'https') { return ([string]$Url).Trim() }
        $key = $uri.GetLeftPart([UriPartial]::Path)
        if ($uri.Query) { $key += $uri.Query }
        return $key.TrimEnd('/')
    } catch {
        return ([string]$Url).Trim()
    }
}

function Test-USInstallerUrlExcluded {
    param([string]$Url, [string[]]$ExcludeUrls = @())
    $key = Get-USInstallerUrlKey -Url $Url
    if ([string]::IsNullOrWhiteSpace($key)) { return $false }
    foreach ($excludedUrl in @($ExcludeUrls)) {
        if ($key -eq (Get-USInstallerUrlKey -Url ([string]$excludedUrl))) { return $true }
    }
    return $false
}

function Resolve-USGitHubReleaseAsset {
    <# 失效的 GitHub 直链只在同一官方仓库、同一 tag 内换文件。
       只接受当前架构的 Windows exe setup，且资产名必须包含精确目标版本；
       必须唯一匹配。网页里的其他链接和 portable/blockmap 一律不执行。 #>
    param([string]$FailedUrl, [string]$TargetVersion)

    if ([string]::IsNullOrWhiteSpace($FailedUrl) -or [string]::IsNullOrWhiteSpace($TargetVersion)) { return $null }
    $match = [regex]::Match(
        $FailedUrl,
        '^https://github\.com/(?<owner>[A-Za-z0-9_.-]+)/(?<repo>[A-Za-z0-9_.-]+)/releases/download/(?<tag>[^/?#]+)/[^/?#]+(?:[?#].*)?$',
        [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $match.Success) { return $null }

    $owner = [string]$match.Groups['owner'].Value
    $repo = [string]$match.Groups['repo'].Value
    $tag = [uri]::UnescapeDataString([string]$match.Groups['tag'].Value)
    $targetKey = (([string]$TargetVersion).Trim() -replace '^[vV]', '')
    $tagKey = ($tag.Trim() -replace '^[vV]', '')
    if ([string]::IsNullOrWhiteSpace($targetKey) -or $tagKey -cne $targetKey) { return $null }

    $archPattern = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') {
        '(?i)(?:^|[-_.])(?:arm64|aarch64)(?:[-_.]|$)'
    } else {
        '(?i)(?:^|[-_.])(?:x64|amd64)(?:[-_.]|$)'
    }
    $targetPattern = '(?i)(?:^|[-_.])v?' + [regex]::Escape($targetKey) + '(?:[-_.]|$)'
    $assetPage = 'https://github.com/{0}/{1}/releases/expanded_assets/{2}' -f
        $owner, $repo, [uri]::EscapeDataString($tag)
    $content = Invoke-UpdateScanWeb -Url $assetPage -TimeoutSec 20
    if ([string]::IsNullOrWhiteSpace($content)) { return $null }

    $hrefPattern = ('(?i)href\s*=\s*["'']/{0}/{1}/releases/download/{2}/(?<asset>[A-Za-z0-9._-]+)["'']' -f
        [regex]::Escape($owner), [regex]::Escape($repo), [regex]::Escape([uri]::EscapeDataString($tag)))
    $urls = @()
    foreach ($assetMatch in [regex]::Matches($content, $hrefPattern)) {
        $assetName = [Net.WebUtility]::HtmlDecode([string]$assetMatch.Groups['asset'].Value)
        if ($assetName -notmatch '(?i)(?:^|[-_.])(?:win|windows)(?:[-_.]|$)') { continue }
        if ($assetName -notmatch $archPattern) { continue }
        if ($assetName -notmatch $targetPattern) { continue }
        if ($assetName -notmatch '(?i)(?:^|[-_.])(?:setup|installer)(?:[-_.][A-Za-z0-9._-]+)?\.exe$') { continue }
        $candidate = 'https://github.com/{0}/{1}/releases/download/{2}/{3}' -f
            $owner, $repo, [uri]::EscapeDataString($tag), $assetName
        if (-not (Test-USInstallerUrlExcluded -Url $candidate -ExcludeUrls @($FailedUrl))) {
            $urls += $candidate
        }
    }
    $uniqueUrls = @($urls | Sort-Object -Unique)
    if ($uniqueUrls.Count -eq 1) { return [string]$uniqueUrls[0] }
    return $null
}

function Get-USExecutableArchitecture {
    param([string]$Path)
    if (-not $Path) { return }
    try {
        $reader = [IO.BinaryReader]::new([IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite'))
        try {
            if ($reader.ReadUInt16() -ne 0x5A4D) { return }
            $reader.BaseStream.Position = 60
            $reader.BaseStream.Position = $reader.ReadUInt32()
            if ($reader.ReadUInt32() -ne 0x00004550) { return }
            switch ($reader.ReadUInt16()) {
                0x014c { 'x86' }
                0x8664 { 'x64' }
                0xaa64 { 'arm64' }
            }
        } finally { $reader.Dispose() }
    } catch { }
}

function Get-USRegisteredInstallerExecutable {
    param($Definition)
    $nameKeys = @(foreach ($name in @($Definition.Name) + @($Definition.Match)) { Get-USUpdateNameKey $name })
    $registryKey = [string]$Definition.Installer.VerifyRegistryKey
    $executables = @(Get-USInstalledSoftware -NoStoreApps -NoPortable | Where-Object {
        (Get-USUpdateNameKey ([string]$_.DisplayName)) -in $nameKeys -and
        (-not $registryKey -or $_.PSChildName -eq $registryKey)
    } | ForEach-Object {
        $directory = Resolve-USInstallDirectoryFromItem -Item $_
        $candidate = if ($directory) { Join-Path $directory $Definition.Installer.MatchExeArchitecture }
        if ($candidate -and [IO.File]::Exists($candidate)) { $candidate }
        else { Resolve-AppLaunchPath -Item $_ }
    } | Where-Object {
        [IO.Path]::GetFileName($_) -eq $Definition.Installer.MatchExeArchitecture
    } | Sort-Object -Unique)
    if ($executables.Count -eq 1) { return $executables[0] }
}

function Get-USRegisteredInstallerIdentity {
    param($Definition)
    $expectedKey = [string]$Definition.Installer.VerifyRegistryKey
    $exeName = [string]$Definition.Installer.MatchExeArchitecture
    if (-not $expectedKey -or -not $exeName -or [IO.Path]::GetFileName($exeName) -ne $exeName) { return }
    $entries = @(Get-USInstalledSoftware -NoStoreApps -NoPortable | Where-Object {
        $_.PSChildName -eq $expectedKey -and
        (Get-USUpdateNameKey ([string]$_.DisplayName)) -eq (Get-USUpdateNameKey ([string]$Definition.Name))
    })
    if ($entries.Count -ne 1 -or -not $entries[0].PSPath) { return }
    $directory = Resolve-USInstallDirectoryFromItem -Item $entries[0]
    if (-not $directory) { return }
    $exe = Join-Path $directory $exeName
    $arch = Get-USExecutableArchitecture -Path $exe
    if (-not $arch) { return }
    [pscustomobject]@{
        Name=[string]$Definition.Name; RegistryPath=[string]$entries[0].PSPath; Directory=$directory
        Executable=$exe; Architecture=$arch; Scope=(Get-USInstallScopeFromItem -Item $entries[0])
    }
}

function Get-USRegisteredInstallerVersion {
    param($Identity, [string]$Target, [string]$SignerName)
    $entry = Get-ItemProperty -LiteralPath $Identity.RegistryPath -ErrorAction SilentlyContinue
    if (-not $entry -or (Get-USUpdateNameKey ([string]$entry.DisplayName)) -ne (Get-USUpdateNameKey ([string]$Identity.Name)) -or
        (Compare-Version -A $entry.DisplayVersion -B $Target) -notin @(0,1) -or
        (Resolve-USInstallDirectoryFromItem -Item $entry) -ne $Identity.Directory) { return }
    $exe = Get-Item -LiteralPath $Identity.Executable -ErrorAction SilentlyContinue
    if (-not $exe -or $exe.VersionInfo.ProductName -ne $Identity.Name -or
        (Compare-Version -A $exe.VersionInfo.FileVersion -B $entry.DisplayVersion) -ne 0 -or
        (Get-USExecutableArchitecture -Path $Identity.Executable) -ne $Identity.Architecture) { return }
    $signature = Test-USInstallerPackage -Path $Identity.Executable
    if ($signature.Ok -and $signature.SignerName -eq $SignerName) { return [string]$entry.DisplayVersion }
}

function Resolve-USInstallerSpec {
    <# 给一条更新项解析出「能直接下载并静默安装的官方安装包」。优先级：
       ① 版本库里显式配置的 Installer（Url 或 UrlTemplate，最精确，可跟随版本变化）；
       ② winget 清单里的安装包直链 —— 但仅当目录版本不低于目标版本，
          否则就是把用户降到旧版（实测 ToDesk 目录 4.7.4.3 < 本机 4.8.7.5）。
       解析不到返回 $null，调用方据此退回「打开官网 / 启动软件」。 #>
    param(
        [object]$Item,
        [string]$DbPath,
        [switch]$ForceManifest,
        [switch]$RequireExactVersion,
        [string[]]$ExcludeUrls = @()
    )

    if (-not $Item) { return $null }
    $target = [string]$Item.AvailableVersion
    if ([string]::IsNullOrWhiteSpace($target)) { return $null }
    if ([string]::IsNullOrWhiteSpace($DbPath)) { $DbPath = Join-Path $script:USSharedRoot 'appdb.json' }

    # ① 版本库显式配置
    try {
        if (Test-Path $DbPath) {
            $db = Get-Content -LiteralPath $DbPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $key = Get-USUpdateNameKey ([string]$Item.Name)
            foreach ($a in @($db.Apps)) {
                if (-not $a.Installer) { continue }
                $hitName = ((Get-USUpdateNameKey ([string]$a.Name)) -eq $key)
                if (-not $hitName) {
                    foreach ($alias in @($a.Match)) {
                        if ((Get-USUpdateNameKey ([string]$alias)) -eq $key) { $hitName = $true; break }
                    }
                }
                if (-not $hitName) { continue }
                if ($a.Installer.Kind -eq 'GitHubReleaseInstaller') {
                    $versionPattern = if ($a.Installer.VersionPattern) { $a.Installer.VersionPattern } else { '^\d+(?:\.\d+)+$' }
                    if ($target -notmatch $versionPattern -or
                        $a.Api.Url -notmatch '^https://api\.github\.com/repos/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/releases/latest$') { return $null }
                    $repository = $Matches[1]
                    $path = Get-USRegisteredInstallerExecutable -Definition $a
                    $arch = Get-USExecutableArchitecture -Path $path
                    if (-not $arch) { return $null }
                    $fileName = [string]$a.Installer.Files.$arch
                    $numericVersion = ($target -replace '\.windows\.1$', '').Replace('.windows.', '.')
                    $fileName = $fileName.Replace('{numericVersion}', $numericVersion).Replace('{version}', $target)
                    if ($fileName -notmatch '^[A-Za-z0-9._-]+\.exe$') { return $null }
                    $release = Invoke-UpdateScanWeb -Url $a.Api.Url | ConvertFrom-Json
                    if ($release.draft -or $release.prerelease -or $release.tag_name -cnotin @($target,"v$target")) { return $null }
                    $expectedUrl = "https://github.com/$repository/releases/download/$($release.tag_name)/$fileName"
                    $assets = @($release.assets | Where-Object { $_.name -ceq $fileName -and $_.browser_download_url -ceq $expectedUrl })
                    if ($assets.Count -ne 1 -or $assets[0].digest -notmatch '^sha256:([0-9a-fA-F]{64})$') { return $null }
                    $sha256 = $Matches[1]
                    if (Test-USInstallerUrlExcluded -Url $expectedUrl -ExcludeUrls $ExcludeUrls) { return $null }
                    return [pscustomobject]@{
                        Url=$expectedUrl; Type=[string]$a.Installer.Type; Args=[string]$a.Installer.Args; Version=$target
                        Origin='发布方 GitHub 安装包'; Sha256=$sha256; ExactFileVersion=$true
                        VerifyRegistryKey=[string]$a.Installer.VerifyRegistryKey
                        InstalledDirectory=(Resolve-USPhysicalDirectory -Path (Split-Path -Parent $path))
                    }
                }
                if ($a.Installer.Kind -eq 'PublisherJsonInstaller') {
                    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
                    if ($target -notmatch '^\d+(?:\.\d+)+$' -or $arch -ne $a.Installer.Arch) { return $null }
                    $metadata = Invoke-UpdateScanWeb -Url $a.Api.Url | ConvertFrom-Json
                    $expectedUrl = ([string]$a.Installer.UrlTemplate).Replace('{version}', $target)
                    if ([string]$metadata.data.version -ne $target -or $metadata.data.downloadPath -cne $expectedUrl -or
                        -not $a.Installer.SignerName -or (Test-USInstallerUrlExcluded -Url $expectedUrl -ExcludeUrls $ExcludeUrls)) { return $null }
                    $reviewedHash = if ($a.Installer.ReviewedRelease.Version -eq $target -and
                        $a.Installer.ReviewedRelease.Sha256 -match '^[0-9a-fA-F]{64}$') { [string]$a.Installer.ReviewedRelease.Sha256 }
                    return [pscustomobject]@{
                        Url=$expectedUrl; Type=[string]$a.Installer.Type; Args=[string]$a.Installer.Args; Version=$target
                        Origin='发布方官方安装包'; SignerName=[string]$a.Installer.SignerName; ExactFileVersion=$true; Sha256=$reviewedHash
                        PreserveElectronLocation=[bool]$a.Installer.PreserveElectronLocation; AppName=[string]$a.Name
                    }
                }
                if ($a.Installer.Kind -eq 'ElectronFeed') {
                    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
                    if (($a.Installer.Arch -and $arch -ne $a.Installer.Arch) -or
                        $arch -notin @('AMD64','ARM64') -or $target -notmatch '^\d+(\.\d+)+$') { return $null }
                    $feed = Invoke-UpdateScanWeb -Url $a.Api.Url
                    if ((Resolve-AppDbVersion -Api $a.Api -Content $feed) -ne $target) { return $null }
                    $assetArch = if ($arch -eq 'ARM64') { 'arm64' } else { 'x64' }
                    $fileName = $a.Installer.File.Replace('{version}', $target).Replace('{arch}', $assetArch)
                    $packageUrl = $a.Installer.Base.Replace('{version}', $target) + $fileName
                    $pathField = [regex]::Match($feed,'(?m)^path:[ \t]+(\S+)\s*$').Groups[1].Value
                    if ($pathField -cin @($fileName,$packageUrl)) {
                        $digest = [regex]::Match($feed,'(?m)^sha512:[ \t]+([A-Za-z0-9+/]{86,}={0,2})\s*$').Groups[1].Value
                    } else {
                        $pattern = '(?m)^[ \t]+-[ \t]+url:[ \t]+(?:' + [regex]::Escape($packageUrl) + '|' +
                            [regex]::Escape($fileName) + ')[ \t]*\r?\n[ \t]+sha512:[ \t]+([A-Za-z0-9+/]{86,}={0,2})[ \t]*\r?$'
                        $digest = [regex]::Match($feed, $pattern).Groups[1].Value
                    }
                    if (-not $digest -or (Test-USInstallerUrlExcluded -Url $packageUrl -ExcludeUrls $ExcludeUrls)) { return $null }
                    $reviewedHash = if ($a.Installer.ReviewedRelease.Version -eq $target) { $a.Installer.ReviewedRelease.Sha256 }
                    if (-not $reviewedHash -and $packageUrl -match '^https://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/([^/?#]+)$') {
                        try {
                            $ghTagUrl = ('https://api.github.com/repos/{0}/{1}/releases/tags/{2}' -f $Matches[1], $Matches[2], $Matches[3])
                            $ghAssetName = $Matches[4]
                            $ghJson = Invoke-UpdateScanWeb -Url $ghTagUrl -Headers @{ 'Accept' = 'application/vnd.github+json' } -TimeoutSec 10
                            if ($ghJson) {
                                $ghRel = $ghJson | ConvertFrom-Json
                                $ghAsset = @($ghRel.assets | Where-Object { [string]$_.name -eq $ghAssetName } | Select-Object -First 1)
                                if ($ghAsset.Count -gt 0 -and [string]$ghAsset[0].digest -match '^sha256:([0-9a-fA-F]{64})$') {
                                    $reviewedHash = $Matches[1].ToUpperInvariant()
                                }
                            }
                        } catch { }
                    }
                    return [pscustomobject]@{
                        Url=$packageUrl; Version=$target; Type='nullsoft'; Args='--updated /S'
                        Origin='发布方更新清单'; AppName=[string]$a.Name
                        Sha512=[BitConverter]::ToString([Convert]::FromBase64String($digest)).Replace('-','')
                        Sha256=$reviewedHash
                    }
                }

                # Edge 这类「版本和安装包由官方 API 同时给出」的软件，直接问 API 要 MSI 直链
                if ([string]$a.Installer.Kind -eq 'EdgeApi') {
                    $eu = Get-USEdgeInstallerUrl -Version $target
                    if (-not [string]::IsNullOrWhiteSpace($eu) -and
                        -not (Test-USInstallerUrlExcluded -Url $eu -ExcludeUrls $ExcludeUrls)) {
                        return [pscustomobject]@{
                            Url = $eu; Type = 'msi'; Args = '/qn /norestart'
                            Version = $target; Origin = 'Edge 官方更新接口'
                        }
                    }
                }

                $identity = $null
                if ($a.Installer.VerifyRegisteredExecutable) {
                    $identity = Get-USRegisteredInstallerIdentity -Definition $a
                    if (-not $identity -or -not $a.Installer.SignerName) { return $null }
                }
                $u = [string]$a.Installer.Url
                if ([string]::IsNullOrWhiteSpace($u) -and $a.Installer.UrlTemplate) {
                    $build = ($target -split '\.')[-1]
                    # 有些厂商的下载文件名固定四段（ToDesk 的 ToDesk_5.3.1.0.exe），
                    # 版本号只有三段时直接拼会拼错，这里单独提供 {version4} 补零到四段。
                    $seg = @($target -split '\.')
                    while ($seg.Count -lt 4) { $seg += '0' }
                    $ver4 = ($seg -join '.')
                    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') { 'arm64' } else { 'x64' }
                    if ($a.Installer.MatchExeArchitecture) {
                        $arch = if ($identity) { $identity.Architecture }
                            else { Get-USExecutableArchitecture -Path (Get-USRegisteredInstallerExecutable -Definition $a) }
                        $architectures = if ($a.Installer.Architectures) { $a.Installer.Architectures } else { 'x86','x64' }
                        if ($arch -notin $architectures) { return $null }
                    } elseif ([string]$a.Installer.UrlTemplate -like '*{arch}*' -and -not [Environment]::Is64BitOperatingSystem) {
                        continue
                    }
                    $u = ([string]$a.Installer.UrlTemplate).Replace('{version4}', $ver4).Replace('{version}', $target).Replace('{build}', $build).Replace('{arch}', $arch)
                }
                # 网易 UU 这类下载地址带时效性签名 token，无法在版本库里写死；
                # 改为「安装时实时抓取网关页面，用正则抽出当前有效直链」后返回。
                if ([string]::IsNullOrWhiteSpace($u) -and $a.Installer.LinkPage -and $a.Installer.LinkRegex) {
                    $linkPattern = [string]$a.Installer.LinkRegex
                    if ($linkPattern.Contains('{version}')) {
                        if ($target -notmatch '^\d+(?:\.\d+)+$') { return $null }
                        $linkPattern = $linkPattern.Replace('{version}', [regex]::Escape($target))
                    }
                    if ($linkPattern.Contains('{arch}')) {
                        if (-not $identity -or $identity.Architecture -notin $a.Installer.Architectures) { return $null }
                        $linkPattern = $linkPattern.Replace('{arch}', [regex]::Escape($identity.Architecture))
                    }
                    $pg = Invoke-UpdateScanWeb -Url ([string]$a.Installer.LinkPage)
                    if (-not [string]::IsNullOrWhiteSpace($pg)) {
                        $lm = [regex]::Match($pg.Replace('\u002F','/'), $linkPattern)
                        if ($lm.Success -and $lm.Groups.Count -gt 1 -and -not [string]::IsNullOrWhiteSpace($lm.Groups[1].Value)) {
                            $u = $lm.Groups[1].Value
                        }
                    }
                }
                if (-not [string]::IsNullOrWhiteSpace($u) -and
                    (Test-USInstallerUrlExcluded -Url $u -ExcludeUrls $ExcludeUrls)) {
                    $u = Resolve-USGitHubReleaseAsset -FailedUrl $u -TargetVersion $target
                }
                if (-not [string]::IsNullOrWhiteSpace($u) -and
                    -not (Test-USInstallerUrlExcluded -Url $u -ExcludeUrls $ExcludeUrls)) {
                    return [pscustomobject]@{
                        Url = $u; Type = [string]$a.Installer.Type; Args = [string]$a.Installer.Args
                        Version = $target; Origin = '发布方官方安装包'
                        Mode = [string]$a.Installer.Mode; SignerName = [string]$a.Installer.SignerName
                        VerifyRegistryKey = [string]$a.Installer.VerifyRegistryKey
                        VerifyIdentity = $identity; ExactFileVersion = [bool]$identity
                    }
                }
            }
        }
    } catch { }

    # ② winget 清单直链
    $wid = [string]$Item.WingetId
    if (-not [string]::IsNullOrWhiteSpace($wid) -and $wid -notlike 'domestic:*') {
        try {
            $manifestArgs = @{ Id = $wid; Force = $ForceManifest }
            if ($RequireExactVersion) { $manifestArgs.TargetVersion = $target }
            $m = Get-USInstallerManifest @manifestArgs
            if($m -and $m.FromCache -and -not $RequireExactVersion){
                $cachedComparison=Compare-Version -A ([string]$m.Version) -B $target
                if($null -ne $cachedComparison -and $cachedComparison -lt 0){$m=Get-USInstallerManifest -Id $wid -Force}
            }
            if ($m -and -not [string]::IsNullOrWhiteSpace($m.Url)) {
                $mv = [string]$m.Version
                if ($RequireExactVersion -and -not $mv) { return $null }
                if ([string]::IsNullOrWhiteSpace($mv)) { $mv = [string](Get-WingetCatalogVersion -Id $wid) }
                $c = $null
                if (-not [string]::IsNullOrWhiteSpace($mv)) { $c = Compare-Version -A $mv -B $target }
                $candidateUrl = [string]$m.Url
                $fromReleaseAssets = $false
                if (Test-USInstallerUrlExcluded -Url $candidateUrl -ExcludeUrls $ExcludeUrls) {
                    $candidateUrl = Resolve-USGitHubReleaseAsset -FailedUrl $candidateUrl -TargetVersion $target
                    if ($candidateUrl) {
                        $fromReleaseAssets = (Get-USInstallerUrlKey -Url $candidateUrl) -ne
                            (Get-USInstallerUrlKey -Url ([string]$m.Url))
                    }
                }
                if ([string]::IsNullOrWhiteSpace($candidateUrl) -or
                    (Test-USInstallerUrlExcluded -Url $candidateUrl -ExcludeUrls $ExcludeUrls)) {
                    $candidateUrl = $null
                }
                # 版本查不到时先信它（下载后还会用安装包自身的版本号再校验一次）
                $manifestHashMissing = -not $fromReleaseAssets -and -not $m.Sha256
                if ($candidateUrl -and $RequireExactVersion -and
                    ($null -eq $c -or $c -ne 0 -or $candidateUrl -notlike 'https://*' -or $manifestHashMissing)) {
                    return $null
                }
                if ($candidateUrl -and ($null -eq $c -or $c -ge 0)) {
                    $t = [string]$m.Type
                    if ([string]::IsNullOrWhiteSpace($t)) {
                        $t = if ($candidateUrl -match '\.msi(\?|$)') { 'msi' } else { 'exe' }
                    }
                    return [pscustomobject]@{
                        Url = [string]$candidateUrl; Type = $t; Args = ''
                        Version = $mv
                        Sha256 = $(if ($fromReleaseAssets) { '' } else { [string]$m.Sha256 })
                        Origin = $(if ($fromReleaseAssets) { 'GitHub 官方发布资产（同仓库同版本）' } else { 'winget 目录安装包' })
                    }
                }
            }
        } catch { }
    }

    return $null
}

function Invoke-USDownloadFile {
    param([string]$Url,[string]$OutFile,[int]$TimeoutSec=1800,[scriptblock]$OnProgress,[switch]$PublisherHashRequired,
        [string]$ExpectedSha256)
    $res=[pscustomobject]@{Ok=$false;Path=$OutFile;Bytes=0;Total=0;Error=''}
    $part=$OutFile+'.part'; $meta=$part+'.url'; $errFile=$part+'.log'; $p=$null
    try {
        $uri=[uri]$Url
        if($uri.Scheme -ne 'https'){throw '安装包必须使用 HTTPS 官方下载地址。'}
        $dir=Split-Path -Parent $OutFile
        if($dir){[void][IO.Directory]::CreateDirectory($dir)}
        if((Test-Path -LiteralPath $part) -and ((-not(Test-Path -LiteralPath $meta)) -or [IO.File]::ReadAllText($meta) -cne $Url)){
            Remove-Item -LiteralPath $part -Force
        }
        [IO.File]::WriteAllText($meta,$Url)
        $curl=Get-Command curl.exe -ErrorAction Stop
        $watch=[Diagnostics.Stopwatch]::StartNew()
        $useBestEffortRevocation = $false
        for($attempt=0;$attempt -lt 3;$attempt++){
            $remaining=[int]($TimeoutSec-$watch.Elapsed.TotalSeconds)
            if($remaining -le 0){throw '下载超过总时间限制；已保留断点，重试将继续下载。'}
            $args=@('--location','--fail','--silent','--show-error','--proto','=https','--proto-redir','=https',
                '--connect-timeout','15','--max-time',[string]$remaining,'--speed-time','45','--speed-limit','1024',
                '--user-agent',('Mozilla/5.0 UpdateScan/' + (Get-UpdateScanVersion)),
                '--referer',($uri.GetLeftPart([UriPartial]::Authority)+'/'),'--write-out','%{http_code}',
                '--output',$part,'--url',$Url)
            if ($useBestEffortRevocation) { $args += '--ssl-revoke-best-effort' }
            $resume = (Get-Item -LiteralPath $part -ErrorAction SilentlyContinue).Length -gt 0
            if ($resume) { $args += @('--continue-at','-') }
            $psi=New-Object Diagnostics.ProcessStartInfo
            $psi.FileName=$curl.Source
            $psi.Arguments = ConvertTo-USNativeArguments $args
            $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
            $psi.RedirectStandardError=$true; $psi.RedirectStandardOutput=$true
            $p=New-Object Diagnostics.Process; $p.StartInfo=$psi; [void]$p.Start()
            $errTask=$p.StandardError.ReadToEndAsync(); $outTask=$p.StandardOutput.ReadToEndAsync()
            while(-not $p.WaitForExit(500)){
                if($watch.Elapsed.TotalSeconds -ge $TimeoutSec){throw '下载超时；已保留断点。'}
                if($OnProgress){
                    $bytes = (Get-Item -LiteralPath $part -ErrorAction SilentlyContinue).Length
                    if ($bytes -and $bytes -ne $res.Bytes) {
                        $res.Bytes = $bytes
                        try { & $OnProgress $res.Bytes 0 } catch { }
                    }
                }
            }
            $p.WaitForExit(); $exitCode=$p.ExitCode; $errorText=$errTask.GetAwaiter().GetResult()
            $httpStatus = $outTask.GetAwaiter().GetResult().Trim()
            $p.Dispose(); $p=$null
            if ($exitCode -eq 22 -and $httpStatus -notmatch '^[1-5]\d\d$' -and $errorText -match '\b([45]\d\d)\b') {
                $httpStatus = $Matches[1]
            }
            $resumeRejected = $resume -and ($exitCode -in 33,36 -or $httpStatus -eq '416')
            if ($resumeRejected -and $ExpectedSha256 -match '^[a-f0-9]{64}$' -and
                (Get-USFileHash -LiteralPath $part -ErrorAction SilentlyContinue) -eq $ExpectedSha256) {
                # 上次已收完文件但没能完成改名。哈希一致就直接交给安装前校验。
                $exitCode = 0
            }
            if($exitCode -eq 0){
                $res.Bytes=(Get-Item -LiteralPath $part).Length; $res.Total=$res.Bytes
                if($res.Bytes -lt 512){throw '服务器返回的文件过小，未作为安装包使用。'}
                Move-Item -LiteralPath $part -Destination $OutFile -Force
                Remove-Item -LiteralPath $meta,$errFile -Force -ErrorAction SilentlyContinue
                $res.Ok=$true
                if($OnProgress){try{& $OnProgress $res.Bytes $res.Total}catch{}}
                return $res
            }
            [IO.File]::WriteAllText($errFile,$errorText)
            if ($httpStatus -in '401','403','404','410') {
                throw ('官方下载链接被拒绝或已失效：'+$errorText.Trim()+'；请刷新官方版本源或使用软件内更新。')
            }
            if ($attempt -lt 2 -and $resumeRejected) {
                Remove-Item -LiteralPath $part -Force -ErrorAction Stop
                $res.Bytes = 0
                continue
            }
            if ($attempt -lt 2 -and -not $useBestEffortRevocation -and
                $exitCode -in 35,60 -and $errorText -match 'CRYPT_E_REVOCATION_OFFLINE') {
                $useBestEffortRevocation = $true
                continue
            }
            # curl 35 也可能是证书或 TLS 配置错误。只把明确的连接重置视为临时故障。
            $connectionReset = $exitCode -eq 35 -and $errorText -match '(?i)connection (?:was )?reset|forcibly closed by the remote host|WSAECONNRESET|\b10054\b'
            $transient = $connectionReset -or $httpStatus -in '408','429','500','502','503','504' -or
                $exitCode -in 5,6,7,16,18,28,52,55,56,92,95,96
            if ($attempt -eq 2 -or -not $transient) {
                $partial = Get-Item -LiteralPath $part -ErrorAction SilentlyContinue
                $retryHint = if ($partial -and $partial.Length -gt 0) { '；已保留断点，可重试下载。' } else { '' }
                throw ('curl {0}：{1}{2}' -f $exitCode, $errorText.Trim(), $retryHint)
            }
            Start-Sleep -Milliseconds (500*($attempt+1))
        }
    }catch{$res.Error=$_.Exception.Message}
    finally{if($p){try{if(-not $p.HasExited){$p.Kill()}}catch{};$p.Dispose()}}
    return $res
}

function Test-USInstallerNeedsElevation {
    <# 读安装包内嵌清单里的 requestedExecutionLevel：requireAdministrator 就是必须提权。
       实测 WPS 12.2 / ToDesk 5.3 都是 requireAdministrator —— 不提权启动会直接抛
       「请求的操作需要提升」(Win32 740)，等于装了也白装。提前判掉比事后看 1603 清楚。 #>
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $false }
    if ($Path -match '\.msi$') { return $true }
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $len = [int][Math]::Min($fs.Length, 8MB)
            $buf = New-Object byte[] $len
            [void]$fs.Read($buf, 0, $len)
        } finally { $fs.Dispose() }
        $txt = [Text.Encoding]::ASCII.GetString($buf)
        return $txt.Contains('requireAdministrator')
    } catch { return $false }
}

function Get-USInstallerFramework {
    <# 识别安装包用的是哪套安装框架，用来决定静默参数——参数猜错的后果是安装器弹出界面干等。
       取头部 2MB + 尾部 4MB 扫描特征串：NSIS 的头在文件末尾（所以必须扫尾部），
       Inno 在头部带 "Inno Setup"，MSI 是 OLE 复合文档，7-Zip 自解压则带 7-Zip 标记。
       实测：ToDesk/WPS 是 NSIS（/S 有效）；迅雷 25.x 既无 NSIS 也无 Inno 标记，只有 7-Zip，
       属于自研引导器，/S 未必被识别，因此单独标出而不是假装知道。 #>
    param([string]$Path, [int]$ChunkBytes = 4MB)
    $r = [pscustomobject]@{ Framework = 'unknown'; Note = '' }
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $r }
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $len = $fs.Length
            $head = New-Object byte[] ([int][Math]::Min($len, 4MB))
            [void]$fs.Read($head, 0, $head.Length)
            $tailLen = [Math]::Min($len, $ChunkBytes)
            $tail = New-Object byte[] $tailLen
            [void]$fs.Seek(($len - $tailLen), [IO.SeekOrigin]::Begin)
            [void]$fs.Read($tail, 0, $tailLen)
        } finally { $fs.Dispose() }

        if ($head.Length -ge 8 -and $head[0] -eq 0xD0 -and $head[1] -eq 0xCF -and $head[2] -eq 0x11 -and $head[3] -eq 0xE0) {
            $r.Framework = 'msi'; return $r
        }
        $hs = [Text.Encoding]::ASCII.GetString($head)
        $ts = [Text.Encoding]::ASCII.GetString($tail)
        if ($ts.Contains('Nullsoft') -or $ts.Contains('NSIS') -or $hs.Contains('Nullsoft Install System')) {
            $r.Framework = 'nsis'; return $r
        }
        if ($hs.Contains('Inno Setup') -or $ts.Contains('Inno Setup')) {
            $r.Framework = 'inno'; return $r
        }
        if ($hs.Contains('WixBundle') -or $hs.Contains('burn.exe')) {
            $r.Framework = 'burn'; return $r
        }
        if ($hs.Contains('7-Zip') -or $ts.Contains('7-Zip')) {
            $r.Framework = '7zsfx'
            $r.Note = '7-Zip 自解压/自研引导器，静默参数无法确认'
            return $r
        }
    } catch { }
    return $r
}

function Get-USSilentArgs {
    <# 按安装器类型给静默参数：NSIS 用 /S、Inno 用 /VERYSILENT、MSI 用 msiexec /qn。
       版本库里配了 Args 时以配置为准（各家魔改安装器只能逐个记）。 #>
    param([string]$Type, [string]$Path, [string]$Override, [string]$Framework)
    if (-not [string]::IsNullOrWhiteSpace($Override)) { return $Override }
    # 判定优先级：包自身特征 > winget 声明的类型 > 扩展名。
    # winget 对国产安装器常只写 "exe"，等于没给信息；而包里的框架标记是硬证据。
    $fw = ([string]$Framework).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($fw) -or $fw -eq 'unknown') {
        $fw = ([string]$Type).ToLowerInvariant()
    }
    if ($Path -match '\.msi$' -or $fw -eq 'msi' -or $fw -eq 'wix') { return '/qn /norestart' }
    switch ($fw) {
        'nsis'     { return '/S' }
        'nullsoft' { return '/S' }
        'inno'     { return '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' }
        'burn'     { return '/quiet /norestart' }
        # NSIS 安装包可能同时带 7-Zip 压缩标记。包内出现 Nullsoft/NSIS 证据时，
        # 仍用 /S；只有纯 7-Zip 自解压且没有可靠静默参数时才拒绝自动执行。
        '7zsfx'    { return '' }
        default    { return '' }
    }
}

function Get-USMsiProductVersion {
    param([string]$Path)
    $installer = $database = $view = $record = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer -ErrorAction Stop
        $database = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, [object[]]@($Path, [int]0))
        $query = 'SELECT `Value` FROM `Property` WHERE `Property` = ''ProductVersion'''
        $view = $database.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $database, @($query))
        [void]$view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null)
        $record = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
        if ($record) {
            return [string]$record.GetType().InvokeMember('StringData', 'GetProperty', $null, $record, @(1))
        }
    } catch {
        return ''
    } finally {
        foreach ($object in @($record, $view, $database, $installer)) {
            if ($object) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($object) }
        }
    }
}

function Test-USInstallerPackage {
    <# 执行前的硬性校验：大小 + 数字签名。签名不是 Valid 一律不自动执行——
       静默安装意味着用户看不到任何界面，装错包的代价太大，宁可停下来报告。 #>
    param([string]$Path)
    $r = [pscustomobject]@{ Ok = $false; Length = 0; Signature = ''; Signer = ''; SignerName = ''; FileVersion = ''; Reason = '' }
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        $r.Reason = '安装包文件不存在'
        return $r
    }
    $fi = Get-Item -LiteralPath $Path
    $r.Length = $fi.Length
    if ($fi.Length -lt 512) {
        $r.Reason = ('文件仅 {0:N0} 字节，不是有效安装包' -f $fi.Length)
        return $r
    }
    $sigStatusMsg = ''
    $isSelfSigned = $false
    try {
        $sig = Get-AuthenticodeSignature -FilePath $Path
        $r.Signature = [string]$sig.Status
        $sigStatusMsg = [string]$sig.StatusMessage
        if ($sig.SignerCertificate) {
            $r.Signer = [string]$sig.SignerCertificate.Subject
            $r.SignerName = $sig.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
            if ($sig.SignerCertificate.Subject -and $sig.SignerCertificate.Issuer -and
                $sig.SignerCertificate.Subject -eq $sig.SignerCertificate.Issuer) {
                $isSelfSigned = $true
            }
        }
    } catch { $r.Signature = 'Unknown' }
    try { $r.FileVersion = [string]$fi.VersionInfo.FileVersion } catch { }
    if ($fi.Extension -eq '.msi') { $r.FileVersion = Get-USMsiProductVersion -Path $fi.FullName }

    if ($r.Signature -ne 'Valid') {
        if ($r.Signature -eq 'UnknownError' -and ($isSelfSigned -or $sigStatusMsg -match 'not trusted by the trust provider|不受信任')) {
            $r.Reason = '数字签名状态为「UnknownError」（开发者自签名/测试证书，不受系统信任链认可），出于安全考虑不自动执行；若确认信任可手动安装'
        } else {
            $r.Reason = ('数字签名状态为「{0}」，出于安全考虑不自动执行' -f $r.Signature)
        }
        return $r
    }
    $r.Ok = $true
    return $r
}

function Invoke-USSilentInstall {
    # 统一处理普通启动与 UAC 启动。安装结果仍由调用方回验版本。
    param([string]$Path, [string]$Arguments, [string]$Type, [int]$TimeoutSec = 1800,
        [switch]$AllowElevation, [switch]$Interactive, [switch]$RequireElevation)
    $r = [pscustomobject]@{
        Ok = $false
        ExitCode = -1
        TimedOut = $false
        Elevated = $false
        Note = ''
        ProcessTreeStopped = $null
        TerminationUnconfirmed = $false
        RemainingProcessIds = @()
    }
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        $r.Note = '安装包不存在'
        return $r
    }
    $isMsi = ($Path -match '\.msi$') -or ([string]$Type).ToLowerInvariant() -eq 'msi'
    $isAdmin = Test-USIsElevated
    $needsAdmin = $isMsi -or $RequireElevation -or (Test-USInstallerNeedsElevation -Path $Path)
    if ($needsAdmin -and -not $isAdmin -and -not $AllowElevation) {
        $r.Note = '安装包要求管理员权限（requireAdministrator），当前非管理员运行'
        return $r
    }
    $runElevated = ($needsAdmin -and -not $isAdmin -and [bool]$AllowElevation)
    $p = $null
    try {
        if ($isMsi) {
            $exe = Join-Path $env:SystemRoot 'System32\msiexec.exe'
            $argLine = ('/i "{0}" {1}' -f $Path, $Arguments)
        } else {
            $exe = $Path
            $argLine = $Arguments
        }
        $start = @{ FilePath = $exe; PassThru = $true; ErrorAction = 'Stop' }
        if ($argLine) { $start.ArgumentList = $argLine }
        if (-not $Interactive -and -not $runElevated) { $start.WindowStyle = 'Hidden' }
        if ($runElevated) { $start.Verb = 'RunAs' }
        try {
            $p = Start-Process @start
        } catch {
            if (-not $AllowElevation -or $isAdmin -or $runElevated -or
                $_.Exception.Message -notmatch '(?<!\d)740(?!\d)|要求提升|需要提升|requires elevation') { throw }
            # 部分安装器直到启动时才返回 Win32 740。
            [void]$start.Remove('WindowStyle')
            $start.Verb = 'RunAs'
            $p = Start-Process @start
            $runElevated = $true
        }
        $r.Elevated = $runElevated
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            $r.TimedOut = $true
            $r.TerminationUnconfirmed = $true
            $r.RemainingProcessIds = @($p.Id)
            $stop = Stop-USProcessTree -RootProcessId $p.Id
            $r.ProcessTreeStopped = [bool]$stop.Stopped
            $r.TerminationUnconfirmed = [bool]$stop.Unconfirmed
            $r.RemainingProcessIds = @($stop.RemainingProcessIds)
            $r.Note = if ($stop.Stopped) {
                ('安装超过 {0} 秒未结束，进程树已确认终止（可能弹出了界面在等确认）' -f $TimeoutSec)
            } else {
                ('安装超过 {0} 秒未结束，进程树终止未确认；仍在运行的 PID: {1}' -f
                    $TimeoutSec, ((@($stop.RemainingProcessIds) -join ',')))
            }
            return $r
        }
        try {
            $exitCode = $p.ExitCode
            if ($null -ne $exitCode) { $r.ExitCode = [int]$exitCode }
        } catch { }
        $r.Ok = $r.ExitCode -in 0, 3010, 1641
        if ($r.Elevated) { $r.Note = '已通过 UAC 提权执行' }
        if (-not $r.Ok) {
            $map = @{
                1602 = '安装被取消'; 1603 = 'Windows Installer 报告严重错误，请查看 Windows Installer 事件'
                1618 = '另一个安装正在进行中'; 1619 = '安装包无法打开'
                1625 = '被系统策略禁止安装'; 1638 = '已安装更高版本'
                1642 = '安装程序无法继续'; 1925 = '权限不足：需要以管理员身份运行'
            }
            if ($map.ContainsKey([int]$r.ExitCode)) { $r.Note = $map[[int]$r.ExitCode] }
            elseif ($r.ExitCode -eq -1) {
                $r.Note = if ($null -eq $exitCode) { '未读取到安装器退出码，等待安装后回验' }
                    else { '0xFFFFFFFF，未提供具体原因。请核对安全软件的安装拦截记录' }
            }
        }
        return $r
    } catch {
        $r.Note = $_.Exception.Message
        if ($r.Note -match '(?<!\d)740(?!\d)|要求提升|需要提升|requires elevation') {
            $r.Note = '安装包要求管理员权限，需要以管理员身份运行（或允许 UAC 提权）'
        }
        return $r
    } finally {
        if ($p) { try { $p.Dispose() } catch { } }
    }
}

function Get-USInstalledVersionByName {
    <# 只按名称读注册表版本（4 个视图），用于安装后回验。
       比全量 Get-USInstalledSoftware 快一个数量级，安装回验要循环调用。#>
    param([string]$Name, [string]$RegistryKey)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $null }
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $target = Get-USUpdateNameKey $Name
    $exact = ''; $loose = ''
    foreach ($p in $paths) {
        foreach ($e in @(Get-ItemProperty -Path $p -ErrorAction SilentlyContinue)) {
            $dn = [string]$e.DisplayName
            if ([string]::IsNullOrWhiteSpace($dn)) { continue }
            $v = [string]$e.DisplayVersion
            if ([string]::IsNullOrWhiteSpace($v)) { continue }
            if ($RegistryKey -and $e.PSChildName -ne $RegistryKey) { continue }
            $nk = Get-USUpdateNameKey $dn
            if ($RegistryKey -or $nk -ceq $target) {
                if ([string]::IsNullOrWhiteSpace($exact)) { $exact = $v }
                else {
                    $c = Compare-Version -A $v -B $exact
                    if ($null -ne $c -and $c -gt 0) { $exact = $v }
                }
            } elseif ([string]::IsNullOrWhiteSpace($loose) -and ($nk.StartsWith($target) -or $target.StartsWith($nk))) {
                $loose = $v
            }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($exact)) { return $exact }
    if (-not [string]::IsNullOrWhiteSpace($loose)) { return $loose }
    return $null
}

function Get-USInstallerDownloadDirectory {
    Join-Path $env:USERPROFILE 'UpdateScan\downloads'
}

function Remove-USDownloadedInstaller {
    param([string]$Path)
    $directory = Get-Item -LiteralPath (Get-USInstallerDownloadDirectory) -ErrorAction Stop
    if (-not $directory.PSIsContainer -or
        $directory.FullName -ne [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path)) -or
        ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        ($directory.Parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw '无法确认安装包位于 UpdateScan 下载缓存。'
    }

    $bytes = 0L
    $errors = @(
        foreach ($artifactPath in @($Path, "$Path.part", "$Path.part.url", "$Path.part.log")) {
            try {
                $artifact = Get-Item -LiteralPath $artifactPath -Force -ErrorAction Stop
                if ($artifact.PSIsContainer -or ($artifact.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw '缓存路径指向目录或链接。'
                }
                $length = $artifact.Length
                Remove-Item -LiteralPath $artifact.FullName -Force -ErrorAction Stop
                $bytes += $length
            } catch [System.Management.Automation.ItemNotFoundException] {
                # 下载成功后，断点文件通常已清除。
            } catch {
                [IO.Path]::GetFileName($artifactPath) + ' · ' + $_.Exception.Message
            }
        }
    )
    return [pscustomobject]@{ Bytes = $bytes; Errors = $errors }
}

function Get-USPaviseFileVersion {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $info = (Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo
    if ($info.ProductName -eq 'Pavise Auto' -and $info.OriginalFilename -eq 'Pavise.exe' -and
        $info.FileVersion -match '^3\.3\.\d+\.\d+$') { return [version]$info.FileVersion }
}

function Get-USPaviseStartupPath {
    param([switch]$RequireVerifiedTask)
    $taskError = if ($RequireVerifiedTask) { 'Stop' } else { 'SilentlyContinue' }
    $task = Get-ScheduledTask -TaskPath '\' -TaskName 'PaviseAuto' -ErrorAction $taskError
    if (-not $task) { return }
    $actions = @($task.Actions)
    if ($actions.Count -ne 1 -or -not $actions[0].Execute -or $actions[0].Arguments -notmatch '^--autostart(?:\s|$)') {
        throw '无法确认 Pavise 开机启动副本。'
    }
    return ([string]$actions[0].Execute).Trim('"')
}

function Get-USPaviseInstallState {
    param([switch]$RequireVerifiedTask)
    $paths = @(Get-USInstalledSoftware -NoStoreApps | Where-Object DisplayName -eq 'Pavise Auto' |
        ForEach-Object { Resolve-AppLaunchPath -Item $_ } |
        Where-Object { Get-USPaviseFileVersion -Path $_ } | Sort-Object -Unique)
    if ($paths.Count -ne 1) { throw '无法唯一确认 Pavise 主程序。' }
    $startup = Get-USPaviseStartupPath -RequireVerifiedTask:$RequireVerifiedTask
    $startupVersion = if ($startup) { Get-USPaviseFileVersion -Path $startup }
    if ($startup -and -not $startupVersion) { throw '无法验证 Pavise 开机启动副本。' }
    [pscustomobject]@{
        Path=$paths[0]; Version=(Get-USPaviseFileVersion -Path $paths[0])
        StartupPath=$startup; StartupVersion=$startupVersion
    }
}

function Invoke-USMagpiePublisherUpdate {
    param($Result, [string]$Path, [string]$Target, [switch]$VerifyOnly,
        [int]$TimeoutSec, [scriptblock]$OnStage, [scriptblock]$OnProgress)
    $architecture = Get-USExecutableArchitecture -Path $Path
    $arch = switch ($architecture) { 'x64' { 'amd64' }; 'arm64' { 'arm64' } }
    $original = Get-Item -LiteralPath $Path -ErrorAction Stop
    $current = Get-USMagpieVersion -Path $Path
    if (-not $arch -or -not $current -or ($original.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw '无法核对 Magpie 的登记程序或架构。'
    }
    if (-not $VerifyOnly -and (Compare-Version -A $current -B $Target) -in 0,1) {
        $Result.Ok = $true; $Result.ExitCode = 0; $Result.NewVersion = $current
        $Result.Msg = "已核对登记版本 $current。"
        return
    }
    $name = "magpie-windows-$arch.exe"
    $release = Invoke-UpdateScanWeb -Url 'https://usemagpie.ai/api/latest' | ConvertFrom-Json -ErrorAction Stop
    $publishedVersion = [string]$release.version
    if ($publishedVersion -notmatch '^0\.1\.\d+$' -or
        (Compare-Version -A $publishedVersion -B $Target) -notin 0,1 -or
        $release.url -cne "https://github.com/yetone/magpie-releases/releases/tag/v$publishedVersion") {
        throw 'Magpie 官网未返回可核实的目标版本，请重新扫描。'
    }
    $Target = $publishedVersion
    $asset = $release.assets.$name
    $url = [string]$asset.url
    $officialUrls = @("https://usemagpie.ai/files/v$Target/$name",
        "https://github.com/yetone/magpie-releases/releases/download/v$Target/$name")
    $sha256 = [string]$asset.sha256
    if (-not $asset) {
        # 官网有时只返回发布校验和，此时用同版本的官网文件地址。
        $pattern = '(?m)^([0-9a-fA-F]{64})[ \t]+\*?' + [regex]::Escape($name) + '[ \t]*\r?$'
        $checksums = [regex]::Matches([string]$release.signed.sums, $pattern)
        if ($checksums.Count -eq 1) {
            $sha256 = $checksums[0].Groups[1].Value
            $url = $officialUrls[0]
        }
    }
    if ($url -cnotin $officialUrls -or $sha256 -notmatch '^[0-9a-f]{64}$') {
        throw 'Magpie 官网缺少对应架构的文件或 SHA256，请重新扫描。'
    }
    $Result.TargetVersion = $Target
    $folder = Get-USInstallerDownloadDirectory
    [void][IO.Directory]::CreateDirectory($folder)
    $downloadPath = Join-Path $folder ('Magpie_{0}_{1}' -f $Target,$name)
    $lockPath = Join-Path $folder 'Magpie-update.lock'
    $lock = [IO.FileStream]::new($lockPath, 'OpenOrCreate', 'ReadWrite', 'None', 4096, 'DeleteOnClose')
    $stage = $null
    try {
        if ($OnStage) { & $OnStage 'download' | Out-Null }
        $downloadArgs = @{
            Url=$url; OutFile=$downloadPath; TimeoutSec=$TimeoutSec; ExpectedSha256=$sha256
            PublisherHashRequired=$true; OnProgress=$OnProgress
        }
        $package = Invoke-USDownloadFile @downloadArgs
        if (-not $package.Ok) { throw $package.Error }
        if ($OnStage) { & $OnStage 'verify' | Out-Null }
        $info = (Get-Item -LiteralPath $downloadPath -ErrorAction Stop).VersionInfo
        if ((Get-USFileHash -LiteralPath $downloadPath) -ne $sha256 -or
            $info.ProductName -ne 'magpie' -or $info.CompanyName -ne 'magpie' -or
            $info.ProductVersion -ne $Target -or (Get-USExecutableArchitecture -Path $downloadPath) -ne $architecture) {
            throw 'Magpie 的官网 SHA256、版本或架构校验失败。'
        }
        if ($VerifyOnly) {
            $Result.Ok = $true; $Result.Msg = '官网文件已通过 SHA256、版本和架构校验。'
            return
        }
        $registered = @(Get-USInstalledSoftware -NoStoreApps -NoPortable | ForEach-Object {
            Get-USRegisteredMagpiePath -Item $_
        } | Sort-Object -Unique)
        if ($registered.Count -ne 1 -or $registered[0] -ne $Path -or (Get-USMagpieVersion -Path $Path) -ne $current) {
            throw 'Magpie 登记路径或版本已变化，请重新扫描。'
        }
        $running = @(Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($Path)) -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -eq $Path })
        if ($OnStage) { & $OnStage 'install' | Out-Null }
        $suffix = [Guid]::NewGuid().ToString('N')
        $stage = "$Path.$suffix.new"
        $backup = "$Path.$suffix.bak"
        [IO.File]::Copy($downloadPath,$stage)
        if ($running.Count) {
            # Windows permits renaming a mapped executable while the old process finishes.
            [IO.File]::Move($Path,$backup)
            try {
                [IO.File]::Move($stage,$Path)
            } catch {
                [IO.File]::Move($backup,$Path)
                throw
            }
        } else {
            [IO.File]::Replace($stage,$Path,$backup)
        }
        try {
            if ((Get-USMagpieVersion -Path $Path) -ne $Target -or (Get-USFileHash -LiteralPath $Path) -ne $sha256) {
                throw 'Magpie 更新后无法核实原路径中的文件。'
            }
        } catch {
            if ($running.Count) {
                [IO.File]::Move($Path,$stage)
                [IO.File]::Move($backup,$Path)
            } else {
                [IO.File]::Replace($backup,$Path,[NullString]::Value)
            }
            throw
        }
        $Result.Ok = $true; $Result.ExitCode = 0; $Result.NewVersion = $Target
        $Result.Stage = '已回验'
        $Result.Msg = "已在登记路径核对官网版本 $Target。"
        if ($running.Count) { $Result.Msg += ' 当前会话继续运行旧版，下次启动加载新版。' }
        try {
            [void](Remove-USDownloadedInstaller -Path $downloadPath)
        } catch { $Result.Msg += ' 安装缓存清理未完成。' }
        try { [IO.File]::Delete($backup) } catch {
            $Result.Msg += " 旧文件暂存为 $([IO.Path]::GetFileName($backup))。"
        }
    } finally {
        try { if ($stage -and [IO.File]::Exists($stage)) { [IO.File]::Delete($stage) } }
        finally { $lock.Dispose() }
    }
}

function Invoke-USDirectUpdate {
    <# 一条更新项的完整直连安装流程：解析地址 → 下载 → 校验（大小/签名/版本）→ 静默安装 → 回验版本。
       判定成功只看「安装后注册表版本是否真的变高」，不看安装器退出码——
       退出码 0 却版本没变（安装器弹了界面被关掉、被占用跳过）是最常见的假成功。
       -VerifyOnly 只做下载与校验，不执行安装（用于验证链路，不改动系统）。 #>
    param(
        [Parameter(Mandatory = $true)][object]$Item,
        [string]$DbPath,
        [switch]$VerifyOnly,
        [switch]$AllowElevation,
        [switch]$RefreshInstaller,
        [switch]$RequireExactVersion,
        [switch]$UserAuthorized,
        [switch]$DeferHistory,
        [scriptblock]$OnStage,
        [int]$DownloadTimeoutSec = 1800,
        [int]$InstallTimeoutSec = 1800,
        [string[]]$ExcludeUrls = @(),
        [scriptblock]$OnProgress
    )

    $name   = [string]$Item.Name
    $target = [string]$Item.AvailableVersion
    $cur    = [string]$Item.CurrentVersion
    $res = [pscustomobject]@{
        Name = $name; Id = [string]$Item.Id; TargetVersion = $target
        Ok = $false; Stage = '解析'; ExitCode = ''; OldVersion = $cur; NewVersion = ''
        Origin = ''; Url = ''; Verify = ''; Msg = ''
        ProcessTreeStopped = $null; TerminationUnconfirmed = $false; RemainingProcessIds = @()
    }

    if ([string]$Item.Id -match '^(?:steam|resource|rollout):') {
        $res.Msg = '此项目需通过所属应用的更新渠道处理。'
        return $res
    }

    if ([string]$Item.Id -like 'store:*') {
        $res.Origin = 'Microsoft Store'
        $res.Stage = '商店更新'
        if (-not $UserAuthorized -or $VerifyOnly -or $Item.Action -ne '商店更新' -or
            $Item.Excluded -eq '是' -or [bool]$Item.ManualOnly -or
            [string]$Item.Id -notmatch '^store:([A-Z0-9]{12})$') {
            $res.Msg = '此商店项需要明确勾选，且必须能核实商店包身份。'
            return $res
        }
        $productId = $Matches[1]
        $res.Url = Get-USStoreLink -ProductId $productId
        if ($target -notmatch '^\d+(?:\.\d+)+$') {
            $res.Msg = '目标商店版本无法核实。'
            return $res
        }
        $storeVersion = if ($Item.InstallVersion) { [string]$Item.InstallVersion } else { $target }
        if ($storeVersion -notmatch '^\d+(?:\.\d+)+$' -or (Compare-Version -A $storeVersion -B $target) -ne 0) {
            $res.Msg = '商店包版本与官网目标不一致。'
            return $res
        }
        $installedVersion = Get-USInstalledWingetVersion -Id $productId -Store -TimeoutSec 15
        $comparison = Compare-Version -A $installedVersion -B $target
        if ($null -eq $comparison) {
            $res.Msg = 'Microsoft Store 未能回报已安装版本，请从商店核实此应用。'
            return $res
        }
        if ($comparison -ge 0) {
            $res.Ok = $true
            $res.NewVersion = $installedVersion
            $res.Msg = "商店版已达到目标版本 $installedVersion。"
            return $res
        }
        if ($OnStage) { & $OnStage 'install' }
        $upgradeArgs = @('upgrade','--id',$productId,'--exact','--source','msstore','--version',$storeVersion,
            '--accept-package-agreements','--accept-source-agreements','--disable-interactivity')
        $run = Invoke-WingetWithTimeout -Arguments $upgradeArgs -TimeoutSec $InstallTimeoutSec
        $res.ExitCode = [string]$run.ExitCode
        $res.ProcessTreeStopped = $run.ProcessTreeStopped
        $res.TerminationUnconfirmed = [bool]$run.TerminationUnconfirmed
        $res.RemainingProcessIds = @($run.RemainingProcessIds)
        if ($res.TerminationUnconfirmed) {
            $res.Msg = '商店更新超时，进程结束未确认。'
        } else {
            $res.NewVersion = Get-USInstalledWingetVersion -Id $productId -Store -TimeoutSec 15
            $comparison = Compare-Version -A $res.NewVersion -B $target
            $res.Ok = $null -ne $comparison -and $comparison -ge 0
            $res.Msg = if ($res.Ok) { "商店版已回验到 $($res.NewVersion)。" }
            else { "商店未回验到目标版本 $target。退出码 $($res.ExitCode)。" }
            if (-not $res.Ok -and $run.Error) { $res.Msg += " $($run.Error)" }
        }
        if (-not $DeferHistory) {
            Write-USInstallResult -Name $name -Id ([string]$Item.Id) -TargetVersion $target -Ok $res.Ok -Code $res.ExitCode -Note $res.Msg -Source $res.Origin
        }
        return $res
    }

    if ((-not $UserAuthorized) -and ([bool]$Item.ManualOnly -or [string]$Item.Action -eq '需确认')) {
        $res.Stage = '需确认'
        $res.Msg = '该更新需先确认发布渠道或安装目录，已按软件内更新或官网下载页处理。'
        return $res
    }
    if ($name -eq 'Magpie' -and $Item.Id -eq 'domestic:Magpie' -and $Item.Action -eq '自动安装') {
        $res.Origin = 'Magpie 原厂更新器'
        $res.Stage = '客户端内更新'
        try {
            if ($target -notmatch '^0\.1\.\d+$') { throw 'Magpie 官网版本无法核实。' }
            $paths = @(Get-USInstalledSoftware -NoStoreApps -NoPortable |
                ForEach-Object { Get-USRegisteredMagpiePath -Item $_ } | Sort-Object -Unique)
            if ($paths.Count -ne 1) { throw '无法唯一定位 yetone Magpie 的本机程序。' }
            $path = $paths[0]
            if ([IO.Path]::GetFileName($path) -ne 'magpie.exe') {
                $res.Origin = 'Magpie 官网直连'
                $magpieArgs = @{Result=$res; Path=$path; Target=$target; VerifyOnly=$VerifyOnly; TimeoutSec=$DownloadTimeoutSec; OnStage=$OnStage; OnProgress=$OnProgress}
                Invoke-USMagpiePublisherUpdate @magpieArgs
                if (-not $DeferHistory -and -not $VerifyOnly) {
                    Write-USInstallResult -Name $name -Id ([string]$Item.Id) -TargetVersion $res.TargetVersion -Ok $res.Ok -Code $res.ExitCode -Note $res.Msg -Source $res.Origin
                }
                return $res
            }
            if ($VerifyOnly) {
                $res.Msg = '已核对本机软件身份，验证模式未启动 Magpie 原厂更新器。'
                return $res
            }
            $currentVersion = Compare-Version -A (Get-USMagpieVersion -Path $path) -B $target
            if ($null -eq $currentVersion) { throw '无法确认本机 Magpie 版本。' }
            if ($currentVersion -lt 0) {
                if ($OnStage) { & $OnStage 'install' }
                $run = Invoke-USSilentInstall -Path $path -Type 'exe' -Arguments 'update' -TimeoutSec $InstallTimeoutSec
                if (-not $run.Ok -and -not $run.TimedOut -and -not [bool]$run.TerminationUnconfirmed) {
                    # GitHub Releases 偶发瞬时断连会导致 magpie update 返回退出码 1，自动等待 3 秒重试一次
                    Start-Sleep -Seconds 3
                    $run = Invoke-USSilentInstall -Path $path -Type 'exe' -Arguments 'update' -TimeoutSec $InstallTimeoutSec
                }
                $res.ExitCode = [string]$run.ExitCode
                $res.ProcessTreeStopped = $run.ProcessTreeStopped
                $res.TerminationUnconfirmed = [bool]$run.TerminationUnconfirmed
                $res.RemainingProcessIds = @($run.RemainingProcessIds)
            }
            for ($attempt = 0; $attempt -lt 8 -and -not $res.TerminationUnconfirmed; $attempt++) {
                if ($attempt) { Start-Sleep -Seconds 2 }
                $res.NewVersion = [string](Get-USMagpieVersion -Path $path)
                $comparison = Compare-Version -A $res.NewVersion -B $target
                if ($null -ne $comparison -and $comparison -ge 0) { $res.Ok = $true; break }
            }
            $res.Msg = if ($res.Ok) { "Magpie 原厂更新已回验至 $($res.NewVersion)。" }
                elseif ($res.TerminationUnconfirmed) { 'Magpie 原厂更新进程终止未确认。' }
                else { "Magpie 原厂更新未回验到 $target。$($run.Note)" }
        } catch {
            $res.Msg = $_.Exception.Message
        }
        if (-not $DeferHistory -and -not $VerifyOnly) {
            Write-USInstallResult -Name $name -Id ([string]$Item.Id) -TargetVersion $res.TargetVersion -Ok $res.Ok -Code $res.ExitCode -Note $res.Msg -Source $res.Origin
        }
        return $res
    }
    if ($name -eq 'Pavise Auto' -and $Item.Id -eq 'domestic:Pavise Auto' -and $Item.Action -eq '自动安装') {
        $res.Origin = 'Pavise 原厂更新器'
        $res.Stage = '客户端内更新'
        if ($VerifyOnly) {
            $res.Msg = '验证模式未启动 Pavise 原厂更新器。'
            return $res
        }
        if ($target -notmatch '^3\.[34]\.\d+\.\d+$') {
            $res.Msg = 'Pavise 目标版本不属于已验证的界面分支。'
            return $res
        }
        $state = $null
        try { $state = Get-USPaviseInstallState -RequireVerifiedTask } catch { }
        if ($state.Version -and $state.StartupVersion -and $state.Version -ge [version]$target -and $state.StartupVersion -ge [version]$target) {
            $res.Ok = $true
            $res.Stage = '已回验'
            $res.ExitCode = '0'
            $res.NewVersion = [string]$state.Version
            $res.Msg = "Pavise 主程序和开机副本均已达到目标版本 $target。"
            if (-not $DeferHistory) {
                Write-USInstallResult -Name $name -Id ([string]$Item.Id) -TargetVersion $target -Ok $true -Code '0' -Note $res.Msg -Source $res.Origin
            }
            return $res
        }
        $isElevated = Test-USIsElevated
        if (-not $isElevated -and -not $AllowElevation) {
            $res.Msg = 'Pavise 原厂更新需要在交互桌面以管理员身份运行。'
            return $res
        }
        $helper = Join-Path $script:USSharedRoot 'UpdateScan.PaviseUpdate.ps1'
        $worker = $null
        $resultFile = Join-Path ([IO.Path]::GetTempPath()) ('UpdateScan-Pavise-' + [guid]::NewGuid().ToString('N') + '.json')
        try {
            if ($OnStage) { & $OnStage 'install' }
            $start = @{
                FilePath = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
                ArgumentList = ('-NoProfile -STA -ExecutionPolicy Bypass -File "{0}" -TargetVersion {1} -ResultFile "{2}"' -f $helper,$target,$resultFile)
                WindowStyle = 'Hidden'; PassThru = $true; ErrorAction = 'Stop'
            }
            if (-not $isElevated) { $start.Verb = 'RunAs' }
            $worker = Start-Process @start
            if (-not $worker.WaitForExit(330000)) { throw '等待 Pavise 原厂更新超时。' }
            $receipt = Get-Content -LiteralPath $resultFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
            $exitCode = $null
            try { $exitCode = $worker.ExitCode } catch { }
            $res.ExitCode = [string]$exitCode
            $res.NewVersion = [string]$receipt.Version
            $versionMatch = Compare-Version -A $res.NewVersion -B $target
            $res.Ok = $receipt.Ok -and $null -ne $versionMatch -and $versionMatch -ge 0 -and
                ($null -eq $exitCode -or $exitCode -eq 0)
            $res.TerminationUnconfirmed = [bool]$receipt.InProgress
            $res.Msg = [string]$receipt.Message
        } catch {
            $res.Msg = $_.Exception.Message
            $res.TerminationUnconfirmed = ($null -ne $worker)
        } finally {
            if (-not $res.TerminationUnconfirmed) { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue }
            if ($worker) { $worker.Dispose() }
        }
        if (-not $DeferHistory) {
            Write-USInstallResult -Name $name -Id ([string]$Item.Id) -TargetVersion $target -Ok $res.Ok -Code $res.ExitCode -Note $res.Msg -Source $res.Origin
        }
        return $res
    }

    $spec = $null
    try {
        $resolveArgs = @{ Item = $Item; DbPath = $DbPath }
        if ($RefreshInstaller) { $resolveArgs.ForceManifest = $true }
        if ($RequireExactVersion) { $resolveArgs.RequireExactVersion = $true }
        if (@($ExcludeUrls).Count -gt 0) { $resolveArgs.ExcludeUrls = $ExcludeUrls }
        $spec = Resolve-USInstallerSpec @resolveArgs
    } catch { $spec = $null }
    if (-not $spec -or ($RequireExactVersion -and $spec.Url -notlike 'https://*') -or
        (Test-USInstallerUrlExcluded -Url ([string]$spec.Url) -ExcludeUrls $ExcludeUrls)) {
        $res.Msg = if (@($ExcludeUrls).Count -gt 0) {
            '已排除本次失败的同一官方下载地址，未找到可安全替换的同版本安装包；请从软件内检查更新或打开官网下载页。'
        } else {
            '未找到与目标版本匹配的官方安装包，可从软件内检查更新或打开官网下载页。'
        }
        return $res
    }
    $res.Origin = [string]$spec.Origin
    $res.Url    = [string]$spec.Url
    if ($spec.VerifyIdentity -and -not $VerifyOnly) {
        $version = Get-USRegisteredInstallerVersion -Identity $spec.VerifyIdentity -Target $target -SignerName $spec.SignerName
        if ($version) {
            $res.Ok = $true
            $res.Stage = '已回验'
            $res.NewVersion = $version
            $res.Msg = "原安装目录的签名主程序已达到 $version。"
            return $res
        }
    }
    if ($spec.Origin -eq '发布方 GitHub 安装包' -and -not $VerifyOnly) {
        $installedVersion = Get-USInstalledVersionByName -Name $name -RegistryKey $spec.VerifyRegistryKey
        $installedComparison = Compare-Version -A $installedVersion -B $target
        if ($null -eq $installedComparison -or -not $spec.InstalledDirectory) {
            $res.Msg = '无法核对原安装版本与路径。'
            return $res
        }
        if ($installedComparison -ge 0) {
            $res.Ok = $true
            $res.Stage = '已回验'
            $res.NewVersion = $installedVersion
            $res.Msg = "本机已达到目标版本 $installedVersion。"
            return $res
        }
    }
    $interactive = $spec.Mode -eq 'Interactive'
    if ($interactive) {
        if (-not $UserAuthorized -or $res.Url -notlike 'https://*' -or -not $spec.SignerName -or -not $spec.VerifyRegistryKey) {
            $res.Stage = '需确认'
            $res.Msg = '原厂安装窗口需要用户勾选，且必须确认下载来源、签名者和已安装软件身份。'
            return $res
        }
        $installedVersion = Get-USInstalledVersionByName -Name $name -RegistryKey $spec.VerifyRegistryKey
        $installedComparison = Compare-Version -A $installedVersion -B $target
        if ($null -eq $installedComparison) {
            $res.Stage = '需确认'
            $res.Msg = '无法确认原安装版本，已暂停覆盖安装。'
            return $res
        }
        if ($installedComparison -ge 0 -and -not $VerifyOnly) {
            $res.Ok = $true
            $res.Stage = '已回验'
            $res.NewVersion = $installedVersion
            $res.Msg = "本机已达到目标版本 $installedVersion"
            return $res
        }
    }

    # MSI 全机安装必须提权：不提权会白下载一百多 MB，最后只得到一个 1603。
    # 允许提权时不做这项短路，交给安装阶段走 UAC。
    $isMsi = ([string]$spec.Type -eq 'msi' -or [string]$spec.Type -eq 'wix' -or [string]$spec.Url -match '(?i)\.msi(\?|$)')
    if (-not $VerifyOnly -and $isMsi -and -not $AllowElevation -and -not (Test-USIsElevated)) {
        $res.Stage = '需要管理员'
        $res.Msg = '该系统级安装包（MSI）需要管理员权限，请以管理员身份运行 UpdateScan 后再装'
        return $res
    }

    $res.Stage = '下载'
    if ($OnStage) { & $OnStage 'download' }
    $safe = ($name -replace '[\\/:*?"<>|]', '_')
    $ext  = if ($isMsi) { 'msi' } else { 'exe' }
    $downloadDirectory = Get-USInstallerDownloadDirectory
    $file = Join-Path $downloadDirectory ('{0}_{1}.{2}' -f $safe, ($target -replace '[\\/:*?"<>|]', '_'), $ext)
    # 界面和命令行共用同一版本的缓存，锁保持到安装、回验和清理结束。
    try {
        [void][IO.Directory]::CreateDirectory($downloadDirectory)
        $lock = [IO.FileStream]::new("$file.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
            [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
    } catch {
        $res.Msg = '无法锁定本次安装包缓存。' + $_.Exception.Message
        return $res
    }
    try {
    $dl = $null
    $reused = $false
    $chk = $null
    $hasSha256 = -not [string]::IsNullOrWhiteSpace([string]$spec.Sha256)
    $publisherManifest = $spec.Origin -eq '发布方更新清单'
    $trustedSha256 = [string]$spec.Sha256 -match '^[a-f0-9]{64}$' -and $spec.Url -match '^https://' -and
        $spec.Origin -in @('winget 目录安装包','发布方 GitHub 安装包')
    if (Test-Path -LiteralPath $file) {
        $pre = Test-USInstallerPackage -Path $file
        $cachedVersion = Compare-Version -A $pre.FileVersion -B $target
        $cacheMatchesTarget = $null -eq $cachedVersion -or $cachedVersion -ge 0
        if ($isMsi -and $null -eq $cachedVersion) { $cacheMatchesTarget = $false }
        if ($interactive -and ($null -eq $cachedVersion -or $pre.SignerName -ne $spec.SignerName)) { $cacheMatchesTarget = $false }
        if ($spec.ExactFileVersion -and $cachedVersion -ne 0) { $cacheMatchesTarget = $false }
        if ($spec.SignerName -and $pre.SignerName -ne $spec.SignerName) { $cacheMatchesTarget = $false }
        if ($cacheMatchesTarget -and
            ($pre.Ok -or ($publisherManifest -and $hasSha256) -or ($pre.Signature -eq 'NotSigned' -and $trustedSha256)) -and
            (-not $hasSha256 -or (Get-USFileHash -LiteralPath $file -ErrorAction SilentlyContinue) -eq $spec.Sha256) -and
            (-not $publisherManifest -or (Test-USManifestHash -Path $file -Spec $spec))) {
            $dl = [pscustomobject]@{ Ok = $true; Path = $file }
            $chk = $pre
            $reused = $true
        }
    }
    if (-not $dl) {
        $downloadOptions = @{}
        if ($hasSha256) { $downloadOptions.ExpectedSha256 = [string]$spec.Sha256 }
        if ($spec.Origin -in @('发布方更新清单','发布方 GitHub 安装包') -or
            ($spec.ExactFileVersion -and $spec.SignerName -and $spec.Sha256 -match '^[0-9a-fA-F]{64}$')) {
            $downloadOptions.PublisherHashRequired = $true
        }
        $dl = Invoke-USDownloadFile -Url $spec.Url -OutFile $file -TimeoutSec $DownloadTimeoutSec -OnProgress $OnProgress @downloadOptions
    }
    if (-not $dl.Ok) {
        $res.Msg = ('下载失败：{0}' -f $dl.Error)
        return $res
    }

    if ($OnStage) { & $OnStage 'verify' }

    if (-not $reused) {
        if ($hasSha256 -and (Get-USFileHash -LiteralPath $dl.Path -ErrorAction SilentlyContinue) -ne $spec.Sha256) {
            Remove-Item -LiteralPath $dl.Path -Force -ErrorAction SilentlyContinue
            $res.Stage='校验'; $res.Msg='安装包 SHA256 与官方清单不一致，已删除该包，请重新下载。'; return $res
        }
        if ($publisherManifest -and -not (Test-USManifestHash -Path $dl.Path -Spec $spec)) {
            $res.Stage='校验'; $res.Msg='安装包 SHA512 与发布方更新清单不符'; return $res
        }
        $chk = Test-USInstallerPackage -Path $dl.Path
    }
    $res.Stage = '校验'
    # 这里缓存和新包都已核对配置的哈希。发布方清单需双哈希才允许非有效签名。
    if (($chk.Signature -eq 'NotSigned' -and $trustedSha256) -or
        ($publisherManifest -and [string]$spec.Sha256 -match '^[a-f0-9]{64}$')) { $chk.Ok = $true }
    $res.Verify = ('{0}签名={1}；文件版本={2}；{3:N1} MB' -f $(if ($reused) { '(复用已下载) ' } else { '' }), $chk.Signature, $(if ($chk.FileVersion) { $chk.FileVersion } else { '未知' }), ($chk.Length / 1MB))
    if ($chk.SignerName) { $res.Verify += ('；签名者={0}' -f $chk.SignerName) }
    $fw = Get-USInstallerFramework -Path $dl.Path
    $res.Verify += ('；安装框架={0}' -f $fw.Framework)
    if($chk.Ok -and $chk.Signature -eq 'NotSigned'){$res.Verify+='；更新清单哈希一致'}
    if ($reviewedPackage) { $res.Verify += '；发布资产 SHA256 与更新清单 SHA512 均一致' }
    if (-not $chk.Ok) {
        $res.Msg = ('安装包校验未通过：{0}' -f $chk.Reason)
        return $res
    }
    if ($spec.SignerName -and ($chk.Signature -ne 'Valid' -or $chk.SignerName -ne $spec.SignerName)) {
        $res.Msg = '安装包的签名者与官网配置不符。'
        return $res
    }
    if ($spec.ExactFileVersion -and (Compare-Version -A $chk.FileVersion -B $target) -ne 0) {
        $res.Msg = '安装包内部版本与官网目标不一致。'
        return $res
    }
    if ($interactive -and ($chk.Signature -ne 'Valid' -or $chk.SignerName -ne $spec.SignerName -or
        $null -eq (Compare-Version -A $chk.FileVersion -B $target))) {
        $res.Msg = '原厂安装包的签名者或内部版本无法核实，已暂停执行。'
        return $res
    }
    # 安装包自带的版本资源是最可信的「这个包到底是哪一版」，低于目标说明下到了旧包
    if ($isMsi -and $null -eq (Compare-Version -A $chk.FileVersion -B $target)) {
        $res.Msg = '无法核实 MSI 的内部产品版本'
        return $res
    }
    if (-not [string]::IsNullOrWhiteSpace($chk.FileVersion)) {
        $cv = Compare-Version -A $chk.FileVersion -B $target
        if ($null -ne $cv -and $cv -lt 0) {
            Remove-Item -LiteralPath $dl.Path -Force -ErrorAction SilentlyContinue
            $res.Stage = '等待发布方提供新版'
            $res.Msg = ('发布方下载入口返回 {0}，目标版本为 {1}。请在软件内检查更新或等待发布方提供目标安装包。' -f $chk.FileVersion, $target)
            return $res
        }
    }

    $electronArgs = ''
    if ($spec.VerifyIdentity -and $spec.Type -eq 'nullsoft') {
        $electronArgs = '{0} /{1} /D={2}' -f $spec.Args, $spec.VerifyIdentity.Scope, $spec.VerifyIdentity.Directory
    } elseif ($spec.Origin -eq '发布方更新清单' -or $spec.PreserveElectronLocation) {
        $uninstallerName = [regex]::Escape('Uninstall ' + $spec.AppName + '.exe')
        $installEntries = @(Get-USInstalledSoftware -NoStoreApps -NoPortable | Where-Object {
            $_.UninstallString -match ('(?i)^"[^"]+\\' + $uninstallerName + '"\s+/(currentuser|allusers)\s*$')
        })
        if ($installEntries.Count -eq 1 -and $installEntries[0].UninstallString -match '(?i)^"([^"]+)"\s+/(currentuser|allusers)\s*$') {
            $installedDirectory = Resolve-USPhysicalDirectory -Path (Split-Path -Parent $Matches[1])
            $scope = $Matches[2]
            $electronExe = @(Get-ChildItem -LiteralPath $installedDirectory -Filter '*.exe' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -eq ($spec.AppName + '.exe') -or $_.BaseName -eq $spec.AppName } |
                Select-Object -First 1)
            if ($electronExe.Count -eq 1) {
                $electronArgs = '{0} /{1} /D={2}' -f $spec.Args, $scope, $installedDirectory
            }
        }
        if (-not $electronArgs) {
            # 没有卸载器但能从本机元数据确认物理目录时，用同一套通用解析继续。
            # 范围按卸载字符串/注册表位置判断，不按软件名硬编码。
            try {
                $nameKey = Get-USUpdateNameKey ([string]$Item.Name)
                $entries = @(Get-USInstalledSoftware -NoStoreApps -NoPortable | Where-Object {
                    (Get-USUpdateNameKey ([string]$_.DisplayName)) -eq $nameKey
                })
                if ($entries.Count -eq 1) {
                    $fallbackDir = Resolve-USInstallDirectoryFromItem -Item $entries[0]
                    $scope = Get-USInstallScopeFromItem -Item $entries[0]
                    if ($fallbackDir -and $scope -and (Test-Path -LiteralPath $fallbackDir -PathType Container)) {
                        $electronArgs = '{0} /{1} /D={2}' -f $spec.Args, $scope, $fallbackDir
                    }
                }
            } catch { }
        }
        if (-not $electronArgs) {
            $res.Msg = '无法唯一确认原安装目录与安装范围；已停止直连安装，避免覆盖到错误目录'
            return $res
        }
    }
    if ($VerifyOnly) {
        $res.Ok = $true
        $res.Stage = '校验通过（未安装）'
        $res.Msg = '安装包已通过完整性和版本校验，按 -VerifyOnly 跳过安装'
        return $res
    }

    $res.Stage = '安装'
    $silentArgs = if ($interactive) { '' } else {
        Get-USSilentArgs -Type $spec.Type -Path $dl.Path -Override $spec.Args -Framework $fw.Framework
    }
    if ($electronArgs) { $silentArgs = $electronArgs }
    $dir = [string]$spec.InstalledDirectory
    if ($spec.Origin -eq 'winget 目录安装包') {
        try {
            $installed = @(Get-USInstalledSoftware -NoStoreApps -NoPortable)
            $nameKey = Get-USUpdateNameKey ([string]$Item.Name)
            $hit = @($installed | Where-Object { (Get-USUpdateNameKey ([string]$_.DisplayName)) -eq $nameKey } | Select-Object -First 1)[0]
            if ($hit) { $dir = Resolve-USInstallDirectoryFromItem -Item $hit }
        } catch { }
    }
    if ($dir -and $fw.Framework -eq 'inno' -and $silentArgs -notmatch '/VERYSILENT') {
        $res.Stage='需手动安装'
        $res.Msg=('已定位原安装目录 {0}，但 Inno 安装器不支持可靠的静默目录参数；为避免覆盖错误目录，已改为手动安装。安装包：{1}' -f $dir,$dl.Path)
        return $res
    }
    if ($dir -and $silentArgs -match '/VERYSILENT') { $silentArgs = ('/DIR="{0}" {1}' -f $dir, $silentArgs) }
    if (-not $interactive -and [string]::IsNullOrWhiteSpace($silentArgs)) {
        $res.Stage='需手动安装'; $res.Msg=('该安装器没有可靠的静默参数；请双击安装包：'+$dl.Path); return $res
    }
    if ($OnStage) { & $OnStage $(if ($interactive) { 'interactive-install' } else { 'install' }) }
    $installOptions = @{}
    if ($interactive) { $installOptions.Interactive = $true }
    if ($spec.VerifyIdentity.Scope -eq 'allusers') { $installOptions.RequireElevation = $true }
    $ins = Invoke-USSilentInstall -Path $dl.Path -Arguments $silentArgs -Type $spec.Type -TimeoutSec $InstallTimeoutSec -AllowElevation:$AllowElevation @installOptions
    $res.ExitCode = [string]$ins.ExitCode
    $res.ProcessTreeStopped = if ($ins.PSObject.Properties['ProcessTreeStopped']) { $ins.ProcessTreeStopped } else { $null }
    $res.TerminationUnconfirmed = [bool]$(if ($ins.PSObject.Properties['TerminationUnconfirmed']) { $ins.TerminationUnconfirmed } else { $false })
    $res.RemainingProcessIds = @($(if ($ins.PSObject.Properties['RemainingProcessIds']) { @($ins.RemainingProcessIds) } else { @() }))

    # 安装器退出码不是最终事实：部分安装器会返回 87/1603，但新版本已经写入；
    # 也可能返回 0 却仍运行旧版。无论退出码如何，都必须回验本机版本。
    $installerFailure = ''
    if (-not $ins.Ok) {
        $failureDetail = [string]$ins.Note
        if ($ins.TimedOut) {
            if ($res.TerminationUnconfirmed -and [string]::IsNullOrWhiteSpace($failureDetail)) {
                $failureDetail = '安装超时，进程树终止未确认'
            } elseif (-not $res.TerminationUnconfirmed -and [string]::IsNullOrWhiteSpace($failureDetail)) {
                $failureDetail = '安装超时被终止'
            }
        }
        $installerFailure = if ([string]::IsNullOrWhiteSpace($failureDetail)) {
            ('安装器返回 {0}' -f $ins.ExitCode)
        } else {
            ('安装器返回 {0}：{1}' -f $ins.ExitCode, $failureDetail)
        }
    }
    $res.Stage = $(if($installerFailure){'安装返回错误，正在回验'}else{'回验'})
    $newVer = $null
    $verifyAttempts = if ($interactive -and -not $ins.TimedOut -and $ins.ExitCode -eq 0) { 16 } elseif($ins.Ok){8}elseif($ins.TimedOut){3}else{2}
    if ($spec.VerifyIdentity -and $ins.Ok -and -not $ins.TimedOut -and -not $res.TerminationUnconfirmed) { $verifyAttempts = 46 }
    $verifyOptions = @{}
    if ($spec.VerifyRegistryKey) { $verifyOptions.RegistryKey = $spec.VerifyRegistryKey }
    for ($i = 0; $i -lt $verifyAttempts; $i++) {
        if($i -gt 0){Start-Sleep -Seconds 2}
        $newVer = if ($spec.VerifyIdentity) {
            Get-USRegisteredInstallerVersion -Identity $spec.VerifyIdentity -Target $target -SignerName $spec.SignerName
        } else { Get-USInstalledVersionByName -Name $name @verifyOptions }
        if ($Item.Id -eq 'Git.Git') {
            $entries = @(Get-USInstalledSoftware -NoStoreApps -NoPortable | Where-Object { $_.PSChildName -eq 'Git_is1' })
            foreach ($entry in $entries) {
                $gitVersion = Get-USLocalVersion -Item $entry
                if ($gitVersion -and (-not $newVer -or (Compare-Version -A $gitVersion -B $newVer) -gt 0)) { $newVer = $gitVersion }
            }
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$newVer)) {
            $c = Compare-Version -A ([string]$newVer) -B $target
            if ($null -ne $c -and $c -ge 0) { break }
        }
    }
    $res.NewVersion = [string]$newVer

    $advanced = $false
    if (-not [string]::IsNullOrWhiteSpace([string]$newVer)) {
        $c2 = Compare-Version -A ([string]$newVer) -B $target
        if ($null -ne $c2 -and $c2 -ge 0) { $advanced = $true }
    }
    if ($advanced -and -not $res.TerminationUnconfirmed) {
        $res.Ok = $true
        $res.Stage = '已回验'
        $res.Msg = ('已安装到目标版本：{0}（原版本：{1}）' -f $newVer, $cur)
        if($installerFailure){$res.Msg += '；' + $installerFailure + '，但版本回验通过'}
    } elseif ($advanced -and $res.TerminationUnconfirmed) {
        $res.Stage = '终止未确认'
        $res.Msg = ('版本回验已达到 {0}，但安装进程树未能确认终止；为避免后续安装锁冲突，本项不报成功' -f $newVer)
        if($installerFailure){$res.Msg += '；' + $installerFailure}
    } elseif ($installerFailure) {
        $res.Stage='安装失败'
        $res.Msg = $installerFailure
        if(-not [string]::IsNullOrWhiteSpace([string]$newVer)){
            $res.Msg += ('；回验版本仍为 {0}' -f $newVer)
        } else {
            $res.Msg += '；安装后读不到版本'
        }
    } elseif ([string]::IsNullOrWhiteSpace([string]$newVer)) {
        $res.Msg = if ($spec.VerifyIdentity) { '回验窗口内，原安装记录与签名主程序未同时达到目标。重新扫描可核对状态。' }
            else { ('安装器返回 {0}，但安装后读不到版本，需人工确认' -f $ins.ExitCode) }
    } else {
        $res.Msg = ('安装器返回 {0}，版本仍为 {1}（未见变化）' -f $ins.ExitCode, $newVer)
    }
    if ($res.Ok -and -not $ins.TimedOut -and $ins.ExitCode -notin @(1641, 3010)) {
        try {
            $cleanup = Remove-USDownloadedInstaller -Path $file
            if ($cleanup.Bytes -gt 0) { $res.Msg += ('。已清理安装缓存 {0:N1} MB' -f ($cleanup.Bytes / 1MB)) }
            if ($cleanup.Errors.Count) { $res.Msg += '。部分安装缓存待清理。' + ($cleanup.Errors -join '，') }
        } catch {
            $res.Msg += '。安装缓存待清理。' + $_.Exception.Message
        }
    } elseif (-not $res.Ok) {
        $res.Msg += ('。安装包已保存在 {0}' -f $dl.Path)
    } elseif ($ins.ExitCode -in @(1641, 3010)) {
        $res.Msg += '。需要重启，安装包暂时保留。'
    }

    if (-not $DeferHistory) {
        try {
            Write-USInstallResult -Name $name -Id ([string]$Item.Id) -TargetVersion $target `
                -Ok $res.Ok -Code ([string]$ins.ExitCode) -Note $res.Msg -Source ('直连安装包/' + $res.Origin)
        } catch { }
    }

    return $res
    } finally {
        $lock.Dispose()
    }
}

# ---------------- 版本源覆盖健康度（定位「有更新却没扫出来」） ----------------
function Get-USUpdateCoverage {
    <# 逐个本机软件给出版本源状态，回答「哪些软件的更新其实根本没被检测」。
       五态：已核实（有在线源且源版本不低于本机）/ 仅基线（无在线源，Latest 等于本机版本，
       永远不会报更新）/ 源滞后（在线源版本低于本机，源数据不可信）/ 查询失败 / 未纳管。
       NI、VC++、.NET、NVIDIA、Autodesk 等运行库与子组件单独计数，不进明细表。
       纯本地计算：不联网、不写文件、不修改任何配置。 #>
    param([string]$DbPath, [hashtable]$PublisherVersions, [object[]]$Installed, $SteamScan)
    $blank = [pscustomobject]@{
        Summary = [pscustomobject]@{ Total=0; Managed=0; Verified=0; BaselineOnly=0; ChannelManaged=0; StaleSource=0; SourceFailed=0; Unmanaged=0; SystemComponents=0; InDbPending=0; Duplicate=0 }
        Rows    = @()
    }
    if ([string]::IsNullOrWhiteSpace($DbPath)) { $DbPath = Join-Path $script:USSharedRoot 'appdb.json' }
    if (-not (Test-Path $DbPath)) { return $blank }
    try { $db = Get-Content $DbPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $blank }
    $publisherOnly = $null -ne $PublisherVersions
    if ($null -eq $Installed) { $Installed = @(Get-USInstalledSoftware) }
    $apps = @(Get-USEffectiveAppDefinitions -Apps @($db.Apps) -Installed $Installed -PublisherOnly:$publisherOnly)

    # 在线版本缓存（由 Invoke-AppDbRefresh 写入）
    $overlay = @{}
    $cachePath = Resolve-USAppDbCachePath -DbPath $DbPath
    if ($publisherOnly) { $overlay = $PublisherVersions }
    elseif (Test-Path $cachePath) {
        try {
            $c = Get-Content $cachePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($c.Versions) {
                foreach ($p in $c.Versions.PSObject.Properties) { $overlay[[string]$p.Name] = [string]$p.Value }
            }
        } catch { }
    }

    # 与检测链路同源：4 个注册表视图 + 便携候选。
    # 按归一名称分组（Clash Verge / Clash.Verge、OCS Desktop / OCS Desktop 2.9.24 视为同一软件），
    # 组内优先保留注册表项而非便携目录候选：目录名常不是产品名（Clash.Verge 实为 Bandicam 安装包），
    # 且卸载器 / 第三方安装包的版本号可能反而更高，纯按版本取最大会选错代表。
    foreach($store in @($installed|Where-Object {$_.USSource -eq 'Microsoft Store' -and $_.USFriendlyName})){
        $store.DisplayName=[string]$store.USFriendlyName
    }
    $byName = @{}
    foreach ($it in $installed) {
        $n = [string]$it.DisplayName
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $key = [string]$it.USNormName
        if ($it.USSteamAppId) { $key = [string]$it.USKey }
        if ([string]::IsNullOrWhiteSpace($key)) { $key = $n.ToLowerInvariant() }
        if (-not $byName.ContainsKey($key)) { $byName[$key] = $it; continue }
        $cur = $byName[$key]
        $curPortable = ([string]$cur.USSource) -like '*便携*'
        $newPortable = ([string]$it.USSource) -like '*便携*'
        if ($curPortable -and -not $newPortable) { $byName[$key] = $it; continue }
        if (-not $curPortable -and $newPortable) { continue }
        $cc = Compare-Version -A ([string]$it.DisplayVersion) -B ([string]$cur.DisplayVersion)
        if ($null -ne $cc -and $cc -gt 0) { $byName[$key] = $it }
    }

    # 运行库 / 子组件前缀：数量单独统计，不进明细（它们本来就不该做版本检测）
    $sysPrefixes = @(
        'Microsoft .NET','Microsoft ASP.NET','Microsoft Visual C++','Microsoft Windows Desktop Runtime',
        'Microsoft Edge WebView2 Runtime','Microsoft SQL Server','Microsoft UI.Xaml','Microsoft VCLibs','Microsoft VCRedist',
        'Microsoft WindowsApp','Microsoft Windows Desktop','Visual C++','.NET ',
        'National Instruments','NI ','NI-','NI软件','NI错误','NI服务','NI许可证',
        'NVIDIA ','Intel(R)','Realtek','AMD ','Math Kernel','AntiCheat','Autodesk','AutoCAD','ACAD ',
        'UE4 ','WPTx64','Sentinel ','OCSetUp','UE4 Prerequisites','Windows 桌面运行时'
    )
    $standaloneNames = @{}
    foreach ($app in $apps | Where-Object Standalone) {
        foreach ($name in @($app.Name) + @($app.Match)) {
            $standaloneNames[(Get-USUpdateNameKey $name)] = $true
        }
    }

    $s = @{ Managed=0; Verified=0; BaselineOnly=0; ChannelManaged=0; StaleSource=0; SourceFailed=0; Unmanaged=0; SystemComponents=0; InDbPending=0; Duplicate=0 }

    # 同一软件的多个注册表条目 / 残留条目：归一后指向已纳管的主条目，避免重复计入「未纳管」。
    # 这三个都是本机实测的重复项：WXWork 是「企业微信」的进程名条目、Google 是 Chrome 的残留、
    # Kingsoft 是 WPS 的逗号版本条目（12,1,0,29690）。旧版把它们算成「未纳管」，让缺口看起来更大。
    $aliasMap = @{
        'wxwork'   = '企业微信'
        'wecom'    = '企业微信'
        'google'   = 'Google Chrome'
        'googlechrome' = 'Google Chrome'
        'kingsoft' = 'WPS Office'
        'wpsoffice' = 'WPS Office'
    }
    $managedKeys = @{}
    foreach ($groupKey in @($byName.Keys)) {
        $kk = Get-USUpdateNameKey ([string]$byName[$groupKey].DisplayName)
        # 别名源自身不算「主条目」，否则 WXWork 会自证存在、永远判不出重复
        if ($kk -and -not $aliasMap.ContainsKey($kk)) { $managedKeys[$kk] = $true }
    }

    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($groupKey in @($byName.Keys | Sort-Object)) {
        $it = $byName[$groupKey]
        $n = [string]$it.DisplayName
        $localVer = Get-USLocalVersion -Item $it
        if ($it.USSteamAppId -and $it.USKind -ne '系统组件') {
            $s.Managed++
            $id = [string]$it.USSteamAppId
            $online = ''
            $url = ''
            $page = "https://store.steampowered.com/app/$id/"
            if ($id -eq 'client') {
                $page = 'https://store.steampowered.com/about/'
                $url = [string]$SteamScan.VersionUrl
                $online = [string]$SteamScan.Latest
                if ($online -and $localVer) {
                    $s.Verified++
                    $status = if ((Compare-Version -A $online -B $localVer) -eq 1) { 'Steam 客户端有更新' } else { '已核实' }
                    $note = '核对 Valve 稳定版客户端发布清单。'
                } elseif ($SteamScan.Queried -and -not $online) {
                    $s.SourceFailed++
                    $status = '查询失败'; $note = 'Valve 客户端发布清单没有返回版本。'
                } else {
                    $s.ChannelManaged++
                    $status = 'Steam 内核对'; $note = '当前客户端分支或本机版本由 Steam 自行核对。'
                }
            } else {
                $s.ChannelManaged++
                $online = [string]$it.USSteamTarget
                $url = 'steam://open/downloads'
                $status = if ($it.USSteamAmbiguous) { 'Steam 多库副本' }
                    elseif ($it.USSteamInProgress) { 'Steam 更新进行中' }
                    elseif ($it.USSteamPending) { 'Steam 已发现更新' }
                    else { 'Steam 未报告更新' }
                $note = '按本机 Steam 游戏清单读取已装 Build ID 和当前分支的更新状态。'
            }
            $rows.Add([pscustomobject]@{
                Name=$n; LocalVersion=$localVer; Status=$status; DbLatest=''; OnlineVersion=$online
                ApiKind='Steam'; InstallSource='Steam'; Note=$note; PublisherUrl=$page; VersionSourceUrl=$url
            })
            continue
        }
        $isSys = $false
        foreach ($p in $sysPrefixes) {
            if ($n.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)) { $isSys = $true; break }
        }
        if([string]$it.USSource -eq 'Microsoft Store'){
            if($it.USKind -eq '系统组件'){
                $s.SystemComponents++
                $rows.Add([pscustomobject]@{
                    Name=$n; LocalVersion=$localVer; Status='系统组件'; DbLatest=''; OnlineVersion=''
                    ApiKind='Microsoft Store'; InstallSource='Microsoft Store'
                    Note='随 Microsoft Store 或 Windows 组件更新，不单独安装桌面版。'; PublisherUrl=''
                    VersionSourceUrl=''
                })
                continue
            }
            $rows.Add([pscustomobject]@{
                Name=$n; LocalVersion=$localVer; Status='商店内检查'; DbLatest=''; OnlineVersion=''
                ApiKind='Microsoft Store'; InstallSource='Microsoft Store'
                PublisherUrl=(Get-USStoreLink -PackageFamilyName $it.USPackageFamilyName); VersionSourceUrl=''
                Note='可在商店核对此应用，也可在 UpdateScan 的更新列表查看已确认的商店更新。'
            })
            continue
        }
        if (($isSys -and -not $standaloneNames.ContainsKey((Get-USUpdateNameKey $n))) -or
            $it.USKind -in '组件目录','第三方安装包' -or ($it.USSteamAppId -and $it.USKind -eq '系统组件')) {
            $s.SystemComponents++
            $rows.Add([pscustomobject]@{
                Name=$n; LocalVersion=$localVer; Status='系统组件'; DbLatest=''; OnlineVersion=''
                ApiKind=''; InstallSource=[string]$it.USSource
                Note='运行库、驱动组件或第三方安装包，随父软件或 Windows 更新。'; PublisherUrl=''
                VersionSourceUrl=''
            })
            continue
        }

        # 与 Get-DomesticUpgrades 相同的匹配口径：精确名称优先，避免「微信」命中「企业微信」
        $normName = $n -replace '(?<=\S)\s*\d[\d\.]*\s*$', ''
        if ([string]::IsNullOrWhiteSpace($normName)) { $normName = $n }
        $matched = $null
        $bestQ = 99
        foreach ($app in $apps) {
            if ($app.MatchNameRegex -and $n -notmatch [string]$app.MatchNameRegex) { continue }
            if ($app.MatchPublisherRegex -and [string]$it.Publisher -notmatch [string]$app.MatchPublisherRegex) { continue }
            foreach ($kw in @($app.Match | Where-Object { $_ })) {
                $k = [string]$kw
                if ($k -match '^[\x00-\x7F]+$') {
                    $rx = '(?i)\b' + [regex]::Escape($k) + '\b'
                    $ok = ($n -match $rx) -or ($normName -match $rx)
                } else { $ok = $n.Contains($k) }
                if (-not $ok) { continue }
                $q = 2
                if ([string]::Equals($n.Trim(), $k.Trim(), [StringComparison]::OrdinalIgnoreCase)) { $q = 0 }
                elseif ([string]::Equals($normName.Trim(), $k.Trim(), [StringComparison]::OrdinalIgnoreCase)) { $q = 1 }
                if ($q -lt $bestQ) { $bestQ = $q; $matched = $app }
                break
            }
        }

        $apiKind = if ($matched -and $matched.Api) { [string]$matched.Api.Kind } else { '' }
        $online  = if ($matched -and $overlay.ContainsKey([string]$matched.Name)) { $overlay[[string]$matched.Name] } else { '' }
        if ($matched.VersionFromName -or $matched.NativeUpdate -eq 'Magpie' -or $matched.VerifiedLocalRelease) {
            $localVer = Get-USLocalVersion -Item $it -Definition $matched
        }
        $dbLatest = if ($matched) { [string]$matched.Latest } else { '' }

        if (-not $matched) {
            # 先剔除「同一软件的残留条目」，再判未纳管；否则缺口被重复项放大
            $dupKey = Get-USUpdateNameKey $n
            $dupTarget = if ($dupKey -and $aliasMap.ContainsKey($dupKey)) { $aliasMap[$dupKey] } else { '' }
            if ($dupTarget) {
                $tk = Get-USUpdateNameKey $dupTarget
                if ($tk -and $managedKeys.ContainsKey($tk)) {
                    $status = '重复项'; $note = ('与本机「' + $dupTarget + '」为同一软件的残留条目，不单独统计')
                    $s.Duplicate++
                    $rows.Add([pscustomobject]@{
                        Name = $n; LocalVersion = $localVer; Status = $status; DbLatest = $dbLatest
                        OnlineVersion = ''; ApiKind = ''; InstallSource = [string]$it.USSource; Note = $note
                    })
                    continue
                }
            }
            $status = '未纳管'; $note = '不在版本库，需补 Match + 在线版本源'
            $s.Unmanaged++
        } else {
            $s.Managed++
            if ($publisherOnly -and ($apiKind -eq 'Winget' -or -not $matched.Api -or $matched.Api.Url -notlike 'https://*')) {
                if ($matched.UpdateChannel) {
                    $status = [string]$matched.UpdateChannel
                    $note = if ($matched.ManualNote) { [string]$matched.ManualNote } else { '该软件使用客户端内更新通道，扫描不伪造在线版本。' }
                    $s.ChannelManaged++
                } else {
                    $status = '尚无官网版本源'; $note = '可通过软件内更新或发布方下载页核实。'
                    $s.BaselineOnly++
                }
            } elseif (-not $matched.Api) {
                # 无在线源时不再一律叫「仅基线」：版本库 Latest 高于本机就是真有更新（如网易UU 6.10 → 6.21），
                # 旧逻辑把它标成「Latest 为本机基线版本，不会报更新」，与 Get-DomesticUpgrades 的结论自相矛盾。
                $cmpDb = Compare-Version -A $localVer -B $dbLatest
                if ($null -ne $cmpDb -and $cmpDb -lt 0) {
                    $status = '库内待更新'; $note = '版本库有更高版本但无在线源核实，会报更新；建议补 Api 提高可信度'
                    $s.InDbPending++
                } else {
                    $status = '仅基线'; $note = 'Latest 为本机基线版本，不会报更新；需补 Api'
                    $s.BaselineOnly++
                }
            } elseif (-not $online) {
                if ($matched.ReferenceOnly -and $matched.Api.Kind -eq 'VerifiedPackageRelease') {
                    $status = '官网包已变更（待复核）'
                    $note = '官网安装包已更新，与上次复核记录不同；请通过软件内更新或官网确认。'
                    $s.ChannelManaged++
                } else {
                    $status = '查询失败'; $note = '在线源未返回版本，检查 Api 的 Url / Id'
                    if ($matched.ReferenceOnly) { $note = '当前官网包未能匹配已核验的发布信息，等待确认新包。' }
                    $s.SourceFailed++
                }
            } elseif ($matched.VerifiedLocalRelease -and $localVer -eq $matched.VerifiedLocalRelease.Version -and
                (Compare-Version -A $localVer -B $online) -eq 0) {
                $status = '已核实'
                $note = '本机关键文件与同版本官方安装包的 SHA256 一致。'
                $s.Verified++
            } elseif ($matched.ReferenceOnly) {
                $status = '官网发布已核对'
                $note = [string]$matched.ManualNote
                $s.ChannelManaged++
            } else {
                $cc = Compare-Version -A $localVer -B $online
                if ($null -eq $cc) {
                    $status = '本机版本未知'; $note = '在线源返回了版本，但无法读取或比较本机版本，需人工确认。'
                } elseif ($cc -gt 0) {
                    # 在线源常只给 3 段（微信 4.2.0 vs 本机 4.2.0.13、元宝 2.92.1 vs 2.92.1.611）。
                    # 这不是源滞后，是「源截断了版本号」：本机多出来的段只是构建号。
                    # 旧版一律判「源滞后、该源不可信」，把 3 个正常源错杀成坏源。
                    $lo = @(([regex]::Replace($localVer, '[^0-9]+', '.')).Trim('.') -split '\.' | Where-Object { $_ -ne '' })
                    $on = @(([regex]::Replace($online,   '[^0-9]+', '.')).Trim('.') -split '\.' | Where-Object { $_ -ne '' })
                    $isPrefix = ($on.Count -gt 0 -and $on.Count -le $lo.Count)
                    if ($isPrefix) {
                        for ($i = 0; $i -lt $on.Count; $i++) {
                            if ([string]$lo[$i] -ne [string]$on[$i]) { $isPrefix = $false; break }
                        }
                    }
                    if ($isPrefix) {
                        $status = '已核实'; $note = ('在线源只给到 ' + $on.Count + ' 段版本号，视为与本机同版本（本机多出构建号）')
                        $s.Verified++
                    } elseif ($matched.AllowLocalAhead) {
                        $status = '本机版本较新'
                        $note = '官网公开清单低于本机版本，可能是内部预览、分阶段发布或更新环差异。'
                        $s.Verified++
                    } else {
                        $status = '源滞后'; $note = '在线源版本低于本机，该源不可信，需换源'
                        $s.StaleSource++
                    }
                } else {
                    $status = '已核实'; $note = '在线源已比对，可正常检出更新'
                    $s.Verified++
                }
        if ($apiKind -eq 'Regex' -and $matched.Api.Url -match 'https://(example\.(?:com|org|net)|localhost)[:/]') {
            $status = '尚无官网版本源'; $note = '软件自带更新配置使用占位地址，需发布方提供真实 feed。'
            $s.BaselineOnly++
        }
            }
        }
        $page = @($matched.Download, $it.URLUpdateInfo, $it.URLInfoAbout) |
            Where-Object { [string]$_ -match '^https://[^\s]+$' } | Select-Object -First 1
        $rows.Add([pscustomobject]@{
            Name = $n; LocalVersion = $localVer; Status = $status; DbLatest = $dbLatest
            OnlineVersion = $online; ApiKind = $apiKind; InstallSource = [string]$it.USSource; Note = $note
            PublisherUrl = [string]$page
            VersionSourceUrl = if ($apiKind -ne 'Winget') { [string]$matched.Api.Url } else { '' }
        })
    }
    $s.Total = $rows.Count
    # PS 5.1 中把 PSObject / 泛型 List 塞进 [pscustomobject]@{...} 会抛「参数类型不匹配」，
    # 这里一律用 Add-Member 显式构造，避免类型转换路径。
    $summary = New-Object PSObject
    foreach ($k in @($s.Keys)) { $summary | Add-Member -NotePropertyName $k -NotePropertyValue $s[$k] }
    # PS 5.1 的 @($list) 对 List[object] 会抛「参数类型不匹配」，必须显式 ToArray()
    $rowArray = [object[]]$rows.ToArray()
    $result = New-Object PSObject
    $result | Add-Member -NotePropertyName Summary -NotePropertyValue $summary
    $result | Add-Member -NotePropertyName Rows    -NotePropertyValue $rowArray
    return $result
}

function Get-USDownloadCacheSummary {
    <# 统计 UpdateScan 下载缓存目录（默认 %USERPROFILE%\UpdateScan\downloads）的占用情况与过期旧包清单。#>
    [CmdletBinding()]
    param(
        [string]$CacheDir = (Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') 'downloads'),
        [int]$MaxAgeDays = 14
    )
    $cutoff = (Get-Date).AddDays(-[Math]::Max(0, $MaxAgeDays))
    $allFiles = @()
    if ($CacheDir -and (Test-Path -LiteralPath $CacheDir -PathType Container)) {
        $allFiles = @(Get-ChildItem -LiteralPath $CacheDir -File -ErrorAction SilentlyContinue)
    }
    $stale = @($allFiles | Where-Object { $_.LastWriteTime -lt $cutoff -or $_.Name -match '\.(lock|part|part\.log|part\.url)$' })
    $totalBytes = [long]0
    foreach ($f in $allFiles) { $totalBytes += [long]$f.Length }
    $staleBytes = [long]0
    foreach ($f in $stale) { $staleBytes += [long]$f.Length }
    return [pscustomobject]@{
        CacheDir    = $CacheDir
        TotalFiles  = $allFiles.Count
        TotalBytes  = $totalBytes
        TotalMB     = [math]::Round($totalBytes / 1MB, 1)
        StaleFiles  = $stale.Count
        StaleBytes  = $staleBytes
        StaleMB     = [math]::Round($staleBytes / 1MB, 1)
        MaxAgeDays  = $MaxAgeDays
        Items       = @($stale | Sort-Object Length -Descending | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; Path = $_.FullName; SizeMB = [math]::Round($_.Length / 1MB, 1); LastWriteTime = $_.LastWriteTime }
        })
    }
}

function Clear-USStaleDownloadCache {
    <# 安全清理过期或残余的 UpdateScan 下载缓存（默认仅清理超过 MaxAgeDays 天的旧安装包及 .lock/.part 残留；支持 -DryRun 审计预览）。#>
    [CmdletBinding()]
    param(
        [string]$CacheDir = (Join-Path (Join-Path $env:USERPROFILE 'UpdateScan') 'downloads'),
        [int]$MaxAgeDays = 14,
        [switch]$All,
        [switch]$DryRun
    )
    $summary = Get-USDownloadCacheSummary -CacheDir $CacheDir -MaxAgeDays $(if ($All) { 0 } else { $MaxAgeDays })
    $targets = if ($All -and $CacheDir -and (Test-Path -LiteralPath $CacheDir -PathType Container)) {
        @(Get-ChildItem -LiteralPath $CacheDir -File -ErrorAction SilentlyContinue)
    } else {
        @($summary.Items | ForEach-Object { Get-Item -LiteralPath $_.Path -ErrorAction SilentlyContinue } | Where-Object { $_ })
    }
    $deleted = 0
    $freed = [long]0
    $skipped = 0
    foreach ($f in $targets) {
        if ($DryRun) {
            $deleted++
            $freed += [long]$f.Length
            continue
        }
        try {
            $len = [long]$f.Length
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            $deleted++
            $freed += $len
        } catch {
            $skipped++
        }
    }
    return [pscustomobject]@{
        CacheDir      = $CacheDir
        DryRun        = [bool]$DryRun
        DeletedFiles  = $deleted
        FreedBytes    = $freed
        FreedMB       = [math]::Round($freed / 1MB, 1)
        SkippedLocked = $skipped
        TotalBeforeMB = $summary.TotalMB
    }
}
