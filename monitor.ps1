<#
    monitor.ps1 - Zero-Trace Roblox Monitoring Tool

    - Self-deletes on exit.
    - No log file by default.
    - Single-pass ESP renderer.
    - WDA_EXCLUDEFROMCAPTURE.
    - Hidden from Alt+Tab.
    - Insert menu.
    - Dead-player hiding.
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

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    Write-Host '[!] FATAL: Overlay requires STA mode.' -ForegroundColor Red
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

# ---- IN-MEMORY VISUAL STATE ----
$script:guiVisible = $false
$script:insertWasPressed = $false
$script:menuWindow = $null

$script:showDots = $false
$script:showBoxes = $true
$script:showNames = $true
$script:showHealth = $true
$script:showDistance = $true
$script:showHealthText = $false

$script:healthOffset = [uint64]0
$script:maxHealthOffset = [uint64]0

function Write-Log {
    param([string]$Text, [string]$Colour = 'Gray')
    Write-Host $Text -ForegroundColor $Colour
}

function Add-LogLine {
    param([string]$Text)
    # No logging by default.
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

function Remove-ScriptFile {
    if ([string]::IsNullOrEmpty($PSCommandPath)) { return }

    try {
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
    } catch { }

    for ($i = 0; $i -lt 12; $i++) {
        if (-not (Test-Path -LiteralPath $PSCommandPath)) { return }

        try {
            $item = Get-Item -LiteralPath $PSCommandPath -ErrorAction Stop
            $item.Attributes = 'Normal'
        } catch { }

        try {
            Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction Stop
            if (-not (Test-Path -LiteralPath $PSCommandPath)) { return }
        } catch { }

        try {
            [System.IO.File]::Delete($PSCommandPath)
            if (-not (Test-Path -LiteralPath $PSCommandPath)) { return }
        } catch { }

        Start-Sleep -Milliseconds 150
    }

    # Last resort: delayed hidden delete if the file is still locked.
    try {
        $psExe = (Get-Process -Id $PID).Path
        if (-not $psExe) {
            $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        }

        $escapedPath = $PSCommandPath.Replace("'", "''")
        $delCommand = "Start-Sleep -Milliseconds 800; try { Remove-Item -LiteralPath '$escapedPath' -Force -ErrorAction SilentlyContinue } catch {}"

        Start-Process -FilePath $psExe -ArgumentList @(
            '-STA',
            '-NoProfile',
            '-NonInteractive',
            '-WindowStyle', 'Hidden',
            '-Command', $delCommand
        ) -WindowStyle Hidden | Out-Null
    } catch { }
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

    try { [void][Win32Helper]::timeEndPeriod(1) } catch { }

    # Delete log if it somehow exists.
    if ($LogPath -and (Test-Path -LiteralPath $LogPath)) {
        try { Remove-Item -LiteralPath $LogPath -Force -ErrorAction SilentlyContinue } catch { }
    }

    # Delete script file.
    Remove-ScriptFile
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

if (-not ([System.Management.Automation.PSTypeName]'Win32Helper').Type) {
    try { Add-Type -TypeDefinition $win32Signature -ErrorAction Stop } catch { throw }
}

try { [void][Win32Helper]::SetProcessDPIAware() } catch { }
try { [void][Win32Helper]::timeBeginPeriod(1) } catch { }

try {
    $self = Get-Process -Id $PID
    if ($self.PriorityClass -ne 'High') {
        $self.PriorityClass = 'High'
    }
} catch { }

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

function Set-WindowExcludedFromCapture {
    param([IntPtr]$Hwnd)

    if ($Hwnd -eq [IntPtr]::Zero) { return }

    try {
        [void][Win32Helper]::SetWindowDisplayAffinity($Hwnd, [Win32Helper]::WDA_EXCLUDEFROMCAPTURE)
    } catch { }

    try {
        [int]$value = 1
        [void][Win32Helper]::DwmSetWindowAttribute($Hwnd, [Win32Helper]::DWMWA_EXCLUDED_FROM_CAPTURE, [ref]$value, 4)
    } catch { }
}

function Set-WindowNoAltTab {
    param([IntPtr]$Hwnd)

    if ($Hwnd -eq [IntPtr]::Zero) { return }

    try {
        $ex = [Win32Helper]::GetWindowLong($Hwnd, [Win32Helper]::GWL_EXSTYLE)
        $ex = $ex -bor [Win32Helper]::WS_EX_TOOLWINDOW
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

    if ($ShowConsole) {
        Write-Host '[*] starting watched child.' -ForegroundColor Cyan
        $child = Start-Process -FilePath $exe -ArgumentList $childArgs -NoNewWindow -PassThru
    } else {
        $child = Start-Process -FilePath $exe -ArgumentList $childArgs -WindowStyle Hidden -PassThru
    }

    try { $child.WaitForExit() } catch { }

    $code = $null
    try {
        if ($child.HasExited) { $code = $child.ExitCode }
    } catch { }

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

# No transcript / no log file by default.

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
    }
}
'@

try {
    if (-not ([System.Management.Automation.PSTypeName]'RbxMem.Mem').Type) {
        Add-Type -TypeDefinition $engineSource -Language CSharp -ErrorAction Stop
    }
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
}

$cachedOffsets = $null

function Resolve-Offsets {
    if ($cachedOffsets) { return $cachedOffsets }

    try {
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
        $cachedOffsets = $t
        return $t
    } catch {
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

    Resolve-HealthOffsets

    $h = [RbxMem.Mem]::Open($Process.Id)
    if ($h -eq [IntPtr]::Zero) {
        throw "OpenProcess failed"
    }

    $base = [uint64]$Process.MainModule.BaseAddress.ToInt64()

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
                if ([RbxMem.Rbx]::ReadName($h, $part) -eq 'HumanoidRootPart') {
                    $rp = $part
                }
            }

            if ($healthOff -ne 0 -and $hum -eq 0) {
                if ([RbxMem.Rbx]::ReadClass($h, $part) -eq 'Humanoid') {
                    $hum = $part
                }
            }

            if ($rp -ne 0 -and ($healthOff -eq 0 -or $hum -ne 0)) {
                break
            }
        }

        if ($rp -eq 0) { continue }

        $prim = [RbxMem.Mem]::U64($h, $rp + $bpOff)
        if ($prim -eq 0) { continue }

        $hasHealth = $false
        $health = 0.0
        $maxHealth = 100.0

        if ($healthOff -ne 0) {
            if ($hum -eq 0) { continue }

            $health = [RbxMem.Mem]::Float($h, $hum + $healthOff)
            if ([float]::IsNaN($health) -or $health -le 0) { continue }

            if ($maxOff -ne 0) {
                $maxHealth = [RbxMem.Mem]::Float($h, $hum + $maxOff)
            }

            if ([float]::IsNaN($maxHealth) -or $maxHealth -le 0) {
                $maxHealth = 100.0
            }

            if ($health -gt $maxHealth) {
                $maxHealth = $health
            }

            $hasHealth = $true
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
        LocalPrim = $localPrim
    }
}

function Add-EspOverlayType {
    if (([System.Management.Automation.PSTypeName]'EspNs.EspOverlay').Type) {
        return
    }

    $espCSharp = @'
#pragma warning disable CS0618
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Windows;
using System.Windows.Media;

namespace EspNs
{
    public class EspItem
    {
        public bool ShowDot;
        public bool ShowBox;
        public bool ShowName;
        public bool ShowDistance;
        public bool ShowHealth;
        public bool ShowHealthText;

        public double X;
        public double Y;
        public double DotSize;

        public double BoxX;
        public double BoxY;
        public double BoxW;
        public double BoxH;

        public double HealthPct;

        public string Name;
        public string DistanceText;
        public string HealthText;
    }

    public class EspOverlay : FrameworkElement
    {
        private readonly List<EspItem> _items = new List<EspItem>();

        private static readonly Pen BoxPen;
        private static readonly Pen DotPen;
        private static readonly Brush DotBrush;
        private static readonly Brush HealthBgBrush;
        private static readonly Brush HealthHigh;
        private static readonly Brush HealthMid;
        private static readonly Brush HealthLow;
        private static readonly Typeface Typeface;

        private readonly Dictionary<string, FormattedText> _nameCache = new Dictionary<string, FormattedText>();

        static EspOverlay()
        {
            BoxPen = new Pen(Brushes.White, 1.0);
            DotPen = new Pen(Brushes.Black, 1.0);
            DotBrush = Brushes.White;

            HealthBgBrush = new SolidColorBrush(Color.FromArgb(120, 0, 0, 0));
            HealthHigh = new SolidColorBrush(Color.FromRgb(76, 175, 80));
            HealthMid = new SolidColorBrush(Color.FromRgb(255, 193, 7));
            HealthLow = new SolidColorBrush(Color.FromRgb(244, 67, 54));

            Typeface = new Typeface("Segoe UI");

            BoxPen.Freeze();
            DotPen.Freeze();
            DotBrush.Freeze();
            HealthBgBrush.Freeze();
            HealthHigh.Freeze();
            HealthMid.Freeze();
            HealthLow.Freeze();
        }

        public void ClearItems()
        {
            _items.Clear();
        }

        public void AddItem(EspItem item)
        {
            if (item != null) _items.Add(item);
        }

        protected override Size MeasureOverride(Size availableSize)
        {
            double w = double.IsInfinity(availableSize.Width) ? 0 : availableSize.Width;
            double h = double.IsInfinity(availableSize.Height) ? 0 : availableSize.Height;
            return new Size(w, h);
        }

        protected override Size ArrangeOverride(Size finalSize)
        {
            return finalSize;
        }

        private FormattedText GetNameText(string name)
        {
            FormattedText ft;
            if (!_nameCache.TryGetValue(name, out ft))
            {
                ft = new FormattedText(
                    name,
                    CultureInfo.InvariantCulture,
                    FlowDirection.LeftToRight,
                    Typeface,
                    12.0,
                    Brushes.White
                );

                _nameCache[name] = ft;
            }

            return ft;
        }

        private FormattedText MakeText(string text, double size, Brush brush)
        {
            return new FormattedText(
                text,
                CultureInfo.InvariantCulture,
                FlowDirection.LeftToRight,
                Typeface,
                size,
                brush
            );
        }

        protected override void OnRender(DrawingContext dc)
        {
            foreach (var it in _items)
            {
                if (it.ShowBox)
                {
                    dc.DrawRectangle(null, BoxPen, new Rect(it.BoxX, it.BoxY, it.BoxW, it.BoxH));
                }

                if (it.ShowHealth)
                {
                    double barW = Math.Max(2.0, it.BoxW * 0.08);
                    double barX = it.BoxX - barW - 3.0;
                    double barY = it.BoxY;

                    double pct = it.HealthPct;
                    if (pct < 0) pct = 0;
                    if (pct > 1) pct = 1;

                    double fillH = Math.Max(0.0, it.BoxH * pct);

                    Brush fill = pct > 0.5 ? HealthHigh : (pct > 0.25 ? HealthMid : HealthLow);

                    dc.DrawRectangle(HealthBgBrush, null, new Rect(barX, barY, barW, it.BoxH));
                    dc.DrawRectangle(fill, null, new Rect(barX, barY + it.BoxH - fillH, barW, fillH));
                }

                if (it.ShowDot)
                {
                    double r = it.DotSize / 2.0;
                    dc.DrawEllipse(DotBrush, DotPen, new Point(it.X, it.Y), r, r);
                }

                double textTop = it.BoxY;

                if (it.ShowName && !string.IsNullOrEmpty(it.Name))
                {
                    var ft = GetNameText(it.Name);
                    textTop -= ft.Height + 2.0;
                    dc.DrawText(ft, new Point(it.X - ft.Width / 2.0, textTop));
                }

                if (it.ShowDistance && !string.IsNullOrEmpty(it.DistanceText))
                {
                    var ft = MakeText(it.DistanceText, 10.0, Brushes.LightGray);
                    textTop -= ft.Height + 1.0;
                    dc.DrawText(ft, new Point(it.X - ft.Width / 2.0, textTop));
                }

                if (it.ShowHealthText && !string.IsNullOrEmpty(it.HealthText))
                {
                    double barW = Math.Max(2.0, it.BoxW * 0.08);
                    var ft = MakeText(it.HealthText, 10.0, Brushes.White);

                    dc.DrawText(
                        ft,
                        new Point(
                            it.BoxX - barW - ft.Width - 6.0,
                            it.BoxY + it.BoxH / 2.0 - ft.Height / 2.0
                        )
                    );
                }
            }
        }
    }
}
'@

    $wanted = @('PresentationFramework', 'PresentationCore', 'WindowsBase', 'System.Xaml')
    $loaded = [AppDomain]::CurrentDomain.GetAssemblies()

    $refPaths = New-Object System.Collections.Generic.List[string]

    foreach ($name in $wanted) {
        $asm = $loaded | Where-Object { $_.GetName().Name -eq $name } | Select-Object -First 1
        if ($asm -and $asm.Location) {
            $refPaths.Add($asm.Location)
        }
    }

    if ($refPaths.Count -gt 0) {
        try {
            Add-Type -TypeDefinition $espCSharp -ReferencedAssemblies $refPaths.ToArray() -ErrorAction Stop
            return
        } catch { }
    }

    try {
        Add-Type -TypeDefinition $espCSharp -ReferencedAssemblies $wanted -ErrorAction Stop
        return
    } catch { }

    Add-Type -TypeDefinition $espCSharp -ErrorAction Stop
}

$script:overlayInitialized = $false
$script:window = $null
$script:overlayControl = $null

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
        Add-EspOverlayType

        $script:window = New-Object System.Windows.Window

        $script:window.WindowStyle = [System.Windows.WindowStyle]::None
        $script:window.AllowsTransparency = $true
        $script:window.Background = [System.Windows.Media.Brushes]::Transparent
        $script:window.Topmost = $true
        $script:window.ShowInTaskbar = $false
        $script:window.IsHitTestVisible = $false
        $script:window.ResizeMode = [System.Windows.ResizeMode]::NoResize
        $script:window.UseLayoutRounding = $true
        $script:window.SnapsToDevicePixels = $true
        $script:window.Focusable = $false

        $script:overlayControl = New-Object EspNs.EspOverlay
        $script:window.Content = $script:overlayControl

        try {
            [System.Windows.Media.TextOptions]::SetTextFormattingMode(
                $script:overlayControl,
                [System.Windows.Media.TextFormattingMode]::Display
            )
        } catch { }

        $hwnd = $Process.MainWindowHandle
        if ($hwnd -eq [IntPtr]::Zero) {
            $script:window.Left = 0
            $script:window.Top = 0
            $script:window.Width = 800
            $script:window.Height = 600
        } else {
            Sync-OverlayGeometry -hwnd $hwnd
        }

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

        Set-WindowNoAltTab -Hwnd $hwnd
        Set-WindowExcludedFromCapture -Hwnd $hwnd

        $script:overlayInitialized = $true
        Write-Host '[+] overlay up' -ForegroundColor Green
    } catch {
        Write-Host "[!] overlay init failed: $($_.Exception.Message)" -ForegroundColor Red

        if ($script:window) {
            try { $script:window.Close() } catch { }
            $script:window = $null
        }
    }
}

function Clear-AllVisuals {
    if ($script:overlayControl) {
        try {
            $script:overlayControl.ClearItems()
            $script:overlayControl.InvalidateVisual()
        } catch { }
    }
}

function Test-AnyVisualEnabled {
    return (
        $script:showDots -or
        $script:showBoxes -or
        $script:showNames -or
        $script:showHealth -or
        $script:showDistance -or
        $script:showHealthText
    )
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
        ResizeMode="NoResize">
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
                                    Background="#555555">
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

            <CheckBox x:Name="DotsToggle" Style="{StaticResource MonitorToggle}" Content="Show Dots" IsChecked="False"/>
            <CheckBox x:Name="BoxesToggle" Style="{StaticResource MonitorToggle}" Content="Show Boxes" IsChecked="True"/>
            <CheckBox x:Name="NamesToggle" Style="{StaticResource MonitorToggle}" Content="Show Names" IsChecked="True"/>
            <CheckBox x:Name="HealthToggle" Style="{StaticResource MonitorToggle}" Content="Show Health Bar" IsChecked="True"/>
            <CheckBox x:Name="DistToggle" Style="{StaticResource MonitorToggle}" Content="Show Distance" IsChecked="True"/>
            <CheckBox x:Name="HpTxtToggle" Style="{StaticResource MonitorToggle}" Content="Show Health Text" IsChecked="False"/>

            <TextBlock Text="INSERT opens/closes | exit: hold ]"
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

        if (-not $script:menuWindow) { return }

        $dragBar = $script:menuWindow.FindName("DragBar")
        if ($dragBar) {
            $dragBar.Add_MouseLeftButtonDown({
                try { $script:menuWindow.DragMove() } catch { }
            })
        }

        $dotsToggle = $script:menuWindow.FindName("DotsToggle")
        $boxesToggle = $script:menuWindow.FindName("BoxesToggle")
        $namesToggle = $script:menuWindow.FindName("NamesToggle")
        $healthToggle = $script:menuWindow.FindName("HealthToggle")
        $distToggle = $script:menuWindow.FindName("DistToggle")
        $hpTxtToggle = $script:menuWindow.FindName("HpTxtToggle")

        if ($dotsToggle) {
            $dotsToggle.IsChecked = $script:showDots
            $dotsToggle.Add_Checked({ $script:showDots = $true })
            $dotsToggle.Add_Unchecked({ $script:showDots = $false; if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals } })
        }

        if ($boxesToggle) {
            $boxesToggle.IsChecked = $script:showBoxes
            $boxesToggle.Add_Checked({ $script:showBoxes = $true })
            $boxesToggle.Add_Unchecked({ $script:showBoxes = $false; if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals } })
        }

        if ($namesToggle) {
            $namesToggle.IsChecked = $script:showNames
            $namesToggle.Add_Checked({ $script:showNames = $true })
            $namesToggle.Add_Unchecked({ $script:showNames = $false; if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals } })
        }

        if ($healthToggle) {
            $healthToggle.IsChecked = $script:showHealth
            $healthToggle.Add_Checked({ $script:showHealth = $true })
            $healthToggle.Add_Unchecked({ $script:showHealth = $false; if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals } })
        }

        if ($distToggle) {
            $distToggle.IsChecked = $script:showDistance
            $distToggle.Add_Checked({ $script:showDistance = $true })
            $distToggle.Add_Unchecked({ $script:showDistance = $false; if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals } })
        }

        if ($hpTxtToggle) {
            $hpTxtToggle.IsChecked = $script:showHealthText
            $hpTxtToggle.Add_Checked({ $script:showHealthText = $true })
            $hpTxtToggle.Add_Unchecked({ $script:showHealthText = $false; if (-not (Test-AnyVisualEnabled)) { Clear-AllVisuals } })
        }

        try {
            $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:menuWindow)
            $hwnd = $helper.EnsureHandle()

            Set-WindowNoAltTab -Hwnd $hwnd
            Set-WindowExcludedFromCapture -Hwnd $hwnd
        } catch { }
    } catch {
        Write-Host "[!] click gui init failed: $($_.Exception.Message)" -ForegroundColor Red
    }
}

function Update-Overlay {
    param($Connection, $Cache)

    if (-not $script:overlayInitialized -or -not $script:window -or -not $script:overlayControl) {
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
        if ($ve -gt 0) {
            $vmAddr = $ve + $vmOff
        }
    }

    if ($vmAddr -eq 0) { return }

    $posOff = [RbxMem.Rbx]::OffsetOf('Primitive.Position')

    $sw = [single]$script:window.Width
    $sh = [single]$script:window.Height

    if ([float]::IsNaN($sw) -or [float]::IsNaN($sh) -or $sw -lt 50 -or $sh -lt 50) { return }

    $localPos = $null
    $localPrim = [uint64]0

    if ($Cache.LocalPrim) {
        $localPrim = [uint64]$Cache.LocalPrim
    }

    if ($localPrim -ne 0) {
        $localPos = [RbxMem.Rbx]::ReadPosition($h, $localPrim, $posOff)
    }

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

    $vm = [RbxMem.Rbx]::ReadMatrix($h, $vmAddr)
    if ($null -eq $vm) { return }

    $vm2 = [RbxMem.Rbx]::ReadMatrix($h, $vmAddr)
    if ($null -ne $vm2) { $vm = $vm2 }

    $projY = 0.0
    try {
        $projY = [math]::Sqrt(($vm[4] * $vm[4]) + ($vm[5] * $vm[5]) + ($vm[6] * $vm[6]))
    } catch { }

    if ([float]::IsNaN($projY) -or $projY -lt 0.05 -or $projY -gt 50.0) {
        $projY = 0.0
    }

    $script:overlayControl.ClearItems()

    $worldHeight = 5.0
    $rootTopFraction = 0.42
    $rootBottomFraction = 0.58

    foreach ($item in $items) {
        $ent = $item.Ent
        $rootPos = $item.Pos

        $rootSp = [RbxMem.Rbx]::Project($vm, $rootPos, $sw, $sh)
        if ($null -eq $rootSp) { continue }

        $wDepth = [single]$rootSp[2]
        if ([float]::IsNaN($wDepth) -or $wDepth -lt 1.0) { $wDepth = 1.0 }

        $distance = $wDepth

        if ($localPos) {
            $dx = $rootPos[0] - $localPos[0]
            $dy = $rootPos[1] - $localPos[1]
            $dz = $rootPos[2] - $localPos[2]

            $localDist = [math]::Sqrt(($dx * $dx) + ($dy * $dy) + ($dz * $dz))

            if (-not [float]::IsNaN($localDist) -and $localDist -gt 0.5) {
                if ($wDepth -lt ($localDist * 0.6)) {
                    $distance = $localDist
                } else {
                    $distance = $wDepth
                }
            }
        }

        if ($distance -lt 1.0) { $distance = 1.0 }
        if ($distance -gt 5000.0) { $distance = 5000.0 }

        if ($projY -gt 0.0) {
            $boxH = ($sh / 2.0) * $projY * $worldHeight / $distance
        } else {
            $boxH = 1800.0 / $distance
        }

        if ([float]::IsNaN($boxH) -or $boxH -le 0.0) { $boxH = 8.0 }

        $boxH = [math]::Max(5.0, [math]::Min(420.0, $boxH))
        $boxW = [math]::Max(5.0, $boxH * 0.48)

        $topY = $rootSp[1] - ($boxH * $rootTopFraction)
        $bottomY = $rootSp[1] + ($boxH * $rootBottomFraction)

        $boxH = $bottomY - $topY
        if ($boxH -lt 5.0) { $boxH = 5.0 }

        $boxX = $rootSp[0] - ($boxW / 2.0)

        $esp = New-Object EspNs.EspItem

        $esp.X = $rootSp[0]
        $esp.Y = $rootSp[1]

        $esp.DotSize = [math]::Max(3.0, [math]::Min(12.0, $boxH * 0.075))

        $esp.BoxX = $boxX
        $esp.BoxY = $topY
        $esp.BoxW = $boxW
        $esp.BoxH = $boxH

        $esp.Name = $ent.Name

        $esp.ShowDot = $script:showDots
        $esp.ShowBox = $script:showBoxes
        $esp.ShowName = $script:showNames
        $esp.ShowDistance = $script:showDistance
        $esp.ShowHealth = $script:showHealth -and $ent.HasHealth
        $esp.ShowHealthText = $script:showHealthText -and $ent.HasHealth

        if ($esp.ShowDistance) {
            $esp.DistanceText = "[{0:N0}m]" -f [math]::Round($distance)
        }

        if ($ent.HasHealth) {
            $max = [single]$ent.MaxHealth
            if ($max -le 0) { $max = 100.0 }

            $hp = [single]$ent.Health
            if ($hp -lt 0) { $hp = 0.0 }
            if ($hp -gt $max) { $max = $hp }

            $pct = $hp / $max
            if ([float]::IsNaN($pct) -or $pct -lt 0) { $pct = 0 }
            if ($pct -gt 1) { $pct = 1 }

            $esp.HealthPct = $pct

            if ($esp.ShowHealthText) {
                $esp.HealthText = "{0:N0}" -f [math]::Round($hp)
            }
        }

        $script:overlayControl.AddItem($esp)
    }

    $script:overlayControl.InvalidateVisual()
}

$connection = $null
$game = $null
$cache = $null
$gameAnnounced = $false

$lastSlow = [datetime]::MinValue

$started = Get-Date
$process = $null
$exitKeySince = $null

$slowPollMs = 100

Write-Log ("[*] watching {0} (hold ] {1}ms to exit | INSERT for GUI)" -f $ProcessName, $ExitHoldMs) 'Cyan'

while ($true) {
    if ($Seconds -gt 0 -and ((Get-Date) - $started).TotalSeconds -ge $Seconds) {
        break
    }

    $now = Get-Date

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

    $isInsertDown = ([Win32Helper]::GetAsyncKeyState([Win32Helper]::VK_INSERT) -band 0x8000) -ne 0

    if ($isInsertDown -and -not $script:insertWasPressed) {
        $script:guiVisible = -not $script:guiVisible

        if ($script:guiVisible) {
            if (-not $script:menuWindow) { Initialize-ClickGUI }
            if ($script:menuWindow) { $script:menuWindow.Show() }
        } else {
            if ($script:menuWindow) { $script:menuWindow.Hide() }

            if ($process -and $process.MainWindowHandle -ne [IntPtr]::Zero) {
                try { [void][Win32Helper]::SetForegroundWindow($process.MainWindowHandle) } catch { }
            }
        }
    }

    $script:insertWasPressed = $isInsertDown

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

            Clear-AllVisuals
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
                        $gameAnnounced = $true
                    }

                    $cache = Rebuild-PlayerCache -Connection $connection -Game $game
                }

                if (-not $NoOverlay -and $script:overlayInitialized -and $script:window) {
                    try { $script:window.Show() } catch { }
                }
            } catch {
                if ($connection) {
                    [void][RbxMem.Mem]::CloseHandle($connection.Handle)
                }

                $connection = $null
                $game = $null
                $cache = $null
                $gameAnnounced = $false
            }
        }
    }

    if (-not $NoOverlay -and $connection -and $cache -and $script:overlayInitialized) {
        try {
            Update-Overlay -Connection $connection -Cache $cache
        } catch { }
    }

    $dispatcher = $null
    if ($script:overlayInitialized -and $script:window) {
        $dispatcher = $script:window.Dispatcher
    } elseif ($script:guiVisible -and $script:menuWindow) {
        $dispatcher = $script:menuWindow.Dispatcher
    }

    if ($dispatcher) {
        $priority = if ($script:guiVisible -and $script:menuWindow) {
            [System.Windows.Threading.DispatcherPriority]::Input
        } else {
            [System.Windows.Threading.DispatcherPriority]::Render
        }

        try {
            [void]$dispatcher.Invoke([Action]{}, $priority)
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

Invoke-Cleanup
