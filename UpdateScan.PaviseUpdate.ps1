#Requires -Version 5.1
param(
    [Parameter(Mandatory)][ValidatePattern('^3\.[34]\.\d+\.\d+$')][string]$TargetVersion,
    [Parameter(Mandatory)][string]$ResultFile
)

$ErrorActionPreference = 'Stop'
$receipt = [ordered]@{Ok=$false; InProgress=$false; Version=''; Message=''}

function Find-PaviseControl($Root, [string]$Property, [string[]]$Values) {
    foreach ($value in $Values) {
        $propertyId = if ($Property -eq 'Id') {
            [Windows.Automation.AutomationElement]::AutomationIdProperty
        } else {
            [Windows.Automation.AutomationElement]::NameProperty
        }
        $condition = [Windows.Automation.PropertyCondition]::new($propertyId,$value)
        foreach ($control in $Root.FindAll([Windows.Automation.TreeScope]::Descendants,$condition)) {
            if ($control.Current.IsEnabled -and -not $control.Current.IsOffscreen) { $control }
        }
    }
}

function Find-PaviseProcessWindow($Desktop, [int]$ProcessId) {
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::ProcessIdProperty,$ProcessId)
    foreach ($window in $Desktop.FindAll([Windows.Automation.TreeScope]::Children,$condition)) {
        if (-not $window.Current.IsOffscreen -and $window.Current.ProcessId -eq $ProcessId) { $window }
    }
}

function Find-PaviseMainWindow($Desktop, [int]$ProcessId) {
    foreach ($window in Find-PaviseProcessWindow $Desktop $ProcessId) {
        if ($window.Current.Name -eq 'PAVISE AUTO' -and $window.Current.ClassName -like 'WindowsForms10.Window*') {
            [pscustomobject]@{ Window=$window; ProcessId=$ProcessId }
        }
    }
}

function Find-PaviseUpdateWindow($Desktop, [int]$ProcessId) {
    $titles = @('Pavise 软件更新','Pavise software update')
    $handles = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($window in Find-PaviseProcessWindow $Desktop $ProcessId) {
        $candidates = @($window) + @(Find-PaviseControl $window Id 'SelfUpdateDialog') +
            @(Find-PaviseControl $window Name $titles)
        foreach ($candidate in $candidates) {
            $identity = $candidate.Current
            if (($identity.AutomationId -eq 'SelfUpdateDialog' -or $identity.Name -in $titles) -and
                $identity.ControlType.ProgrammaticName -eq 'ControlType.Window' -and
                $identity.ProcessId -eq $ProcessId -and $identity.NativeWindowHandle -and $identity.IsEnabled -and
                $handles.Add($identity.NativeWindowHandle)) { $candidate }
        }
    }
}

function Find-PaviseMainControl($Desktop, [int]$ProcessId, [string]$Property, [string[]]$Values,
    [switch]$InNavigation, [string[]]$FallbackNames, [int]$LegacyRole = 43) {
    foreach ($main in Find-PaviseMainWindow $Desktop $ProcessId) {
        $containers = if ($InNavigation) {
            $navigation = @(Find-PaviseControl $main.Window Id 'MainNavigation')
            if (-not $navigation) { $navigation = @(Find-PaviseControl $main.Window Name @('导航','Navigation')) }
            if ($navigation) { $navigation } else { $main.Window }
        } else { $main.Window }
        $found = $false
        foreach ($container in $containers) {
            $controls = @(Find-PaviseControl $container $Property $Values)
            if (-not $controls -and $FallbackNames) {
                $controls = @(Find-PaviseControl $container Name $FallbackNames)
            }
            if ($InNavigation -and $container -eq $main.Window) {
                $controls = @($controls | Where-Object { $_.Current.ControlType.ProgrammaticName -eq 'ControlType.TabItem' })
            }
            foreach ($control in $controls) {
                $found = $true
                [pscustomobject]@{ Control=$control; Window=$main.Window }
            }
        }
        if (-not $found) {
            $names = if ($Property -eq 'Name') { $Values } else { $FallbackNames }
            if ($names) {
                foreach ($control in Find-PaviseLegacyControl $main.Window $names $LegacyRole) {
                    [pscustomobject]@{ Control=$control; Window=$main.Window }
                }
            }
        }
    }
}

function Find-PaviseLegacyControl($Window, [string[]]$Names, [int]$Role) {
    $current = $Window.Current
    if ($current.NativeWindowHandle) {
        [UpdateScan.PaviseWindow]::FindLegacy([IntPtr]$current.NativeWindowHandle,$current.ProcessId,$Names,$Role)
    }
}

function Request-PaviseMainWindow {
    $signal = $null
    try {
        $signal = [Threading.EventWaitHandle]::OpenExisting('Global\Pavise_ShowPanel',
            [Security.AccessControl.EventWaitHandleRights]::Modify)
        return $signal.Set()
    } catch [Threading.WaitHandleCannotBeOpenedException] { return $false }
    catch [UnauthorizedAccessException] { return $false }
    finally { if ($signal) { $signal.Dispose() } }
}

function Wait-PaviseControl([scriptblock]$Find, [string]$Label) {
    $until = [DateTime]::UtcNow.AddSeconds(12)
    do {
        try { $matchesFound = @(& $Find) } catch [Windows.Automation.ElementNotAvailableException] { $matchesFound = @() }
        if ($matchesFound.Count -eq 1) { return $matchesFound[0] }
        if ($matchesFound.Count -gt 1) { throw "Pavise 控件不唯一：$Label" }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $until)
    throw "未找到可操作的 Pavise 控件：$Label。请确认客户端没有处于游戏守护或维护状态。"
}

function Invoke-PaviseControl($Control, $WindowControl, [string]$Label, [switch]$Tab) {
    $owner = $WindowControl.Current
    $root = [IntPtr]$owner.NativeWindowHandle
    if ($Control -is [UpdateScan.PaviseWindow+LegacyControl]) {
        if ($Control.Activate($root, $owner.ProcessId)) { return }
        throw "Pavise「$Label」已识别，但无法执行原厂控件动作。"
    }
    $current = $Control.Current
    if ($current.ProcessId -ne $owner.ProcessId -or -not $current.IsEnabled -or $current.IsOffscreen -or
        -not [UpdateScan.PaviseWindow]::IsActionWindow($root, $root, $owner.ProcessId)) {
        throw "Pavise「$Label」的窗口、进程或可操作状态已变化。"
    }
    $role = if ($Tab) { 37 } else { 43 }
    if ($current.Name) {
        $legacy = @(Find-PaviseLegacyControl $WindowControl @($current.Name) $role)
        if ($legacy.Count -eq 1 -and $legacy[0].Activate($root, $owner.ProcessId)) { return }
    }
    # 原厂 PillButton 的 Enter 动作直接调用 PerformClick。仅发往该按钮本身的句柄。
    $handle = $current.NativeWindowHandle
    if (-not $Tab -and $handle -and $current.ControlType -eq [Windows.Automation.ControlType]::Button -and
        [UpdateScan.PaviseWindow]::ActivateButton([IntPtr]$handle, $root, $owner.ProcessId)) { return }
    $pattern = $null
    if ($Tab -and $Control.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
        try { $pattern.Select(); return } catch [InvalidOperationException] { }
    }
    if ($Control.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
        try { $pattern.Invoke(); return } catch [InvalidOperationException] { }
    }
    if (-not $handle) {
        $walker = [Windows.Automation.TreeWalker]::RawViewWalker
        $ancestor = $walker.GetParent($Control)
        while ($ancestor -and $ancestor.Current.ProcessId -eq $owner.ProcessId) {
            $handle = $ancestor.Current.NativeWindowHandle
            if ($handle) { break }
            $ancestor = $walker.GetParent($ancestor)
        }
    }
    if (-not $handle) { $handle = $owner.NativeWindowHandle }
    $rect = $current.BoundingRectangle
    if ($rect.IsEmpty -or $rect.Width -lt 2 -or $rect.Height -lt 2 -or
        -not [UpdateScan.PaviseWindow]::Click([IntPtr]$handle,$root,$current.ProcessId,
            [int]($rect.X + $rect.Width / 2),[int]($rect.Y + $rect.Height / 2))) {
        throw "Pavise「$Label」已识别，但原厂动作不可用，且无法确认目标控件未被遮挡。"
    }
}

try {
    Import-Module (Join-Path $PSScriptRoot 'UpdateScan.Shared.psm1') -Force -DisableNameChecking
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    if (-not (Test-USIsElevated) -or $sessionId -eq 0 -or -not [Environment]::UserInteractive) {
        throw 'Pavise 原厂更新需要登录的 Windows 桌面和管理员权限。'
    }
    $state = Get-USPaviseInstallState
    $path = $state.Path
    $localVersion = $state.Version
    $receipt.Version = [string]$localVersion
    $target = [version]$TargetVersion
    $startupPath = $state.StartupPath
    if ($localVersion -lt [version]'3.3.1.3') { throw '当前 Pavise 版本的更新控件尚未验证。' }
    if ($localVersion -ge $target -and (-not $startupPath -or $state.StartupVersion -ge $target)) {
        $receipt.Ok = $true
        $receipt.Message = "Pavise 已达到目标版本 $localVersion。"
        return
    }

    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,WindowsBase
    Add-Type -ReferencedAssemblies 'Accessibility.dll' -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Accessibility;
namespace UpdateScan {
    public static class PaviseWindow {
        private const int PageTab = 37;
        private const int UnavailableOrHidden = 0x18001;
        [StructLayout(LayoutKind.Sequential)] private struct Point { public int X, Y; }
        [StructLayout(LayoutKind.Sequential)] private struct Rect { public int Left, Top, Right, Bottom; }
        private delegate bool WindowVisitor(IntPtr window, IntPtr state);
        [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr parent, WindowVisitor visitor, IntPtr state);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr h, out int pid);
        [DllImport("user32.dll")] private static extern bool ScreenToClient(IntPtr h, ref Point p);
        [DllImport("user32.dll")] private static extern bool GetClientRect(IntPtr h, out Rect rect);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] private static extern bool IsWindowEnabled(IntPtr h);
        [DllImport("user32.dll")] private static extern bool IsChild(IntPtr parent, IntPtr child);
        [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr h, uint flags);
        [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr h);
        [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Point p);
        [DllImport("user32.dll")] private static extern IntPtr SendMessageTimeout(IntPtr h, uint m, UIntPtr w, IntPtr l, uint flags, uint timeout, out UIntPtr result);
        [DllImport("oleacc.dll")] private static extern int AccessibleObjectFromWindow(
            IntPtr window, uint objectId, ref Guid interfaceId, [MarshalAs(UnmanagedType.Interface)] out IAccessible accessible);
        [DllImport("oleacc.dll")] private static extern int AccessibleChildren(IAccessible accessible, int start, int count,
            [Out, MarshalAs(UnmanagedType.LPArray, ArraySubType = UnmanagedType.Struct, SizeParamIndex = 2)] object[] children,
            out int obtained);
        [DllImport("oleacc.dll")] private static extern int WindowFromAccessibleObject(IAccessible accessible, out IntPtr window);

        public sealed class LegacyControl {
            internal IAccessible Target;
            internal object Child;
            internal IntPtr Handle;
            internal int Role;
            internal bool NativeButton;
            public string Name { get; internal set; }

            public bool Activate(IntPtr root, int expectedPid) {
                if (!IsActionWindow(Handle, root, expectedPid)) return false;
                try {
                    if (!String.Equals(Target.get_accName(Child), Name, StringComparison.Ordinal) ||
                        !MatchesRoleAndState(Target, Child, Role)) return false;
                    if (Role == PageTab) {
                        Target.accDoDefaultAction(Child);
                        return true;
                    }
                    if (NativeButton && ActivateButton(Handle, root, expectedPid)) return true;
                    int left, top, width, height;
                    Target.accLocation(out left, out top, out width, out height, Child);
                    return width > 1 && height > 1 &&
                        Click(Handle, root, expectedPid, left + width / 2, top + height / 2);
                } catch (COMException) { return false; }
            }
        }

        private static bool IsOwnedVisibleWindow(IntPtr handle, int expectedPid) {
            int ownerPid;
            return handle != IntPtr.Zero && GetWindowThreadProcessId(handle, out ownerPid) != 0 &&
                ownerPid == expectedPid && IsWindowVisible(handle);
        }

        public static bool IsActionWindow(IntPtr handle, IntPtr root, int expectedPid) {
            return IsOwnedVisibleWindow(root, expectedPid) && IsWindowEnabled(root) &&
                IsOwnedVisibleWindow(handle, expectedPid) && IsWindowEnabled(handle) &&
                (handle == root || IsChild(root, handle));
        }

        public static bool ActivateButton(IntPtr handle, IntPtr root, int expectedPid) {
            if (handle == root || !IsActionWindow(handle, root, expectedPid)) return false;
            UIntPtr ignored;
            return SendMessageTimeout(handle, 0x0100, (UIntPtr)13, new IntPtr(0x001C0001),
                2, 1500, out ignored) != IntPtr.Zero;
        }

        public static LegacyControl[] FindLegacy(IntPtr root, int expectedPid, string[] names, int role) {
            var matches = new List<LegacyControl>();
            if (!IsOwnedVisibleWindow(root, expectedPid)) return matches.ToArray();
            var seen = new HashSet<string>();
            var wanted = new HashSet<string>(names, StringComparer.OrdinalIgnoreCase);
            EnumChildWindows(root, delegate(IntPtr handle, IntPtr state) {
                if (!IsOwnedVisibleWindow(handle, expectedPid)) return true;
                try {
                    Guid accessibilityId = typeof(IAccessible).GUID;
                    IAccessible accessible;
                    if (AccessibleObjectFromWindow(handle, 0xfffffffc, ref accessibilityId, out accessible) != 0 ||
                        accessible == null) return true;
                    MatchLegacy(accessible, 0, handle, expectedPid, role, wanted, seen, matches);
                    if (role != PageTab || accessible.accChildCount <= 0) return true;
                    object[] children = new object[Math.Min(64, accessible.accChildCount)];
                    int count;
                    if (AccessibleChildren(accessible, 0, children.Length, children, out count) < 0) return true;
                    for (int index = 0; index < count; index++) {
                        var childObject = children[index] as IAccessible;
                        if (childObject != null) MatchLegacy(childObject, 0, handle, expectedPid, role, wanted, seen, matches);
                        else if (children[index] is int) MatchLegacy(accessible, children[index], handle, expectedPid, role, wanted, seen, matches);
                    }
                } catch (COMException) { }
                return true;
            }, IntPtr.Zero);
            return matches.ToArray();
        }

        private static void MatchLegacy(IAccessible accessible, object child, IntPtr fallbackHandle, int expectedPid,
            int role, HashSet<string> names, HashSet<string> seen, List<LegacyControl> matches) {
            try {
                string name = accessible.get_accName(child);
                if (!names.Contains(name ?? "") || !MatchesRoleAndState(accessible, child, role)) return;
                int left, top, width, height;
                accessible.accLocation(out left, out top, out width, out height, child);
                if (width < 2 || height < 2) return;
                IntPtr handle;
                if (WindowFromAccessibleObject(accessible, out handle) != 0 || handle == IntPtr.Zero) handle = fallbackHandle;
                if (!IsOwnedVisibleWindow(handle, expectedPid)) return;
                int x = left + width / 2, y = top + height / 2;
                if (!seen.Add(role + ":" + x + ":" + y + ":" + name)) return;
                matches.Add(new LegacyControl {
                    Target = accessible, Child = child, Handle = handle, Role = role, Name = name,
                    NativeButton = role == 43 && child is int && (int)child == 0 && handle == fallbackHandle
                });
            } catch (COMException) { }
        }

        private static bool MatchesRoleAndState(IAccessible accessible, object child, int role) {
            object actualRole = accessible.get_accRole(child);
            object state = accessible.get_accState(child);
            return actualRole is int && (int)actualRole == role && state is int &&
                ((int)state & UnavailableOrHidden) == 0;
        }

        public static bool Click(IntPtr h, IntPtr root, int expectedPid, int x, int y) {
            Point p = new Point { X = x, Y = y };
            Rect rect;
            if (!IsActionWindow(h, root, expectedPid)) return false;
            SetForegroundWindow(GetAncestor(h, 2));
            IntPtr hit = WindowFromPoint(p);
            if (!IsActionWindow(hit, root, expectedPid) || (hit != h && !IsChild(h, hit))) return false;
            if (!ScreenToClient(hit, ref p) || !GetClientRect(hit, out rect) ||
                p.X < 0 || p.Y < 0 || p.X >= rect.Right || p.Y >= rect.Bottom || p.X > 32767 || p.Y > 32767) return false;
            IntPtr pos = new IntPtr((p.Y << 16) | p.X);
            UIntPtr ignored;
            bool down = SendMessageTimeout(hit, 0x0201, (UIntPtr)1, pos, 2, 1500, out ignored) != IntPtr.Zero;
            bool up = SendMessageTimeout(hit, 0x0202, UIntPtr.Zero, pos, 2, 1500, out ignored) != IntPtr.Zero;
            return down && up;
        }
    }
}
'@
    $allowedPaths = @(@($path,$startupPath) | Where-Object { $_ })
    if (@(Get-Process -Name 'Pavise.Update' -ErrorAction SilentlyContinue | Where-Object SessionId -eq $sessionId).Count -gt 0) {
        $receipt.InProgress = $true
        throw 'Pavise 原厂更新已经运行，请等它完成。'
    }
    $processNames = @($allowedPaths | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) } | Sort-Object -Unique)
    $old = @(Get-Process -Name $processNames -ErrorAction SilentlyContinue | Where-Object {
        $_.SessionId -eq $sessionId -and $_.Path -in $allowedPaths
    })
    if ($old.Count -gt 1) { throw '当前会话中存在多个 Pavise 实例。' }
    $desktop = [Windows.Automation.AutomationElement]::RootElement
    $visibleMain = @()
    if ($old) {
        try { $visibleMain = @(Find-PaviseMainWindow $desktop $old[0].Id) }
        catch [Windows.Automation.ElementNotAvailableException] { }
    }
    if (-not $visibleMain -and (-not $old -or -not (Request-PaviseMainWindow))) {
        Start-Process -FilePath $path -WorkingDirectory (Split-Path -Parent $path)
    }
    $main = Wait-PaviseControl {
        foreach ($process in @(Get-Process -Name $processNames -ErrorAction SilentlyContinue | Where-Object {
            $_.SessionId -eq $sessionId -and $_.Path -in $allowedPaths
        })) {
            Find-PaviseMainWindow $desktop $process.Id
        }
    } '主窗口（PAVISE AUTO）'
    $ownerId = $main.ProcessId
    $owner = Get-Process -Id $ownerId -ErrorAction SilentlyContinue
    if (-not $owner -or $owner.SessionId -ne $sessionId -or $owner.Path -notin $allowedPaths) {
        throw 'Pavise 窗口所属进程已退出或改变，请重新扫描。'
    }
    $openDialogs = @(Find-PaviseUpdateWindow $desktop $ownerId)
    if ($openDialogs.Count -gt 1) { throw 'Pavise 原厂更新窗口不唯一。' }
    if (-not $openDialogs) {
        $settings = Wait-PaviseControl {
            Find-PaviseMainControl $desktop $ownerId Name @('设置','Settings','設定','Configurações') -InNavigation -LegacyRole 37
        } '设置'
        Invoke-PaviseControl $settings.Control $settings.Window '设置' -Tab
        $about = Wait-PaviseControl {
            Find-PaviseMainControl $desktop $ownerId Id 'SettingsCategory3' -FallbackNames @('关于','About','バージョン情報','Sobre') -LegacyRole 37
        } '关于'
        Invoke-PaviseControl $about.Control $about.Window '关于' -Tab
        $check = Wait-PaviseControl {
            Find-PaviseMainControl $desktop $ownerId Id 'aboutWebsiteDownload' -FallbackNames @('检查与更新','Check for updates')
        } '检查与更新'
        Invoke-PaviseControl $check.Control $check.Window '检查与更新'
    }
    $dialog = Wait-PaviseControl { Find-PaviseUpdateWindow $desktop $ownerId } '原厂更新窗口'
    $start = Wait-PaviseControl {
        $button = @(Find-PaviseControl $dialog Id 'UpdateStart')
        if (-not $button) { $button = @(Find-PaviseControl $dialog Name @('立即更新','Update now')) }
        if ($button) { $button } else { Find-PaviseLegacyControl $dialog @('立即更新','Update now') 43 }
    } '立即更新'
    $receipt.InProgress = $true
    Invoke-PaviseControl $start $dialog '立即更新'
    $deadline = [DateTime]::UtcNow.AddSeconds(240)
    do {
        Start-Sleep -Seconds 2
        $newVersion = Get-USPaviseFileVersion -Path $path
        $newStartup = if ($startupPath) { Get-USPaviseStartupPath }
        $activeHelper = @(Get-Process -Name 'Pavise.Update' -ErrorAction SilentlyContinue | Where-Object SessionId -eq $sessionId)
        $owner.Refresh()
        if (-not $owner.HasExited -and -not $activeHelper) {
            try {
                $retry = @(Find-PaviseControl $dialog Id 'UpdateStart' | Where-Object {
                    $_.Current.Name -in @('重试自动更新','Retry automatic update','重新检查','Check again')
                })
                if ($retry.Count -eq 1) {
                    $receipt.InProgress = $false
                    throw 'Pavise 原厂更新器报告本次更新未完成，详情见客户端窗口。'
                }
            } catch [Windows.Automation.ElementNotAvailableException] { }
        }
        $activePath = if ($newStartup) { $newStartup } else { $path }
        $restarted = @(Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($activePath)) -ErrorAction SilentlyContinue |
            Where-Object { $_.Id -ne $ownerId -and $_.SessionId -eq $sessionId -and $_.Path -eq $activePath })
        if ($owner.HasExited -and $restarted.Count -eq 1 -and -not $activeHelper -and
            $newVersion -ge $target -and (-not $startupPath -or ($newStartup -and (Get-USPaviseFileVersion -Path $newStartup) -ge $target))) {
            $receipt.Version = [string]$newVersion
            $receipt.Ok = $true
            $receipt.InProgress = $false
            $receipt.Message = "Pavise 原厂更新完成，已回验重启版本 $newVersion。"
            return
        }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'Pavise 尚未确认完成更新。原厂更新进程可能仍在执行，请查看其窗口状态。'
} catch {
    $receipt.Message = $_.Exception.Message
} finally {
    [IO.File]::WriteAllText($ResultFile,($receipt | ConvertTo-Json -Compress),[Text.UTF8Encoding]::new($false))
    if (-not $receipt.Ok) { exit 1 }
}
