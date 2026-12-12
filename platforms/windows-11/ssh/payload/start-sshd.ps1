<#
.SYNOPSIS
    Start the herdr SSH listener (sshd.exe) without a visible console window.

.DESCRIPTION
    Task Scheduler runs this script through powershell.exe, which is a console
    application, so the console shows up on the desktop. Two things keep it
    off the desktop:

      1. This script hides the console it was given (ShowWindow(SW_HIDE)).
         The task's "Hidden" flag and powershell.exe's -WindowStyle Hidden do
         NOT work for console programs - both were measured on Windows 11.
      2. The helper assembly is precompiled
         (<bindir>\ConsoleWindow.dll) so the console is hidden a few
         milliseconds into the script instead of after a ~1 s Add-Type
         compile.

    sshd.exe is started as a child process (not detached), so it inherits the
    hidden console and stays windowless. The exit code of sshd is propagated
    so Task Scheduler still records a failing listener as failed.
#>
[CmdletBinding()]
param(
    [string] $SshdPath   = 'C:\Windows\System32\OpenSSH\sshd.exe',
    [string] $ConfigPath = '',
    [string] $LogPath    = ''
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is not populated while the param block is evaluated under
# Windows PowerShell 5.1, so path defaults resolve here instead.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'sshd_config' }
if (-not $LogPath)    { $LogPath    = Join-Path $PSScriptRoot 'sshd.log' }

$binDir = Join-Path $env:USERPROFILE '.local\bin'
$helperAssembly = Join-Path $binDir 'ConsoleWindow.dll'
if (Test-Path $helperAssembly) {
    [void] [Reflection.Assembly]::LoadFrom($helperAssembly)
} else {
    Add-Type @'
using System;
using System.Runtime.InteropServices;

public static class ConsoleWindow
{
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetConsoleWindow();

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
}
'@
}

# SW_HIDE on our own console: the listener and the shells it spawns inherit it.
$console = [ConsoleWindow]::GetConsoleWindow()
if ($console -ne [IntPtr]::Zero) {
    [void] [ConsoleWindow]::ShowWindow($console, 0)
}

# Clean up session handlers ("-R" relay / "-z" session) left behind by a
# previous listener: sshd spawns them outside the task's job object, so they
# survive a task restart and keep a dead TCP session alive.
Get-CimInstance Win32_Process -Filter "Name='sshd.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match ' -R| -z' } |
    ForEach-Object {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }

# sshd -E appends forever; a multi-hundred-MB log makes sshd fail startup
# with "load_server_config: allocate: insufficient buffer space" (observed
# with a 144 MB log on Windows 11, rebuildup/pc-setup#514). Keep only the
# tail when the log exceeds the cap.
$logCapBytes = 50MB
try {
    if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt $logCapBytes) {
        $tail = Get-Content -LiteralPath $LogPath -Tail 2000 -ErrorAction SilentlyContinue
        if ($tail) { Set-Content -LiteralPath $LogPath -Value $tail -Encoding ascii -ErrorAction Stop }
    }
} catch {
    # Rotation is best-effort; never block the listener on it.
}

# Native stderr (sshd diagnostics) must not be turned into a terminating error;
# the sshd exit code is what Task Scheduler records.
$ErrorActionPreference = 'Continue'
& $SshdPath '-D' '-E' $LogPath '-f' $ConfigPath
$exitCode = $LASTEXITCODE
exit $exitCode
