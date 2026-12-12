<#
.SYNOPSIS
    Hide console windows that OpenSSH creates for SSH sessions on this desktop.

.DESCRIPTION
    Windows OpenSSH gives every SSH session its own console window:

      * do_exec_no_pty() spawns the session command with CreateProcessAsUserW(),
        which does not inherit the caller's console, so cmd.exe allocates a new
        one -> a visible console window on the desktop.
      * the interactive (pty) path calls MakeNewConsole() -> FreeConsole() +
        AllocConsole() in the session process -> another visible console window.

    There is no sshd_config knob for this and DefaultShell
    (HKLM\SOFTWARE\OpenSSH) needs administrator rights, which this account does
    not have. So the windows are hidden as soon as they appear:

      * a WinEvent hook (EVENT_OBJECT_CREATE / EVENT_OBJECT_SHOW) catches the
        console window while it is being shown, so it never flashes on screen;
      * a 250 ms poll is the fallback for windows that miss the hook.

    Only console windows ("ConsoleWindowClass") whose owning process belongs to
    a background chain are hidden: an sshd.exe process or one of its
    descendants, and processes started by the Task Scheduler engine.

    The helper is precompiled (<bindir>\SshConsoleJanitor.dll) so startup is
    fast; the source lives next to this script and is compiled on demand.

    Run it hidden: powershell -NoProfile -ExecutionPolicy Bypass -File console-janitor.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$binDir = Join-Path $env:USERPROFILE '.local\bin'
$janitorAssembly = Join-Path $binDir 'SshConsoleJanitor.dll'
$janitorSource = Join-Path $PSScriptRoot 'SshConsoleJanitor.cs'
$janitorExe = Join-Path $binDir 'SshConsoleJanitor.exe'

if (-not (Test-Path $janitorAssembly) -and (Test-Path $janitorSource)) {
    Add-Type -TypeDefinition (Get-Content $janitorSource -Raw) `
        -OutputAssembly $janitorAssembly -OutputType Library
}

$consoleAssembly = Join-Path $binDir 'ConsoleWindow.dll'
if (Test-Path $consoleAssembly) {
    [void] [Reflection.Assembly]::LoadFrom($consoleAssembly)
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

# Keep this script's own console off the desktop as well.
$console = [ConsoleWindow]::GetConsoleWindow()
if ($console -ne [IntPtr]::Zero) {
    [void] [ConsoleWindow]::ShowWindow($console, 0)
}

# The janitor runs as a standalone exe: the WinEvent hook only delivers
# reliably on a plain message loop, which powershell.exe's host does not
# provide dependably. The exe inherits this (hidden) console.
& $janitorExe
exit $LASTEXITCODE
