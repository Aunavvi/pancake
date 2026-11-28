<#
    monitor.ps1 - Roblox ESP overlay.
    imtheo offsets. Window-space W2S (TRANS matrix) + camera-space depth test (no behind-camera dots).
#>

[CmdletBinding()]
param(
    [string]$ProcessName = 'RobloxPlayerBeta',
    [int]$IntervalMs = 1000,
    [string]$OffsetsUrl = 'https://offsets.imtheo.lol/offsets.hpp',
    [int]$Seconds = 0,
    [Switch]$Child,
    [Switch]$NoWatchdog,
    [Switch]$NoOverlay
)

$ErrorActionPreference = 'Stop'

function Write-Log { param([string]$Text, [string]$Colour = 'Gray') Write-Host $Text -ForegroundColor $Colour }

function Hold-Open {
    param([string]$Title, [string]$Details = '', [string]$Colour = 'Red')
    Write-Host ''; Write-Host '==================================================================' -ForegroundColor $Colour
    Write-Host $Title -ForegroundColor $Colour
    Write-Host '==================================================================' -ForegroundColor $Colour
    if ($Details) { Write-Host $Details }
    Write-Host ''
    if (-not [Console]::IsInputRedirected) { try { [void](Read-Host 'Press Enter to close') } catch { } }
}

trap {
    Write-Host ''; Write-Host '[!] FATAL:' $_.Exception.Message -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor Yellow
    if ($window) { try { $window.Close() } catch { } }
    exit 1
}

if (-not [Environment]::Is64BitProcess) { Hold-Open '[!] need 64-bit PowerShell'; exit 1 }

function Invoke-Watchdog {
    $exe = (Get-Process -Id $PID).Path
    if (-not $exe) { $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }
    $childArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$PSCommandPath,'-Child',
        '-ProcessName',$ProcessName,'-IntervalMs',$IntervalMs,'-OffsetsUrl',$OffsetsUrl)
    Write-Host '[*] starting watched child.' -ForegroundColor Cyan
    $child = Start-Process -FilePath $exe -ArgumentList $childArgs -NoNewWindow -PassThru
    try { $child.WaitForExit() } catch { }
    $code = $null; try { if ($child.HasExited) { $code = $child.ExitCode } } catch { }
    Hold-Open "[!] ended: $code"
}

if (-not $Child -and -not $NoWatchdog) {
    if (-not [string]::IsNullOrEmpty($PSCommandPath) -and (Test-Path -LiteralPath $PSCommandPath)) { Invoke-Watchdog; exit }
}

$win32Signature = @"
using System;
using System.Runtime.InteropServices;
public class Win32Helper {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
    public const int GWL_EXSTYLE = -20;
    public const int WS_EX_TRANSPARENT = 0x00000020;
    public const int WS_EX_LAYERED = 0x00080000;
}
"@
try { Add-Type -TypeDefinition $win32Signature -ErrorAction Stop } catch { throw }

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
        public static IntPtr Open(int pid) { return OpenProcess(PROCESS_VM_READ | PROCESS_QUERY_INFORMATION, false, pid); }
        public static ulong U64(IntPtr h, ulong a)
        {
            byte[] b = new byte[8]; IntPtr r;
            if (!ReadProcessMemory(h, (IntPtr)(long)a, b, (IntPtr)8, out r)) return 0;
            return BitConverter.ToUInt64(b, 0);
        }
        public static byte[] Bytes(IntPtr h, ulong a, int len)
        {
            if (len <= 0 || len > 0x100000) return null;
            byte[] b = new byte[len]; IntPtr r;
            if (!ReadProcessMemory(h, (IntPtr)(long)a, b, (IntPtr)len, out r)) return null;
            return b;
        }
        public static string ReadStdString(IntPtr h, ulong a, ulong lenOff)
        {
            if (a == 0) return null;
            byte[] lb = new byte[4]; IntPtr r;
            if (!ReadProcessMemory(h, (IntPtr)(long)(a + lenOff), lb, (IntPtr)4, out r)) return null;
            int len = BitConverter.ToInt32(lb, 0);
            if (len < 0 || len > 4096) return null;
            ulong buf = a;
            if (len >= 16) { byte[] pb = new byte[8]; if (!ReadProcessMemory(h, (IntPtr)(long)a, pb, (IntPtr)8, out r)) return null; buf = BitConverter.ToUInt64(pb, 0); }
            byte[] sb = new byte[len];
            if (!ReadProcessMemory(h, (IntPtr)(long)buf, sb, (IntPtr)len, out r)) return null;
            return Encoding.UTF8.GetString(sb);
        }
    }

    public static class Rbx
    {
        public static Dictionary<string, ulong> Offsets = new Dictionary<string, ulong>(StringComparer.OrdinalIgnoreCase);
        public static ulong StringLengthOffset = 0x10;
        public static ulong OffsetOf(string k) { ulong v; return Offsets.TryGetValue(k, out v) ? v : 0; }
        public static bool HasOffset(string k) { return Offsets.ContainsKey(k); }

        public static string ReadName(IntPtr h, ulong inst)
        {
            if (inst == 0) return null;
            ulong hc = OffsetOf("Instance.NameContainer");
            if (hc != 0) { ulong holder = Mem.U64(h, inst + hc); if (holder != 0) { string s = Mem.ReadStdString(h, holder + OffsetOf("Instance.Name"), StringLengthOffset); if (!string.IsNullOrEmpty(s)) return s; } }
            return null;
        }
        public static string ReadClass(IntPtr h, ulong inst)
        {
            if (inst == 0) return null;
            ulong d = Mem.U64(h, inst + OffsetOf("Instance.ClassDescriptor"));
            if (d == 0) return null;
            ulong cp = Mem.U64(h, d + OffsetOf("Instance.ClassName"));
            if (cp == 0) return null;
            return Mem.ReadStdString(h, cp, StringLengthOffset);
        }
        public static List<ulong> Children(IntPtr h, ulong inst)
        {
            var list = new List<ulong>();
            if (inst == 0) return list;
            ulong cont = Mem.U64(h, inst + OffsetOf("Instance.ChildrenStart"));
            if (cont == 0) return list;
            ulong begin = Mem.U64(h, cont);
            ulong end = Mem.U64(h, cont + OffsetOf("Instance.ChildrenEnd"));
            if (begin == 0 || end == 0 || end <= begin) return list;
            ulong count = (end - begin) / 0x10;
            if (count > 10000) return list;
            for (ulong i = 0; i < count; i++) { ulong c = Mem.U64(h, begin + i * 0x10); if (c != 0) list.Add(c); }
            return list;
        }
        public static ulong FindChildByClass(IntPtr h, ulong inst, string cls)
        { foreach (ulong c in Children(h, inst)) if (string.Equals(ReadClass(h, c), cls, StringComparison.Ordinal)) return c; return 0; }
        public static ulong FindChild(IntPtr h, ulong inst, string name)
        { foreach (ulong c in Children(h, inst)) if (string.Equals(ReadName(h, c), name, StringComparison.Ordinal)) return c; return 0; }

        public static float[] GetRootPosition(IntPtr h, ulong model)
        {
            if (model == 0) return null;
            ulong rp = FindChild(h, model, "HumanoidRootPart");
            if (rp == 0) return null;
            ulong prim = Mem.U64(h, rp + OffsetOf("BasePart.Primitive"));
            if (prim == 0) return null;
            byte[] pb = Mem.Bytes(h, prim + OffsetOf("Primitive.Position"), 12);
            if (pb == null) return null;
            float[] p = new float[3];
            p[0] = BitConverter.ToSingle(pb, 0); p[1] = BitConverter.ToSingle(pb, 4); p[2] = BitConverter.ToSingle(pb, 8);
            if (p[0] == 0f && p[1] == 0f && p[2] == 0f) return null;
            return p;
        }

        // Read camera position + rotation (Euler XYZ degrees) for a robust behind-camera test.
        private static bool GetCamPosFwd(IntPtr h, ulong cam, out float[] pos, out float[] fwd)
        {
            pos = null; fwd = null;
            if (cam == 0) return false;
            byte[] p = Mem.Bytes(h, cam + OffsetOf("Camera.Position"), 12);
            byte[] r = Mem.Bytes(h, cam + OffsetOf("Camera.Rotation"), 12);
            if (p == null || r == null) return false;
            float px = BitConverter.ToSingle(p, 0), py = BitConverter.ToSingle(p, 4), pz = BitConverter.ToSingle(p, 8);
            float rx = BitConverter.ToSingle(r, 0), ry = BitConverter.ToSingle(r, 4), rz = BitConverter.ToSingle(r, 8);
            float pitch = rx * (float)Math.PI / 180f;
            float yaw = ry * (float)Math.PI / 180f;
            float cp = (float)Math.Cos(pitch), sp = (float)Math.Sin(pitch);
            float cy = (float)Math.Cos(yaw), sy = (float)Math.Sin(yaw);
            pos = new float[] { px, py, pz };
            fwd = new float[] { cp * -sy, -sp, cp * cy };
            return true;
        }

        public static float[] WorldToScreen(IntPtr h, ulong vmAddr, ulong camAddr, float[] wp, int sw, int sh)
        {
            // Robust behind-camera / depth test using camera position + look direction.
            float[] cpos, cfwd;
            if (GetCamPosFwd(h, camAddr, out cpos, out cfwd))
            {
                float vx = wp[0] - cpos[0], vy = wp[1] - cpos[1], vz = wp[2] - cpos[2];
                float depth = vx * cfwd[0] + vy * cfwd[1] + vz * cfwd[2];
                if (depth < 1f) return null; // behind camera or too close -> hide (kills center-drift)
            }

            byte[] vb = Mem.Bytes(h, vmAddr, 64);
            if (vb == null) return null;
            float[] vm = new float[16];
            Buffer.BlockCopy(vb, 0, vm, 0, 64);

            float w = vm[12] * wp[0] + vm[13] * wp[1] + vm[14] * wp[2] + vm[15];
            if (w > 0.01f)
            {
                float x = vm[0] * wp[0] + vm[1] * wp[1] + vm[2] * wp[2] + vm[3];
                float y = vm[4] * wp[0] + vm[5] * wp[1] + vm[6] * wp[2] + vm[7];
                if (Math.Abs(x) < 0.005f && Math.Abs(y) < 0.005f) return null;
                float sx = (sw / 2f) + (x * (sw / 2f) / w);
                float sy = (sh / 2f) - (y * (sh / 2f) / w);
                if (sx >= -50 && sx <= sw + 50 && sy >= -50 && sy <= sh + 50)
                    return new float[] { sx, sy };
            }
            float w2 = vm[3] * wp[0] + vm[7] * wp[1] + vm[11] * wp[2] + vm[15];
            if (w2 > 0.01f)
            {
                float x = vm[0] * wp[0] + vm[4] * wp[1] + vm[8] * wp[2] + vm[12];
                float y = vm[1] * wp[0] + vm[5] * wp[1] + vm[9] * wp[2] + vm[13];
                if (Math.Abs(x) < 0.005f && Math.Abs(y) < 0.005f) return null;
                float sx = (sw / 2f) + (x * (sw / 2f) / w2);
                float sy = (sh / 2f) - (y * (sh / 2f) / w2);
                if (sx >= -50 && sx <= sw + 50 && sy >= -50 && sy <= sh + 50)
                    return new float[] { sx, sy };
            }
            return null;
        }
    }
}
'@
try {
    if (-not ([System.Management.Automation.PSTypeName]'RbxMem.Mem').Type) { Add-Type -TypeDefinition $engineSource -Language CSharp -ErrorAction Stop }
    Write-Host '[+] engine loaded' -ForegroundColor Green
} catch { Write-Host "[!] engine load failed: $($_.Exception.Message)" -ForegroundColor Red; throw }

function ConvertTo-OffsetValue { param([string]$Text) $t=$Text.Trim(); if ($t -match '^0[xX]([0-9A-Fa-f]+)$') { return [Convert]::ToUInt64($Matches[1],16) } return [Convert]::ToUInt64($t,10) }
function Get-OffsetTable {
    param([string]$Text)
    $table=@{}; $stack=New-Object System.Collections.Generic.List[string]
    foreach ($line in ($Text -split "\r?\n")) {
        if ($line -match '^\s*namespace\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{?\s*$') { $stack.Add($Matches[1]); continue }
        if ($line -match '^\s*\}') { if ($stack.Count -gt 0) { $stack.RemoveAt($stack.Count-1) }; continue }
        if ($line -match '(?:inline\s+)?(?:static\s+)?(?:constexpr\s+)?(?:std::)?u?int(?:ptr|64)_t\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(0[xX][0-9A-Fa-f]+|\d+)\s*;') {
            $parts=@($stack)+$Matches[1]; if ($parts.Count -gt 1 -and $parts[0] -eq 'Offsets') { $parts=$parts[1..($parts.Count-1)] }
            $table[($parts -join '.')] = ConvertTo-OffsetValue -Text $Matches[2]
        }
    }
    return $table
}
function Set-Offsets { param([System.Collections.IDictionary]$Table) $o=[RbxMem.Rbx]::Offsets; $o.Clear(); foreach ($k in $Table.Keys) { $o[$k]=[uint64]$Table[$k] } }
function Get-MissingOffsets {
    $req=@('FakeDataModel.Pointer','FakeDataModel.RealDataModel','Instance.ChildrenStart','Instance.ChildrenEnd','Instance.ClassDescriptor','Instance.ClassName','Instance.NameContainer','Misc.StringLength','Player.LocalPlayer')
    if (-not $NoOverlay) { $req+=@('Player.ModelInstance','BasePart.Primitive','Primitive.Position','VisualEngine.Pointer','VisualEngine.ViewMatrix','Workspace.CurrentCamera','Camera.Position','Camera.Rotation') }
    $m=New-Object System.Collections.Generic.List[string]; foreach ($k in $req) { if (-not [RbxMem.Rbx]::HasOffset($k)) { $m.Add($k) } }
    return $m
}
$cachedOffsets=$null
function Resolve-Offsets {
    if ($cachedOffsets) { return $cachedOffsets }
    try {
        Write-Host "[*] fetching offsets..." -ForegroundColor Cyan
        $req=@{Uri=$OffsetsUrl;TimeoutSec=15;ErrorAction='Stop'}
        if ($PSVersionTable.PSVersion.Major -lt 6) { $req['UseBasicParsing']=$true }
        $resp=Invoke-WebRequest @req
        $txt= if ($resp -is [string]) { $resp } else { [string]$resp.Content }
        $t=Get-OffsetTable -Text $txt
        Write-Host "[+] loaded $($t.Count) offsets" -ForegroundColor Green
        $cachedOffsets=$t; return $t
    } catch { Write-Host "[!] offset fetch failed: $($_.Exception.Message)" -ForegroundColor Red; throw }
}

function Connect-Roblox {
    param($Process)
    $o=Resolve-Offsets; Set-Offsets -Table $o
    $missing=@(Get-MissingOffsets)
    if ($missing.Count -gt 0) { throw ("Missing offsets: {0}" -f ($missing -join ', ')) }
    $h=[RbxMem.Mem]::Open($Process.Id)
    if ($h -eq [IntPtr]::Zero) { throw "OpenProcess failed" }
    $base=[uint64]$Process.MainModule.BaseAddress.ToInt64()
    Write-Host ("[+] PID {0} base 0x{1:X}" -f $Process.Id,$base) -ForegroundColor Green
    return [pscustomobject]@{ Handle=$h; Pid=$Process.Id; BaseAddress=$base }
}
function Resolve-Game {
    param($Connection)
    $h=$Connection.Handle
    $fd=[RbxMem.Mem]::U64($h,[uint64]$Connection.BaseAddress+[RbxMem.Rbx]::OffsetOf('FakeDataModel.Pointer'))
    if ($fd -eq 0) { return $null }
    $dm=[RbxMem.Mem]::U64($h,$fd+[RbxMem.Rbx]::OffsetOf('FakeDataModel.RealDataModel'))
    if ($dm -eq 0 -or [RbxMem.Rbx]::ReadClass($h,$dm) -ne 'DataModel') { return $null }
    $ws=[RbxMem.Rbx]::FindChildByClass($h,$dm,'Workspace')
    $cam=0; if ($ws -ne 0) { $cam=[RbxMem.Mem]::U64($h,$ws+[RbxMem.Rbx]::OffsetOf('Workspace.CurrentCamera')) }
    $pl=[RbxMem.Rbx]::FindChildByClass($h,$dm,'Players')
    if ($pl -eq 0) { return $null }
    $lp=[RbxMem.Mem]::U64($h,$pl+[RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))
    $pid2=[RbxMem.Mem]::U64($h,$dm+[RbxMem.Rbx]::OffsetOf('DataModel.PlaceId'))
    return [pscustomobject]@{ DataModel=$dm; Players=$pl; Camera=$cam; LocalPlayer=$lp; LocalName=$(if($lp -ne 0){[RbxMem.Rbx]::ReadName($h,$lp)}else{$null}); PlaceId=$pid2 }
}
function Test-Game {
    param($Connection,$Game)
    if (-not $Game -or $Game.Players -eq 0) { return $false }
    $h=$Connection.Handle
    if ([RbxMem.Rbx]::ReadClass($h,$Game.Players) -ne 'Players') { return $false }
    $lp=[RbxMem.Mem]::U64($h,$Game.Players+[RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))
    if ($lp -eq 0 -or [RbxMem.Rbx]::ReadClass($h,$lp) -ne 'Player') { return $false }
    $Game.LocalPlayer=$lp; $Game.LocalName=[RbxMem.Rbx]::ReadName($h,$lp); return $true
}
function Get-PlayerCount { param($Connection,$Game) $h=$Connection.Handle; $c=0; foreach ($ch in [RbxMem.Rbx]::Children($h,$Game.Players)) { if ([RbxMem.Rbx]::ReadClass($h,$ch) -eq 'Player') { $c++ } }; return $c }

$overlayInitialized=$false; $window=$null; $canvas=$null; $playerEllipses=@{}

function Initialize-Overlay {
    param($Process)
    if ($overlayInitialized) { return }
    try {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop
        $xaml=@"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RobloxOverlay" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" Topmost="True" ShowInTaskbar="False" IsHitTestVisible="False">
    <Canvas Name="OverlayCanvas" />
</Window>
"@
        $r=(New-Object System.Xml.XmlNodeReader ([xml]$xaml))
        $script:window=[Windows.Markup.XamlReader]::Load($r)
        $script:canvas=$window.FindName("OverlayCanvas")
        $rect=New-Object Win32Helper+RECT
        [Win32Helper]::GetWindowRect($Process.MainWindowHandle,[ref]$rect)|Out-Null
        $window.Left=$rect.Left; $window.Top=$rect.Top; $window.Width=$rect.Right-$rect.Left; $window.Height=$rect.Bottom-$rect.Top
        $window.Show()
        $helper=New-Object System.Windows.Interop.WindowInteropHelper($window)
        $hwnd=$helper.Handle
        $ex=[Win32Helper]::GetWindowLong($hwnd,[Win32Helper]::GWL_EXSTYLE)
        [Win32Helper]::SetWindowLong($hwnd,[Win32Helper]::GWL_EXSTYLE,$ex -bor [Win32Helper]::WS_EX_TRANSPARENT -bor [Win32Helper]::WS_EX_LAYERED)
        $script:overlayInitialized=$true
        Write-Host '[+] overlay up (window-space, depth-culled, per-frame pump, click-through)' -ForegroundColor Green
    } catch { Write-Host "[!] overlay init failed: $($_.Exception.Message)" -ForegroundColor Red }
}

function Update-Overlay {
    param($Connection,$Game)
    if (-not $overlayInitialized -or -not $window) { return }
    $rect=New-Object Win32Helper+RECT
    if ([Win32Helper]::GetWindowRect($process.MainWindowHandle,[ref]$rect)) {
        $window.Left=$rect.Left; $window.Top=$rect.Top; $window.Width=$rect.Right-$rect.Left; $window.Height=$rect.Bottom-$rect.Top
    }
    $h=$Connection.Handle
    $veOff=[RbxMem.Rbx]::OffsetOf('VisualEngine.Pointer'); $vmOff=[RbxMem.Rbx]::OffsetOf('VisualEngine.ViewMatrix')
    $vmAddr=0
    if ($veOff -gt 0) { $ve=[RbxMem.Mem]::U64($h,[uint64]$Connection.BaseAddress+$veOff); if ($ve -gt 0) { $vmAddr=$ve+$vmOff } }
    $cam=$Game.Camera
    $active=@{}
    if ($vmAddr -gt 0 -and $cam -gt 0 -and $Game -and $Game.Players -gt 0) {
        foreach ($ch in [RbxMem.Rbx]::Children($h,$Game.Players)) {
            if ([RbxMem.Rbx]::ReadClass($h,$ch) -ne 'Player') { continue }
            $name=[RbxMem.Rbx]::ReadName($h,$ch)
            if ($name -eq $Game.LocalName) { continue }
            $mi=[RbxMem.Mem]::U64($h,$ch+[RbxMem.Rbx]::OffsetOf('Player.ModelInstance'))
            if ($mi -eq 0) { continue }
            $rp=[RbxMem.Rbx]::GetRootPosition($h,$mi)
            if ($null -eq $rp) { continue }
            $sp=[RbxMem.Rbx]::WorldToScreen($h,$vmAddr,$cam,$rp,[int]$window.Width,[int]$window.Height)
            if ($null -ne $sp) { $active[$name]=$sp }
        }
    }
    foreach ($n in @($script:playerEllipses.Keys)) { if (-not $active.ContainsKey($n)) { $null=$canvas.Children.Remove($script:playerEllipses[$n]); $null=$script:playerEllipses.Remove($n) } }
    foreach ($n in $active.Keys) {
        $p=$active[$n]; $x=$p[0]-5; $y=$p[1]-5
        if ($script:playerEllipses.ContainsKey($n)) {
            $e=$script:playerEllipses[$n]
            [System.Windows.Controls.Canvas]::SetLeft($e,$x); [System.Windows.Controls.Canvas]::SetTop($e,$y)
        } else {
            $e=New-Object System.Windows.Shapes.Ellipse
            $e.Width=10; $e.Height=10; $e.Fill=[System.Windows.Media.Brushes]::White
            $e.Stroke=[System.Windows.Media.Brushes]::Black; $e.StrokeThickness=2
            [System.Windows.Controls.Canvas]::SetLeft($e,$x); [System.Windows.Controls.Canvas]::SetTop($e,$y)
            $null=$canvas.Children.Add($e); $script:playerEllipses[$n]=$e
        }
    }
    $canvas.InvalidateVisual()
}

$connection=$null; $game=$null; $gameAnnounced=$false; $lastSample=$null; $lastConsole=[datetime]::MinValue; $started=Get-Date
Write-Log ("[*] watching {0}" -f $ProcessName) 'Cyan'

while ($true) {
    if ($Seconds -gt 0 -and ((Get-Date)-$started).TotalSeconds -ge $Seconds) { break }
    $now=Get-Date
    $process=Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
    if (-not $process) { $process=Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if (-not $process) {
        if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle); $connection=$null; $game=$null; $gameAnnounced=$false }
        Start-Sleep -Milliseconds ([Math]::Max(250,$IntervalMs)); continue
    }
    try {
        if (-not $connection -or $connection.Pid -ne $process.Id) {
            if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
            $connection=$null; $game=$null; $gameAnnounced=$false
            $connection=Connect-Roblox -Process $process
            if (-not $NoOverlay) { Initialize-Overlay -Process $process }
        }
        if (-not (Test-Game -Connection $connection -Game $game)) { $game=Resolve-Game -Connection $connection; $gameAnnounced=$false }
        if ($game) {
            if (-not $gameAnnounced) { Write-Host ("[+] in game as {0} (place {1})" -f $game.LocalName,$game.PlaceId) -ForegroundColor Green; $gameAnnounced=$true }
            $playerCount=Get-PlayerCount -Connection $connection -Game $game
        }
    } catch {
        Write-Host ("[!] {0}" -f $_.Exception.Message) -ForegroundColor Red
        if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
        $connection=$null; $game=$null; $gameAnnounced=$false
    }

    if (-not $NoOverlay -and $connection -and $game -and $overlayInitialized) {
        try { Update-Overlay -Connection $connection -Game $game } catch { }
    }

    if ($overlayInitialized -and $window) {
        try { $window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Render) } catch { }
    }

    try {
        if (($now-$lastConsole).TotalMilliseconds -ge $IntervalMs) {
            $cpu=($process|Measure-Object -Property CPU -Sum).Sum
            if ($null -ne $lastSample -and $lastSample.Pid -eq $process.Id) {
                $el=($now-$lastSample.Time).TotalSeconds
                if ($el -gt 0) {
                    $pc=($cpu-$lastSample.Cpu)/$el*100/[Environment]::ProcessorCount
                    $pt= if ($null -ne $playerCount) { [string]$playerCount } else { '-' }
                    Write-Host ("{0:HH:mm:ss}   CPU {1,6:N1}%   |   players: {2}" -f $now,$pc,$pt)
                }
            }
            $lastSample=[pscustomobject]@{ Cpu=$cpu; Time=$now; Pid=$process.Id }
            $lastConsole=$now
        }
    } catch { }

    Start-Sleep -Milliseconds 1
}
if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
if ($window) { $window.Close() }
Write-Log ("[*] stopped after {0:N0}s" -f ((Get-Date)-$started).TotalSeconds) 'Cyan'
