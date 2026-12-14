function Get-USSteamWorkshopResources {
    param([string]$Root, [string]$AppId, [string]$ItemId, [hashtable]$GameNames = @{})
    if (-not $Root) { return }
    $seen = @{}
    $filter = if ($AppId) { "appworkshop_$AppId.acf" } else { 'appworkshop_*.acf' }
    foreach ($folder in (Get-USSteamLibraryFolders -Root $Root)) {
        $workshop = Join-Path $folder 'workshop'
        foreach ($file in (Get-ChildItem -LiteralPath $workshop -Filter $filter -File -ErrorAction SilentlyContinue)) {
            if ($file.Name -notmatch '^appworkshop_([1-9]\d{0,9})\.acf$') { continue }
            $game = $Matches[1]
            $data = Read-USSteamKeyValues -Path $file.FullName
            if (-not $data -or [string]$data.AppWorkshop.appid -ne $game) { continue }
            $state = $data.AppWorkshop
            if ($state.WorkshopItemsInstalled -isnot [hashtable]) { continue }
            foreach ($id in $state.WorkshopItemsInstalled.Keys) {
                if ($id -notmatch '^[1-9]\d{0,19}$' -or ($ItemId -and $id -ne $ItemId)) { continue }
                $key = "resource:workshop:$($game):$id"
                $local = [string]$state.WorkshopItemsInstalled[$id].manifest
                $content = Join-Path $workshop "content\$game\$id"
                if ($local -notmatch '^[1-9]\d{0,19}$' -or -not (Test-Path -LiteralPath $content)) { continue }
                if ($seen.ContainsKey($key)) {
                    $seen[$key].CanUpdate = $false
                    $seen[$key].Status = 'Steam 工坊多库副本'
                    continue
                }
                $latest = ''
                if ($state.WorkshopItemDetails -is [hashtable]) { $latest = [string]$state.WorkshopItemDetails[$id].latest_manifest }
                if ($latest -notmatch '^[1-9]\d{0,19}$') { $latest = '' }
                $gameName = if ($GameNames[$game]) { $GameNames[$game] } else { "Steam App $game" }
                $title = ''
                if ($game -eq '431960' -and (Test-Path -LiteralPath $content -PathType Container)) {
                    $project = Get-USResourceJson -Path (Join-Path $content 'project.json')
                    $title = (([string]$project.title -replace '\s+', ' ').Trim())
                }
                $label = if ($title -and $title.Length -le 160) { "$gameName · $title [$id]" } else { "$gameName · 工坊 $id" }
                $pending = $latest -and $latest -ne $local
                $seen[$key] = [pscustomobject]@{
                    Id=$key; Name=$label; Source='Steam 创意工坊'; CurrentVersion=$local; AvailableVersion=$latest
                    Status=$(if ($pending) { 'Steam 工坊有更新' } else { 'Steam 工坊未报告更新' })
                    CanUpdate=[bool]$pending; Url="https://steamcommunity.com/sharedfiles/filedetails/?id=$id"
                    Note='按 Steam 创意工坊下载队列处理，完成后对照该项目的 Manifest ID。'
                }
            }
        }
    }
    return $seen.Values
}

function Get-USResourceJson {
    param([string]$Path)
    try {
        $file = Get-Item -LiteralPath $Path -ErrorAction Stop
        if (-not $file.PSIsContainer -and $file.Length -le 1MB) {
            return ([IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -ErrorAction Stop)
        }
    } catch { }
}

function Get-USOllamaManifestVersion {
    param($Manifest)
    if ($Manifest.schemaVersion -ne 2 -or -not $Manifest.layers -or
        $Manifest.config.digest -notmatch '^sha256:[0-9a-f]{64}$') { return }
    # Ollama may append the downloaded manifest itself as a local compatibility anchor.
    $layers = @($Manifest.layers | Where-Object mediaType -ne 'application/vnd.docker.distribution.manifest.v2+json')
    if ($layers.Count -eq 0 -or @($layers | Where-Object { -not $_.mediaType -or $_.digest -notmatch '^sha256:[0-9a-f]{64}$' }).Count -gt 0) { return }
    $parts = @($Manifest.config.digest, $Manifest.runner, $Manifest.format) + @($layers | ForEach-Object { "$($_.mediaType)=$($_.digest)" })
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($parts -join [char]10))))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-USOllamaModelsRoot {
    $root = if ($env:OLLAMA_MODELS) { $env:OLLAMA_MODELS } else { Join-Path $env:USERPROFILE '.ollama\models' }
    if ([IO.Path]::IsPathRooted($root) -and (Test-Path -LiteralPath (Join-Path $root 'manifests') -PathType Container)) { return $root }
}

function Get-USOllamaModelRecord {
    param([System.IO.FileInfo]$File, [string]$Root)
    if (-not $File -or $File.Length -gt 1MB) { return }
    $manifest = Get-USResourceJson -Path $File.FullName
    if (-not $manifest) { return }
    $version = Get-USOllamaManifestVersion -Manifest $manifest
    $identity = @($File.Directory.Parent.Parent.Name, $File.Directory.Parent.Name, $File.Directory.Name, $File.Name)
    if ($File.Directory.Parent.Parent.Parent.FullName -ne (Join-Path $Root 'manifests') -or
        @($identity | Where-Object { $_ -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$' }).Count -gt 0) { return }
    $official = $identity[0] -ceq 'registry.ollama.ai' -and $identity[1] -ceq 'library' -and $identity[2] -cmatch '^[a-z0-9_][a-z0-9_.-]{0,127}$'
    $ref = "$($identity[2]):$($identity[3])"
    $downloaded = $false
    if ($official -and $version) {
        foreach ($layer in @($manifest.layers | Where-Object mediaType -eq 'application/vnd.docker.distribution.manifest.v2+json')) {
            if ([string]$layer.digest -notmatch '^sha256:([a-f0-9]{64})$') { continue }
            $digest = $Matches[1]
            $blob = Join-Path $Root "blobs\sha256-$digest"
            $original = Get-USResourceJson -Path $blob
            if ($original -and (Get-USOllamaManifestVersion -Manifest $original) -eq $version -and
                (Get-USFileHash -LiteralPath $blob -ErrorAction SilentlyContinue) -eq $digest) {
                $downloaded = $true
                break
            }
        }
    }
    [pscustomobject]@{
        Id="resource:ollama:$($identity -join '/')"; Ref=$ref
        Name=$(if ($official) { "Ollama · $ref" } else { "Ollama · $($identity[0])/$($identity[1])/$ref" })
        RegistryUrl=$(if ($official -and $version) { "https://registry.ollama.ai/v2/library/$($identity[2])/manifests/$($identity[3])" } else { '' })
        Url=$(if ($official) { "https://ollama.com/library/$($identity[2]):$($identity[3])" } else { '' })
        Version=$version; Downloaded=$downloaded
        ManifestHash=(Get-USFileHash -LiteralPath $File.FullName -ErrorAction SilentlyContinue)
    }
}

function Get-USOllamaOfficialVersion {
    param([string]$Url)
    if (-not $Url) { return }
    try {
        $content = Invoke-UpdateScanWeb -Url $Url -TimeoutSec 5
        return (Get-USOllamaManifestVersion -Manifest ($content | ConvertFrom-Json -ErrorAction Stop))
    } catch { }
}

function Get-USOllamaResources {
    $root = Get-USOllamaModelsRoot
    if (-not $root) { return }
    $models = @(Get-ChildItem -LiteralPath (Join-Path $root 'manifests') -File -Recurse -Depth 3 -ErrorAction SilentlyContinue |
        ForEach-Object { Get-USOllamaModelRecord -File $_ -Root $root })
    # Only proven downloaded library models can trigger a publisher request.
    $online = @($models | Where-Object { $_.Downloaded -and $_.RegistryUrl })
    $versions = @{}
    if ($online.Count -eq 1) {
        $versions[$online[0].Id] = Get-USOllamaOfficialVersion -Url $online[0].RegistryUrl
    } elseif ($online.Count -gt 1) {
        $pool = New-UpdateScanRunspacePool -MaxParallel 4
        $jobs = @()
        $deadline = [datetime]::UtcNow.AddSeconds(12)
        try {
            $pool.Open()
            foreach ($model in $online) {
                $ps = [powershell]::Create()
                $ps.RunspacePool = $pool
                [void]$ps.AddScript({ param($url) Invoke-UpdateScanWeb -Url $url -TimeoutSec 5 }).AddArgument($model.RegistryUrl)
                $jobs += @{ Pipe=$ps; Handle=$ps.BeginInvoke(); Id=$model.Id }
            }
            foreach ($job in $jobs) {
                $remaining = [int][Math]::Max(0, ($deadline - [datetime]::UtcNow).TotalMilliseconds)
                if (-not $job.Handle.AsyncWaitHandle.WaitOne($remaining)) { continue }
                try {
                    $content = $job.Pipe.EndInvoke($job.Handle) -join ''
                    $versions[$job.Id] = Get-USOllamaManifestVersion -Manifest ($content | ConvertFrom-Json -ErrorAction Stop)
                } catch { }
            }
        } finally {
            foreach ($job in $jobs) { $job.Pipe.Dispose() }
            $pool.Dispose()
        }
    }
    foreach ($model in $models) {
        $latest = [string]$versions[$model.Id]
        $status = '本地或自定义模型'
        if ($model.RegistryUrl) {
            $status = if (-not $model.Downloaded) { 'Ollama 模型来源待确认' }
                elseif (-not $latest) { 'Ollama 官方标签待核实' }
                elseif ($latest -eq $model.Version) { '与官方模型一致' }
                else { 'Ollama 模型有更新' }
        }
        [pscustomobject]@{
            Id=$model.Id; Name=$model.Name; Source='Ollama 模型'; Url=$model.Url
            CurrentVersion=[string]$model.Version; AvailableVersion=[string]$latest; Status=$status
            CanUpdate=($status -eq 'Ollama 模型有更新')
            Note='按原模型标签拉取。更新前保留旧版本别名，完成后核对内容摘要。'
        }
    }
}

function Get-USInstalledRuntimeResources {
    param([string[]]$DotNetRoots)
    if (-not $PSBoundParameters.ContainsKey('DotNetRoots')) {
        $DotNetRoots = @(foreach ($dir in @($env:ProgramW6432,$env:ProgramFiles,${env:ProgramFiles(x86)}) | Where-Object { $_ } | Select-Object -Unique) {
            Join-Path $dir 'dotnet'
            Join-Path $dir 'dotnet\x64'
        })
    }
    $families = [ordered]@{
        Runtime=@{Folder='shared\Microsoft.NETCore.App'; File='Microsoft.NETCore.App.deps.json'; Name='.NET Runtime'}
        DesktopRuntime=@{Folder='shared\Microsoft.WindowsDesktop.App'; File='Microsoft.WindowsDesktop.App.deps.json'; Name='.NET Desktop Runtime'}
        AspNetCore=@{Folder='shared\Microsoft.AspNetCore.App'; File='Microsoft.AspNetCore.App.deps.json'; Name='ASP.NET Core Runtime'}
        SDK=@{Folder='sdk'; File='dotnet.dll'; Name='.NET SDK'}
    }
    $rows = @{}
    foreach ($root in $DotNetRoots | Select-Object -Unique) {
        $arch = Get-USExecutableArchitecture -Path (Join-Path $root 'dotnet.exe')
        if ($arch -notin 'x86','x64','arm64') { continue }
        foreach ($family in $families.Keys) {
            $info = $families[$family]
            foreach ($dir in Get-ChildItem -LiteralPath (Join-Path $root $info.Folder) -Directory -ErrorAction SilentlyContinue) {
                if ($dir.Name -notmatch '^([1-9]\d?)\.0\.\d+$' -or
                    -not [IO.File]::Exists((Join-Path $dir.FullName $info.File))) { continue }
                $major = $Matches[1]
                $id = "resource:dotnet:$($family):$($major):$arch"
                if (-not $rows[$id] -or (Compare-Version -A $dir.Name -B $rows[$id].CurrentVersion) -eq 1) {
                    $rows[$id] = [pscustomobject]@{
                        Id=$id; Name="$($info.Name) $major ($arch)"; CurrentVersion=$dir.Name; Architecture=$arch
                        PackageId="Microsoft.DotNet.$family.$major"; Source='Microsoft .NET'; Url="https://dotnet.microsoft.com/download/dotnet/$major.0"
                    }
                }
            }
        }
    }
    foreach ($prefix in @('HKLM:\SOFTWARE\Microsoft','HKLM:\SOFTWARE\WOW6432Node\Microsoft')) {
        foreach ($key in Get-ChildItem -LiteralPath "$prefix\VisualStudio\14.0\VC\Runtimes" -ErrorAction SilentlyContinue) {
            $arch = ([string]$key.PSChildName).ToLowerInvariant()
            if ($arch -notin 'x86','x64','arm64') { continue }
            $installed = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            $version = ([string]$installed.Version).TrimStart('v')
            if ($installed.Installed -ne 1 -or $version -notmatch '^14\.\d+\.\d+(?:\.\d+)?$') { continue }
            $id = "resource:vc14:$arch"
            if (-not $rows[$id] -or (Compare-Version -A $version -B $rows[$id].CurrentVersion) -eq 1) {
                $rows[$id] = [pscustomobject]@{
                    Id=$id; Name="Visual C++ v14 运行库 ($arch)"; CurrentVersion=$version; Architecture=$arch
                    PackageId="Microsoft.VCRedist.2015+.$arch"; Source='Microsoft Visual C++'; Url='https://learn.microsoft.com/cpp/windows/latest-supported-vc-redist'
                }
            }
        }
    }
    $webviewClient = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    foreach ($entry in @(
        @{ Scope='machine'; Label='系统'; Root='HKLM:\SOFTWARE\WOW6432Node\Microsoft' },
        @{ Scope='machine'; Label='系统'; Root='HKLM:\SOFTWARE\Microsoft' },
        @{ Scope='user'; Label='当前用户'; Root='HKCU:\SOFTWARE\Microsoft' }
    )) {
        $version = [string](Get-ItemProperty -LiteralPath "$($entry.Root)\EdgeUpdate\Clients\$webviewClient" -ErrorAction SilentlyContinue).pv
        if ($version -notmatch '^[1-9]\d*\.\d+\.\d+\.\d+$') { continue }
        $id = "resource:webview2:$($entry.Scope)"
        if (-not $rows[$id] -or (Compare-Version -A $version -B $rows[$id].CurrentVersion) -eq 1) {
            $rows[$id] = [pscustomobject]@{
                Id=$id; Name="WebView2 Evergreen 运行库 ($($entry.Label))"; CurrentVersion=$version
                PackageId='Microsoft.EdgeWebView2Runtime'; Source='Microsoft Edge Update'; Url='https://developer.microsoft.com/microsoft-edge/webview2/'
            }
        }
    }
    $rows.Values | Sort-Object Name
}

function Get-USRuntimeResourceRows {
    param([object[]]$CatalogRows)
    $installed = @(Get-USInstalledRuntimeResources)
    $ids = @($installed | Where-Object Source -eq 'Microsoft .NET' | Select-Object -ExpandProperty PackageId -Unique)
    $versions = Get-USDotNetComponentVersions -PackageIds $ids
    foreach ($row in $installed) {
        $target = ''
        $canUpdate = $false
        switch ($row.Source) {
            'Microsoft .NET' {
                $target = [string]$versions[$row.PackageId]
                $difference = Compare-Version -A $target -B $row.CurrentVersion
                $canUpdate = $difference -eq 1
                $status = if (-not $target) { '微软发布清单待核实' } elseif ($canUpdate) { 'Microsoft .NET 有更新' }
                    elseif ($difference -eq -1) { '本机版本较新' } else { '与微软发布清单一致' }
                $note = '按已装组件、架构和大版本核对同分支补丁。'
            }
            'Microsoft Visual C++' {
                $catalog = $CatalogRows | Where-Object { $_.Id -eq $row.PackageId -and $_.Source -eq 'winget' } | Select-Object -First 1
                $target = [string]$catalog.AvailableVersion
                $canUpdate = (Compare-Version -A $target -B $row.CurrentVersion) -eq 1
                $status = if ($canUpdate) { '目录有新版 · 安装前核对微软包' } else { '目录未报告可用升级' }
                $note = '安装前从微软官方链接下载，并核对签名、版本和原架构。'
            }
            default {
                $status = '由 Microsoft Edge Update 维护'
                $note = 'Evergreen 运行库按本机安装范围接收更新。'
            }
        }
        [pscustomobject]@{
            Id=$row.Id; Name=$row.Name; Source=$row.Source; Url=$row.Url; PackageId=$row.PackageId
            CurrentVersion=$row.CurrentVersion; AvailableVersion=$target; CanUpdate=$canUpdate; Status=$status; Note=$note
        }
    }
}

function Get-USAppResourceScan {
    param($SteamScan, [object[]]$Installed, [object[]]$CatalogRows, [switch]$SkipRuntimeResources)
    $names = @{}
    foreach ($app in $Installed) {
        if ([string]$app.USSteamAppId -match '^[1-9]\d{0,9}$') { $names[$app.USSteamAppId] = $app.DisplayName }
    }
    $rows = @()
    $errors = @()
    try { $rows += @(Get-USSteamWorkshopResources -Root $SteamScan.Client.InstallLocation -GameNames $names) }
    catch { $errors += "Steam 创意工坊检查中断。$($_.Exception.Message)" }
    try { $rows += @(Get-USOllamaResources) }
    catch { $errors += "Ollama 模型检查中断。$($_.Exception.Message)" }
    if (-not $SkipRuntimeResources) {
        try { $rows += @(Get-USRuntimeResourceRows -CatalogRows $CatalogRows) }
        catch { $errors += "Microsoft 运行库检查中断。$($_.Exception.Message)" }
    }
    $updates = @(foreach ($row in $rows | Where-Object CanUpdate) {
        [pscustomobject]@{
            Name=$row.Name; Id=$row.Id; WingetId=[string]$row.PackageId; CatalogSource=''; PublisherCatalogMatch=$false; InstallVersion=''
            CurrentVersion=$row.CurrentVersion; AvailableVersion=$row.AvailableVersion; Source=$row.Source
            Action='资源更新'; Url=$row.Url; Launch=''; Note=$row.Note; Excluded='否'; ManualOnly=$false
        }
    })
    [pscustomobject]@{ Rows=@($rows | Sort-Object Name); Updates=$updates; Errors=$errors }
}

function Invoke-USLocalOllama {
    param([ValidateSet('tags','copy','pull')][string]$Endpoint, [hashtable]$Body, [int]$TimeoutSec = 5)
    if ($env:OLLAMA_HOST -and $env:OLLAMA_HOST -notmatch '^(?:http://)?(?:127\.0\.0\.1|localhost)(?::11434)?/?$') {
        throw 'Ollama 使用非默认本地地址。'
    }
    $request = @{ Uri="http://127.0.0.1:11434/api/$Endpoint"; TimeoutSec=$TimeoutSec; MaximumRedirection=0; ErrorAction='Stop' }
    if ($Body) {
        $request.Method='Post'
        $request.ContentType='application/json'
        $request.Body=$Body | ConvertTo-Json -Compress
    }
    return (Invoke-RestMethod @request)
}

function Get-USLocalOllamaTags {
    if ($env:OLLAMA_HOST -and $env:OLLAMA_HOST -notmatch '^(?:http://)?(?:127\.0\.0\.1|localhost)(?::11434)?/?$') {
        throw 'Ollama 使用非默认本地地址。'
    }
    try { return (Invoke-USLocalOllama -Endpoint tags -TimeoutSec 2) } catch { }
    $command = Get-Command ollama.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $exe = if ($command) { $command.Source } else { Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe' }
    $sig = Get-AuthenticodeSignature -LiteralPath $exe -ErrorAction Stop
    if ($sig.Status -ne 'Valid' -or
        $sig.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) -ne 'Ollama Inc.') {
        throw '无法核实官方 Ollama 客户端签名。'
    }
    Start-Process -FilePath $exe -ArgumentList 'serve' -WindowStyle Hidden -ErrorAction Stop
    for ($attempt = 0; $attempt -lt 6; $attempt++) {
        Start-Sleep -Milliseconds 500
        try { return (Invoke-USLocalOllama -Endpoint tags -TimeoutSec 2) } catch { }
    }
    throw 'Ollama 本地服务未就绪。'
}

function Update-USOllamaModel {
    param([string]$Name, [string]$Tag, [string]$Current, [string]$Target)
    $root = Get-USOllamaModelsRoot
    if (-not $root) { throw '找不到当前用户的 Ollama 模型目录。' }
    $path = Join-Path $root "manifests\registry.ollama.ai\library\$Name\$Tag"
    $model = Get-USOllamaModelRecord -File (Get-Item -LiteralPath $path -ErrorAction Stop) -Root $root
    if (-not $model.Downloaded -or -not $model.ManifestHash -or $model.Version -ne $Current -or
        (Get-USOllamaOfficialVersion -Url $model.RegistryUrl) -ne $Target) {
        throw '模型来源、已装版本或官方目标已变化，请重新扫描。'
    }
    $tags = Get-USLocalOllamaTags
    if (-not ($tags.models | Where-Object { $_.name -ceq $model.Ref -and $_.digest -eq $model.ManifestHash })) {
        throw 'Ollama 服务使用的不是已核实的本机模型。'
    }
    $backupName = "updatescan-backup/$($Name):$($Tag.Substring(0,[Math]::Min(64,$Tag.Length)))-$($model.ManifestHash.Substring(0,16).ToLowerInvariant())"
    $backup = $tags.models | Where-Object name -ceq $backupName | Select-Object -First 1
    if ($backup -and $backup.digest -ne $model.ManifestHash) { throw '旧版本别名已被其他模型使用。' }
    if (-not $backup) { $null = Invoke-USLocalOllama -Endpoint copy -Body @{source=$model.Ref;destination=$backupName} }
    $tags = Invoke-USLocalOllama -Endpoint tags
    if (-not ($tags.models | Where-Object { $_.name -ceq $backupName -and $_.digest -eq $model.ManifestHash }) -or
        (Get-USFileHash -LiteralPath $path -ErrorAction Stop) -ne $model.ManifestHash) {
        throw '未能确认旧模型备份，或当前模型已被其他操作修改。'
    }
    try { $null = Invoke-USLocalOllama -Endpoint pull -Body @{model=$model.Ref;stream=$false} -TimeoutSec 1800 }
    catch { throw "Ollama 拉取失败或超时，旧版已保留为 $backupName。" }
    $after = Get-USOllamaModelRecord -File (Get-Item -LiteralPath $path -ErrorAction Stop) -Root $root
    if ($after.Version -ne $Target) { throw "未回验到官方目标，旧版已保留为 $backupName。" }
    return "已核对目标模型摘要。旧版保留为 $backupName。"
}

function Get-USRuntimeResourceInstaller {
    param($Installed, [string]$Target)
    $arch = [string]$Installed.Architecture
    if ($arch -notin 'x86','x64','arm64') { return }
    if ($Installed.Id -eq "resource:vc14:$arch" -and $Target -match '^14\.\d+\.\d+(?:\.\d+)?$') {
        return @{ Url="https://aka.ms/vc14/vc_redist.$arch.exe"; ExactFileVersion=$true; Sha512='' }
    }
    if ($Installed.PackageId -notmatch '^Microsoft\.DotNet\.(Runtime|DesktopRuntime|AspNetCore|SDK)\.([1-9]\d?)$') { return }
    $major = [int]$Matches[2]
    $manifest = Get-USDotNetReleaseManifest -Major $major
    $component = Get-USDotNetReleaseComponent -Manifest $manifest -PackageId $Installed.PackageId
    if ($component.version -ne $Target) { return }
    $files = @($component.files | Where-Object {
        $_.rid -eq "win-$arch" -and $_.name -match '\.exe$' -and $_.hash -match '^[0-9a-f]{128}$' -and
        $_.url -match '^https://(builds\.dotnet\.microsoft\.com|download\.visualstudio\.microsoft\.com|dotnetcli\.blob\.core\.windows\.net|dotnetcli\.azureedge\.net)/[^?#]+\.exe$'
    })
    if ($files.Count -eq 1) { return @{ Url=[string]$files[0].url; ExactFileVersion=$false; Sha512=[string]$files[0].hash } }
}

function Install-USRuntimeResource {
    param([string]$Id, [string]$Target, [scriptblock]$OnStage, [scriptblock]$OnProgress, $Result)
    if ($Target -notmatch '^[1-9]\d?\.\d+\.\d+(?:\.\d+)?$') { throw '运行库目标版本无效。' }
    $installed = Get-USInstalledRuntimeResources | Where-Object Id -eq $Id | Select-Object -First 1
    if (-not $installed) { throw '原运行库或架构已变化，请重新扫描。' }
    $Result.Origin = $installed.Source
    if ((Compare-Version -A $installed.CurrentVersion -B $Target) -in @(0,1)) {
        $Result.Ok = $true; $Result.ExitCode = 0
        $Result.Msg = "同架构运行库已达到目标 $($installed.CurrentVersion)。"
        return
    }
    $spec = Get-USRuntimeResourceInstaller -Installed $installed -Target $Target
    if (-not $spec) { throw '微软发布目标已变化，或当前架构的官方安装包无法核实。请重新扫描。' }
    $folder = Get-USInstallerDownloadDirectory
    [void][IO.Directory]::CreateDirectory($folder)
    $file = Join-Path $folder ('{0}_{1}.exe' -f $Id.Replace(':','_'), $Target)
    $lock = [IO.FileStream]::new("$file.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
        [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
    try {
        if ($OnStage) { & $OnStage 'download' | Out-Null }
        $download = Invoke-USDownloadFile -Url $spec.Url -OutFile $file -OnProgress $OnProgress -PublisherHashRequired:([bool]$spec.Sha512)
        if (-not $download.Ok) { throw "微软运行库下载失败：$($download.Error)" }
        if ($OnStage) { & $OnStage 'verify' | Out-Null }
        if ($spec.Sha512 -and (Get-USFileHash -LiteralPath $file -Algorithm SHA512) -ne $spec.Sha512) { throw '安装包与微软发布清单的 SHA512 不一致。' }
        $check = Test-USInstallerPackage -Path $file
        $microsoftSigner = $check.SignerName -eq 'Microsoft Corporation' -or
            ($spec.Sha512 -and $check.SignerName -eq '.NET' -and $check.Signer -match '(?:^|,\s*)O=Microsoft Corporation(?:,|$)')
        if (-not $check.Ok -or -not $microsoftSigner) { throw '微软安装包数字签名无法核实。' }
        if ($spec.ExactFileVersion -and (Compare-Version -A $check.FileVersion -B $Target) -ne 0) {
            throw "微软当前发布包版本为 $($check.FileVersion)，与目录目标 $Target 不一致。"
        }
        if ($OnStage) { & $OnStage 'install' | Out-Null }
        $run = Invoke-USSilentInstall -Path $file -Type 'exe' -Arguments '/install /quiet /norestart' -AllowElevation
        $Result.ExitCode = $run.ExitCode
        $Result.TerminationUnconfirmed = [bool]$run.TerminationUnconfirmed
        if ($Result.TerminationUnconfirmed) { throw '运行库安装进程结束状态未确认，已暂停后续安装。' }
        for ($attempt = 0; $attempt -lt 5; $attempt++) {
            $after = Get-USInstalledRuntimeResources | Where-Object Id -eq $Id | Select-Object -First 1
            $difference = Compare-Version -A $after.CurrentVersion -B $Target
            if ($null -ne $difference -and $difference -ge 0) {
                $Result.Ok = $true
                $Result.Msg = "已核对同架构运行库 $($after.CurrentVersion)。"
                if ($run.ExitCode -in @(1641,3010)) { $Result.Msg += ' 安装器要求重启。' }
                elseif (-not $run.TimedOut) { [void](Remove-USDownloadedInstaller -Path $file) }
                return
            }
            if ($attempt -lt 4) { Start-Sleep -Milliseconds 750 }
        }
        if ($run.ExitCode -in @(1641,3010)) {
            $Result.Pending = $true; $Result.Msg = '安装器要求重启。重启后重新扫描回验。'
        } else {
            throw "未回验到目标 $Target（退出码 $($run.ExitCode)）。$($run.Note)"
        }
    } finally { $lock.Dispose() }
}

function Invoke-USAppResourceUpdate {
    param($Item, [switch]$UserAuthorized, [scriptblock]$OnStage, [scriptblock]$OnProgress)
    $result = [pscustomobject]@{ Ok=$false; Pending=$false; ExitCode=-1; Msg=''; Origin=''; TerminationUnconfirmed=$false }
    if (-not $UserAuthorized -or $Item.Action -ne '资源更新' -or $Item.Excluded -eq '是') {
        $result.Msg = '应用资源更新需要明确勾选。'
        return $result
    }
    $id = [string]$Item.Id
    $target = [string]$Item.AvailableVersion
    $modelId = [regex]::Match($id, '^resource:ollama:registry\.ollama\.ai/library/([a-z0-9_][a-z0-9_.-]{0,127})/([A-Za-z0-9_][A-Za-z0-9_.-]{0,127})$')
    try {
        if ($id -match '^resource:(?:dotnet:(?:Runtime|DesktopRuntime|AspNetCore|SDK):[1-9]\d?:|vc14:)(?:x64|x86|arm64)$') {
            Install-USRuntimeResource -Id $id -Target $target -OnStage $OnStage -OnProgress $OnProgress -Result $result
            return $result
        }
        if ($modelId.Success -and $target -match '^[a-f0-9]{64}$' -and [string]$Item.CurrentVersion -match '^[a-f0-9]{64}$') {
            $result.Origin = 'Ollama 模型'
            if ($OnStage) { & $OnStage 'download' | Out-Null }
            $result.Msg = Update-USOllamaModel -Name $modelId.Groups[1].Value -Tag $modelId.Groups[2].Value -Current $Item.CurrentVersion -Target $target
        } elseif ($id -match '^resource:workshop:([1-9]\d{0,9}):([1-9]\d{0,19})$') {
            $appId, $itemId = $Matches[1], $Matches[2]
            $result.Origin = 'Steam 创意工坊'
            $root = Get-USSteamRoot
            $resource = Get-USSteamWorkshopResources -Root $root -AppId $appId -ItemId $itemId
            if (-not $resource -or $target -notmatch '^[1-9]\d{0,19}$') { throw '工坊资源已不可用，请重新扫描。' }
            if ($resource.CurrentVersion -eq $target -and $resource.Status -ne 'Steam 工坊多库副本') {
                $result.Msg = "已核对工坊资源 Manifest $target。"
            } else {
                if (-not $resource.CanUpdate -or $resource.AvailableVersion -ne $target) { throw '工坊目标已变化，请重新扫描。' }
                Start-USSteamNativeUpdate -Root $root
                $result.Pending = $true; $result.ExitCode = 0
                $result.Msg = '已交给 Steam 创意工坊下载队列，完成后重新扫描可核对 Manifest ID。'
                return $result
            }
        } else { throw '资源身份或目标版本无法核实。' }
        $result.Ok = $true; $result.ExitCode = 0
    } catch { $result.Msg = $_.Exception.Message }
    return $result
}
