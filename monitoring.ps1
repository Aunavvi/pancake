<#
    monitor.ps1 - Roblox Monitoring Tool (STEALTH build)
    - Insert key opens/closes the click GUI
    - Dots / Boxes / Names / Health toggles
    - Built-in health check: dead players disappear, alive players reappear
    - Faster root-only ESP updates
    - Projection/distance-based scaling so far players do not become huge
    - DPI awareness + high resolution timer for tighter overlay sync
    - WDA_EXCLUDEFROMCAPTURE via SetWindowDisplayAffinity
    - Overlay/menu hidden from Alt+Tab via WS_EX_TOOLWINDOW / no WS_EX_APPWINDOW
    - Camera-drift fix: positions read first, freshest view matrix read last
    - Teleport fix: pointer chain + PlaceId revalidated every cycle, empty
      results force a full re-resolve, health filter can no longer empty the list
    - ZERO-TRACE:
        * no log file, no transcript
        * script executes from memory (no .ps1 on disk)
        * host exe runs as a uniquely named hidden copy in a Microsoft folder
        * URL never appears in the process command line (env var indirection)
        * event log channels disabled for the session, wiped + restored on exit
        * prefetch + DNS scrubbed on a timer WHILE running, not just on exit
        * RunMRU + MuiCache scrubbed, delayed helper deletes the copy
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
    [Switch]$NoStealth,
    [string]$LogPath = ''
)

$ErrorActionPreference = 'Stop'

# ---- SAFEGUARD: Enforce STA mode for WPF overlay ----
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    Write-Host '[!] FATAL: Overlay requires STA (Single-Threaded Apartment) mode.' -ForegroundColor Red
    Write-Host 'Please launch with: powershell -STA -NoProfile -ExecutionPolicy Bypass -File monitor.ps1' -ForegroundColor Yellow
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

# ---- MENU / VISUAL STATE ----
$script:guiVisible = $false
$script:insertWasPressed = $false
$script:menuWindow = $null

$script:showDots = $true
$script:showBoxes = $true
$script:showNames = $true
$script:showHealth = $true

# ---- HEALTH OFFSETS ----
$script:healthOffset = [uint64]0
$script:maxHealthOffset = [uint64]0

# ---- STEALTH STATE ----
$script:isAdmin = $false
$script:cleaned = $false
$script:winTitle = ''
$script:disabledChannels = New-Object System.Collections.Generic.List[string]
$script:ownDir = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\PowerShell'

function Write-Log {
    param([string]$Text, [string]$Colour = 'Gray')
    Write-Host $Text -ForegroundColor $Colour
}

function Add-LogLine {
    param([string]$Text)
    # DISABLED FOR ZERO-TRACE
}

# ===================== STEALTH CORE =====================

function Get-ChannelState {
    param([string]$Name)

    try {
        foreach ($l in (& wevtutil gl $Name 2>$null)) {
            if ($l -match '^\s*enabled:\s*(true|false)') {
                return ($Matches[1] -eq 'true')
            }
        }
    } catch { }

    return $null
}

function Get-SelfExePath {
    try {
        $p = (Get-Process -Id $PID).Path
        if ($p) { return $p }
    } catch { }

    return $null
}

function Test-IsOwnCopy {
    param([string]$Path)

    if (-not $Path) { return $false }

    $dir = Split-Path $Path -Parent
    $leaf = Split-Path $Path -Leaf

    return (($dir -ieq $script:ownDir) -and ($leaf -match '^p\d+\.exe$'))
}

function Hide-SelfExe {
    $self = Get-SelfExePath
    if (-not (Test-IsOwnCopy $self)) { return }

    try {
        $item = Get-Item -LiteralPath $self -Force -ErrorAction Stop
        $item.Attributes = $item.Attributes -bor [IO.FileAttributes]::Hidden
    } catch { }
}

function Disable-LogChannels {
    if (-not $script:isAdmin) { return }

    # Classic channel: wevtutil sl is rejected on some builds, so write the
    # channel config directly. The clear-at-exit covers it either way.
    try { & wevtutil sl 'Windows PowerShell' /e:false 2>$null | Out-Null } catch { }

    try {
        & reg add 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\WINEVT\Channels\Windows PowerShell' /v Enabled /t REG_DWORD /d 0 /f 2>$null | Out-Null
    } catch { }

    $script:disabledChannels.Add('Windows PowerShell')

    $was = Get-ChannelState 'Microsoft-Windows-PowerShell/Operational'
    if ($was -eq $true) {
        try {
            & wevtutil sl 'Microsoft-Windows-PowerShell/Operational' /e:false 2>$null | Out-Null
            $script:disabledChannels.Add('Microsoft-Windows-PowerShell/Operational')
        } catch { }
    }
}

function Clear-RunMru {
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU'

    try {
        if (-not (Test-Path -LiteralPath $key)) { return }

        $props = Get-ItemProperty -Path $key -ErrorAction Stop
        $drop = New-Object System.Collections.Generic.List[string]

        foreach ($p in $props.PSObject.Properties) {
            if ($p.Name -in @('MRUList', 'PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider')) { continue }
            if ([string]$p.Value -match 'monitor|raw\.githubusercontent|powershell|wevtutil|copy/y|^cmd\\1$') {
                $drop.Add($p.Name)
            }
        }

        if ($drop.Count -eq 0) { return }

        foreach ($n in $drop) {
            Remove-ItemProperty -Path $key -Name $n -ErrorAction SilentlyContinue
        }

        try {
            $list = (Get-ItemProperty -Path $key -Name MRUList -ErrorAction Stop).MRUList
            if ($list) {
                $new = -join ($list.ToCharArray() | Where-Object { -not $drop.Contains([string]$_) })
                Set-ItemProperty -Path $key -Name MRUList -Value $new -ErrorAction SilentlyContinue
            }
        } catch { }
    } catch { }
}

function Clear-MuiCache {
    $key = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\MuiCache'

    try {
        if (-not (Test-Path -LiteralPath $key)) { return }

        $props = Get-ItemProperty -Path $key -ErrorAction Stop

        foreach ($p in $props.PSObject.Properties) {
            if ($p.Name -match 'powershell\.exe|cmd\.exe|\\p\d+\.exe') {
                Remove-ItemProperty -Path $key -Name $p.Name -ErrorAction SilentlyContinue
            }
        }
    } catch { }
}

function Clear-Prefetch {
    if (-not $script:isAdmin) { return }

    try {
        $dir = Join-Path $env:SystemRoot 'Prefetch'
        if (-not (Test-Path -LiteralPath $dir)) { return }

        Get-ChildItem -LiteralPath $dir -Filter '*.pf' -Force -ErrorAction SilentlyContinue | Where-Object {
            ($_.Name -match '^P\d+\.EXE-') -or ($_.Name -like 'POWERSHELL.EXE-*') -or ($_.Name -like 'CSC.EXE-*')
        } | ForEach-Object {
            try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop } catch { }
        }
    } catch { }
}

function Flush-DnsCache {
    try { Clear-DnsClientCache -ErrorAction Stop; return } catch { }
    try { & ipconfig /flushdns 2>$null | Out-Null } catch { }
}

function Invoke-StealthInit {
    if ($NoStealth) { return }

    Hide-SelfExe
    Disable-LogChannels
    Clear-RunMru
    Clear-MuiCache
    Flush-DnsCache
}

function Start-DelayedCleanup {
    if ($NoStealth) { return }

    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add('ping -n 3 127.0.0.1>nul')

    $self = Get-SelfExePath
    if (Test-IsOwnCopy $self) {
        $parts.Add(('del /f /q /a "{0}"' -f $self))
    }

    if (-not [string]::IsNullOrEmpty($PSCommandPath)) {
        $parts.Add(('del /f /q /a "{0}"' -f $PSCommandPath))
    }

    # Sweep copies left behind by killed runs.
    $parts.Add(('del /f /q /a "{0}\p*.exe" 2>nul' -f $script:ownDir))

    if ($script:isAdmin) {
        # Wipe both channels, then restore them. Restoring unconditionally also
        # heals a channel left disabled by a killed run.
        $parts.Add('wevtutil cl "Windows PowerShell"')
        $parts.Add('wevtutil cl "Microsoft-Windows-PowerShell/Operational"')
        $parts.Add('reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\WINEVT\Channels\Windows PowerShell" /v Enabled /t REG_DWORD /d 1 /f >nul')
        $parts.Add('wevtutil sl "Windows PowerShell" /e:true')
        $parts.Add('wevtutil sl "Microsoft-Windows-PowerShell/Operational" /e:true')
    }

    try {
        Start-Process -FilePath 'cmd.exe' -ArgumentList ('/c ' + ($parts -join ' & ')) -WindowStyle Hidden -ErrorAction SilentlyContinue
    } catch { }
}

# ===================== END STEALTH CORE =====================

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
    if ($script:cleaned) { return }
    $script:cleaned = $true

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

    try { [void][Win32Helper]::timeEndPeriod(1) } catch { }

    # Immediate user-level trace scrub.
    if (-not $NoStealth) {
        Clear-RunMru
        Clear-MuiCache
        Clear-Prefetch
        Flush-DnsCache
    }

    # Delete log if it somehow exists.
    if ($LogPath -and (Test-Path -LiteralPath $LogPath)) {
        try { Remove-Item -LiteralPath $LogPath -Force -ErrorAction SilentlyContinue } catch { }
    }

    # Detached helper: waits for exit, deletes the copy, wipes and restores the
    # event log channels so even the shutdown event is never captured.
    Start-DelayedCleanup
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
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();

    [DllImport("user32.dll")] public static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);

    [DllImport("winmm.dll")] public static extern uint timeBeginPeriod(uint uPeriod);
    [DllImport("winmm.dll")] public static extern uint timeEndPeriod(uint uPeriod);

    [DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int dwAttribute, ref int pvAttribute, int cbAttribute);

    public const int GWL_EXSTYLE = -20;

    public const int WS_EX_TRANSPARENT = 0x00000020;
    public const int WS_EX_LAYERED = 0x00080000;
    public const int WS_EX_NOACTIVATE = 0x08000000;
    public const int WS_EX_TOOLWINDOW = 0x00000080;
    public const int WS_EX_APPWINDOW = 0x00040000;

    public const int DWMWA_EXCLUDED_FROM_CAPTURE = 17;

    public const uint WDA_NONE = 0x00000000;
    public const uint WDA_MONITOR = 0x00000001;
    public const uint WDA_EXCLUDEFROMCAPTURE = 0x00000011;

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

# Improve overlay anchoring and reduce DPI drift.
try { [void][Win32Helper]::SetProcessDPIAware() } catch { }

# Improve 1ms sleep accuracy.
try { [void][Win32Helper]::timeBeginPeriod(1) } catch { }

# Reduce scheduling lag.
try {
    $self = Get-Process -Id $PID
    if ($self.PriorityClass -ne 'High') {
        $self.PriorityClass = 'High'
    }
} catch { }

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

# ---- STEALTH BOOTSTRAP ----
try {
    $wp = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    $script:isAdmin = $wp.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { }

Invoke-StealthInit

function Set-WindowExcludedFromCapture {
    param([IntPtr]$Hwnd)

    if ($Hwnd -eq [IntPtr]::Zero) { return }

    # Primary: SetWindowDisplayAffinity WDA_EXCLUDEFROMCAPTURE
    try {
        [void][Win32Helper]::SetWindowDisplayAffinity(
            $Hwnd,
            [Win32Helper]::WDA_EXCLUDEFROMCAPTURE
        )
    } catch { }

    # Secondary: DWM capture exclusion (Windows 10 2004+)
    try {
        [int]$value = 1
        [void][Win32Helper]::DwmSetWindowAttribute(
            $Hwnd,
            [Win32Helper]::DWMWA_EXCLUDED_FROM_CAPTURE,
            [ref]$value,
            4
        )
    } catch { }
}

function Set-WindowNoAltTab {
    param([IntPtr]$Hwnd)

    if ($Hwnd -eq [IntPtr]::Zero) { return }

    try {
        $ex = [Win32Helper]::GetWindowLong($Hwnd, [Win32Helper]::GWL_EXSTYLE)

        # Tool windows are normally excluded from Alt+Tab.
        $ex = $ex -bor [Win32Helper]::WS_EX_TOOLWINDOW

        # Remove app window style just in case WPF/OS tries to include it.
        $ex = $ex -band (-bnot [Win32Helper]::WS_EX_APPWINDOW)

        [void][Win32Helper]::SetWindowLong($Hwnd, [Win32Helper]::GWL_EXSTYLE, $ex)
    } catch { }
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
    if ($NoStealth) { $childArgs += '-NoStealth' }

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

# Memory execution has no $PSCommandPath, so the watchdog only applies to file runs.
if (-not $Child -and -not $NoWatchdog -and -not [string]::IsNullOrEmpty($PSCommandPath)) {
    if (Test-Path -LiteralPath $PSCommandPath) {
        Invoke-Watchdog
        Invoke-Cleanup
        exit
    }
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

        public static float Float(IntPtr h, ulong a) {
            byte[] b = new byte[4];
            IntPtr r;

            if (!ReadProcessMemory(h, (IntPtr)(long)a, b, (IntPtr)4, out r)) return 0f;

            return BitConverter.ToSingle(b, 0);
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

        public static float[] ReadMatrix(IntPtr h, ulong vmAddr) {
            byte[] vb = Mem.Bytes(h, vmAddr, 64);
            if (vb == null) return null;

            float[] vm = new float[16];
            Buffer.BlockCopy(vb, 0, vm, 0, 64);

            return vm;
        }

        public static float[] Project(float[] vm, float[] wp, float sw, float sh) {
            if (vm == null || wp == null) return null;

            float w = vm[12] * wp[0] + vm[13] * wp[1] + vm[14] * wp[2] + vm[15];
            if (w <= 0.01f) return null;

            float x = vm[0] * wp[0] + vm[1] * wp[1] + vm[2] * wp[2] + vm[3];
            float y = vm[4] * wp[0] + vm[5] * wp[1] + vm[6] * wp[2] + vm[7];

            float ndx = x / w;
            float ndy = y / w;

            if (ndx < -2.0f || ndx > 2.0f || ndy < -2.0f || ndy > 2.0f) return null;

            return new float[] {
                (sw / 2f) * (1f + ndx),
                (sh / 2f) * (1f - ndy),
                w
            };
        }

        public static float[] WorldToScreen(IntPtr h, ulong vmAddr, float[] wp, float sw, float sh) {
            float[] vm = ReadMatrix(h, vmAddr);
            if (vm == null) return null;

            return Project(vm, wp, sw, sh);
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

function Get-ExactOffset {
    param([string[]]$Names)

    foreach ($n in $Names) {
        if ([RbxMem.Rbx]::HasOffset($n)) {
            return [RbxMem.Rbx]::OffsetOf($n)
        }
    }

    return [uint64]0
}

function Get-OffsetByKeyRegex {
    param(
        [string[]]$MatchPatterns,
        [string[]]$ExcludePatterns = @()
    )

    foreach ($k in [RbxMem.Rbx]::Offsets.Keys) {
        $matched = $false

        foreach ($p in $MatchPatterns) {
            if ($k -match $p) {
                $matched = $true
                break
            }
        }

        if (-not $matched) { continue }

        $excluded = $false

        foreach ($p in $ExcludePatterns) {
            if ($k -match $p) {
                $excluded = $true
                break
            }
        }

        if (-not $excluded) {
            return [RbxMem.Rbx]::Offsets[$k]
        }
    }

    return [uint64]0
}

function Resolve-HealthOffsets {
    # Current health
    $script:healthOffset = Get-ExactOffset @(
        'Humanoid.Health',
        'Humanoid.CurrentHealth',
        'Humanoid.HealthValue',
        'Character.Health',
        'Health'
    )

    if ($script:healthOffset -eq 0) {
        $script:healthOffset = Get-OffsetByKeyRegex @(
            'Humanoid.*Health',
            'Character.*Health',
            'CurrentHealth',
            'HealthValue',
            '^Health$'
        ) @(
            'Max',
            'Maximum',
            'MaxHealth',
            'HealthMax',
            'Distance'
        )
    }

    # Max health, optional
    $script:maxHealthOffset = Get-ExactOffset @(
        'Humanoid.MaxHealth',
        'Humanoid.HealthMax',
        'Character.MaxHealth',
        'Character.HealthMax',
        'MaxHealth',
        'HealthMax'
    )

    if ($script:maxHealthOffset -eq 0) {
        $script:maxHealthOffset = Get-OffsetByKeyRegex @(
            'Humanoid.*Max.*Health',
            'Humanoid.*Health.*Max',
            'Character.*Max.*Health',
            'Character.*Health.*Max',
            'MaxHealth',
            'HealthMax',
            'MaximumHealth'
        )
    }

    if ($script:healthOffset -eq 0) {
        Write-Host '[!] health offset not found; health bars and dead-player hiding disabled' -ForegroundColor Yellow
    } else {
        if ($script:maxHealthOffset -ne 0) {
            Write-Host '[+] health offsets found: current + max' -ForegroundColor Green
        } else {
            Write-Host '[+] health offset found: current only, assuming 100 max' -ForegroundColor Green
        }
    }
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

    # Drop the DNS entry for the offsets host now that it is resolved.
    Flush-DnsCache

    $missing = @(Get-MissingOffsets)
    if ($missing.Count -gt 0) {
        throw ("Missing offsets: {0}" -f ($missing -join ', '))
    }

    Resolve-HealthOffsets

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
    $base = [uint64]$Connection.BaseAddress

    $fd = [RbxMem.Mem]::U64($h, $base + [RbxMem.Rbx]::OffsetOf('FakeDataModel.Pointer'))
    if ($fd -eq 0) { return $null }

    $dm = [RbxMem.Mem]::U64($h, $fd + [RbxMem.Rbx]::OffsetOf('FakeDataModel.RealDataModel'))
    if ($dm -eq 0) { return $null }

    # Class read can miss while the tree is being rebuilt; give it a second try.
    if ([RbxMem.Rbx]::ReadClass($h, $dm) -ne 'DataModel') {
        Start-Sleep -Milliseconds 2
        if ([RbxMem.Rbx]::ReadClass($h, $dm) -ne 'DataModel') { return $null }
    }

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
    $base = [uint64]$Connection.BaseAddress

    # Walk the chain fresh every cycle. A teleport swaps the DataModel out and
    # leaves every cached pointer dangling, so comparing is what detects it.
    $fd = [RbxMem.Mem]::U64($h, $base + [RbxMem.Rbx]::OffsetOf('FakeDataModel.Pointer'))
    if ($fd -eq 0) { return $false }

    $dm = [RbxMem.Mem]::U64($h, $fd + [RbxMem.Rbx]::OffsetOf('FakeDataModel.RealDataModel'))
    if ($dm -eq 0) { return $false }
    if ($dm -ne $Game.DataModel) { return $false }

    if ([RbxMem.Rbx]::ReadClass($h, $Game.Players) -ne 'Players') { return $false }

    # PlaceId changes on teleport even if the DataModel is recycled.
    $place = [RbxMem.Mem]::U64($h, $dm + [RbxMem.Rbx]::OffsetOf('DataModel.PlaceId'))
    if ($place -ne $Game.PlaceId) { return $false }

    $lp = [RbxMem.Mem]::U64($h, $Game.Players + [RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))
    if ($lp -eq 0) { return $false }

    $Game.LocalPlayer = $lp
    $Game.LocalName = [RbxMem.Rbx]::ReadName($h, $lp)

    return $true
}

function Rebuild-PlayerCache {
    param($Connection, $Game, [Switch]$IgnoreHealth)

    $h = $Connection.Handle

    $list = New-Object System.Collections.Generic.List[object]
    $count = 0
    $skipped = 0
    $localPrim = [uint64]0

    $miOff = [RbxMem.Rbx]::OffsetOf('Player.ModelInstance')
    $bpOff = [RbxMem.Rbx]::OffsetOf('BasePart.Primitive')

    $healthOff = $script:healthOffset
    $maxOff = $script:maxHealthOffset

    foreach ($ch in [RbxMem.Rbx]::Children($h, $Game.Players)) {
        if ([RbxMem.Rbx]::ReadClass($h, $ch) -ne 'Player') { continue }

        $count++

        $name = [RbxMem.Rbx]::ReadName($h, $ch)
        if ([string]::IsNullOrEmpty($name)) { $name = "Player" }

        # Resolve local player root for distance scaling.
        $isLocal = ($name -eq $Game.LocalName) -or ($ch -eq $Game.LocalPlayer)
        if ($isLocal) {
            if ($localPrim -eq 0) {
                $lmi = [RbxMem.Mem]::U64($h, $ch + $miOff)
                if ($lmi -ne 0) {
                    $lrp = [RbxMem.Rbx]::FindChild($h, $lmi, 'HumanoidRootPart')
                    if ($lrp -ne 0) {
                        $localPrim = [RbxMem.Mem]::U64($h, $lrp + $bpOff)
                    }
                }
            }

            continue
        }

        $mi = [RbxMem.Mem]::U64($h, $ch + $miOff)
        if ($mi -eq 0) { continue }

        $rp = 0
        $hum = 0

        foreach ($part in [RbxMem.Rbx]::Children($h, $mi)) {
            if ($rp -eq 0) {
                $partName = [RbxMem.Rbx]::ReadName($h, $part)
                if ($partName -eq 'HumanoidRootPart') {
                    $rp = $part
                }
            }

            if ($healthOff -ne 0 -and -not $IgnoreHealth -and $hum -eq 0) {
                $partClass = [RbxMem.Rbx]::ReadClass($h, $part)
                if ($partClass -eq 'Humanoid') {
                    $hum = $part
                }
            }

            if ($rp -ne 0 -and ($healthOff -eq 0 -or $IgnoreHealth -or $hum -ne 0)) {
                break
            }
        }

        if ($rp -eq 0) { continue }

        $prim = [RbxMem.Mem]::U64($h, $rp + $bpOff)
        if ($prim -eq 0) { continue }

        $hasHealth = $false
        $health = 0.0
        $maxHealth = 100.0

        # Health is advisory. A missing Humanoid must not hide the player,
        # otherwise a broken class read wipes the whole list.
        if ($healthOff -ne 0 -and -not $IgnoreHealth -and $hum -ne 0) {
            $health = [RbxMem.Mem]::Float($h, $hum + $healthOff)

            if (-not [float]::IsNaN($health) -and $health -le 0) {
                # Dead player: remove from overlay.
                $skipped++
                continue
            }

            if ($maxOff -ne 0) {
                $maxHealth = [RbxMem.Mem]::Float($h, $hum + $maxOff)
            }

            if ([float]::IsNaN($maxHealth) -or $maxHealth -le 0) {
                $maxHealth = 100.0
            }

            if ($health -gt $maxHealth) {
                $maxHealth = $health
            }

            if (-not [float]::IsNaN($health)) {
                $hasHealth = $true
            }
        }

        $list.Add([pscustomobject]@{
            Name = $name
            Prim = $prim
            HasHealth = $hasHealth
            Health = $health
            MaxHealth = $maxHealth
        })
    }

    return @{
        Entities = $list
        Count = $count
        Skipped = $skipped
        LocalPrim = $localPrim
    }
}

$script:overlayInitialized = $false
$script:window = $null
$script:canvas = $null
$script:playerVisuals = @{}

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
        ResizeMode="NoResize"
        UseLayoutRounding="True"
        SnapsToDevicePixels="True">
    <Canvas Name="OverlayCanvas" />
</Window>
"@

        $r = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
        $script:window = [Windows.Markup.XamlReader]::Load($r)

        if (-not $script:window) {
            throw "WPF Window failed to initialize (null). Ensure PowerShell is running in STA mode."
        }

        $script:window.Title = $script:winTitle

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

        # Create handle before showing so we can hide it from Alt+Tab and capture.
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:window)
        $hwnd = $helper.EnsureHandle()

        if ($hwnd -eq [IntPtr]::Zero) {
            throw "Failed to get overlay window handle."
        }

        $ex = [Win32Helper]::GetWindowLong($hwnd, [Win32Helper]::GWL_EXSTYLE)
        $ex = $ex -bor [Win32Helper]::WS_EX_TRANSPARENT -bor [Win32Helper]::WS_EX_LAYERED -bor [Win32Helper]::WS_EX_NOACTIVATE
        [void][Win32Helper]::SetWindowLong($hwnd, [Win32Helper]::GWL_EXSTYLE, $ex)

        Set-WindowNoAltTab -Hwnd $hwnd
        Set-WindowExcludedFromCapture -Hwnd $hwnd

        $script:window.Show()

        # Re-apply after showing; some properties can be touched by WPF during first show.
        Set-WindowNoAltTab -Hwnd $hwnd
        Set-WindowExcludedFromCapture -Hwnd $hwnd

        $script:overlayInitialized = $true
        Write-Host '[+] overlay up (fast root ESP, freshest-matrix camera sync, capture-excluded)' -ForegroundColor Green
    } catch {
        Write-Host "[!] overlay init failed: $($_.Exception.Message)" -ForegroundColor Red

        if ($script:window) {
            try { $script:window.Close() } catch { }
            $script:window = $null
        }
    }
}

function Clear-AllVisuals {
    if ($script:canvas) {
        try { $script:canvas.Children.Clear() } catch { }
    }

    $script:playerVisuals.Clear()
}

function Remove-PlayerVisual {
    param($vis)

    if (-not $vis) { return }

    foreach ($k in @('Dot', 'Box', 'Name', 'HealthBg', 'HealthFill')) {
        if ($vis[$k]) {
            try { $null = $script:canvas.Children.Remove($vis[$k]) } catch { }
            $vis[$k] = $null
        }
    }
}

function Set-ElementVisible {
    param($el, [bool]$show)

    if (-not $el) { return }

    if ($show) {
        $el.Visibility = [System.Windows.Visibility]::Visible
    } else {
        $el.Visibility = [System.Windows.Visibility]::Collapsed
    }
}

function Get-PlayerVisual {
    param([string]$Name)

    if (-not $script:playerVisuals.ContainsKey($Name)) {
        $script:playerVisuals[$Name] = @{
            Dot = $null
            Box = $null
            Name = $null
            HealthBg = $null
            HealthFill = $null
        }
    }

    return $script:playerVisuals[$Name]
}

function Ensure-OverlayBrushes {
    if (-not $script:brushGreen) {
        $script:brushGreen = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(76, 175, 80))
    }

    if (-not $script:brushYellow) {
        $script:brushYellow = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(255, 193, 7))
    }

    if (-not $script:brushRed) {
        $script:brushRed = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(244, 67, 54))
    }

    if (-not $script:brushHealthBg) {
        $script:brushHealthBg = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(100, 0, 0, 0))
    }
}

function Ensure-Dot {
    param($vis)

    if (-not $vis.Dot) {
        $e = New-Object System.Windows.Shapes.Ellipse
        $e.Fill = [System.Windows.Media.Brushes]::White
        $e.Stroke = [System.Windows.Media.Brushes]::Black
        [System.Windows.Controls.Canvas]::SetZIndex($e, 3)
        $null = $script:canvas.Children.Add($e)
        $vis.Dot = $e
    }

    return $vis.Dot
}

function Ensure-Box {
    param($vis)

    if (-not $vis.Box) {
        $rc = New-Object System.Windows.Shapes.Rectangle
        $rc.Stroke = [System.Windows.Media.Brushes]::White
        $rc.StrokeThickness = 1.0
        $rc.RadiusX = 2.0
        $rc.RadiusY = 2.0
        [System.Windows.Controls.Canvas]::SetZIndex($rc, 0)
        $null = $script:canvas.Children.Add($rc)
        $vis.Box = $rc
    }

    return $vis.Box
}

function Ensure-Name {
    param($vis)

    if (-not $vis.Name) {
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Foreground = [System.Windows.Media.Brushes]::White
        $tb.FontFamily = New-Object System.Windows.Media.FontFamily("Segoe UI")
        $tb.FontWeight = [System.Windows.FontWeights]::SemiBold
        $tb.FontSize = 11
        [System.Windows.Controls.Canvas]::SetZIndex($tb, 4)
        $null = $script:canvas.Children.Add($tb)
        $vis.Name = $tb
    }

    return $vis.Name
}

function Ensure-HealthBg {
    param($vis)

    Ensure-OverlayBrushes

    if (-not $vis.HealthBg) {
        $rc = New-Object System.Windows.Shapes.Rectangle
        $rc.Fill = $script:brushHealthBg
        $rc.Stroke = [System.Windows.Media.Brushes]::Black
        $rc.StrokeThickness = 0.5
        $rc.RadiusX = 1.0
        $rc.RadiusY = 1.0
        [System.Windows.Controls.Canvas]::SetZIndex($rc, 1)
        $null = $script:canvas.Children.Add($rc)
        $vis.HealthBg = $rc
    }

    return $vis.HealthBg
}

function Ensure-HealthFill {
    param($vis)

    Ensure-OverlayBrushes

    if (-not $vis.HealthFill) {
        $rc = New-Object System.Windows.Shapes.Rectangle
        $rc.Fill = $script:brushGreen
        $rc.RadiusX = 1.0
        $rc.RadiusY = 1.0
        [System.Windows.Controls.Canvas]::SetZIndex($rc, 2)
        $null = $script:canvas.Children.Add($rc)
        $vis.HealthFill = $rc
    }

    return $vis.HealthFill
}

function Test-AnyVisualEnabled {
    return ($script:showDots -or $script:showBoxes -or $script:showNames -or $script:showHealth)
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
        Width="210"
        SizeToContent="Height"
        ResizeMode="NoResize"
        UseLayoutRounding="True"
        SnapsToDevicePixels="True">
    <Window.Resources>
        <Style x:Key="MonitorToggle" TargetType="CheckBox">
            <Setter Property="Margin" Value="0,4,0,0"/>
            <Setter Property="Cursor" Value="Hand"/>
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
    </Window.Resources>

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
                      Style="{StaticResource MonitorToggle}"
                      Content="Show Dots"
                      Foreground="White"
                      FontFamily="Segoe UI"
                      FontSize="13"
                      IsChecked="True"/>

            <CheckBox x:Name="BoxesToggle"
                      Style="{StaticResource MonitorToggle}"
                      Content="Show Boxes"
                      Foreground="White"
                      FontFamily="Segoe UI"
                      FontSize="13"
                      IsChecked="True"/>

            <CheckBox x:Name="NamesToggle"
                      Style="{StaticResource MonitorToggle}"
                      Content="Show Names"
                      Foreground="White"
                      FontFamily="Segoe UI"
                      FontSize="13"
                      IsChecked="True"/>

            <CheckBox x:Name="HealthToggle"
                      Style="{StaticResource MonitorToggle}"
                      Content="Show Health"
                      Foreground="White"
                      FontFamily="Segoe UI"
                      FontSize="13"
                      IsChecked="True"/>

            <TextBlock Text="INSERT opens/closes | dead players hidden"
                       Foreground="#777777"
                       FontSize="10"
                       TextWrapping="Wrap"
                       HorizontalAlignment="Center"
                       Margin="0,10,0,0"/>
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

        $script:menuWindow.Title = $script:winTitle

        # Drag only from the title bar.
        $dragBar = $script:menuWindow.FindName("DragBar")
        if ($dragBar) {
            $dragBar.Add_MouseLeftButtonDown({
                param($sender, $e)
                try {
                    $script:menuWindow.DragMove()
                } catch { }
            })
        }

        $dotsToggle = $script:menuWindow.FindName("DotsToggle")
        $boxesToggle = $script:menuWindow.FindName("BoxesToggle")
        $namesToggle = $script:menuWindow.FindName("NamesToggle")
        $healthToggle = $script:menuWindow.FindName("HealthToggle")

        if ($dotsToggle) {
            $dotsToggle.IsChecked = $script:showDots

            $dotsToggle.Add_Checked({
                $script:showDots = $true
            })

            $dotsToggle.Add_Unchecked({
                $script:showDots = $false
                if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals }
            })
        }

        if ($boxesToggle) {
            $boxesToggle.IsChecked = $script:showBoxes

            $boxesToggle.Add_Checked({
                $script:showBoxes = $true
            })

            $boxesToggle.Add_Unchecked({
                $script:showBoxes = $false
                if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals }
            })
        }

        if ($namesToggle) {
            $namesToggle.IsChecked = $script:showNames

            $namesToggle.Add_Checked({
                $script:showNames = $true
            })

            $namesToggle.Add_Unchecked({
                $script:showNames = $false
                if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals }
            })
        }

        if ($healthToggle) {
            $healthToggle.IsChecked = $script:showHealth

            $healthToggle.Add_Checked({
                $script:showHealth = $true
            })

            $healthToggle.Add_Unchecked({
                $script:showHealth = $false
                if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals }
            })
        }

        # Hide menu from Alt+Tab and capture before showing.
        try {
            $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:menuWindow)
            $hwnd = $helper.EnsureHandle()

            if ($hwnd -ne [IntPtr]::Zero) {
                Set-WindowNoAltTab -Hwnd $hwnd
                Set-WindowExcludedFromCapture -Hwnd $hwnd
            }
        } catch { }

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

    if (-not (Test-AnyVisualEnabled)) {
        Clear-AllVisuals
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
        if ($ve -gt 0x10000 -and $ve -lt 0x7FFFFFFFFFFF) {
            $vmAddr = $ve + $vmOff
        }
    }

    if ($vmAddr -eq 0) { return }

    $posOff = [RbxMem.Rbx]::OffsetOf('Primitive.Position')

    $sw = [single]$script:window.Width
    $sh = [single]$script:window.Height

    # Local player position for distance sanity checking.
    $localPos = $null
    $localPrim = [uint64]0

    if ($Cache.LocalPrim) {
        $localPrim = [uint64]$Cache.LocalPrim
    }

    if ($localPrim -ne 0) {
        $localPos = [RbxMem.Rbx]::ReadPosition($h, $localPrim, $posOff)
    }

    # ---- CAMERA DRIFT FIX ----
    # Read all world positions FIRST, then read the view matrix LAST.
    # This makes the camera matrix as fresh as possible relative to the positions.
    $items = New-Object System.Collections.Generic.List[object]

    foreach ($ent in $Cache.Entities) {
        $rootPos = [RbxMem.Rbx]::ReadPosition($h, $ent.Prim, $posOff)
        if ($null -eq $rootPos) { continue }

        $items.Add([pscustomobject]@{
            Ent = $ent
            Pos = $rootPos
        })
    }

    if ($items.Count -eq 0) {
        Clear-AllVisuals
        return
    }

    # Read the matrix until one passes a sanity check. The VisualEngine is
    # rebuilt on teleport, so a single bad read is normal and recoverable.
    $vm = $null
    $projY = 0.0

    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        $cand = [RbxMem.Rbx]::ReadMatrix($h, $vmAddr)
        if ($null -eq $cand) { continue }

        $p = 0.0
        try {
            $p = [math]::Sqrt(($cand[4] * $cand[4]) + ($cand[5] * $cand[5]) + ($cand[6] * $cand[6]))
        } catch {
            $p = 0.0
        }

        if (-not [float]::IsNaN($p) -and $p -ge 0.05 -and $p -le 50.0) {
            $vm = $cand
            $projY = $p
            break
        }
    }

    if ($null -eq $vm) { return }

    $active = @{}

    # Tuning. If boxes feel too tall/short, adjust this.
    $worldHeight = 5.0

    # HumanoidRootPart is usually around hips/waist.
    # More of the box should be below the root than above it.
    $rootTopFraction = 0.42
    $rootBottomFraction = 0.58

    foreach ($item in $items) {
        $ent = $item.Ent
        $rootPos = $item.Pos

        $rootSp = [RbxMem.Rbx]::Project($vm, $rootPos, $sw, $sh)
        if ($null -eq $rootSp) { continue }

        $active[$ent.Name] = $true

        $vis = Get-PlayerVisual -Name $ent.Name

        # Distance selection.
        $wDepth = [single]$rootSp[2]
        if ([float]::IsNaN($wDepth) -or $wDepth -lt 1.0) {
            $wDepth = 1.0
        }

        $distance = $wDepth

        if ($localPos) {
            $dx = $rootPos[0] - $localPos[0]
            $dy = $rootPos[1] - $localPos[1]
            $dz = $rootPos[2] - $localPos[2]

            $localDist = [math]::Sqrt(($dx * $dx) + ($dy * $dy) + ($dz * $dz))

            if (-not [float]::IsNaN($localDist) -and $localDist -gt 0.5) {
                # If projected depth looks inverted / too small, use local distance.
                if ($wDepth -lt ($localDist * 0.6)) {
                    $distance = $localDist
                } else {
                    $distance = $wDepth
                }
            }
        }

        if ($distance -lt 1.0) { $distance = 1.0 }
        if ($distance -gt 5000.0) { $distance = 5000.0 }

        # Proper perspective scaling.
        if ($projY -gt 0.0) {
            $boxH = ($sh / 2.0) * $projY * $worldHeight / $distance
        } else {
            # Fallback if matrix projection scale cannot be read.
            $boxH = 1800.0 / $distance
        }

        if ([float]::IsNaN($boxH) -or $boxH -le 0.0) {
            $boxH = 8.0
        }

        # Clamp so near players do not become absurd and far players remain visible.
        $boxH = [math]::Max(5.0, [math]::Min(420.0, $boxH))

        $boxW = [math]::Max(5.0, $boxH * 0.48)

        $topY = $rootSp[1] - ($boxH * $rootTopFraction)
        $bottomY = $rootSp[1] + ($boxH * $rootBottomFraction)

        # Reconstruct box height after placement.
        $boxH = $bottomY - $topY
        if ($boxH -lt 5.0) { $boxH = 5.0 }

        $boxX = $rootSp[0] - ($boxW / 2.0)

        $dotSize = [math]::Max(3.0, [math]::Min(12.0, $boxH * 0.075))

        # Dot
        if ($script:showDots) {
            $dot = Ensure-Dot $vis
            Set-ElementVisible $dot $true

            $dot.Width = $dotSize
            $dot.Height = $dotSize
            $dot.StrokeThickness = [math]::Max(0.65, $dotSize * 0.14)

            [System.Windows.Controls.Canvas]::SetLeft($dot, $rootSp[0] - $dotSize / 2.0)
            [System.Windows.Controls.Canvas]::SetTop($dot, $rootSp[1] - $dotSize / 2.0)
        } else {
            Set-ElementVisible $vis.Dot $false
        }

        # Box
        if ($script:showBoxes) {
            $box = Ensure-Box $vis
            Set-ElementVisible $box $true

            $box.Width = $boxW
            $box.Height = $boxH

            [System.Windows.Controls.Canvas]::SetLeft($box, $boxX)
            [System.Windows.Controls.Canvas]::SetTop($box, $topY)
        } else {
            Set-ElementVisible $vis.Box $false
        }

        # Name
        if ($script:showNames) {
            $nm = Ensure-Name $vis
            Set-ElementVisible $nm $true

            $nm.Text = $ent.Name
            $nm.FontSize = [math]::Max(8.0, [math]::Min(16.0, $boxH * 0.12))

            $nameWidth = 0
            try {
                if ($nm.ActualWidth -gt 0) {
                    $nameWidth = $nm.ActualWidth
                }
            } catch { }

            if ($nameWidth -le 0) {
                $nameWidth = $ent.Name.Length * ($nm.FontSize * 0.62)
            }

            $nameY = $topY - ($nm.FontSize + 3.0)

            [System.Windows.Controls.Canvas]::SetLeft($nm, $rootSp[0] - $nameWidth / 2.0)
            [System.Windows.Controls.Canvas]::SetTop($nm, $nameY)
        } else {
            Set-ElementVisible $vis.Name $false
        }

        # Health bar
        if ($script:showHealth -and $ent.HasHealth) {
            $barH = $boxH
            $barW = [math]::Max(2.0, $boxW * 0.08)
            $barX = $boxX - $barW - 3.0
            $barY = $topY

            $max = [single]$ent.MaxHealth
            if ($max -le 0) { $max = 100.0 }

            $hp = [single]$ent.Health
            if ($hp -lt 0) { $hp = 0.0 }
            if ($hp -gt $max) { $max = $hp }

            $pct = $hp / $max
            if ($pct -lt 0) { $pct = 0 }
            if ($pct -gt 1) { $pct = 1 }

            $fillH = [math]::Max(0.0, $barH * $pct)

            $bg = Ensure-HealthBg $vis
            $fill = Ensure-HealthFill $vis

            Set-ElementVisible $bg $true
            Set-ElementVisible $fill $true

            $bg.Width = $barW
            $bg.Height = $barH
            [System.Windows.Controls.Canvas]::SetLeft($bg, $barX)
            [System.Windows.Controls.Canvas]::SetTop($bg, $barY)

            $fill.Width = $barW
            $fill.Height = $fillH
            [System.Windows.Controls.Canvas]::SetLeft($fill, $barX)
            [System.Windows.Controls.Canvas]::SetTop($fill, $barY + $barH - $fillH)

            if ($pct -gt 0.5) {
                $fill.Fill = $script:brushGreen
            } elseif ($pct -gt 0.25) {
                $fill.Fill = $script:brushYellow
            } else {
                $fill.Fill = $script:brushRed
            }
        } else {
            Set-ElementVisible $vis.HealthBg $false
            Set-ElementVisible $vis.HealthFill $false
        }
    }

    foreach ($n in @($script:playerVisuals.Keys)) {
        if (-not $active.ContainsKey($n)) {
            Remove-PlayerVisual $script:playerVisuals[$n]
            $script:playerVisuals.Remove($n)
        }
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
$lastStealth = [datetime]::MinValue

$started = Get-Date
$process = $null
$exitKeySince = $null

# Faster player cache rebuild for dead/alive updates.
$slowPollMs = 100

# Interval for the live trace scrub while the session is running.
$stealthTickMs = 15000

# Consecutive empty rebuilds before forcing a full re-resolve.
$emptyStreak = 0
$emptyLimit = 25

$stealthState = if ($NoStealth) { 'off' } elseif ($script:isAdmin) { 'full' } else { 'user-only' }
Write-Log ("[*] watching {0} (hold ] {1}ms to exit | INSERT for GUI | stealth: {2})" -f $ProcessName, $ExitHoldMs, $stealthState) 'Cyan'

while ($true) {
    if ($Seconds -gt 0 -and ((Get-Date) - $started).TotalSeconds -ge $Seconds) {
        break
    }

    $now = Get-Date

    # ---- LIVE TRACE SCRUB (runs during the session, not just on exit) ----
    if (-not $NoStealth -and ($now - $lastStealth).TotalMilliseconds -ge $stealthTickMs) {
        $lastStealth = $now

        try { Clear-Prefetch } catch { }
        try { Flush-DnsCache } catch { }
    }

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

                try {
                    $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:menuWindow)
                    $hwnd = $helper.Handle

                    if ($hwnd -ne [IntPtr]::Zero) {
                        Set-WindowNoAltTab -Hwnd $hwnd
                        Set-WindowExcludedFromCapture -Hwnd $hwnd
                    }
                } catch { }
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
    if (($now - $lastSlow).TotalMilliseconds -ge $slowPollMs) {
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

            if ($script:overlayInitialized -and $script:window) {
                try { $script:window.Hide() } catch { }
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
                    $emptyStreak = 0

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

                    # Health filtering must never be able to blank the overlay.
                    if ($cache.Entities.Count -eq 0 -and $cache.Skipped -gt 0) {
                        $cache = Rebuild-PlayerCache -Connection $connection -Game $game -IgnoreHealth
                    }

                    $playerCount = $cache.Count

                    if ($cache.Entities.Count -eq 0) {
                        $emptyStreak++

                        # Still empty after ~2.5s: the pointers are probably stale.
                        if ($emptyStreak -ge $emptyLimit) {
                            $emptyStreak = 0
                            $game = $null
                            $cache = $null
                        }
                    } else {
                        $emptyStreak = 0
                    }
                }

                if (-not $NoOverlay -and $script:overlayInitialized -and $script:window) {
                    try { $script:window.Show() } catch { }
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
                $emptyStreak = 0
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
