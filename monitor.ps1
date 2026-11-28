<#
    monitor.ps1 - Roblox Official Monitoring Tool.
    imtheo offsets. Client-rect + DPI anchoring. Cached entities + per-frame minimal reads = near-zero lag.
    Distance-scaled dots.
    Console hidden by default; all output goes to monitor.log. Use -ShowConsole for the old behavior.
    Exit: hold ] for 800ms (tune with -ExitHoldMs).

    MENU:
    - INSERT opens/closes the menu.
    - Drag only the top MONITOR bar.
    - Checkbox toggles player dots.
#>

[CmdletBinding()]
param(
    [string]$ProcessName = 'RobloxPlayerBeta',
    [int]$IntervalMs = 1000,
    [string]$OffsetsUrl = 'https://offsets.imtheo.lol/offsets.hpp',
    [int]$Seconds = 0,
    [int]$ExitHoldMs = 800,
    [Switch]$Child,
    [Switch]$NoWatchdog,
    [Switch]$NoOverlay,
    [Switch]$ShowConsole,
    [string]$LogPath = ''
)

$ErrorActionPreference = 'Stop'

# ---- SAFEGUARD: Enforce STA mode for WPF overlay ----
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    Write-Host '[!] FATAL: Overlay requires STA (Single-Threaded Apartment) mode.' -ForegroundColor Red
    Write-Host 'Please launch with: powershell -STA -NoProfile -ExecutionPolicy Bypass -Command "..."' -ForegroundColor Yellow
    exit 1
}

if (-not $LogPath) {
    $logBase = if ($PSScriptRoot) { $PSScriptRoot } else { $env:TEMP }
    $LogPath = Join-Path $logBase 'monitor.log'
}

$script:consoleHwnd = [IntPtr]::Zero
$script:consoleWasVisible = $false
$script:consoleHidden = $false
$script:transcripting = $false

# ---- MENU STATE ----
$script:guiVisible = $false
$script:showDots = $true
$script:menuWindow = $null
$script:insertWasPressed = $false

function Write-Log {
    param([string]$Text, [string]$Colour = 'Gray')
    Write-Host $Text -ForegroundColor $Colour
}

function Add-LogLine {
    param([string]$Text)
    try {
        Add-Content -LiteralPath $LogPath -Value ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $Text) -Encoding UTF8
    } catch { }
}

function Hold-Open {
    param([string]$Title, [string]$Details = '', [string]$Colour = 'Red')
    if ($script:consoleHidden) {
        Add-LogLine "$Title $Details"
        return
    }

    Write-Host ''
    Write-Host '==================================================================' -ForegroundColor $Colour
    Write-Host $Title -ForegroundColor $Colour
    Write-Host '==================================================================' -ForegroundColor $Colour
    if ($Details) { Write-Host $Details }
    Write-Host ''

    if (-not [Console]::IsInputRedirected) {
        try { [void](Read-Host 'Press Enter to close') } catch { }
    }
}

function Restore-Console {
    if ($script:consoleHidden -and $script:consoleWasVisible -and $script:consoleHwnd -ne [IntPtr]::Zero) {
        try { [void][Win32Helper]::ShowWindow($script:consoleHwnd, [Win32Helper]::SW_SHOW) } catch { }
    }
}

function Invoke-Cleanup {
    if ($script:transcripting) {
        try { Stop-Transcript | Out-Null } catch { }
    }

    Restore-Console

    if ($script:menuWindow) {
        try { $script:menuWindow.Close() } catch { }
    }

    if ($script:window) {
        try { $script:window.Close() } catch { }
    }

    # ZERO-TRACE CLEANUP
    if ($LogPath -and (Test-Path -LiteralPath $LogPath)) {
        try { Remove-Item -LiteralPath $LogPath -Force -ErrorAction SilentlyContinue } catch { }
    }

    if ($PSCommandPath -and (Test-Path -LiteralPath $PSCommandPath)) {
        try { Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue } catch { }
    }
}

trap {
    Write-Host ''
    Write-Host '[!] FATAL:' $_.Exception.Message -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor Yellow

    if ($script:window) { try { $script:window.Close() } catch { } }
    if ($script:menuWindow) { try { $script:menuWindow.Close() } catch { } }

    Invoke-Cleanup
    exit 1
}

$win32Signature = @"
using System;
using System.Runtime.InteropServices;

public class Win32Helper {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X, Y; }

    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hWnd, ref POINT lpPoint);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);

    public const int GWL_EXSTYLE = -20;
    public const int WS_EX_TRANSPARENT = 0x00000020;
    public const int WS_EX_LAYERED = 0x00080000;
    public const int WS_EX_NOACTIVATE = 0x08000000;
    public const int SW_HIDE = 0;
    public const int SW_SHOW = 5;
    public const int VK_OEM_6 = 0xDD;
    public const int VK_INSERT = 0x2D;
}
"@

try {
    Add-Type -TypeDefinition $win32Signature -ErrorAction Stop
} catch {
    throw
}

# ---- Hide console window as early as possible ----
if (-not $ShowConsole) {
    $script:consoleHwnd = [Win32Helper]::GetConsoleWindow()
    if ($script:consoleHwnd -ne [IntPtr]::Zero) {
        $script:consoleWasVisible = [Win32Helper]::IsWindowVisible($script:consoleHwnd)
        [void][Win32Helper]::ShowWindow($script:consoleHwnd, [Win32Helper]::SW_HIDE)
        $script:consoleHidden = $true
    }
}

if (-not [Environment]::Is64BitProcess) {
    Hold-Open '[!] need 64-bit PowerShell'
    Restore-Console
    exit 1
}

function Invoke-Watchdog {
    $exe = (Get-Process -Id $PID).Path
    if (-not $exe) {
        $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    }

    $childArgs = @(
        '-STA',
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', ('"{0}"' -f $PSCommandPath),
        '-Child',
        '-ProcessName', $ProcessName,
        '-IntervalMs', $IntervalMs,
        '-OffsetsUrl', $OffsetsUrl,
        '-ExitHoldMs', $ExitHoldMs,
        '-LogPath', ('"{0}"' -f $LogPath)
    )

    if ($Seconds -gt 0) { $childArgs += @('-Seconds', $Seconds) }
    if ($NoOverlay) { $childArgs += '-NoOverlay' }
    if ($ShowConsole) { $childArgs += '-ShowConsole' }

    if ($ShowConsole) {
        Write-Host '[*] starting watched child.' -ForegroundColor Cyan
        $child = Start-Process -FilePath $exe -ArgumentList $childArgs -NoNewWindow -PassThru
    } else {
        Add-LogLine '[watchdog] starting watched child (hidden).'
        $child = Start-Process -FilePath $exe -ArgumentList $childArgs -WindowStyle Hidden -PassThru
    }

    try { $child.WaitForExit() } catch { }

    $code = $null
    try {
        if ($child.HasExited) { $code = $child.ExitCode }
    } catch { }

    Add-LogLine "[watchdog] child ended: $code"

    if ($ShowConsole) {
        Hold-Open "[!] ended: $code"
    }
}

if (-not $Child -and -not $NoWatchdog) {
    if (-not [string]::IsNullOrEmpty($PSCommandPath) -and (Test-Path -LiteralPath $PSCommandPath)) {
        Invoke-Watchdog
        Invoke-Cleanup
        exit
    }
}

# worker: keep all console output in a log file when running hidden
if (-not $ShowConsole -and -not $script:transcripting) {
    try {
        Start-Transcript -Path $LogPath -Append | Out-Null
        $script:transcripting = $true
    } catch { }
}

$engineSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace RbxMem
{
    public static class Mem
    {
        public const uint PROCESS_VM_READ = 0x0010;
        public const uint PROCESS_QUERY_INFORMATION = 0x0400;

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint a, bool b, int pid);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ReadProcessMemory(IntPtr h, IntPtr baseAddr, [Out] byte[] buf, IntPtr size, out IntPtr read);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr h);

        public static IntPtr Open(int pid) {
            return OpenProcess(PROCESS_VM_READ | PROCESS_QUERY_INFORMATION, false, pid);
        }

        public static ulong U64(IntPtr h, ulong a) {
            byte[] b = new byte[8];
            IntPtr r;
            if (!ReadProcessMemory(h, (IntPtr)(long)a, b, (IntPtr)8, out r)) return 0;
            return BitConverter.ToUInt64(b, 0);
        }

        public static byte[] Bytes(IntPtr h, ulong a, int len) {
            if (len <= 0 || len > 0x100000) return null;
            byte[] b = new byte[len];
            IntPtr r;
            if (!ReadProcessMemory(h, (IntPtr)(long)a, b, (IntPtr)len, out r)) return null;
            return b;
        }

        public static string ReadStdString(IntPtr h, ulong a, ulong lenOff) {
            if (a == 0) return null;

            byte[] lb = new byte[4];
            IntPtr r;

            if (!ReadProcessMemory(h, (IntPtr)(long)(a + lenOff), lb, (IntPtr)4, out r)) return null;

            int len = BitConverter.ToInt32(lb, 0);
            if (len < 0 || len > 4096) return null;

            ulong buf = a;
            if (len >= 16) {
                byte[] pb = new byte[8];
                if (!ReadProcessMemory(h, (IntPtr)(long)a, pb, (IntPtr)8, out r)) return null;
                buf = BitConverter.ToUInt64(pb, 0);
            }

            byte[] sb = new byte[len];
            if (!ReadProcessMemory(h, (IntPtr)(long)buf, sb, (IntPtr)len, out r)) return null;

            return Encoding.UTF8.GetString(sb);
        }
    }

    public static class Rbx
    {
        public static Dictionary<string, ulong> Offsets = new Dictionary<string, ulong>(StringComparer.OrdinalIgnoreCase);
        public static ulong StringLengthOffset = 0x10;

        public static ulong OffsetOf(string k) {
            ulong v;
            return Offsets.TryGetValue(k, out v) ? v : 0;
        }

        public static bool HasOffset(string k) {
            return Offsets.ContainsKey(k);
        }

        public static string ReadName(IntPtr h, ulong inst) {
            if (inst == 0) return null;

            ulong hc = OffsetOf("Instance.NameContainer");
            if (hc != 0) {
                ulong holder = Mem.U64(h, inst + hc);
                if (holder != 0) {
                    string s = Mem.ReadStdString(h, holder + OffsetOf("Instance.Name"), StringLengthOffset);
                    if (!string.IsNullOrEmpty(s)) return s;
                }
            }

            return null;
        }

        public static string ReadClass(IntPtr h, ulong inst) {
            if (inst == 0) return null;

            ulong d = Mem.U64(h, inst + OffsetOf("Instance.ClassDescriptor"));
            if (d == 0) return null;

            ulong cp = Mem.U64(h, d + OffsetOf("Instance.ClassName"));
            if (cp == 0) return null;

            return Mem.ReadStdString(h, cp, StringLengthOffset);
        }

        public static List<ulong> Children(IntPtr h, ulong inst) {
            var list = new List<ulong>();
            if (inst == 0) return list;

            ulong cont = Mem.U64(h, inst + OffsetOf("Instance.ChildrenStart"));
            if (cont == 0) return list;

            ulong begin = Mem.U64(h, cont);
            ulong end = Mem.U64(h, cont + OffsetOf("Instance.ChildrenEnd"));

            if (begin == 0 || end == 0 || end <= begin) return list;

            ulong count = (end - begin) / 0x10;
            if (count > 10000) return list;

            for (ulong i = 0; i < count; i++) {
                ulong c = Mem.U64(h, begin + i * 0x10);
                if (c != 0) list.Add(c);
            }

            return list;
        }

        public static ulong FindChildByClass(IntPtr h, ulong inst, string cls) {
            foreach (ulong c in Children(h, inst)) {
                if (string.Equals(ReadClass(h, c), cls, StringComparison.Ordinal)) return c;
            }
            return 0;
        }

        public static ulong FindChild(IntPtr h, ulong inst, string name) {
            foreach (ulong c in Children(h, inst)) {
                if (string.Equals(ReadName(h, c), name, StringComparison.Ordinal)) return c;
            }
            return 0;
        }

        public static float[] ReadPosition(IntPtr h, ulong prim, ulong posOff) {
            if (prim == 0) return null;

            byte[] pb = Mem.Bytes(h, prim + posOff, 12);
            if (pb == null) return null;

            float[] p = new float[3];
            p[0] = BitConverter.ToSingle(pb, 0);
            p[1] = BitConverter.ToSingle(pb, 4);
            p[2] = BitConverter.ToSingle(pb, 8);

            if (p[0] == 0f && p[1] == 0f && p[2] == 0f) return null;

            return p;
        }

        public static float[] WorldToScreen(IntPtr h, ulong vmAddr, float[] wp, float sw, float sh) {
            byte[] vb = Mem.Bytes(h, vmAddr, 64);
            if (vb == null) return null;

            float[] vm = new float[16];
            Buffer.BlockCopy(vb, 0, vm, 0, 64);

            float w = vm[12] * wp[0] + vm[13] * wp[1] + vm[14] * wp[2] + vm[15];
            if (w <= 0.01f) return null;

            float x = vm[0] * wp[0] + vm[1] * wp[1] + vm[2] * wp[2] + vm[3];
            float y = vm[4] * wp[0] + vm[5] * wp[1] + vm[6] * wp[2] + vm[7];

            float ndx = x / w;
            float ndy = y / w;

            if (ndx < -1.05f || ndx > 1.05f || ndy < -1.05f || ndy > 1.05f) return null;
            if (Math.Abs(x) < 0.005f && Math.Abs(y) < 0.005f) return null;

            return new float[] {
                (sw / 2f) * (1f + ndx),
                (sh / 2f) * (1f - ndy),
                w
            };
        }
    }
}
'@

try {
    if (-not ([System.Management.Automation.PSTypeName]'RbxMem.Mem').Type) {
        Add-Type -TypeDefinition $engineSource -Language CSharp -ErrorAction Stop
    }
    Write-Host '[+] engine loaded' -ForegroundColor Green
} catch {
    Write-Host "[!] engine load failed: $($_.Exception.Message)" -ForegroundColor Red
    throw
}

function ConvertTo-OffsetValue {
    param([string]$Text)

    $t = $Text.Trim()
    if ($t -match '^0[xX]([0-9A-Fa-f]+)$') {
        return [Convert]::ToUInt64($Matches[1], 16)
    }

    return [Convert]::ToUInt64($t, 10)
}

function Get-OffsetTable {
    param([string]$Text)

    $table = @{}
    $stack = New-Object System.Collections.Generic.List[string]

    foreach ($line in ($Text -split "\r?\n")) {
        if ($line -match '^\s*namespace\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{?\s*$') {
            $stack.Add($Matches[1])
            continue
        }

        if ($line -match '^\s*\}') {
            if ($stack.Count -gt 0) { $stack.RemoveAt($stack.Count - 1) }
            continue
        }

        if ($line -match '(?:inline\s+)?(?:static\s+)?(?:constexpr\s+)?(?:std::)?u?int(?:ptr|64)_t\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(0[xX][0-9A-Fa-f]+|\d+)\s*;') {
            $parts = @($stack) + $Matches[1]
            if ($parts.Count -gt 1 -and $parts[0] -eq 'Offsets') {
                $parts = $parts[1..($parts.Count - 1)]
            }

            $table[($parts -join '.')] = ConvertTo-OffsetValue -Text $Matches[2]
        }
    }

    return $table
}

function Set-Offsets {
    param([System.Collections.IDictionary]$Table)

    $o = [RbxMem.Rbx]::Offsets
    $o.Clear()

    foreach ($k in $Table.Keys) {
        $o[$k] = [uint64]$Table[$k]
    }
}

function Get-MissingOffsets {
    $req = @(
        'FakeDataModel.Pointer',
        'FakeDataModel.RealDataModel',
        'Instance.ChildrenStart',
        'Instance.ChildrenEnd',
        'Instance.ClassDescriptor',
        'Instance.ClassName',
        'Instance.NameContainer',
        'Misc.StringLength',
        'Player.LocalPlayer'
    )

    if (-not $NoOverlay) {
        $req += @(
            'Player.ModelInstance',
            'BasePart.Primitive',
            'Primitive.Position',
            'VisualEngine.Pointer',
            'VisualEngine.ViewMatrix'
        )
    }

    $m = New-Object System.Collections.Generic.List[string]

    foreach ($k in $req) {
        if (-not [RbxMem.Rbx]::HasOffset($k)) {
            $m.Add($k)
        }
    }

    return $m
}

$cachedOffsets = $null

function Resolve-Offsets {
    if ($cachedOffsets) { return $cachedOffsets }

    try {
        Write-Host "[*] fetching offsets..." -ForegroundColor Cyan

        $req = @{
            Uri = $OffsetsUrl
            TimeoutSec = 15
            ErrorAction = 'Stop'
        }

        if ($PSVersionTable.PSVersion.Major -lt 6) {
            $req['UseBasicParsing'] = $true
        }

        $resp = Invoke-WebRequest @req
        $txt = if ($resp -is [string]) { $resp } else { [string]$resp.Content }

        $t = Get-OffsetTable -Text $txt
        Write-Host "[+] loaded $($t.Count) offsets" -ForegroundColor Green

        $cachedOffsets = $t
        return $t
    } catch {
        Write-Host "[!] offset fetch failed: $($_.Exception.Message)" -ForegroundColor Red
        throw
    }
}

function Connect-Roblox {
    param($Process)

    $o = Resolve-Offsets
    Set-Offsets -Table $o

    $missing = @(Get-MissingOffsets)
    if ($missing.Count -gt 0) {
        throw ("Missing offsets: {0}" -f ($missing -join ', '))
    }

    $h = [RbxMem.Mem]::Open($Process.Id)
    if ($h -eq [IntPtr]::Zero) {
        throw "OpenProcess failed"
    }

    $base = [uint64]$Process.MainModule.BaseAddress.ToInt64()
    Write-Host ("[+] PID {0} base 0x{1:X}" -f $Process.Id, $base) -ForegroundColor Green

    return [pscustomobject]@{
        Handle = $h
        Pid = $Process.Id
        BaseAddress = $base
    }
}

function Resolve-Game {
    param($Connection)

    $h = $Connection.Handle

    $fd = [RbxMem.Mem]::U64($h, [uint64]$Connection.BaseAddress + [RbxMem.Rbx]::OffsetOf('FakeDataModel.Pointer'))
    if ($fd -eq 0) { return $null }

    $dm = [RbxMem.Mem]::U64($h, $fd + [RbxMem.Rbx]::OffsetOf('FakeDataModel.RealDataModel'))
    if ($dm -eq 0 -or [RbxMem.Rbx]::ReadClass($h, $dm) -ne 'DataModel') { return $null }

    $pl = [RbxMem.Rbx]::FindChildByClass($h, $dm, 'Players')
    if ($pl -eq 0) { return $null }

    $lp = [RbxMem.Mem]::U64($h, $pl + [RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))
    $pid2 = [RbxMem.Mem]::U64($h, $dm + [RbxMem.Rbx]::OffsetOf('DataModel.PlaceId'))

    return [pscustomobject]@{
        DataModel = $dm
        Players = $pl
        LocalPlayer = $lp
        LocalName = $(if ($lp -ne 0) { [RbxMem.Rbx]::ReadName($h, $lp) } else { $null })
        PlaceId = $pid2
    }
}

function Test-Game {
    param($Connection, $Game)

    if (-not $Game -or $Game.Players -eq 0) { return $false }

    $h = $Connection.Handle

    if ([RbxMem.Rbx]::ReadClass($h, $Game.Players) -ne 'Players') { return $false }

    $lp = [RbxMem.Mem]::U64($h, $Game.Players + [RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))
    if ($lp -eq 0 -or [RbxMem.Rbx]::ReadClass($h, $lp) -ne 'Player') { return $false }

    $Game.LocalPlayer = $lp
    $Game.LocalName = [RbxMem.Rbx]::ReadName($h, $lp)

    return $true
}

function Rebuild-PlayerCache {
    param($Connection, $Game)

    $h = $Connection.Handle

    $list = New-Object System.Collections.Generic.List[object]
    $count = 0

    $miOff = [RbxMem.Rbx]::OffsetOf('Player.ModelInstance')
    $bpOff = [RbxMem.Rbx]::OffsetOf('BasePart.Primitive')

    foreach ($ch in [RbxMem.Rbx]::Children($h, $Game.Players)) {
        if ([RbxMem.Rbx]::ReadClass($h, $ch) -ne 'Player') { continue }

        $count++
        $name = [RbxMem.Rbx]::ReadName($h, $ch)

        if ($name -eq $Game.LocalName) { continue }

        $mi = [RbxMem.Mem]::U64($h, $ch + $miOff)
        if ($mi -eq 0) { continue }

        $rp = [RbxMem.Rbx]::FindChild($h, $mi, 'HumanoidRootPart')
        if ($rp -eq 0) { continue }

        $prim = [RbxMem.Mem]::U64($h, $rp + $bpOff)
        if ($prim -eq 0) { continue }

        $list.Add([pscustomobject]@{
            Name = $name
            Prim = $prim
        })
    }

    return @{
        Entities = $list
        Count = $count
    }
}

$script:overlayInitialized = $false
$script:window = $null
$script:canvas = $null
$script:playerEllipses = @{}

$dotMinSize = 6.0
$dotMaxSize = 14.0
$dotScale = 120.0

function Sync-OverlayGeometry {
    param($hwnd)

    if (-not $script:window) { return }

    $cr = New-Object Win32Helper+RECT
    if (-not [Win32Helper]::GetClientRect($hwnd, [ref]$cr)) { return }

    $pt = New-Object Win32Helper+POINT
    if (-not [Win32Helper]::ClientToScreen($hwnd, [ref]$pt)) { return }

    $dpi = [Win32Helper]::GetDpiForWindow($hwnd)
    if ($dpi -eq 0) { $dpi = 96 }

    $scale = $dpi / 96.0

    $w = ($cr.Right - $cr.Left) / $scale
    $h = ($cr.Bottom - $cr.Top) / $scale

    if ($w -lt 50 -or $h -lt 50) { return }

    $script:window.Left = $pt.X / $scale
    $script:window.Top = $pt.Y / $scale
    $script:window.Width = $w
    $script:window.Height = $h
}

function Initialize-Overlay {
    param($Process)

    if ($script:overlayInitialized) { return }

    try {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop

        $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RobloxOverlay"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="False"
        IsHitTestVisible="False"
        ResizeMode="NoResize">
    <Canvas Name="OverlayCanvas" />
</Window>
"@

        $r = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
        $script:window = [Windows.Markup.XamlReader]::Load($r)

        if (-not $script:window) {
            throw "WPF Window failed to initialize (null). Ensure PowerShell is running in STA mode."
        }

        $script:canvas = $script:window.FindName("OverlayCanvas")
        if (-not $script:canvas) {
            throw "Canvas not found in XAML."
        }

        $hwnd = $Process.MainWindowHandle
        if ($hwnd -eq [IntPtr]::Zero) {
            $script:window.Left = 0
            $script:window.Top = 0
            $script:window.Width = 800
            $script:window.Height = 600
        } else {
            Sync-OverlayGeometry -hwnd $hwnd
        }

        $script:window.Show()

        $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:window)
        $hwnd = $helper.Handle

        if ($hwnd -eq [IntPtr]::Zero) {
            throw "Failed to get overlay window handle."
        }

        $ex = [Win32Helper]::GetWindowLong($hwnd, [Win32Helper]::GWL_EXSTYLE)
        [Win32Helper]::SetWindowLong(
            $hwnd,
            [Win32Helper]::GWL_EXSTYLE,
            $ex -bor [Win32Helper]::WS_EX_TRANSPARENT -bor [Win32Helper]::WS_EX_LAYERED
        )

        $script:overlayInitialized = $true
        Write-Host '[+] overlay up (cached entities, distance-scaled dots, per-frame pump)' -ForegroundColor Green
    } catch {
        Write-Host "[!] overlay init failed: $($_.Exception.Message)" -ForegroundColor Red

        if ($script:window) {
            try { $script:window.Close() } catch { }
            $script:window = $null
        }
    }
}

function Initialize-ClickGUI {
    try {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop

        $menuXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Monitor"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="False"
        ShowActivated="False"
        Width="200"
        SizeToContent="Height"
        ResizeMode="NoResize">
    <Border CornerRadius="10" Background="#F21B1B1B" BorderBrush="#3A3A3A" BorderThickness="1">
        <StackPanel Margin="14,10,14,12">

            <Border x:Name="DragBar" Background="#01000000" Cursor="SizeAll" Padding="0,0,0,8">
                <TextBlock Text="MONITOR"
                           Foreground="#4CAF50"
                           FontFamily="Segoe UI"
                           FontWeight="SemiBold"
                           FontSize="12"
                           HorizontalAlignment="Center"/>
            </Border>

            <CheckBox x:Name="DotsToggle"
                      Content="Show Player Dots"
                      Foreground="White"
                      FontFamily="Segoe UI"
                      FontSize="13"
                      IsChecked="True"
                      Cursor="Hand">
                <CheckBox.Style>
                    <Style TargetType="CheckBox">
                        <Setter Property="Template">
                            <Setter.Value>
                                <ControlTemplate TargetType="CheckBox">
                                    <StackPanel Orientation="Horizontal" Cursor="Hand">
                                        <Border x:Name="ToggleBorder"
                                                Width="36"
                                                Height="18"
                                                CornerRadius="9"
                                                Background="#555555"
                                                BorderThickness="0">
                                            <Ellipse x:Name="ToggleThumb"
                                                     Width="14"
                                                     Height="14"
                                                     Fill="White"
                                                     HorizontalAlignment="Left"
                                                     Margin="2,0,0,0"/>
                                        </Border>
                                        <TextBlock Text="{TemplateBinding Content}"
                                                   Foreground="White"
                                                   Margin="10,0,0,0"
                                                   VerticalAlignment="Center"
                                                   FontSize="13"/>
                                    </StackPanel>
                                    <ControlTemplate.Triggers>
                                        <Trigger Property="IsChecked" Value="True">
                                            <Setter TargetName="ToggleBorder" Property="Background" Value="#4CAF50"/>
                                            <Setter TargetName="ToggleThumb" Property="HorizontalAlignment" Value="Right"/>
                                            <Setter TargetName="ToggleThumb" Property="Margin" Value="0,0,2,0"/>
                                        </Trigger>
                                    </ControlTemplate.Triggers>
                                </ControlTemplate>
                            </Setter.Value>
                        </Setter>
                    </Style>
                </CheckBox.Style>
            </CheckBox>

            <TextBlock Text="INSERT opens/closes"
                       Foreground="#777777"
                       FontSize="10"
                       HorizontalAlignment="Center"
                       Margin="0,8,0,0"/>
        </StackPanel>
    </Border>
</Window>
"@

        $r = New-Object System.Xml.XmlNodeReader ([xml]$menuXaml)
        $script:menuWindow = [Windows.Markup.XamlReader]::Load($r)

        if (-not $script:menuWindow) {
            Write-Host "[!] Click GUI failed to initialize (null)." -ForegroundColor Red
            return
        }

        # Drag only from the title bar, not the whole window.
        $dragBar = $script:menuWindow.FindName("DragBar")
        if ($dragBar) {
            $dragBar.Add_MouseLeftButtonDown({
                param($sender, $e)
                try {
                    $script:menuWindow.DragMove()
                } catch { }
            })
        }

        # Dot toggle.
        $dotsToggle = $script:menuWindow.FindName("DotsToggle")
        if ($dotsToggle) {
            $dotsToggle.Add_Checked({
                $script:showDots = $true
            })

            $dotsToggle.Add_Unchecked({
                $script:showDots = $false

                if ($script:canvas) {
                    try { $script:canvas.Children.Clear() } catch { }
                }

                $script:playerEllipses.Clear()
            })
        }

        Write-Host '[+] click gui initialized (Press INSERT to toggle)' -ForegroundColor Green
    } catch {
        Write-Host "[!] click gui init failed: $($_.Exception.Message)" -ForegroundColor Red
    }
}

function Update-Overlay {
    param($Connection, $Cache)

    if (-not $script:overlayInitialized -or -not $script:window -or -not $script:canvas) {
        return
    }

    # Menu toggle support.
    if (-not $script:showDots) {
        if ($script:canvas.Children.Count -gt 0) {
            $script:canvas.Children.Clear()
            $script:playerEllipses.Clear()
        }
        return
    }

    if ($process -and $process.MainWindowHandle -ne [IntPtr]::Zero) {
        Sync-OverlayGeometry -hwnd $process.MainWindowHandle
    }

    $h = $Connection.Handle

    $veOff = [RbxMem.Rbx]::OffsetOf('VisualEngine.Pointer')
    $vmOff = [RbxMem.Rbx]::OffsetOf('VisualEngine.ViewMatrix')

    $vmAddr = 0
    if ($veOff -gt 0) {
        $ve = [RbxMem.Mem]::U64($h, [uint64]$Connection.BaseAddress + $veOff)
        if ($ve -gt 0) {
            $vmAddr = $ve + $vmOff
        }
    }

    if ($vmAddr -eq 0) { return }

    $posOff = [RbxMem.Rbx]::OffsetOf('Primitive.Position')

    $sw = [single]$script:window.Width
    $sh = [single]$script:window.Height

    $active = @{}

    foreach ($ent in $Cache.Entities) {
        $rp = [RbxMem.Rbx]::ReadPosition($h, $ent.Prim, $posOff)
        if ($null -eq $rp) { continue }

        $sp = [RbxMem.Rbx]::WorldToScreen($h, $vmAddr, $rp, $sw, $sh)
        if ($null -ne $sp) {
            $active[$ent.Name] = $sp
        }
    }

    foreach ($n in @($script:playerEllipses.Keys)) {
        if (-not $active.ContainsKey($n)) {
            $null = $script:canvas.Children.Remove($script:playerEllipses[$n])
            $null = $script:playerEllipses.Remove($n)
        }
    }

    foreach ($n in $active.Keys) {
        $p = $active[$n]

        $size = [math]::Max(
            $dotMinSize,
            [math]::Min($dotMaxSize, $dotScale / [math]::Sqrt([math]::Max(1.0, $p[2])))
        )

        $x = $p[0] - $size / 2
        $y = $p[1] - $size / 2

        if ($script:playerEllipses.ContainsKey($n)) {
            $e = $script:playerEllipses[$n]
        } else {
            $e = New-Object System.Windows.Shapes.Ellipse
            $e.Fill = [System.Windows.Media.Brushes]::White
            $e.Stroke = [System.Windows.Media.Brushes]::Black
            $null = $script:canvas.Children.Add($e)
            $script:playerEllipses[$n] = $e
        }

        $e.Width = $size
        $e.Height = $size
        $e.StrokeThickness = [math]::Max(0.75, $size * 0.15)

        [System.Windows.Controls.Canvas]::SetLeft($e, $x)
        [System.Windows.Controls.Canvas]::SetTop($e, $y)
    }

    $script:canvas.InvalidateVisual()
}

$connection = $null
$game = $null
$cache = $null
$gameAnnounced = $false

$lastSample = $null
$lastConsole = [datetime]::MinValue
$lastSlow = [datetime]::MinValue

$started = Get-Date
$process = $null
$exitKeySince = $null

Write-Log ("[*] watching {0} (hold ] {1}ms to exit | INSERT for GUI)" -f $ProcessName, $ExitHoldMs) 'Cyan'

while ($true) {
    if ($Seconds -gt 0 -and ((Get-Date) - $started).TotalSeconds -ge $Seconds) {
        break
    }

    $now = Get-Date

    # ---- EXIT KEY ----
    if (([Win32Helper]::GetAsyncKeyState([Win32Helper]::VK_OEM_6) -band 0x8000) -ne 0) {
        if ($null -eq $exitKeySince) {
            $exitKeySince = $now
        } elseif (($now - $exitKeySince).TotalMilliseconds -ge $ExitHoldMs) {
            Write-Log '[*] exit hotkey held - shutting down' 'Cyan'
            break
        }
    } else {
        $exitKeySince = $null
    }

    # ---- MENU TOGGLE: INSERT ----
    $isInsertDown = ([Win32Helper]::GetAsyncKeyState([Win32Helper]::VK_INSERT) -band 0x8000) -ne 0

    if ($isInsertDown -and -not $script:insertWasPressed) {
        $script:guiVisible = -not $script:guiVisible

        if ($script:guiVisible) {
            if (-not $script:menuWindow) {
                Initialize-ClickGUI
            }

            if ($script:menuWindow) {
                $script:menuWindow.Show()
            }
        } else {
            if ($script:menuWindow) {
                $script:menuWindow.Hide()
            }

            # Try to give focus back to Roblox when the menu is closed.
            if ($process -and $process.MainWindowHandle -ne [IntPtr]::Zero) {
                try {
                    [void][Win32Helper]::SetForegroundWindow($process.MainWindowHandle)
                } catch { }
            }
        }
    }

    $script:insertWasPressed = $isInsertDown

    # ---- SLOW POLL: process/game state ----
    if (($now - $lastSlow).TotalMilliseconds -ge 250) {
        $lastSlow = $now

        if (-not $process -or $process.HasExited) {
            $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue |
                Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
                Select-Object -First 1

            if (-not $process) {
                $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue |
                    Select-Object -First 1
            }
        }

        if (-not $process) {
            if ($connection) {
                [void][RbxMem.Mem]::CloseHandle($connection.Handle)
                $connection = $null
                $game = $null
                $cache = $null
                $gameAnnounced = $false
            }
        } else {
            try {
                if (-not $connection -or $connection.Pid -ne $process.Id) {
                    if ($connection) {
                        [void][RbxMem.Mem]::CloseHandle($connection.Handle)
                    }

                    $connection = $null
                    $game = $null
                    $cache = $null
                    $gameAnnounced = $false

                    $connection = Connect-Roblox -Process $process

                    if (-not $NoOverlay) {
                        Initialize-Overlay -Process $process
                    }
                }

                if (-not (Test-Game -Connection $connection -Game $game)) {
                    $game = Resolve-Game -Connection $connection
                    $gameAnnounced = $false
                    $cache = $null
                }

                if ($game) {
                    if (-not $gameAnnounced) {
                        Write-Host ("[+] in game as {0} (place {1})" -f $game.LocalName, $game.PlaceId) -ForegroundColor Green
                        $gameAnnounced = $true
                    }

                    $cache = Rebuild-PlayerCache -Connection $connection -Game $game
                    $playerCount = $cache.Count
                }
            } catch {
                Write-Host ("[!] {0}" -f $_.Exception.Message) -ForegroundColor Red

                if ($connection) {
                    [void][RbxMem.Mem]::CloseHandle($connection.Handle)
                }

                $connection = $null
                $game = $null
                $cache = $null
                $gameAnnounced = $false
            }
        }

        try {
            if (($now - $lastConsole).TotalMilliseconds -ge $IntervalMs) {
                if ($process) {
                    $cpu = ($process | Measure-Object -Property CPU -Sum).Sum

                    if ($null -ne $lastSample -and $lastSample.Pid -eq $process.Id) {
                        $el = ($now - $lastSample.Time).TotalSeconds

                        if ($el -gt 0) {
                            $pc = ($cpu - $lastSample.Cpu) / $el * 100 / [Environment]::ProcessorCount
                            $pt = if ($null -ne $playerCount) { [string]$playerCount } else { '-' }

                            Write-Host ("{0:HH:mm:ss}   CPU {1,6:N1}%   |   players: {2}" -f $now, $pc, $pt)
                        }
                    }

                    $lastSample = [pscustomobject]@{
                        Cpu = $cpu
                        Time = $now
                        Pid = $process.Id
                    }
                }

                $lastConsole = $now
            }
        } catch { }
    }

    # ---- OVERLAY UPDATE ----
    if (-not $NoOverlay -and $connection -and $cache -and $script:overlayInitialized) {
        try {
            Update-Overlay -Connection $connection -Cache $cache
        } catch { }
    }

    # Keep WPF responsive.
    if ($script:overlayInitialized -and $script:window) {
        try {
            $script:window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Render)
        } catch { }
    }

    if ($script:guiVisible -and $script:menuWindow) {
        try {
            $script:menuWindow.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Input)
        } catch { }
    }

    Start-Sleep -Milliseconds 1
}

if ($connection) {
    [void][RbxMem.Mem]::CloseHandle($connection.Handle)
}

if ($script:window) {
    $script:window.Close()
}

Write-Log ("[*] stopped after {0:N0}s" -f ((Get-Date) - $started).TotalSeconds) 'Cyan'

Invoke-Cleanup
