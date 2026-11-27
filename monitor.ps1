<#
    monitor.ps1 - Roblox CPU meter, live player counter and character overlay.

    Console, every sample line:
        16:31:02   CPU   3.4%   |   players: 18   |   esp: 17

    On screen: a click-through marker is drawn on every other player's character, with their
    name directly below it (and their world position under the name).

    Rules it follows:
      * Only living characters are drawn: Humanoid.Health must be > 0. A dead character (or a
        corpse still lying in the workspace) is hidden immediately.
      * Death and respawn both change the character model pointer, so the cache re-resolves the
        new Humanoid / HumanoidRootPart on respawn and the name is drawn again under the new body.

    How it works (same method as Roblox's own external monitoring tool):
      * No administrator, no SeDebugPrivilege, no injection. The client runs in your own security
        context at the same integrity level, so its DACL grants VM read/write. Do NOT run this
        elevated - an elevated token is filtered and the target may then deny it.
      * Module base from a Toolhelp32 module snapshot, with a PEB -> Ldr fallback.
      * Data: base + FakeDataModel.Pointer -> FakeDataModel.RealDataModel -> DataModel ->
        Players -> Player.ModelInstance -> HumanoidRootPart -> BasePart.Primitive ->
        Primitive.Position. Screen space comes from VisualEngine.ViewMatrix with the same
        clip-space math as the reference tool (WorldToViewport).
      * The overlay is a layered, transparent, click-through WinForms window that follows the
        client rectangle. It never takes focus and is hidden while Roblox is not the foreground
        application.

    Requirements: 64-bit Windows PowerShell (5.1 recommended - it is STA, which is what WinForms
    wants). Offsets are fetched from https://offsets.imtheo.lol/offsets.hpp, cached in %TEMP%,
    compared against the installed client version, with built-in values as the offline fallback.

    Usage:
        powershell -ep bypass -File .\monitor.ps1
        powershell -ep bypass -File .\monitor.ps1 -IntervalMs 1000
        powershell -ep bypass -File .\monitor.ps1 -NoEsp          # console only
        powershell -ep bypass -File .\monitor.ps1 -Seconds 30     # stop after 30 s
#>

[CmdletBinding()]
param(
    [string]$ProcessName = 'RobloxPlayerBeta',
    [int]$IntervalMs = 500,
    [string]$OffsetsUrl = 'https://offsets.imtheo.lol/offsets.hpp',
    [Switch]$NoEsp,
    [int]$Seconds = 0,
    [Switch]$Trace
)

$ErrorActionPreference = 'Stop'

$logPath = Join-Path ([System.IO.Path]::GetTempPath()) 'rbxmonitor.log'

function Write-Log {
    param([string]$Text, [string]$Colour = 'Gray')

    Write-Host $Text -ForegroundColor $Colour
    try { Add-Content -LiteralPath $logPath -Value ("{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $Text) -ErrorAction Stop } catch { }
}

$tracePath = Join-Path ([System.IO.Path]::GetTempPath()) 'rbxmonitor-trace.txt'

# Opt-in phase heartbeat: with -Trace, every loop stage is stamped to a file, so if the
# process ever disappears the last line says exactly which stage it was in.
function Trace-Phase {
    param([string]$Phase)

    if (-not $Trace) { return }
    try { [System.IO.File]::AppendAllText($tracePath, ("{0:HH:mm:ss.fff}  {1}{2}" -f (Get-Date), $Phase, [Environment]::NewLine)) } catch { }
}

# Whatever would otherwise kill the host silently gets printed, logged, and left on screen.
trap {
    $detail = ("[!] FATAL {0}`n{1}" -f $_.Exception.Message, $_.ScriptStackTrace)
    try { Add-Content -LiteralPath $logPath -Value $detail -ErrorAction Stop } catch { }
    Write-Host $detail -ForegroundColor Red
    Write-Host ("    log: {0}" -f $logPath) -ForegroundColor Yellow
    if (-not [Console]::IsInputRedirected) { [void](Read-Host 'Press Enter to close') }
    exit 1
}

if (-not [Environment]::Is64BitProcess) {
    Write-Host '[!] This must run in 64-bit PowerShell: a 32-bit host cannot hold Roblox 64-bit addresses.' -ForegroundColor Red
    Write-Host '    Use C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe (never SysWOW64), then run again.' -ForegroundColor Yellow
    if (-not [Console]::IsInputRedirected) { [void](Read-Host 'Press Enter to close') }
    exit 1
}

# =============================================================================================
# 1. Memory engine
# =============================================================================================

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
        public const uint PROCESS_VM_WRITE = 0x0020;
        public const uint PROCESS_VM_OPERATION = 0x0008;
        public const uint PROCESS_QUERY_INFORMATION = 0x0400;
        public const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct MODULEENTRY32W
        {
            public uint dwSize;
            public uint th32ModuleID;
            public uint th32ProcessID;
            public uint GlblcntUsage;
            public uint ProccntUsage;
            public IntPtr modBaseAddr;
            public uint modBaseSize;
            public IntPtr hModule;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
            public string szModule;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string szExePath;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_BASIC_INFORMATION
        {
            public IntPtr Reserved1;
            public IntPtr PebBaseAddress;
            public IntPtr Reserved2_0;
            public IntPtr Reserved2_1;
            public IntPtr UniqueProcessId;
            public IntPtr Reserved3;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ReadProcessMemory(IntPtr hProcess, IntPtr lpBaseAddress, [Out] byte[] lpBuffer, IntPtr nSize, out IntPtr lpNumberOfBytesRead);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr hObject);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, int th32ProcessID);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool Module32FirstW(IntPtr hSnapshot, ref MODULEENTRY32W lpme);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool Module32NextW(IntPtr hSnapshot, ref MODULEENTRY32W lpme);

        [DllImport("ntdll.dll")]
        private static extern int NtQueryInformationProcess(IntPtr hProcess, int infoClass, ref PROCESS_BASIC_INFORMATION pbi, int cb, out int cbReturned);

        // Smallest access mask that is granted, tried from most useful to least.
        public static IntPtr Open(int pid, out uint granted, out int error)
        {
            uint[] masks = new uint[]
            {
                PROCESS_VM_READ | PROCESS_VM_WRITE | PROCESS_VM_OPERATION | PROCESS_QUERY_INFORMATION,
                PROCESS_VM_READ | PROCESS_VM_WRITE | PROCESS_VM_OPERATION | PROCESS_QUERY_LIMITED_INFORMATION,
                PROCESS_VM_READ | PROCESS_QUERY_INFORMATION,
                PROCESS_VM_READ | PROCESS_QUERY_LIMITED_INFORMATION,
                PROCESS_VM_READ
            };

            error = 0;
            for (int i = 0; i < masks.Length; i++)
            {
                IntPtr handle = OpenProcess(masks[i], false, pid);
                if (handle != IntPtr.Zero)
                {
                    granted = masks[i];
                    return handle;
                }
                error = Marshal.GetLastWin32Error();
            }

            granted = 0;
            return IntPtr.Zero;
        }

        public static bool Read(IntPtr handle, ulong address, byte[] buffer)
        {
            if (handle == IntPtr.Zero || address == 0 || buffer == null || buffer.Length == 0) return false;

            IntPtr bytesRead;
            if (!ReadProcessMemory(handle, (IntPtr)(long)address, buffer, (IntPtr)buffer.Length, out bytesRead)) return false;
            return bytesRead.ToInt64() == buffer.Length;
        }

        public static byte[] Bytes(IntPtr handle, ulong address, int length)
        {
            if (length <= 0 || length > 0x100000) return null;

            byte[] buffer = new byte[length];
            if (!Read(handle, address, buffer)) return null;
            return buffer;
        }

        public static ulong U64(IntPtr handle, ulong address)
        {
            byte[] buffer = new byte[8];
            if (!Read(handle, address, buffer)) return 0;
            return BitConverter.ToUInt64(buffer, 0);
        }

        public static uint U32(IntPtr handle, ulong address)
        {
            byte[] buffer = new byte[4];
            if (!Read(handle, address, buffer)) return 0;
            return BitConverter.ToUInt32(buffer, 0);
        }

        public static int I32(IntPtr handle, ulong address)
        {
            byte[] buffer = new byte[4];
            if (!Read(handle, address, buffer)) return 0;
            return BitConverter.ToInt32(buffer, 0);
        }

        public static float F32(IntPtr handle, ulong address)
        {
            byte[] buffer = new byte[4];
            if (!Read(handle, address, buffer)) return 0.0f;
            return BitConverter.ToSingle(buffer, 0);
        }

        // Raw null-terminated string.
        public static string ReadCString(IntPtr handle, ulong address, int maxLength)
        {
            if (maxLength <= 0) maxLength = 256;
            byte[] raw = Bytes(handle, address, maxLength);
            if (raw == null) return null;

            int end = Array.IndexOf(raw, (byte)0);
            if (end < 0) end = raw.Length;
            if (end == 0) return "";
            return Encoding.UTF8.GetString(raw, 0, end);
        }

        // MSVC std::string object: length at +lengthOffset, short strings inline at +0,
        // longer ones behind a heap pointer at +0.
        public static string ReadStdString(IntPtr handle, ulong address, ulong lengthOffset)
        {
            if (address == 0) return null;

            int length = I32(handle, address + lengthOffset);
            if (length < 0 || length > 4096) return null;

            ulong bufferAddress = address;
            if (length >= 16)
            {
                bufferAddress = U64(handle, address);
                if (bufferAddress == 0) return null;
            }

            if (length == 0) return "";
            return ReadCString(handle, bufferAddress, length);
        }

        public static ulong ModuleBase(int pid, string moduleName)
        {
            IntPtr snapshot = CreateToolhelp32Snapshot(0x00000008 | 0x00000010, pid);
            if (snapshot == IntPtr.Zero || snapshot == (IntPtr)(-1)) return 0;

            try
            {
                MODULEENTRY32W entry = new MODULEENTRY32W();
                entry.dwSize = (uint)Marshal.SizeOf(typeof(MODULEENTRY32W));

                if (!Module32FirstW(snapshot, ref entry)) return 0;
                do
                {
                    if (string.Equals(entry.szModule, moduleName, StringComparison.OrdinalIgnoreCase))
                        return (ulong)entry.modBaseAddr.ToInt64();
                }
                while (Module32NextW(snapshot, ref entry));

                return 0;
            }
            finally
            {
                CloseHandle(snapshot);
            }
        }

        // Fallback: PEB -> Ldr -> InLoadOrderModuleList. Needs only VM_READ.
        public static ulong ModuleBasePeb(IntPtr handle, string moduleName)
        {
            if (handle == IntPtr.Zero) return 0;

            PROCESS_BASIC_INFORMATION pbi = new PROCESS_BASIC_INFORMATION();
            int returned;
            int status = NtQueryInformationProcess(handle, 0, ref pbi, Marshal.SizeOf(typeof(PROCESS_BASIC_INFORMATION)), out returned);
            if (status != 0 || pbi.PebBaseAddress == IntPtr.Zero) return 0;

            ulong peb = (ulong)pbi.PebBaseAddress.ToInt64();
            ulong ldr = U64(handle, peb + 0x18);
            if (ldr == 0) return 0;

            ulong listHead = ldr + 0x10;
            ulong entry = U64(handle, listHead);

            for (int i = 0; i < 512 && entry != 0 && entry != listHead; i++)
            {
                ulong dllBase = U64(handle, entry + 0x30);
                ushort nameLength = (ushort)(U32(handle, entry + 0x58) & 0xFFFF);
                ulong nameBuffer = U64(handle, entry + 0x60);

                if (nameLength > 0 && nameLength < 1024 && nameBuffer != 0)
                {
                    byte[] raw = Bytes(handle, nameBuffer, nameLength);
                    if (raw != null && string.Equals(Encoding.Unicode.GetString(raw), moduleName, StringComparison.OrdinalIgnoreCase))
                        return dllBase;
                }

                entry = U64(handle, entry);
            }

            return 0;
        }
    }

    public static class Rbx
    {
        // Keys are "Namespace.Name" exactly as they appear in offsets.hpp.
        public static Dictionary<string, ulong> Offsets = new Dictionary<string, ulong>(StringComparer.OrdinalIgnoreCase);
        public static ulong StringLengthOffset = 0x10;

        public static ulong OffsetOf(string key)
        {
            ulong value;
            if (Offsets.TryGetValue(key, out value)) return value;
            return 0;
        }

        // Offset 0 is legal, so presence decides availability.
        public static bool HasOffset(string key)
        {
            return Offsets.ContainsKey(key);
        }

        // instance + Instance.NameContainer points at the name holder; the std::string starts at
        // holder + Instance.Name (0 on current builds). Older dumps point straight at the string
        // object from instance + Instance.Name, which is handled too.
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

            if (holderOffset != 0 || !HasOffset("Instance.Name")) return null;

            ulong namePointer = Mem.U64(handle, instance + OffsetOf("Instance.Name"));
            if (namePointer == 0) return null;
            return Mem.ReadStdString(handle, namePointer, StringLengthOffset);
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

        // instance -> container -> {begin, end}; entries are 16-byte shared_ptrs whose first
        // qword is the child Instance*.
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
            List<ulong> children = Children(handle, instance);
            for (int i = 0; i < children.Count; i++)
            {
                if (string.Equals(ReadClass(handle, children[i]), className, StringComparison.Ordinal))
                    return children[i];
            }
            return 0;
        }

        public static ulong FindChild(IntPtr handle, ulong instance, string name)
        {
            List<ulong> children = Children(handle, instance);
            for (int i = 0; i < children.Count; i++)
            {
                if (string.Equals(ReadName(handle, children[i]), name, StringComparison.Ordinal))
                    return children[i];
            }
            return 0;
        }
    }
}
'@

if (-not ([System.Management.Automation.PSTypeName]'RbxMem.Mem').Type) {
    Add-Type -TypeDefinition $engineSource -Language CSharp -ErrorAction Stop
}

# =============================================================================================
# 2. Overlay (layered, click-through, transparent WinForms window)
# =============================================================================================

$overlaySource = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace RbxOverlay
{
    public class Marker
    {
        public string Name = "";
        public float X;
        public float Y;
        public float Z;
        public float Health;
    }

    public static class Win32
    {
        public struct RECT { public int Left, Top, Right, Bottom; }
        public struct POINT { public int X, Y; }

        [DllImport("user32.dll")]
        public static extern bool GetClientRect(IntPtr hWnd, out RECT rect);

        [DllImport("user32.dll")]
        public static extern bool ClientToScreen(IntPtr hWnd, ref POINT point);

        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        public static extern int GetWindowThreadProcessId(IntPtr hWnd, out int processId);

        // Client area of a window, already translated to screen coordinates.
        public static Rectangle ClientRectangle(IntPtr hWnd)
        {
            RECT rect;
            if (!GetClientRect(hWnd, out rect)) return Rectangle.Empty;

            POINT point = new POINT();
            if (!ClientToScreen(hWnd, ref point)) return Rectangle.Empty;

            int width = rect.Right - rect.Left;
            int height = rect.Bottom - rect.Top;
            if (width <= 0 || height <= 0) return Rectangle.Empty;

            return new Rectangle(point.X, point.Y, width, height);
        }

        public static int ForegroundProcessId()
        {
            IntPtr hwnd = GetForegroundWindow();
            if (hwnd == IntPtr.Zero) return 0;

            int processId;
            GetWindowThreadProcessId(hwnd, out processId);
            return processId;
        }
    }

    public class Overlay : Form
    {
        private const int WS_EX_LAYERED = 0x00080000;
        private const int WS_EX_TRANSPARENT = 0x00000020;
        private const int WS_EX_TOOLWINDOW = 0x00000080;
        private const int WS_EX_NOACTIVATE = 0x08000000;

        private static readonly Color KeyColour = Color.FromArgb(255, 0, 255);

        private readonly Font nameFont = new Font("Segoe UI", 11f, FontStyle.Bold, GraphicsUnit.Point);
        private readonly Font positionFont = new Font("Segoe UI", 8.5f, FontStyle.Regular, GraphicsUnit.Point);
        private readonly Brush dotBrush = new SolidBrush(Color.FromArgb(235, 255, 64, 64));
        private readonly Pen dotPen = new Pen(Color.FromArgb(255, 0, 0, 0), 1.6f);

        public float[] Matrix;
        public Marker[] Markers;

        public Overlay()
        {
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.Manual;
            ShowInTaskbar = false;
            TopMost = true;
            MinimizeBox = false;
            MaximizeBox = false;
            BackColor = KeyColour;
            TransparencyKey = KeyColour;

            SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint, true);
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                cp.ExStyle |= WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
                return cp;
            }
        }

        // Never steal focus from the game.
        protected override bool ShowWithoutActivation
        {
            get { return true; }
        }

        public void SetFrame(float[] matrix, Marker[] markers)
        {
            Matrix = matrix;
            Markers = markers;
        }

        // Set when a paint throws, so a drawing problem can never kill the host process.
        public static string LastError = "";

        protected override void OnPaint(PaintEventArgs e)
        {
            try
            {
            base.OnPaint(e);

            float[] matrix = Matrix;
            Marker[] markers = Markers;
            if (matrix == null || markers == null || matrix.Length < 16) return;

            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;

            float width = ClientSize.Width;
            float height = ClientSize.Height;
            List<RectangleF> used = new List<RectangleF>();

            for (int i = 0; i < markers.Length; i++)
            {
                Marker marker = markers[i];
                if (marker == null) continue;

                float sx, sy;
                if (!Project(matrix, marker, width, height, out sx, out sy)) continue;
                if (sx < -80f || sy < -80f || sx > width + 80f || sy > height + 80f) continue;

                // Marker on the character.
                g.FillEllipse(dotBrush, sx - 4f, sy - 4f, 8f, 8f);
                g.DrawEllipse(dotPen, sx - 4f, sy - 4f, 8f, 8f);

                // Name below the body, pushed down when another label already occupies the spot.
                SizeF nameSize = g.MeasureString(marker.Name, nameFont);
                float nameX = sx - nameSize.Width / 2f;
                float nameY = sy + 10f;

                RectangleF label = new RectangleF(nameX, nameY, nameSize.Width, nameSize.Height + positionFont.Height);
                for (int attempt = 0; attempt < 8; attempt++)
                {
                    bool clash = false;
                    for (int u = 0; u < used.Count; u++)
                    {
                        if (used[u].IntersectsWith(label)) { clash = true; break; }
                    }
                    if (!clash) break;

                    label.Y += label.Height + 2f;
                    nameY = label.Y;
                }
                used.Add(label);

                DrawOutlinedText(g, marker.Name, nameFont, nameX, nameY, Color.White);

                // World position under the name.
                string position = string.Format("{0:0}, {1:0}, {2:0}", marker.X, marker.Y, marker.Z);
                SizeF positionSize = g.MeasureString(position, positionFont);
                DrawOutlinedText(g, position, positionFont, sx - positionSize.Width / 2f, nameY + nameSize.Height - 3f, Color.FromArgb(214, 214, 214));
            }
            }
            catch (Exception ex)
            {
                LastError = ex.GetType().Name + ": " + ex.Message;
            }
        }

        private void DrawOutlinedText(Graphics g, string text, Font font, float x, float y, Color colour)
        {
            using (Brush shadow = new SolidBrush(Color.Black))
            using (Brush fill = new SolidBrush(colour))
            {
                g.DrawString(text, font, shadow, x - 1f, y);
                g.DrawString(text, font, shadow, x + 1f, y);
                g.DrawString(text, font, shadow, x, y - 1f);
                g.DrawString(text, font, shadow, x, y + 1f);
                g.DrawString(text, font, fill, x, y);
            }
        }

        private bool Project(float[] matrix, Marker marker, float width, float height, out float screenX, out float screenY)
        {
            screenX = 0f;
            screenY = 0f;

            float w = marker.X * matrix[12] + marker.Y * matrix[13] + marker.Z * matrix[14] + matrix[15];
            if (w < 0.1f) return false;

            float x = marker.X * matrix[0] + marker.Y * matrix[1] + marker.Z * matrix[2] + matrix[3];
            float y = marker.X * matrix[4] + marker.Y * matrix[5] + marker.Z * matrix[6] + matrix[7];

            screenX = width / 2f * (x / w) + width / 2f;
            screenY = -(height / 2f) * (y / w) + height / 2f;
            return true;
        }
    }
}
'@

# =============================================================================================
# 3. Offsets
# =============================================================================================

$offsetsCachePath = Join-Path ([System.IO.Path]::GetTempPath()) 'rbxmonitor-offsets.hpp'

# Only used when neither the cache nor the web copy is reachable.
$embeddedOffsets = @{
    'FakeDataModel.Pointer'       = [uint64]0x8e16368
    'FakeDataModel.RealDataModel' = [uint64]0x1f8
    'Instance.ChildrenStart'      = [uint64]0x70
    'Instance.ChildrenEnd'        = [uint64]0x8
    'Instance.ClassDescriptor'    = [uint64]0x18
    'Instance.ClassName'          = [uint64]0x8
    'Instance.Name'               = [uint64]0x0
    'Instance.NameContainer'      = [uint64]0x68
    'Misc.StringLength'           = [uint64]0x10
    'Player.LocalPlayer'          = [uint64]0x118
    'Player.ModelInstance'        = [uint64]0x2a0
    'DataModel.Workspace'         = [uint64]0x168
    'DataModel.PlaceId'           = [uint64]0x1a0
    'Workspace.CurrentCamera'     = [uint64]0x4a0
    'VisualEngine.Pointer'        = [uint64]0x8896b98
    'VisualEngine.ViewMatrix'     = [uint64]0x1b0
    'BasePart.Primitive'          = [uint64]0x178
    'Primitive.Position'          = [uint64]0xd4
    'Humanoid.Health'             = [uint64]0x184
    'Humanoid.MaxHealth'          = [uint64]0x1a0
}

function ConvertTo-OffsetValue {
    param([string]$Text)

    $trimmed = $Text.Trim()
    if ($trimmed -match '^0[xX]([0-9A-Fa-f]+)$') { return [Convert]::ToUInt64($Matches[1], 16) }
    return [Convert]::ToUInt64($trimmed, 10)
}

# The dump groups offsets in C++ namespaces and reuses names (Position, Pointer, Name...), so
# keys are stored as "Namespace.Name".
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
            if ($parts.Count -gt 1 -and $parts[0] -eq 'Offsets') { $parts = $parts[1..($parts.Count - 1)] }

            $table[($parts -join '.')] = ConvertTo-OffsetValue -Text $Matches[2]
        }
    }

    return $table
}

function Get-OffsetsVersion {
    param([string]$Text)

    if (-not $Text) { return $null }
    if ($Text -match 'ClientVersion\s*=\s*"([^"]+)"') { return $Matches[1] }
    if ($Text -match 'Roblox\s+Version\s*:\s*(\S+)') { return $Matches[1] }
    if ($Text -match '(?m)^\s*//\s*version[-_ ]?([0-9A-Za-z]+)') { return $Matches[1] }
    return $null
}

function ConvertTo-VersionKey {
    param([string]$Version)

    if (-not $Version) { return $null }
    return ($Version.Trim() -replace '^(?i)version[-_ ]?', '').ToLowerInvariant()
}

function Set-Offsets {
    param([System.Collections.IDictionary]$Table)

    $offsets = [RbxMem.Rbx]::Offsets
    $offsets.Clear()

    foreach ($key in $Table.Keys) { $offsets[$key] = [uint64]$Table[$key] }

    $stringLength = [RbxMem.Rbx]::OffsetOf('Misc.StringLength')
    if ($stringLength -gt 0) { [RbxMem.Rbx]::StringLengthOffset = $stringLength }
}

function Get-MissingOffsets {
    $required = @(
        'FakeDataModel.Pointer', 'FakeDataModel.RealDataModel',
        'Instance.ChildrenStart', 'Instance.ChildrenEnd',
        'Instance.ClassDescriptor', 'Instance.ClassName',
        'Instance.Name', 'Misc.StringLength', 'Player.LocalPlayer'
    )

    if (-not $NoEsp) {
        $required += @(
            'Player.ModelInstance', 'BasePart.Primitive', 'Primitive.Position',
            'Humanoid.Health', 'VisualEngine.Pointer', 'VisualEngine.ViewMatrix'
        )
    }

    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($key in $required) {
        if (-not [RbxMem.Rbx]::HasOffset($key)) { $missing.Add($key) }
    }
    return $missing
}

# Cache (only when it matches the client), then the live URL, then a stale cache, then embedded.
function Resolve-Offsets {
    param([string]$LocalVersion)

    $localKey = ConvertTo-VersionKey -Version $LocalVersion

    $cachedText = $null
    if (Test-Path -LiteralPath $offsetsCachePath) {
        try { $cachedText = Get-Content -LiteralPath $offsetsCachePath -Raw -ErrorAction Stop } catch { $cachedText = $null }
    }

    if ($cachedText) {
        $cachedVersion = Get-OffsetsVersion -Text $cachedText
        if ($localKey -and (ConvertTo-VersionKey -Version $cachedVersion) -eq $localKey) {
            return [pscustomobject]@{ Table = (Get-OffsetTable -Text $cachedText); Version = $cachedVersion; Source = 'cache'; VersionOk = $true }
        }
    }

    try {
        $request = @{ Uri = $OffsetsUrl; TimeoutSec = 10; ErrorAction = 'Stop' }
        if ($PSVersionTable.PSVersion.Major -lt 6) { $request['UseBasicParsing'] = $true }
        $response = Invoke-WebRequest @request
        $text = if ($response -is [string]) { $response } else { [string]$response.Content }

        $version = Get-OffsetsVersion -Text $text
        $versionOk = [bool]($localKey -and (ConvertTo-VersionKey -Version $version) -eq $localKey)

        try { Set-Content -LiteralPath $offsetsCachePath -Value $text -Encoding UTF8 -ErrorAction Stop } catch { }

        return [pscustomobject]@{ Table = (Get-OffsetTable -Text $text); Version = $version; Source = 'web'; VersionOk = $versionOk }
    } catch {
        if ($cachedText) {
            return [pscustomobject]@{ Table = (Get-OffsetTable -Text $cachedText); Version = (Get-OffsetsVersion -Text $cachedText); Source = 'cache (stale)'; VersionOk = $false }
        }
    }

    return [pscustomobject]@{ Table = $embeddedOffsets; Version = $null; Source = 'embedded'; VersionOk = $false }
}

# =============================================================================================
# 4. Client helpers
# =============================================================================================

function Get-RobloxPath {
    param($Process)

    $path = $null
    try { $path = $Process.Path } catch { $path = $null }

    if (-not $path) {
        try {
            $info = Get-CimInstance -ClassName Win32_Process -Filter ("ProcessId = {0}" -f $Process.Id) -ErrorAction Stop
            $path = $info.ExecutablePath
        } catch { $path = $null }
    }

    return $path
}

function Get-RobloxVersion {
    param($Process)

    $path = Get-RobloxPath -Process $Process
    if (-not $path) { return $null }

    $directory = [System.IO.Path]::GetDirectoryName($path)
    if (-not $directory) { return $null }
    return [System.IO.Path]::GetFileName($directory)
}

function Connect-Roblox {
    param($Process)

    $version = Get-RobloxVersion -Process $Process
    $resolved = Resolve-Offsets -LocalVersion $version
    Set-Offsets -Table $resolved.Table

    $missing = @(Get-MissingOffsets)
    if ($missing.Count -gt 0) { throw ("offsets.hpp is missing: {0}" -f ($missing -join ', ')) }

    [uint32]$access = 0
    [int]$errorCode = 0
    $handle = [RbxMem.Mem]::Open($Process.Id, [ref]$access, [ref]$errorCode)
    if ($handle -eq [IntPtr]::Zero) {
        $reason = switch ($errorCode) {
            5 { 'access denied - do not run this elevated, and make sure Roblox is not running as administrator' }
            87 { 'the process exited while attaching' }
            default { "Win32 error $errorCode" }
        }
        throw ("OpenProcess failed: {0}" -f $reason)
    }

    $base = [RbxMem.Mem]::ModuleBase($Process.Id, "$ProcessName.exe")
    $baseSource = 'toolhelp'
    if ($base -eq 0) {
        $base = [RbxMem.Mem]::ModuleBasePeb($handle, "$ProcessName.exe")
        $baseSource = 'peb'
    }
    if ($base -eq 0) {
        try { $base = [uint64]$Process.MainModule.BaseAddress.ToInt64(); $baseSource = 'main-module' } catch { }
    }
    if ($base -eq 0) {
        [void][RbxMem.Mem]::CloseHandle($handle)
        throw 'could not resolve the client module base'
    }

    Write-Host ("[+] {0} PID {1}  base 0x{2:X} via {3}  access 0x{4:X}  (no elevation)" -f $Process.ProcessName, $Process.Id, $base, $baseSource, $access) -ForegroundColor Green
    Write-Host ("[+] client {0} / offsets {1} [{2}]{3}" -f $version, $resolved.Version, $resolved.Source, $(if ($resolved.VersionOk) { '' } else { '  version mismatch - offsets may be stale' })) -ForegroundColor DarkGray

    return [pscustomobject]@{
        Handle      = $handle
        Pid         = $Process.Id
        BaseAddress = $base
        Version     = $version
    }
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

    $players = [RbxMem.Rbx]::FindChildByClass($handle, $dataModel, 'Players')
    if ($players -eq 0) { return $null }

    $localPlayer = [RbxMem.Mem]::U64($handle, $players + [RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))

    $placeId = 0
    $placeIdOffset = [RbxMem.Rbx]::OffsetOf('DataModel.PlaceId')
    if ($placeIdOffset -ne 0) { $placeId = [RbxMem.Mem]::U64($handle, $dataModel + $placeIdOffset) }

    return [pscustomobject]@{
        DataModel   = $dataModel
        Players     = $players
        LocalPlayer = $localPlayer
        LocalName   = $(if ($localPlayer -ne 0) { [RbxMem.Rbx]::ReadName($handle, $localPlayer) } else { $null })
        PlaceId     = $placeId
    }
}

# Still valid after a respawn, false after a teleport/rejoin so the caller re-resolves.
function Test-Game {
    param($Connection, $Game)

    if (-not $Game -or $Game.Players -eq 0) { return $false }

    $handle = $Connection.Handle
    if ([RbxMem.Rbx]::ReadClass($handle, $Game.Players) -ne 'Players') { return $false }

    $localPlayer = [RbxMem.Mem]::U64($handle, $Game.Players + [RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))
    if ($localPlayer -eq 0) { return $false }
    if ([RbxMem.Rbx]::ReadClass($handle, $localPlayer) -ne 'Player') { return $false }

    $Game.LocalPlayer = $localPlayer
    $Game.LocalName = [RbxMem.Rbx]::ReadName($handle, $localPlayer)
    return $true
}

# Player children of the Players service = everyone in this server, including you.
function Get-PlayerCount {
    param($Connection, $Game)

    $handle = $Connection.Handle
    $count = 0

    foreach ($child in [RbxMem.Rbx]::Children($handle, $Game.Players)) {
        if ([RbxMem.Rbx]::ReadClass($handle, $child) -eq 'Player') { $count++ }
    }

    return $count
}

# One overlay frame: view matrix plus one marker per living character. Character pointers are
# cached per player and re-resolved whenever the model changes (death, respawn, rejoin).
function Update-EspFrame {
    param($Connection, $Game, $Cache)

    $handle = $Connection.Handle

    $visualEngine = [RbxMem.Mem]::U64($handle, [uint64]$Connection.BaseAddress + [RbxMem.Rbx]::OffsetOf('VisualEngine.Pointer'))
    if ($visualEngine -eq 0) { return $null }

    $raw = [RbxMem.Mem]::Bytes($handle, $visualEngine + [RbxMem.Rbx]::OffsetOf('VisualEngine.ViewMatrix'), 64)
    if (-not $raw) { return $null }

    $matrix = New-Object 'single[]' 16
    for ($i = 0; $i -lt 16; $i++) { $matrix[$i] = [BitConverter]::ToSingle($raw, $i * 4) }

    $markers = New-Object 'System.Collections.Generic.List[RbxOverlay.Marker]'

    foreach ($player in [RbxMem.Rbx]::Children($handle, $Game.Players)) {
        if ([RbxMem.Rbx]::ReadClass($handle, $player) -ne 'Player') { continue }
        if ($player -eq $Game.LocalPlayer) { continue }

        $key = [string]$player
        $model = [RbxMem.Mem]::U64($handle, $player + [RbxMem.Rbx]::OffsetOf('Player.ModelInstance'))

        if ($model -eq 0) {
            [void]$Cache.Remove($key)
            continue
        }

        $entry = $Cache[$key]

        # New model pointer = new character (spawn or respawn): rebuild the body data.
        if (-not $entry -or $entry.Char -ne $model -or $entry.Prim -eq 0) {
            $root = [RbxMem.Rbx]::FindChild($handle, $model, 'HumanoidRootPart')
            if ($root -eq 0) {
                [void]$Cache.Remove($key)
                continue
            }

            $humanoid = [RbxMem.Rbx]::FindChildByClass($handle, $model, 'Humanoid')
            $entry = @{
                Char     = $model
                Root     = $root
                Humanoid = $humanoid
                Prim     = [RbxMem.Mem]::U64($handle, $root + [RbxMem.Rbx]::OffsetOf('BasePart.Primitive'))
                Name     = $(if ($null -ne ($n = [RbxMem.Rbx]::ReadName($handle, $player))) { $n } else { '?' })
            }
            $Cache[$key] = $entry
        }

        if ($entry.Prim -eq 0) { continue }

        # Dead characters are hidden; respawned ones come back with a fresh entry.
        if ($entry.Humanoid -eq 0) { continue }
        $health = [RbxMem.Mem]::F32($handle, $entry.Humanoid + [RbxMem.Rbx]::OffsetOf('Humanoid.Health'))
        if (-not ($health -gt 0) -or [Single]::IsNaN($health)) { continue }

        $positionBytes = [RbxMem.Mem]::Bytes($handle, $entry.Prim + [RbxMem.Rbx]::OffsetOf('Primitive.Position'), 12)
        if (-not $positionBytes) { continue }

        $marker = New-Object RbxOverlay.Marker
        $marker.Name = $entry.Name
        $marker.X = [BitConverter]::ToSingle($positionBytes, 0)
        $marker.Y = [BitConverter]::ToSingle($positionBytes, 4)
        $marker.Z = [BitConverter]::ToSingle($positionBytes, 8)
        $marker.Health = $health
        $markers.Add($marker)
    }

    return [pscustomobject]@{ Matrix = $matrix; Markers = $markers }
}

# =============================================================================================
# 5. Overlay setup
# =============================================================================================

$overlay = $null

if (-not $NoEsp) {
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop

        $references = @(
            [System.Object].Assembly.Location,
            [System.ComponentModel.Component].Assembly.Location,
            [System.Drawing.Graphics].Assembly.Location,
            [System.Windows.Forms.Form].Assembly.Location
        )

        if (-not ([System.Management.Automation.PSTypeName]'RbxOverlay.Overlay').Type) {
            Add-Type -TypeDefinition $overlaySource -Language CSharp -ReferencedAssemblies $references -ErrorAction Stop
        }

        $overlay = New-Object RbxOverlay.Overlay
        $overlay.Show()

        if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
            Write-Host '[i] not STA - if the overlay misbehaves, run Windows PowerShell (powershell.exe).' -ForegroundColor DarkGray
        }
        Write-Log '[+] overlay: click-through markers, name + position under each living character' 'Green'
    } catch {
        Write-Log ("[!] overlay unavailable: {0}" -f $_.Exception.Message) 'Yellow'
        $overlay = $null
    }
}

# =============================================================================================
# 6. CPU + player + overlay loop
# =============================================================================================

$connection = $null
$game = $null
$gameAnnounced = $false
$lastSample = $null
$lastNote = ''
$lastConsole = [datetime]::MinValue
$characterCache = @{}
$started = Get-Date
$espCount = 0
$lastPaintError = ''

Write-Log ("[*] Watching {0} - Ctrl+C to stop   (log: {1})" -f $ProcessName, $logPath) 'Cyan'

Trace-Phase 'start'

while ($true) {
    Trace-Phase 'A-loop-top'

    if ($Seconds -gt 0 -and ((Get-Date) - $started).TotalSeconds -ge $Seconds) { break }

    # Let the overlay paint.
    if ($overlay) { [System.Windows.Forms.Application]::DoEvents() }
    Trace-Phase 'B-after-doevents'

    $now = Get-Date
    $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
    if (-not $process) {
        $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    Trace-Phase 'C-after-process-lookup'

    if (-not $process) {
        if ($connection) {
            [void][RbxMem.Mem]::CloseHandle($connection.Handle)
            $connection = $null
            $game = $null
            $gameAnnounced = $false
            $characterCache.Clear()
        }
        Trace-Phase 'Z-waiting-for-roblox'
        if ($overlay) { $overlay.SetFrame($null, (New-Object 'RbxOverlay.Marker[]' 0)); $overlay.Invalidate() }
        if ($overlay) { $overlay.Hide() }

        if ($lastNote -ne 'closed') {
            Write-Host '[.] Roblox is not running - waiting for it to start' -ForegroundColor Yellow
            $lastNote = 'closed'
        }
        $lastSample = $null
        Start-Sleep -Milliseconds ([Math]::Max(150, $IntervalMs))
        continue
    }
    $lastNote = ''

    # ---- attach, resolve, read players and markers ----
    $playerCount = $null
    $frame = $null
    try {
        if (-not $connection -or $connection.Pid -ne $process.Id) {
            if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
            $connection = $null
            $game = $null
            $gameAnnounced = $false
            $characterCache.Clear()
            $connection = Connect-Roblox -Process $process
        }

        if (-not (Test-Game -Connection $connection -Game $game)) {
            $game = Resolve-Game -Connection $connection
            $gameAnnounced = $false
            $characterCache.Clear()
        }

        if ($game) {
            if (-not $gameAnnounced) {
                Write-Host ("[+] in game as {0}  (place {1})" -f $game.LocalName, $game.PlaceId) -ForegroundColor Green
                $gameAnnounced = $true
            }

            $playerCount = Get-PlayerCount -Connection $connection -Game $game
            Trace-Phase 'C2-after-playercount'

            if ($overlay) {
                $frame = Update-EspFrame -Connection $connection -Game $game -Cache $characterCache
                Trace-Phase 'C3-after-espframe'
            }
        }
    } catch {
        $message = $_.Exception.Message
        if ($message -ne $lastNote) {
            Write-Host ("[!] {0}" -f $message) -ForegroundColor Red
            $lastNote = $message
        }
        if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
        $connection = $null
        $game = $null
        $gameAnnounced = $false
        $characterCache.Clear()
    }

    Trace-Phase 'D-after-players-and-esp'

    # ---- overlay: follow the client window, draw only while Roblox is focused ----
    if ($overlay) {
        try {
        if ($frame -and $process.MainWindowHandle -ne [IntPtr]::Zero -and
            [RbxOverlay.Win32]::ForegroundProcessId() -eq $process.Id) {

            $rect = [RbxOverlay.Win32]::ClientRectangle($process.MainWindowHandle)
            if ($rect.Width -gt 0 -and $overlay.Bounds -ne $rect) { $overlay.Bounds = $rect }
            if (-not $overlay.Visible) { $overlay.Show() }

            $overlay.SetFrame($frame.Matrix, $frame.Markers.ToArray())
            $espCount = $frame.Markers.Count
        } else {
            $overlay.SetFrame($null, (New-Object 'RbxOverlay.Marker[]' 0))
            $espCount = 0
        }

        $overlay.Invalidate()

        $paintError = [RbxOverlay.Overlay]::LastError
        if ($paintError -and $paintError -ne $lastPaintError) {
            Write-Log ("[!] overlay paint error (markers kept: {0}): {1}" -f $espCount, $paintError) 'Red'
            $lastPaintError = $paintError
        }
        } catch {
            Write-Log ("[!] overlay update failed: {0}" -f $_.Exception.Message) 'Red'
        }
    }

    Trace-Phase 'E-after-overlay-block'

    # ---- CPU sample, with the player count echoed after it ----
    try {
    if (($now - $lastConsole).TotalMilliseconds -ge $IntervalMs) {
        $cpu = ($process | Measure-Object -Property CPU -Sum).Sum

        if ($null -ne $lastSample -and $lastSample.Pid -eq $process.Id) {
            $seconds = ($now - $lastSample.Time).TotalSeconds
            if ($seconds -gt 0) {
                $percent = ($cpu - $lastSample.Cpu) / $seconds * 100 / [Environment]::ProcessorCount
                $playersText = if ($null -ne $playerCount) { [string]$playerCount } else { '-' }

                if ($overlay) {
                    Write-Host ("{0:HH:mm:ss}   CPU {1,6:N1}%   |   players: {2}   |   esp: {3}" -f $now, $percent, $playersText, $espCount)
                } else {
                    Write-Host ("{0:HH:mm:ss}   CPU {1,6:N1}%   |   players: {2}" -f $now, $percent, $playersText)
                }
            }
        }

        $lastSample = [pscustomobject]@{ Cpu = $cpu; Time = $now; Pid = $process.Id }
        $lastConsole = $now
    }
    } catch {
        Write-Log ("[!] cpu sample failed: {0}" -f $_.Exception.Message) 'Red'
    }

    Trace-Phase 'F-loop-end'
    Start-Sleep -Milliseconds 25
}

if ($overlay) {
    $overlay.SetFrame($null, (New-Object 'RbxOverlay.Marker[]' 0))
    $overlay.Hide()
    $overlay.Dispose()
}

if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
