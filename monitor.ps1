<#
    monitor.ps1 - Roblox monitor with active Entity Overlay (ESP).
    Renders a white circle below other players' characters. Excludes yourself.
    
    Usage:
        powershell -NoProfile -ExecutionPolicy Bypass -File .\monitor.ps1
        powershell -NoProfile -ExecutionPolicy Bypass -File .\monitor.ps1 -NoWatchdog
        powershell -NoProfile -ExecutionPolicy Bypass -File .\monitor.ps1 -NoOverlay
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

function Get-ExitMeaning {
    param($Code)
    if ($null -eq $Code -or $Code -eq '') { return 'the process ended without reporting a code' }
    switch ([uint32]$Code) {
        0x00000000 { return 'clean exit' }
        0xC000013A { return 'console closed / Ctrl+C' }
        0xC0000005 { return 'ACCESS VIOLATION - native crash' }
        default    { return "exit code $Code" }
    }
}

function Hold-Open {
    param([string]$Title, [string]$Details = '', [string]$Colour = 'Red')
    Write-Host ''
    Write-Host '==================================================================' -ForegroundColor $Colour
    Write-Host $Title -ForegroundColor $Colour
    Write-Host '==================================================================' -ForegroundColor $Colour
    if ($Details) { Write-Host $Details }
    Write-Host ''
    Write-Host 'Window will stay open for 10 seconds so you can read the error...' -ForegroundColor Yellow
    Start-Sleep -Seconds 10
    if (-not [Console]::IsInputRedirected) {
        try { [void](Read-Host 'Press Enter to close (or wait)') } catch { }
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

# =============================================================================================
# 0. Watchdog
# =============================================================================================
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
    
    Hold-Open ('[!] Monitor ended: {0}' -f (Get-ExitMeaning $code)) 'The window stays open on purpose.'
}

if (-not $Child -and -not $NoWatchdog) {
    if ([string]::IsNullOrEmpty($PSCommandPath) -or -not (Test-Path -LiteralPath $PSCommandPath)) {
        Write-Log '[i] started from a pipe, running in-process.' 'DarkYellow'
    } else {
        Invoke-Watchdog
        exit
    }
}

# =============================================================================================
# 1. Memory Engine
# =============================================================================================
Write-Host '[*] Loading memory engine...' -ForegroundColor DarkGray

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
}
"@
try { Add-Type -TypeDefinition $win32Signature -ErrorAction Stop } catch {
    Write-Host "[!] Failed to load Win32Helper: $($_.Exception.Message)" -ForegroundColor Red
    throw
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
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string szModule;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExePath;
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

        public static IntPtr Open(int pid, out uint granted, out int error)
        {
            uint[] masks = new uint[] {
                PROCESS_VM_READ | PROCESS_QUERY_INFORMATION,
                PROCESS_VM_READ | PROCESS_QUERY_LIMITED_INFORMATION,
                PROCESS_VM_READ
            };
            error = 0;
            foreach (uint mask in masks)
            {
                IntPtr handle = OpenProcess(mask, false, pid);
                if (handle != IntPtr.Zero) { granted = mask; return handle; }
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
            byte[] raw = Bytes(handle, bufferAddress, length);
            if (raw == null) return null;
            int end = Array.IndexOf(raw, (byte)0);
            if (end < 0) end = raw.Length;
            return Encoding.UTF8.GetString(raw, 0, end);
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
                } while (Module32NextW(snapshot, ref entry));
                return 0;
            }
            finally { CloseHandle(snapshot); }
        }

        public static ulong ModuleBasePeb(IntPtr handle, string moduleName)
        {
            if (handle == IntPtr.Zero) return 0;
            PROCESS_BASIC_INFORMATION pbi = new PROCESS_BASIC_INFORMATION();
            int returned;
            if (NtQueryInformationProcess(handle, 0, ref pbi, Marshal.SizeOf(typeof(PROCESS_BASIC_INFORMATION)), out returned) != 0 || pbi.PebBaseAddress == IntPtr.Zero) return 0;
            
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
        public static Dictionary<string, ulong> Offsets = new Dictionary<string, ulong>(StringComparer.OrdinalIgnoreCase);
        public static ulong StringLengthOffset = 0x10;

        public static ulong OffsetOf(string key) {
            ulong value;
            return Offsets.TryGetValue(key, out value) ? value : 0;
        }
        public static bool HasOffset(string key) { return Offsets.ContainsKey(key); }

        public static string ReadName(IntPtr handle, ulong instance)
        {
            if (instance == 0) return null;
            ulong nameOffset = OffsetOf("Instance.Name");
            if (nameOffset != 0)
            {
                string name = Mem.ReadStdString(handle, instance + nameOffset, StringLengthOffset);
                if (!string.IsNullOrEmpty(name)) return name;
            }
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

            byte[] cframeBytes = Mem.Bytes(handle, rootPart + OffsetOf("BasePart.CFrame"), 12);
            if (cframeBytes == null) return null;

            float[] pos = new float[3];
            pos[0] = BitConverter.ToSingle(cframeBytes, 0);
            pos[1] = BitConverter.ToSingle(cframeBytes, 4);
            pos[2] = BitConverter.ToSingle(cframeBytes, 8);
            
            if (pos[0] == 0f && pos[1] == 0f && pos[2] == 0f) return null;
            
            return pos;
        }

        public static float[] WorldToScreen(IntPtr handle, ulong viewMatrixAddr, float[] worldPos, int screenWidth, int screenHeight)
        {
            byte[] vmBytes = Mem.Bytes(handle, viewMatrixAddr, 64);
            if (vmBytes == null) return null;
            
            float[] vm = new float[16];
            Buffer.BlockCopy(vmBytes, 0, vm, 0, 64);

            float w = vm[3] * worldPos[0] + vm[7] * worldPos[1] + vm[11] * worldPos[2] + vm[15];
            if (w < 0.01f) return null;

            float x = vm[0] * worldPos[0] + vm[4] * worldPos[1] + vm[8] * worldPos[2] + vm[12];
            float y = vm[1] * worldPos[0] + vm[5] * worldPos[1] + vm[9] * worldPos[2] + vm[13];

            return new float[] {
                (screenWidth / 2f) + (x * (screenWidth / 2f) / w),
                (screenHeight / 2f) - (y * (screenHeight / 2f) / w)
            };
        }
    }
}
'@

try {
    if (-not ([System.Management.Automation.PSTypeName]'RbxMem.Mem').Type) {
        Add-Type -TypeDefinition $engineSource -Language CSharp -ErrorAction Stop
    }
    Write-Host '[+] Memory engine loaded successfully' -ForegroundColor Green
} catch {
    Write-Host "[!] Failed to load memory engine: $($_.Exception.Message)" -ForegroundColor Red
    throw
}

# =============================================================================================
# 2. Offsets
# =============================================================================================
$embeddedOffsets = @{
    'FakeDataModel.Pointer'       = [uint64]0x690D168
    'FakeDataModel.RealDataModel' = [uint64]0x1B8
    'Instance.ChildrenStart'      = [uint64]0x80
    'Instance.ChildrenEnd'        = [uint64]0x8
    'Instance.ClassDescriptor'    = [uint64]0x18
    'Instance.ClassName'          = [uint64]0x8
    'Instance.Name'               = [uint64]0x78
    'Instance.NameContainer'      = [uint64]0x0
    'Misc.StringLength'           = [uint64]0x10
    'Player.LocalPlayer'          = [uint64]0x128
    'Player.ModelInstance'        = [uint64]0x2E8
    'DataModel.Workspace'         = [uint64]0x180
    'DataModel.PlaceId'           = [uint64]0x1A0
    'Workspace.CurrentCamera'     = [uint64]0x3F8
    'VisualEngine.Pointer'        = [uint64]0x675B8E8
    'VisualEngine.ViewMatrix'     = [uint64]0x1A0
    'BasePart.CFrame'             = [uint64]0x11C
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
    $required = @('FakeDataModel.Pointer', 'FakeDataModel.RealDataModel', 'Instance.ChildrenStart', 'Instance.ChildrenEnd', 'Instance.ClassDescriptor', 'Instance.ClassName', 'Instance.Name', 'Misc.StringLength', 'Player.LocalPlayer')
    if (-not $NoOverlay) {
        $required += @('Player.ModelInstance', 'BasePart.CFrame', 'VisualEngine.Pointer', 'VisualEngine.ViewMatrix')
    }
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($key in $required) { if (-not [RbxMem.Rbx]::HasOffset($key)) { $missing.Add($key) } }
    return $missing
}

function Resolve-Offsets {
    param([string]$LocalVersion)
    $table = @{}
    
    foreach ($k in $embeddedOffsets.Keys) { $table[$k] = $embeddedOffsets[$k] }
    
    $source = 'embedded'
    try {
        $request = @{ Uri = $OffsetsUrl; TimeoutSec = 10; ErrorAction = 'Stop' }
        if ($PSVersionTable.PSVersion.Major -lt 6) { $request['UseBasicParsing'] = $true }
        $response = Invoke-WebRequest @request
        $text = if ($response -is [string]) { $response } else { [string]$response.Content }
        $webTable = Get-OffsetTable -Text $text
        
        $keyMappings = @(
            @('CFrame', 'BasePart.CFrame'),
            @('ViewMatrix', 'VisualEngine.ViewMatrix'),
            @('FakeDataModelPointer', 'FakeDataModel.Pointer'),
            @('FakeDataModelToDataModel', 'FakeDataModel.RealDataModel'),
            @('DataModelPtrToRealDataModel', 'FakeDataModel.RealDataModel'),
            @('RenderToDataModel', 'FakeDataModel.RealDataModel'),
            @('Children', 'Instance.ChildrenStart'),
            @('ChildSize', 'Instance.ChildrenEnd'),
            @('ClassDescriptor', 'Instance.ClassDescriptor'),
            @('LocalPlayer', 'Player.LocalPlayer'),
            @('ModelInstance', 'Player.ModelInstance'),
            @('VisualEnginePointer', 'VisualEngine.Pointer')
        )
        
        foreach ($mapping in $keyMappings) {
            $webKey = $mapping[0]
            $ourKey = $mapping[1]
            if ($webTable.ContainsKey($webKey)) {
                $table[$ourKey] = $webTable[$webKey]
            }
        }
        
        $source = 'web'
    } catch { }
    
    return [pscustomobject]@{ Table = $table; Source = $source }
}

# =============================================================================================
# 3. Client Helpers
# =============================================================================================
function Connect-Roblox {
    param($Process)
    $resolved = Resolve-Offsets -LocalVersion "unknown"
    Set-Offsets -Table $resolved.Table
    $missing = @(Get-MissingOffsets)
    if ($missing.Count -gt 0) { throw ("Missing offsets: {0}" -f ($missing -join ', ')) }
    
    [uint32]$access = 0; [int]$errorCode = 0
    $handle = [RbxMem.Mem]::Open($Process.Id, [ref]$access, [ref]$errorCode)
    if ($handle -eq [IntPtr]::Zero) { throw "OpenProcess failed: Win32 error $errorCode" }
    
    $base = [RbxMem.Mem]::ModuleBase($Process.Id, "$ProcessName.exe")
    if ($base -eq 0) { $base = [RbxMem.Mem]::ModuleBasePeb($handle, "$ProcessName.exe") }
    if ($base -eq 0) { [void][RbxMem.Mem]::CloseHandle($handle); throw 'could not resolve module base' }
    
    Write-Host ("[+] Attached to PID {0} | Base: 0x{1:X} | Source: {2}" -f $Process.Id, $base, $resolved.Source) -ForegroundColor Green
    return [pscustomobject]@{ Handle = $handle; Pid = $Process.Id; BaseAddress = $base }
}

function Resolve-Game {
    param($Connection)
    $handle = $Connection.Handle
    $fakePointerOffset = [RbxMem.Rbx]::OffsetOf('FakeDataModel.Pointer')
    $realDataModelOffset = [RbxMem.Rbx]::OffsetOf('FakeDataModel.RealDataModel')
    
    $fakeDataModel = [RbxMem.Mem]::U64($handle, [uint64]$Connection.BaseAddress + $fakePointerOffset)
    if ($fakeDataModel -eq 0) { 
        Write-Host "[.] FakeDataModel pointer is 0 (offset 0x$($fakePointerOffset.ToString('X')))" -ForegroundColor DarkGray
        return $null 
    }
    
    Write-Host "[.] FakeDataModel: 0x$($fakeDataModel.ToString('X'))" -ForegroundColor DarkGray
    Write-Host "[.] Trying RealDataModel offset: 0x$($realDataModelOffset.ToString('X'))" -ForegroundColor DarkGray
    
    $dataModel = [RbxMem.Mem]::U64($handle, $fakeDataModel + $realDataModelOffset)
    Write-Host "[.] Read value at FakeDataModel+0x$($realDataModelOffset.ToString('X')): 0x$($dataModel.ToString('X'))" -ForegroundColor DarkGray
    
    if ($dataModel -eq 0) { 
        Write-Host "[.] RealDataModel pointer is 0 - trying alternative offsets..." -ForegroundColor Yellow
        
        # Try common alternative offsets
        $altOffsets = @(0x198, 0x1A0, 0x1A8, 0x1B0, 0x1C0, 0x1C8)
        foreach ($alt in $altOffsets) {
            $testVal = [RbxMem.Mem]::U64($handle, $fakeDataModel + $alt)
            if ($testVal -ne 0 -and $testVal -gt 0x10000) {
                Write-Host "[.] Found potential DataModel at offset 0x$($alt.ToString('X')): 0x$($testVal.ToString('X'))" -ForegroundColor Cyan
                $dataModel = $testVal
                $realDataModelOffset = $alt
                break
            }
        }
        
        if ($dataModel -eq 0) {
            Write-Host "[.] Could not find RealDataModel" -ForegroundColor Red
            return $null
        }
    }
    
    $className = [RbxMem.Rbx]::ReadClass($handle, $dataModel)
    Write-Host "[.] DataModel class: $className" -ForegroundColor DarkGray
    
    if ($className -ne 'DataModel') { 
        Write-Host "[.] Invalid DataModel class: $className" -ForegroundColor Red
        return $null 
    }
    
    $players = [RbxMem.Rbx]::FindChildByClass($handle, $dataModel, 'Players')
    if ($players -eq 0) { 
        Write-Host "[.] Players service not found" -ForegroundColor DarkGray
        return $null 
    }
    
    $localPlayer = [RbxMem.Mem]::U64($handle, $players + [RbxMem.Rbx]::OffsetOf('Player.LocalPlayer'))
    $placeId = [RbxMem.Mem]::U64($handle, $dataModel + [RbxMem.Rbx]::OffsetOf('DataModel.PlaceId'))
    
    return [pscustomobject]@{
        DataModel   = $dataModel
        Players     = $players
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

# =============================================================================================
# 4. Overlay System
# =============================================================================================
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
        $script:overlayInitialized = $true
        Write-Host '[+] Overlay initialized' -ForegroundColor Green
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
    $vePtrOffset = [RbxMem.Rbx]::OffsetOf('VisualEngine.Pointer')
    $viewMatrixOffset = [RbxMem.Rbx]::OffsetOf('VisualEngine.ViewMatrix')
    
    $viewMatrixAddr = 0
    if ($vePtrOffset -gt 0) {
        $vePtr = [RbxMem.Mem]::U64($handle, [uint64]$Connection.BaseAddress + $vePtrOffset)
        if ($vePtr -gt 0) { $viewMatrixAddr = $vePtr + $viewMatrixOffset }
    }

    $activePlayers = @{}
    
    if ($viewMatrixAddr -gt 0 -and $Game -and $Game.Players -gt 0) {
        foreach ($child in [RbxMem.Rbx]::Children($handle, $Game.Players)) {
            if ([RbxMem.Rbx]::ReadClass($handle, $child) -eq 'Player') {
                $name = [RbxMem.Rbx]::ReadName($handle, $child)
                
                if ($name -eq $Game.LocalName) { continue }
                
                $modelInstance = [RbxMem.Mem]::U64($handle, $child + [RbxMem.Rbx]::OffsetOf('Player.ModelInstance'))
                if ($modelInstance -eq 0) { continue }
                
                $rootPos = [RbxMem.Rbx]::GetRootPosition($handle, $modelInstance)
                if ($null -eq $rootPos) { continue }
                
                $rootPos[1] = $rootPos[1] - 2.5
                
                $screenPos = [RbxMem.Rbx]::WorldToScreen($handle, $viewMatrixAddr, $rootPos, $window.Width, $window.Height)
                if ($null -ne $screenPos -and $screenPos[0] -ge 0 -and $screenPos[0] -le $window.Width -and $screenPos[1] -ge 0 -and $screenPos[1] -le $window.Height) {
                    $activePlayers[$name] = $screenPos
                }
            }
        }
    }
    
    foreach ($name in @($script:playerEllipses.Keys)) {
        if (-not $activePlayers.ContainsKey($name)) {
            $canvas.Children.Remove($script:playerEllipses[$name])
            $script:playerEllipses.Remove($name)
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
            $ellipse.StrokeThickness = 1
            [System.Windows.Controls.Canvas]::SetLeft($ellipse, $x)
            [System.Windows.Controls.Canvas]::SetTop($ellipse, $y)
            $canvas.Children.Add($ellipse)
            $script:playerEllipses[$name] = $ellipse
        }
    }
}

# =============================================================================================
# 5. Main Loop
# =============================================================================================
$connection = $null
$game = $null
$gameAnnounced = $false
$lastSample = $null
$lastNote = ''
$lastReadError = ''
$lastConsole = [datetime]::MinValue
$started = Get-Date

Write-Log ("[*] Watching {0} - Ctrl+C to stop" -f $ProcessName) 'Cyan'
Write-Host '[*] Join a game to see the overlay activate' -ForegroundColor DarkYellow

while ($true) {
    if ($Seconds -gt 0 -and ((Get-Date) - $started).TotalSeconds -ge $Seconds) { break }
    $now = Get-Date

    $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
    if (-not $process) { $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -First 1 }

    if (-not $process) {
        if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle); $connection = $null; $game = $null; $gameAnnounced = $false }
        if ($lastNote -ne 'closed') { Write-Host '[.] Roblox is not running - waiting...' -ForegroundColor Yellow; $lastNote = 'closed' }
        $lastSample = $null
        Start-Sleep -Milliseconds ([Math]::Max(250, $IntervalMs))
        continue
    }
    $lastNote = ''

    try {
        if (-not $connection -or $connection.Pid -ne $process.Id) {
            if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
            $connection = $null; $game = $null; $gameAnnounced = $false
            $connection = Connect-Roblox -Process $process
            if (-not $NoOverlay) { Initialize-Overlay -Process $process }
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
        if ($_.Exception.Message -ne $lastReadError) {
            Write-Host ("[!] {0}" -f $_.Exception.Message) -ForegroundColor Red
            $lastReadError = $_.Exception.Message
        }
        if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
        $connection = $null; $game = $null; $gameAnnounced = $false
    }

    if (-not $NoOverlay -and $connection -and $game -and $overlayInitialized) {
        try { Update-Overlay -Connection $connection -Game $game } catch { }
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

    Start-Sleep -Milliseconds 25
}

if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
if ($window) { $window.Close() }
Write-Log ("[*] stopped after {0:N0}s" -f ((Get-Date) - $started).TotalSeconds) 'Cyan'
