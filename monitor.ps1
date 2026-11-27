<#
    monitor.ps1 - Roblox CPU + live in-game player counter. Single file, no dependencies.

    Every CPU sample line is followed by how many people are in the same server as you:

        16:31:02   CPU   3.4%   |   players: 18

    How it works (same method as Roblox's own external monitoring tool):
      * No administrator, no SeDebugPrivilege, no injection, no overlay. It opens
        RobloxPlayerBeta with the smallest access mask the process DACL will grant. Same user,
        same integrity level is what makes that succeed - do NOT run it elevated, an elevated
        token is filtered and a Medium-integrity target may then deny it.
      * Module base via a Toolhelp32 module snapshot, with a PEB -> Ldr fallback.
      * Pointer chain: base + FakeDataModel.Pointer -> FakeDataModel.RealDataModel -> DataModel,
        then the Players service, then Players + Player.LocalPlayer for your own Player.
      * The number of Player children inside Players is the number of people in your server
        (the client only holds Player objects for the server it is connected to).

    Requirements: 64-bit PowerShell (Windows PowerShell 5.1 or PowerShell 7).
    Offsets are fetched from https://offsets.imtheo.lol/offsets.hpp, cached in %TEMP%, and
    checked against your installed client version; built-in values are used when offline.

    Usage:
        powershell -ExecutionPolicy Bypass -File .\monitor.ps1
        powershell -ExecutionPolicy Bypass -File .\monitor.ps1 -IntervalMs 1000
#>

[CmdletBinding()]
param(
    [string]$ProcessName = 'RobloxPlayerBeta',
    [int]$IntervalMs = 500,
    [string]$OffsetsUrl = 'https://offsets.imtheo.lol/offsets.hpp'
)

$ErrorActionPreference = 'Stop'

if (-not [Environment]::Is64BitProcess) {
    Write-Host '[!] Run this from 64-bit PowerShell: a 32-bit process cannot hold Roblox 64-bit addresses.' -ForegroundColor Red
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
    }
}
'@

if (-not ([System.Management.Automation.PSTypeName]'RbxMem.Mem').Type) {
    Add-Type -TypeDefinition $engineSource -Language CSharp -ErrorAction Stop
}

# =============================================================================================
# 2. Offsets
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
# 3. Client helpers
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

# =============================================================================================
# 4. CPU + player loop
# =============================================================================================

$connection = $null
$game = $null
$gameAnnounced = $false
$lastSample = $null
$lastNote = ''

Write-Host ("[*] Watching {0} - Ctrl+C to stop" -f $ProcessName) -ForegroundColor Cyan

while ($true) {

    $now = Get-Date
    $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
    if (-not $process) {
        $process = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -First 1
    }

    if (-not $process) {
        if ($connection) {
            [void][RbxMem.Mem]::CloseHandle($connection.Handle)
            $connection = $null
            $game = $null
            $gameAnnounced = $false
        }
        if ($lastNote -ne 'closed') {
            Write-Host '[.] Roblox is not running - waiting for it to start' -ForegroundColor Yellow
            $lastNote = 'closed'
        }
        $lastSample = $null
        Start-Sleep -Milliseconds $IntervalMs
        continue
    }
    $lastNote = ''

    # ---- player count (read-only, no admin) ----
    $playerCount = $null
    try {
        if (-not $connection -or $connection.Pid -ne $process.Id) {
            if ($connection) { [void][RbxMem.Mem]::CloseHandle($connection.Handle) }
            $connection = $null
            $game = $null
            $gameAnnounced = $false
            $connection = Connect-Roblox -Process $process
        }

        if (-not (Test-Game -Connection $connection -Game $game)) {
            $game = Resolve-Game -Connection $connection
            $gameAnnounced = $false
        }

        if ($game) {
            if (-not $gameAnnounced) {
                Write-Host ("[+] in game as {0}  (place {1})" -f $game.LocalName, $game.PlaceId) -ForegroundColor Green
                $gameAnnounced = $true
            }
            $playerCount = Get-PlayerCount -Connection $connection -Game $game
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
    }

    # ---- CPU sample, with the player count echoed after it ----
    $cpu = ($process | Measure-Object -Property CPU -Sum).Sum

    if ($null -ne $lastSample -and $lastSample.Pid -eq $process.Id) {
        $seconds = ($now - $lastSample.Time).TotalSeconds
        if ($seconds -gt 0) {
            $percent = ($cpu - $lastSample.Cpu) / $seconds * 100 / [Environment]::ProcessorCount
            $playersText = if ($null -ne $playerCount) { [string]$playerCount } else { '-' }

            Write-Host ("{0:HH:mm:ss}   CPU {1,6:N1}%   |   players: {2}" -f $now, $percent, $playersText)
        }
    }

    $lastSample = [pscustomobject]@{ Cpu = $cpu; Time = $now; Pid = $process.Id }

    Start-Sleep -Milliseconds $IntervalMs
}
