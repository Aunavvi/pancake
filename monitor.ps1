<#
    monitor.ps1 - Roblox monitor with active Entity Overlay (ESP).
    Uses offsets from imtheo.lol exclusively.
    Features: Camera-based W2S (no ViewMatrix dependency), uncapped FPS, click-through.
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

function Write-Log {
    param([string]$Text, [string]$Colour = 'Gray')
    Write-Host $Text -ForegroundColor $Colour
}

function Hold-Open {
    param([string]$Title, [string]$Details = '', [string]$Colour = 'Red')
    Write-Host ''
    Write-Host '==================================================================' -ForegroundColor $Colour
    Write-Host $Title -ForegroundColor $Colour
    Write-Host '==================================================================' -ForegroundColor $Colour
    if ($Details) { Write-Host $Details }
    Write-Host ''
    Write-Host 'Window will stay open for 15 seconds...' -ForegroundColor Yellow
    Start-Sleep -Seconds 15
    if (-not [Console]::IsInputRedirected) {
        try { [void](Read-Host 'Press Enter to close') } catch { }
    }
}

trap {
    Write-Host ''
    Write-Host '==================================================================' -ForegroundColor Red
    Write-Host '[!] FATAL ERROR' -ForegroundColor Red
    Write-Host '==================================================================' -ForegroundColor Red
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host ''
    Write-Host "Stack Trace:" -ForegroundColor Yellow
    Write-Host $_.ScriptStackTrace -ForegroundColor Yellow
    Write-Host ''
    Write-Host 'Window will stay open for 15 seconds...' -ForegroundColor Yellow
    Start-Sleep -Seconds 15
    if (-not [Console]::IsInputRedirected) {
        try { [void](Read-Host 'Press Enter to close') } catch { }
    }
    if ($window) { try { $window.Close() } catch { } }
    exit 1
}

if (-not [Environment]::Is64BitProcess) {
    Hold-Open '[!] wrong PowerShell host' 'This must run in 64-bit PowerShell.'
    exit 1
}

function Invoke-Watchdog {
    $exe = (Get-Process -Id $PID).Path
    if (-not $exe) { $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }

    $childArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $PSCommandPath,
        '-Child',
        '-ProcessName', $ProcessName,
        '-IntervalMs', $IntervalMs,
        '-OffsetsUrl', $OffsetsUrl
    )

    Write-Host '[*] starting the monitor as a watched child process.' -ForegroundColor Cyan
    $child = Start-Process -FilePath $exe -ArgumentList $childArgs -NoNewWindow -PassThru

    try { $child.WaitForExit() } catch { }
    $child.Refresh()

    $code = $null
    try { if ($child.HasExited) { $code = $child.ExitCode } } catch { }
    
    Hold-Open "[!] Monitor ended with code: $code" 'The window stays open on purpose.'
}

if (-not $Child -and -not $NoWatchdog) {
    if ([string]::IsNullOrEmpty($PSCommandPath) -or -not (Test-Path -LiteralPath $PSCommandPath)) {
        Write-Log '[i] started from a pipe, running in-process.' 'DarkYellow'
    } else {
        Invoke-Watchdog
        exit
    }
}

$win32Signature = @"
using System;
using System.Runtime.InteropServices;

public class Win32Helper {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left, Top, Right, Bottom;
    }
    
    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    
    [DllImport("user32.dll")]
    public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    
    [DllImport("user32.dll")]
    public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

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
        private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ReadProcessMemory(IntPtr hProcess, IntPtr lpBaseAddress, [Out] byte[] lpBuffer, IntPtr nSize, out IntPtr lpNumberOfBytesRead);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr hObject);

        public static IntPtr Open(int pid)
        {
            return OpenProcess(PROCESS_VM_READ | PROCESS_QUERY_INFORMATION, false, pid);
        }

        public static ulong U64(IntPtr handle, ulong address)
        {
            byte[] buffer = new byte[8];
            IntPtr bytesRead;
            if (!ReadProcessMemory(handle, (IntPtr)(long)address, buffer, (IntPtr)8, out bytesRead)) return 0;
            return BitConverter.ToUInt64(buffer, 0);
        }

        public static byte[] Bytes(IntPtr handle, ulong address, int length)
        {
            if (length <= 0 || length > 0x100000) return null;
            byte[] buffer = new byte[length];
            IntPtr bytesRead;
            if (!ReadProcessMemory(handle, (IntPtr)(long)address, buffer, (IntPtr)length, out bytesRead)) return null;
            return buffer;
        }

        public static string ReadStdString(IntPtr handle, ulong address, ulong lengthOffset)
        {
            if (address == 0) return null;
            byte[] lenBuf = new byte[4];
            IntPtr bytesRead;
            if (!ReadProcessMemory(handle, (IntPtr)(long)(address + lengthOffset), lenBuf, (IntPtr)4, out bytesRead)) return null;
            int length = BitConverter.ToInt32(lenBuf, 0);
            if (length < 0 || length > 4096) return null;
            
            ulong bufferAddress = address;
            if (length >= 16)
            {
                byte[] ptrBuf = new byte[8];
                if (!ReadProcessMemory(handle, (IntPtr)(long)address, ptrBuf, (IntPtr)8, out bytesRead)) return null;
                bufferAddress = BitConverter.ToUInt64(ptrBuf, 0);
            }
            
            byte[] strBuf = new byte[length];
            if (!ReadProcessMemory(handle, (IntPtr)(long)bufferAddress, strBuf, (IntPtr)length, out bytesRead)) return null;
            return Encoding.UTF8.GetString(strBuf);
        }
    }

    public static class Rbx
    {
        public static Dictionary<string, ulong> Offsets = new Dictionary<string, ulong>(StringComparer.OrdinalIgnoreCase);
        public static ulong StringLengthOffset = 0x10;

        public static ulong OffsetOf(string key) {
            ulong value;
            return Offsets.TryGetValue(key, out value) ? value : 0;
        }

        public static bool HasOffset(string key) { 
            return Offsets.ContainsKey(key); 
        }

        public static string ReadName(IntPtr handle, ulong instance)
        {
            if (instance == 0) return null;
            ulong holderOffset = OffsetOf("Instance.NameContainer");
            if (holderOffset != 0)
            {
                ulong holder = Mem.U64(handle, instance + holderOffset);
                if (holder != 0)
                {
                    string held = Mem.ReadStdString(handle, holder + OffsetOf("Instance.Name"), StringLengthOffset);
                    if (!string.IsNullOrEmpty(held)) return held;
                }
            }
            return null;
        }

        public static string ReadClass(IntPtr handle, ulong instance)
        {
            if (instance == 0) return null;
            ulong descriptor = Mem.U64(handle, instance + OffsetOf("Instance.ClassDescriptor"));
            if (descriptor == 0) return null;
            ulong classPointer = Mem.U64(handle, descriptor + OffsetOf("Instance.ClassName"));
            if (classPointer == 0) return null;
            return Mem.ReadStdString(handle, classPointer, StringLengthOffset);
        }

        public static List<ulong> Children(IntPtr handle, ulong instance)
        {
            List<ulong> children = new List<ulong>();
            if (instance == 0) return children;
            ulong container = Mem.U64(handle, instance + OffsetOf("Instance.ChildrenStart"));
            if (container == 0) return children;
            ulong begin = Mem.U64(handle, container);
            ulong end = Mem.U64(handle, container + OffsetOf("Instance.ChildrenEnd"));
            if (begin == 0 || end == 0 || end <= begin) return children;
            ulong count = (end - begin) / 0x10;
            if (count > 10000) return children;
            for (ulong i = 0; i < count; i++)
            {
                ulong child = Mem.U64(handle, begin + i * 0x10);
                if (child != 0) children.Add(child);
            }
            return children;
        }

        public static ulong FindChildByClass(IntPtr handle, ulong instance, string className)
        {
            foreach (ulong child in Children(handle, instance))
            {
                if (string.Equals(ReadClass(handle, child), className, StringComparison.Ordinal))
                    return child;
            }
            return 0;
        }

        public static ulong FindChild(IntPtr handle, ulong instance, string name)
        {
            foreach (ulong child in Children(handle, instance))
            {
                if (string.Equals(ReadName(handle, child), name, StringComparison.Ordinal))
                    return child;
            }
            return 0;
        }

        public static float[] GetRootPosition(IntPtr handle, ulong modelInstance)
        {
            if (modelInstance == 0) return null;
            ulong rootPart = FindChild(handle, modelInstance, "HumanoidRootPart");
            if (rootPart == 0) return null;

            ulong primitive = Mem.U64(handle, rootPart + OffsetOf("BasePart.Primitive"));
            if (primitive == 0) return null;

            byte[] posBytes = Mem.Bytes(handle, primitive + OffsetOf("Primitive.Position"), 12);
            if (posBytes == null) return null;

            float[] pos = new float[3];
            pos[0] = BitConverter.ToSingle(posBytes, 0);
            pos[1] = BitConverter.ToSingle(posBytes, 4);
            pos[2] = BitConverter.ToSingle(posBytes, 8);
            
            if (pos[0] == 0f && pos[1] == 0f && pos[2] == 0f) return null;
            
            return pos;
        }

        // Build view-projection matrix from Camera position and rotation
        public static float[] WorldToScreen(IntPtr handle, ulong cameraAddr, float[] worldPos, int screenWidth, int screenHeight)
        {
            // Read Camera Position (Vector3: 12 bytes)
            byte[] posBytes = Mem.Bytes(handle, cameraAddr + OffsetOf("Camera.Position"), 12);
            if (posBytes == null) return null;
            float camX = BitConverter.ToSingle(posBytes, 0);
            float camY = BitConverter.ToSingle(posBytes, 4);
            float camZ = BitConverter.ToSingle(posBytes, 8);
            
            // Read Camera Rotation (Vector3: 12 bytes) - Euler angles in degrees
            byte[] rotBytes = Mem.Bytes(handle, cameraAddr + OffsetOf("Camera.Rotation"), 12);
            if (rotBytes == null) return null;
            float pitch = BitConverter.ToSingle(rotBytes, 0) * (float)Math.PI / 180f;
            float yaw = BitConverter.ToSingle(rotBytes, 4) * (float)Math.PI / 180f;
            float roll = BitConverter.ToSingle(rotBytes, 8) * (float)Math.PI / 180f;
            
            // Read Viewport Size (Vector2: 8 bytes)
            byte[] vpBytes = Mem.Bytes(handle, cameraAddr + OffsetOf("Camera.ViewportSize"), 8);
            if (vpBytes == null) return null;
            float vpX = BitConverter.ToSingle(vpBytes, 0);
            float vpY = BitConverter.ToSingle(vpBytes, 4);
            
            if (vpX <= 10f || vpY <= 10f) return null;
            
            // Calculate FOV from viewport aspect ratio (Roblox uses ~70 default FOV)
            float fov = 70f * (float)Math.PI / 180f;
            float aspect = vpX / vpY;
            
            // Transform world position to camera space
            float dx = worldPos[0] - camX;
            float dy = worldPos[1] - camY;
            float dz = worldPos[2] - camZ;
            
            // Apply camera rotation (inverse transform)
            float cosPitch = (float)Math.Cos(pitch);
            float sinPitch = (float)Math.Sin(pitch);
            float cosYaw = (float)Math.Cos(yaw);
            float sinYaw = (float)Math.Sin(yaw);
            
            // Rotate around Y axis (yaw)
            float x1 = dx * cosYaw - dz * sinYaw;
            float z1 = dx * sinYaw + dz * cosYaw;
            
            // Rotate around X axis (pitch)
            float y2 = dy * cosPitch - z1 * sinPitch;
            float z2 = dy * sinPitch + z1 * cosPitch;
            
            // Check if behind camera
            if (z2 <= 0.1f) return null;
            
            // Project to screen
            float tanFov = (float)Math.Tan(fov / 2f);
            float screenX = (vpX / 2f) + (x1 / (z2 * tanFov * aspect)) * (vpX / 2f);
            float screenY = (vpY / 2f) - (y2 / (z2 * tanFov)) * (vpY / 2f);
            
            // Validate screen bounds
            if (screenX >= -100 && screenX <= vpX + 100 && screenY >= -100 && screenY <= vpY + 100)
            {
                return new float[] { screenX, screenY };
            }
            
            return null;
        }
    }
}
'@

try {
    if (-not ([System.Management.Automation.PSTypeName]'RbxMem.Mem').Type) {
        Add-Type -TypeDefinition $engineSource -Language CSharp -ErrorAction Stop
    }
    Write-Host '[+] Memory engine loaded' -ForegroundColor Green
} catch {
    Write-Host "[!] Failed to load memory engine: $($_.Exception.Message)" -ForegroundColor Red
    throw
}

function ConvertTo-OffsetValue {
    param([string]$Text)
    $trimmed = $Text.Trim()
    if ($trimmed -match '^0[xX]([0-9A-Fa-f]+)$') { return [Convert]::ToUInt64($Matches[1], 16) }
    return [Convert]::ToUInt64($trimmed, 10)
}

function Get-OffsetTable {
    param([string]$Text)
    $table = @{}
    $stack = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($Text -split "\r?\n")) {
        if ($line -match '^\s*namespace\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{?\s*$') { $stack.Add($Matches[1]); continue }
        if ($line -match '^\s*\}') { if ($stack.Count -gt 0) { $stack.RemoveAt($stack.Count - 1) }; continue }
        if ($line -match '(?:inline\s+)?(?:static\s+)?(?:constexpr\s+)?(?:std::)?u?int(?:ptr|64)_t\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(0[xX][0-9A-Fa-f]+|\d+)\s*;') {
            $parts = @($stack) + $Matches[1]
            if ($parts.Count -gt 1 -and $parts[0] -eq 'Offsets') { $parts = $parts[1..($parts.Count - 1)] }
            $table[($parts -join '.')] = ConvertTo-OffsetValue -Text $Matches[2]
        }
    }
    return $table
}

function Set-Offsets {
    param([System.Collections.IDictionary]$Table)
    $offsets = [RbxMem.Rbx]::Offsets
    $offsets.Clear()
    foreach ($key in $Table.Keys) { $offsets[$key] = [uint64]$Table[$key] }
}

function Get-MissingOffsets {
    $required = @(
        'FakeDataModel.Pointer', 'FakeDataModel.RealDataModel',
        'Instance.ChildrenStart', 'Instance.ChildrenEnd',
        'Instance.ClassDescriptor', 'Instance.ClassName',
        'Instance.NameContainer', 'Misc.StringLength', 'Player.LocalPlayer'
    )
    if (-not $NoOverlay) {
        $required += @(
            'Player.ModelInstance', 'BasePart.Primitive', 'Primitive.Position',
            'Workspace.CurrentCamera', 'Camera.Position', 'Camera.Rotation', 'Camera.ViewportSize'
        )
    }
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($key in $required) { if (-not [RbxMem.Rbx]::HasOffset($key)) { $missing.Add($key) } }
    return $missing
}

$cachedOffsets = $null

function Resolve-Offsets {
    if ($cachedOffsets) { return $cachedOffsets }
    
    try {
        Write-Host "[*] Fetching offsets from $OffsetsUrl..." -ForegroundColor Cyan
        $request = @{ Uri = $OffsetsUrl; TimeoutSec = 15; ErrorAction = 'Stop' }
        if ($PSVersionTable.PSVersion.Major -lt 6) { $request['UseBasicParsing'] = $true }
        $response = Invoke-WebRequest @request
        $text = if ($response -is [string]) { $response } else { [string]$response.Content }
        $table = Get-OffsetTable -Text $text
        
        Write-Host "[+] Loaded $($table.Count) offsets from web" -ForegroundColor Green
        $cachedOffsets = $table
        return $table
    } catch {
        Write-Host "[!] Failed to fetch offsets: $($_.Exception.Message)" -ForegroundColor Red
        throw
    }
}

function Connect-Roblox {
    param($Process)
    $offsets = Resolve-Offsets
    Set-Offsets -Table $offsets
    
    $missing = @(Get-MissingOffsets)
    if ($missing.Count -gt 0) { 
        Write-Host "[!] Missing offsets: $($missing -join ', ')" -ForegroundColor Red
        throw "Missing offsets" 
    }
    
    $handle = [RbxMem.Mem]::Open($Process.Id)
    if ($handle -eq [IntPtr]::Zero) { throw "OpenProcess failed" }
    
    $base = [uint64]$Process.MainModule.BaseAddress.ToInt64()
    
    Write-Host ("[+] Attached to PID {0} | Base: 0x{1:X}" -f $Process.Id, $base) -ForegroundColor Green
    return [pscustomobject]@{ Handle = $handle; Pid = $Process.Id; BaseAddress = $base }
}

function Resolve-Game {
    param($Connection)
    $handle = $Connection.Handle
    
    $fakePointerOffset = [RbxMem.Rbx]::OffsetOf('FakeDataModel.Pointer')
    $realDataModelOffset = [RbxMem.Rbx]::OffsetOf('FakeDataModel.RealDataModel')
    
    $fakeDataModel = [RbxMem.Mem]::U64($handle, [uint64]$Connection.BaseAddress + $fakePointerOffset)
    if ($fakeDataModel -eq 0) { return $null }
    
    $dataModel = [RbxMem.Mem]::U64($handle, $fakeDataModel + $realDataModelOffset)
    if ($dataModel -eq 0) { return $null }
    
    if ([RbxMem.Rbx]::ReadClass($handle, $dataModel) -ne 'DataModel') { return $null }
    
    $workspace = [RbxMem.Rbx]::FindChildByClass($handle, $dataModel, 'Workspace')
    if ($workspace -eq 0) { return $null }
    
    $camera = [RbxMem.Mem]::U64($handle, $workspace + [RbxMem.Rbx]::OffsetOf('Workspace.CurrentCamera'))
    
    $players = [RbxMem.Rbx]::FindChildByClass($handle, $dataModel, 'Players')
    if ($players -eq 0) { return $null }
    
    $localPlayer = [RbxMem.Mem]::U64($handle, $players + [RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))
    $placeId = [RbxMem.Mem]::U64($handle, $dataModel + [RbxMem.Rbx]::OffsetOf('DataModel.PlaceId'))
    
    return [pscustomobject]@{
        DataModel   = $dataModel
        Players     = $players
        Camera      = $camera
        LocalPlayer = $localPlayer
        LocalName   = $(if ($localPlayer -ne 0) { [RbxMem.Rbx]::ReadName($handle, $localPlayer) } else { $null })
        PlaceId     = $placeId
    }
}

function Test-Game {
    param($Connection, $Game)
    if (-not $Game -or $Game.Players -eq 0) { return $false }
    $handle = $Connection.Handle
    if ([RbxMem.Rbx]::ReadClass($handle, $Game.Players) -ne 'Players') { return $false }
    
    $localPlayer = [RbxMem.Mem]::U64($handle, $Game.Players + [RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))
    if ($localPlayer -eq 0 -or [RbxMem.Rbx]::ReadClass($handle, $localPlayer) -ne 'Player') { return $false }
    
    $Game.LocalPlayer = $localPlayer
    $Game.LocalName = [RbxMem.Rbx]::ReadName($handle, $localPlayer)
    return $true
}

function Get-PlayerCount {
    param($Connection, $Game)
    $handle = $Connection.Handle
    $count = 0
    foreach ($child in [RbxMem.Rbx]::Children($handle, $Game.Players)) {
        if ([RbxMem.Rbx]::ReadClass($handle, $child) -eq 'Player') { $count++ }
    }
    return $count
}

$overlayInitialized = $false
$window = $null
$canvas = $null
$playerEllipses = @{}

function Initialize-Overlay {
    param($Process)
    if ($overlayInitialized) { return }
    try {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop
        $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RobloxOverlay" WindowStyle="None" AllowsTransparency="True" 
        Background="Transparent" Topmost="True" ShowInTaskbar="False" IsHitTestVisible="False">
    <Canvas Name="OverlayCanvas" />
</Window>
"@
        $reader = (New-Object System.Xml.XmlNodeReader ([xml]$xaml))
        $script:window = [Windows.Markup.XamlReader]::Load($reader)
        $script:canvas = $window.FindName("OverlayCanvas")
        
        $rect = New-Object Win32Helper+RECT
        [Win32Helper]::GetWindowRect($Process.MainWindowHandle, [ref]$rect) | Out-Null
        $window.Left = $rect.Left
        $window.Top = $rect.Top
        $window.Width = $rect.Right - $rect.Left
        $window.Height = $rect.Bottom - $rect.Top
        
        $window.Show()
        
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($window)
        $hwnd = $helper.Handle
        $exStyle = [Win32Helper]::GetWindowLong($hwnd, [Win32Helper]::GWL_EXSTYLE)
        [Win32Helper]::SetWindowLong($hwnd, [Win32Helper]::GWL_EXSTYLE, $exStyle -bor [Win32Helper]::WS_EX_TRANSPARENT -bor [Win32Helper]::WS_EX_LAYERED)
        
        $script:overlayInitialized = $true
        Write-Host '[+] Overlay initialized (Camera-based W2S, Uncapped FPS, 100% Click-Through)' -ForegroundColor Green
    } catch {
        Write-Host "[!] Failed to initialize overlay: $($_.Exception.Message)" -ForegroundColor Red
    }
}

function Update-Overlay {
    param($Connection, $Game)
    if (-not $overlayInitialized -or -not $window) { return }
    
    $rect = New-Object Win32Helper+RECT
    if ([Win32Helper]::GetWindowRect($process.MainWindowHandle, [ref]$rect)) {
        $window.Left = $rect.Left
        $window.Top = $rect.Top
        $window.Width = $rect.Right - $rect.Left
        $window.Height = $rect.Bottom - $rect.Top
    }

    $handle = $Connection.Handle
    $activePlayers = @{}
    
    if ($Game -and $Game.Camera -gt 0 -and $Game.Players -gt 0) {
        foreach ($child in [RbxMem.Rbx]::Children($handle, $Game.Players)) {
            if ([RbxMem.Rbx]::ReadClass($handle, $child) -eq 'Player') {
                $name = [RbxMem.Rbx]::ReadName($handle, $child)
                
                if ($name -eq $Game.LocalName) { continue }
                
                $modelInstance = [RbxMem.Mem]::U64($handle, $child + [RbxMem.Rbx]::OffsetOf('Player.ModelInstance'))
                if ($modelInstance -eq 0) { continue }
                
                $rootPos = [RbxMem.Rbx]::GetRootPosition($handle, $modelInstance)
                if ($null -eq $rootPos) { continue }
                
                $screenPos = [RbxMem.Rbx]::WorldToScreen($handle, $Game.Camera, $rootPos, $window.Width, $window.Height)
                
                if ($null -ne $screenPos) {
                    $activePlayers[$name] = $screenPos
                }
            }
        }
    }
    
    foreach ($name in @($script:playerEllipses.Keys)) {
        if (-not $activePlayers.ContainsKey($name)) {
            $null = $canvas.Children.Remove($script:playerEllipses[$name])
            $null = $script:playerEllipses.Remove($name)
        }
    }
    
    foreach ($name in $activePlayers.Keys) {
        $pos = $activePlayers[$name]
        $x = $pos[0] - 5
        $y = $pos[1] - 5
        
        if ($script:playerEllipses.ContainsKey($name)) {
            $ellipse = $script:playerEllipses[$name]
            [System.Windows.Controls.Canvas]::SetLeft($ellipse, $x)
            [System.Windows.Controls.Canvas]::SetTop($ellipse, $y)
        } else {
            $ellipse = New-Object System.Windows.Shapes.Ellipse
            $ellipse.Width = 10
            $ellipse.Height = 10
            $ellipse.Fill = [System.Windows.Media.Brushes]::White
            $ellipse.Stroke = [System.Windows.Media.Brushes]::Black
            $ellipse.StrokeThickness = 2
            [System.Windows.Controls.Canvas]::SetLeft($ellipse, $x)
            [System.Windows.Controls.Canvas]::SetTop($ellipse, $y)
            $null = $canvas.Children.Add($ellipse)
            $script:playerEllipses[$name] = $ellipse
        }
    }
    
    try {
        $canvas.InvalidateVisual()
        $window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Render)
    } catch { }
}

$connection = $null
$game = $null
$gameAnnounced = $false
$lastSample = $null
$lastConsole = [datetime]::MinValue
$started = Get-Date
$connectFailed = $false

Write-Log ("[*] Watching {0} - Ctrl+C to stop" -f $ProcessName) 'Cyan'

while ($true) {
    if ($Seconds -gt 0 -and ((Get-Date) - $started).TotalSeconds -ge $Seconds) { break }
    $now = Get-Date

    $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
    if (-not $process) { $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -First 1 }

    if (-not $process) {
        if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle); $connection = $null; $game = $null; $gameAnnounced = $false; $connectFailed = $false }
        Start-Sleep -Milliseconds ([Math]::Max(250, $IntervalMs))
        continue
    }

    try {
        if (-not $connection -or $connection.Pid -ne $process.Id) {
            if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
            $connection = $null; $game = $null; $gameAnnounced = $false
            
            if (-not $connectFailed) {
                $connection = Connect-Roblox -Process $process
                if (-not $NoOverlay) { Initialize-Overlay -Process $process }
            } else {
                Start-Sleep -Seconds 2
                $connection = Connect-Roblox -Process $process
                if (-not $NoOverlay) { Initialize-Overlay -Process $process }
                $connectFailed = $false
            }
        }

        if (-not (Test-Game -Connection $connection -Game $game)) {
            $game = Resolve-Game -Connection $connection
            $gameAnnounced = $false
        }

        if ($game) {
            if (-not $gameAnnounced) {
                Write-Host ("[+] in game as {0} (place {1})" -f $game.LocalName, $game.PlaceId) -ForegroundColor Green
                $gameAnnounced = $true
            }
            $playerCount = Get-PlayerCount -Connection $connection -Game $game
        }
    } catch {
        Write-Host ("[!] {0}" -f $_.Exception.Message) -ForegroundColor Red
        if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
        $connection = $null; $game = $null; $gameAnnounced = $false
        $connectFailed = $true
    }

    if (-not $NoOverlay -and $connection -and $game -and $overlayInitialized) {
        try { 
            Update-Overlay -Connection $connection -Game $game 
        } catch { }
    }

    try {
        if (($now - $lastConsole).TotalMilliseconds -ge $IntervalMs) {
            $cpu = ($process | Measure-Object -Property CPU -Sum).Sum
            if ($null -ne $lastSample -and $lastSample.Pid -eq $process.Id) {
                $elapsed = ($now - $lastSample.Time).TotalSeconds
                if ($elapsed -gt 0) {
                    $percent = ($cpu - $lastSample.Cpu) / $elapsed * 100 / [Environment]::ProcessorCount
                    $playersText = if ($null -ne $playerCount) { [string]$playerCount } else { '-' }
                    Write-Host ("{0:HH:mm:ss}   CPU {1,6:N1}%   |   players: {2}" -f $now, $percent, $playersText)
                }
            }
            $lastSample = [pscustomobject]@{ Cpu = $cpu; Time = $now; Pid = $process.Id }
            $lastConsole = $now
        }
    } catch { }

    Start-Sleep -Milliseconds 1
}

if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
if ($window) { $window.Close() }
Write-Log ("[*] stopped after {0:N0}s" -f ((Get-Date) - $started).TotalSeconds) 'Cyan'
