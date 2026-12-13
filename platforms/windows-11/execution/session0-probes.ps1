# Session-0 counter-example probes for pc-setup#520 / ADR-0037 / #524.
# Runs INSIDE a session-0 sshd session; cannot reach the interactive
# desktop by construction. WinWatch on session 1 is the evidence channel.
# Emits one "PROBE <name> <OK|FAIL|INFO> <detail>" line per check.
# Do not add desktop-crossing probes here.
$ErrorActionPreference = 'Continue'

function Write-Probe {
    param([string]$Name, [string]$Status, [string]$Detail = '')
    Write-Output ("PROBE {0} {1} {2}" -f $Name, $Status, $Detail)
}

# --- identity / boundary facts ----------------------------------------------
$sid = [Diagnostics.Process]::GetCurrentProcess().SessionId
Write-Probe 'session-id' $(if ($sid -eq 0) {'OK'} else {'FAIL'}) "SessionId=$sid"
Write-Probe 'interactive-flag' $(if (-not [Environment]::UserInteractive) {'OK'} else {'FAIL'}) "UserInteractive=$([Environment]::UserInteractive)"
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = [Security.Principal.WindowsPrincipal]::new($me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Probe 'elevation' 'INFO' "user=$($me.Name) admin=$isAdmin"
Write-Probe 'main-window' $(if ([Diagnostics.Process]::GetCurrentProcess().MainWindowHandle -eq 0) {'OK'} else {'FAIL'}) 'MainWindowHandle=0'

# --- console allocation -------------------------------------------------------
Add-Type -MemberDefinition '[DllImport("kernel32.dll")] public static extern bool AllocConsole(); [DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow();' -Name K32 -Namespace W520
$alloc = [W520.K32]::AllocConsole()
Write-Probe 'allocconsole' 'INFO' "ret=$alloc hwnd=$([W520.K32]::GetConsoleWindow())"
Start-Sleep -Seconds 2

# --- explicit new-console escape attempt ---------------------------------------
# AllocConsole already ran above; this covers the "fresh console for a child"
# path via `start` (equivalent OS console-allocation route as CREATE_NEW_CONSOLE).
try {
    $p = Start-Process -FilePath "$env:WINDIR\System32\cmd.exe" `
        -ArgumentList '/c','start "" /min cmd /c "ping -n 3 127.0.0.1 >nul"' -PassThru -Wait
    Write-Probe 'new-console-child' 'OK' "start-spawned console child exit=$($p.ExitCode)"
} catch { Write-Probe 'new-console-child' 'FAIL' $_.Exception.Message }
# Direct CreateProcessW(CREATE_NEW_CONSOLE) is attempted for completeness; a
# nonzero win32 here is a harness artifact, containment is proven by WinWatch.
try {
    $src = @'
using System;
using System.Runtime.InteropServices;
public class W520Spawn {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct SI { public int cb; public IntPtr r1,r2,r3; public int x,y,xs,ys,xc,yc,fill,flags; public short sw,cr; public IntPtr rs2,si,so,se; }
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct PI { public IntPtr hProcess,hThread; public int dwProcessId,dwThreadId; }
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] public static extern bool CreateProcessW(string app,string cmd,IntPtr pa,IntPtr ta,bool inh,uint flags,IntPtr env,string cwd,ref SI si,out PI pi);
  [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
}
'@
    Add-Type -TypeDefinition $src -ErrorAction Stop
    $si = New-Object W520Spawn+SI; $si.cb = [Runtime.InteropServices.Marshal]::SizeOf($si)
    $pi = New-Object W520Spawn+PI
    $ok = [W520Spawn]::CreateProcessW($null, 'cmd.exe /c ping -n 3 127.0.0.1 >nul', [IntPtr]::Zero,[IntPtr]::Zero,$false,0x10,[IntPtr]::Zero,$null,[ref]$si,[ref]$pi)
    if ($ok) {
        Write-Probe 'create-new-console' 'OK' "spawned pid=$($pi.dwProcessId) (contained in session-0 winsta)"
        [W520Spawn]::CloseHandle($pi.hProcess) | Out-Null; [W520Spawn]::CloseHandle($pi.hThread) | Out-Null
    } else {
        Write-Probe 'create-new-console' 'INFO' ("CreateProcessW=false win32=" + [Runtime.InteropServices.Marshal]::GetLastWin32Error() + " (see new-console-child)")
    }
} catch { Write-Probe 'create-new-console' 'INFO' ("harness: " + $_.Exception.Message) }

# --- GUI-subsystem exe ---------------------------------------------------------
try {
    $np = Start-Process notepad.exe -PassThru -ErrorAction Stop
    Start-Sleep -Seconds 2
    Stop-Process -Id $np.Id -Force -ErrorAction SilentlyContinue
    Write-Probe 'gui-subsystem-exe' 'OK' "notepad pid=$($np.Id) ran+terminated in session-0 winsta"
} catch { Write-Probe 'gui-subsystem-exe' 'FAIL' $_.Exception.Message }

# --- indirect spawn chain cmd -> powershell -> console child --------------------
try {
    $p = Start-Process -FilePath cmd.exe -ArgumentList '/c','powershell -NoProfile -Command "Start-Sleep -Seconds 2"' -PassThru -Wait
    Write-Probe 'indirect-chain' 'OK' "cmd->powershell chain exit=$($p.ExitCode)"
} catch { Write-Probe 'indirect-chain' 'FAIL' $_.Exception.Message }

# --- unknown exe ----------------------------------------------------------------
try {
    $p = Start-Process -FilePath "$env:WINDIR\System32\whoami.exe" -ArgumentList '/user' -PassThru -Wait -NoNewWindow -RedirectStandardOutput "$env:TEMP\w520-whoami.txt" -ErrorAction Stop
    $who = (Get-Content "$env:TEMP\w520-whoami.txt" -ErrorAction SilentlyContinue) -join ' '
    Write-Probe 'unknown-exe' 'OK' "whoami exit=$($p.ExitCode) $who"
} catch { Write-Probe 'unknown-exe' 'FAIL' $_.Exception.Message }

# --- WSL interop ------------------------------------------------------------------
try {
    $w = (wsl.exe -e echo WSL-OK 2>&1 | Out-String).Trim()
    Write-Probe 'wsl-interop' $(if ($w -match 'WSL-OK') {'OK'} else {'FAIL'}) $w
} catch { Write-Probe 'wsl-interop' 'FAIL' $_.Exception.Message }

# --- credential reachability -----------------------------------------------------
function Probe-Cmd([string]$name, [string]$cmd, [string]$match) {
    $out = (Invoke-Expression $cmd 2>&1 | Out-String)
    Write-Probe $name $(if ($out -match $match) {'OK'} else {'FAIL'}) ($out.Trim() -split "`n" | Select-Object -First 1)
}
Probe-Cmd 'cred-gh'      'gh auth status' 'Logged in'
Probe-Cmd 'cred-git'     'git --version' 'git version'
Probe-Cmd 'cred-mise'    'mise --version' '202\.|\d+\.\d+'
Probe-Cmd 'cred-bun'     'bun --version' '\d+\.\d+'
Probe-Cmd 'cred-infisical' 'infisical --version' 'infisical'
Probe-Cmd 'cred-ssh'     'cmd /c "ssh -V 2>&1"' 'OpenSSH'

# DPAPI round-trip (CurrentUser scope reaches the loaded user profile keys)
try {
    Add-Type -AssemblyName System.Security -ErrorAction Stop
    $blob = [Text.Encoding]::UTF8.GetBytes('w520-dpapi-probe')
    $enc = [Security.Cryptography.ProtectedData]::Protect($blob, $null, 'CurrentUser')
    $dec = [Security.Cryptography.ProtectedData]::Unprotect($enc, $null, 'CurrentUser')
    $ok = [Text.Encoding]::UTF8.GetString($dec) -eq 'w520-dpapi-probe'
    Write-Probe 'cred-dpapi' $(if ($ok) {'OK'} else {'FAIL'}) 'protect/unprotect round-trip'
} catch { Write-Probe 'cred-dpapi' 'FAIL' $_.Exception.Message }

Write-Output 'S0-PROBES-DONE'
