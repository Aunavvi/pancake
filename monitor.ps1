<#
    monitor.ps1 - Roblox monitor with active Entity Overlay (ESP).
    Uses offsets from imtheo.lol exclusively.
    Features: True uncapped FPS, Viewport-corrected W2S, Center-snap fail-safe, OS-level click-through.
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

# Watchdog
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

# Memory & Win32 Engine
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

        public static float[] WorldToScreen(IntPtr handle, ulong viewMatrixAddr, ulong cameraAddr, float[] worldPos, int screenWidth, int screenHeight)
        {
            // Read Viewport Size to ensure we have valid internal game dimensions
            byte[] vpBytes = Mem.Bytes(handle, cameraAddr + OffsetOf("Camera.ViewportSize"), 8);
            if (vpBytes == null) return null;
            float vpX = BitConverter.ToSingle(vpBytes, 0);
            float vpY = BitConverter.ToSingle(vpBytes, 4);
            
            if (vpX <= 10f || vpY <= 10f) return null; // Invalid viewport prevents math errors

            byte[] vmBytes = Mem.Bytes(handle, viewMatrixAddr, 64);
            if (vmBytes == null) return null;
            
            float[] vm = new float[16];
            Buffer.BlockCopy(vmBytes, 0, vm, 0, 64);

            // 1. Standard Row-Major View-Projection Matrix
            float w = vm[3] * worldPos[0] + vm[7] * worldPos[1] + vm[11] * worldPos[2] + vm[15];
            if (w > 0.01f)
            {
                float x = vm[0] * worldPos[0] + vm[4] * worldPos[1] + vm[8] * worldPos[2] + vm[12];
                float y = vm[1] * worldPos[0] + vm[5] * worldPos[1] + vm[9] * worldPos[2] + vm[13];
                
                // FAIL-SAFE: If x and y are practically 0, the matrix read is likely returning 
                // an identity/garbage matrix at certain angles. Returning null prevents the 
                // "snapping to center of screen" bug.
                if (Math.Abs(x) < 0.001f && Math.Abs(y) < 0.001f) return null;

                float screenX = (vpX / 
