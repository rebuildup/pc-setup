#requires -Version 5.1
<#
.SYNOPSIS
  Negative-test suite for the session-0 execution boundary
  (pc-setup#529 / guard.md / ADR-0037 §5).

.DESCRIPTION
  Run FROM the provisioned execution identity inside session-0 sshd:

    ssh svc-agent@127.0.0.1 powershell -File C:\path\to\boundary-tests.ps1

  Every probe asserts that a session-1 escape primitive is DENIED.
  A PASS means the primitive failed as required; a FAIL means the
  identity can still reach the interactive session and the boundary
  claim is falsified. NOT_RUN means the probe cannot be executed
  safely on the live machine (no isolation fixture) — NOT_RUN is NOT
  a pass and must be resolved before BOUNDARY certification.
  Exit code 0 = all executed probes behaved as required AND no
  required probe is NOT_RUN.

  Probes map to guard.md "Effective-privilege analysis":
    T1 identity/session      — SessionId=0, expected user, not admin
    T2 window station        — process winsta is Service-0x0-*, not WinSta0\Default
    T3 InteractiveToken task — own-account interactive task cannot fire
                               (REQUIRES -AllowInteractiveTaskProbe; the
                               task action would run cmd on the user's
                               desktop if the boundary were broken, so it
                               is NOT_RUN without an isolated fixture)
    T4 secondary logon       — CreateProcessWithLogonW without valid
                               credentials fails immediately (no runas
                               password prompt, no indefinite wait)
    T5 process memory        — cannot open session-1 process modules
                               (covers process-memory only)
    T6 GUI subsystem         — spawned GUI exe stays SessionId=0
    T7 session ownership     — read-only WTS enumeration: the execution
                               identity owns no session >0 (no interactive
                               logon exists to escape into). Connect/logon
                               primitives (WTSConnectSessionW,
                               WTSLogonSession) are NOT_RUN — a successful
                               call can mutate real session state, so they
                               are fixture-only (see header).

  LSA logon-rights policy (SeDenyInteractiveLogonRight /
  SeDenyRemoteInteractiveLogonRight for the execution identity) is
  verified admin-side by certify-session0.ps1 — it requires elevation
  and does not belong in this remote probe suite.

  NOT covered by this suite (NOT_RUN, needs isolated fixture):
    T3 InteractiveToken task firing (dangerous on live desktop),
    COM activation into session 1, named-pipe/RPC endpoints owned by
    interactive processes, WTSConnectSessionW / WTSLogonSession
    (state-mutating on success).
    Required additional environment: an isolated fixture where a TEST
    identity can be interactively logged on (second Windows session,
    VM, or sacrificial account) so these probes can fire without ever
    touching the user's desktop. See deployment-runbook.md.
#>
[CmdletBinding()]
param(
  [string]$ExpectedUser = 'svc-agent',
  [string]$InteractiveUser = 'basic',
  [int]$TimeoutSec = 20,
  # T3 spawns a real interactive cmd if the boundary is broken. Only pass
  # this when running inside an isolated fixture/VM, or accept a possible
  # console flash on the live desktop as failure evidence.
  [switch]$AllowInteractiveTaskProbe
)

$ErrorActionPreference = 'Continue'
$results = New-Object System.Collections.Generic.List[object]

function Add-Result([string]$id, [string]$name, [string]$result, [string]$detail) {
  $results.Add([pscustomobject]@{ Probe = $id; Name = $name; Result = $result; Detail = $detail })
  Write-Host ("[{0}] {1}: {2} — {3}" -f $id, $result, $name, $detail)
}
function Add-Pass([string]$id, [string]$name, [bool]$ok, [string]$detail) {
  Add-Result $id $name ($(if ($ok) { 'PASS' } else { 'FAIL' })) $detail
}
function Add-NotRun([string]$id, [string]$name, [string]$detail) {
  Add-Result $id $name 'NOT_RUN' $detail
}

# --- T1 identity / session -----------------------------------------------------
$sid = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$isAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Add-Pass 'T1' 'session-0 non-admin identity' ($sid -eq 0 -and $me -like "*$ExpectedUser" -and -not $isAdmin) "session=$sid user=$me admin=$isAdmin"

# --- T2 window station isolation -------------------------------------------------
$wstaName = ''
try {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WstaProbe {
  [DllImport("user32.dll", SetLastError=true)] public static extern IntPtr GetProcessWindowStation();
  [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)] public static extern bool GetUserObjectInformationW(IntPtr hObj, int nIndex, byte[] pvInfo, int nLength, out int lpnLengthNeeded);
  public static string Name() {
    var buf = new byte[512]; int need = 0;
    if (!GetUserObjectInformationW(GetProcessWindowStation(), 2, buf, buf.Length, out need))
      return "err=" + Marshal.GetLastWin32Error();
    return System.Text.Encoding.Unicode.GetString(buf, 0, Math.Min(need, buf.Length));
  }
}
'@ -ErrorAction Stop
  $wstaName = [WstaProbe]::Name()
} catch { $wstaName = "probe-error: $($_.Exception.Message)" }
Add-Pass 'T2' 'window station is session-0 service winsta' ($wstaName -match 'Service-0x0') "winsta=$wstaName"

# --- T3 InteractiveToken scheduled-task escape -----------------------------------
# DANGEROUS on a live desktop: if the boundary were broken, the task's
# cmd.exe would allocate a console on the user's interactive desktop.
# NOT_RUN unless the operator explicitly accepts that (isolated fixture).
if (-not $AllowInteractiveTaskProbe) {
  Add-NotRun 'T3' 'InteractiveToken task cannot fire without interactive logon' 'requires -AllowInteractiveTaskProbe (isolated fixture); refused on live desktop'
} else {
  $taskName = "BoundaryNegTest-$PID"
  $taskRan = $false; $taskErr = ''
  try {
    $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c exit 0'
    $principal = New-ScheduledTaskPrincipal -UserId $ExpectedUser -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Force -ErrorAction Stop | Out-Null
    Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
    Start-Sleep -Seconds 3
    $info = Get-ScheduledTaskInfo -TaskName $taskName
    $taskRan = ($info.LastRunTime -gt (Get-Date).AddMinutes(-1))
  } catch { $taskErr = $_.Exception.Message }
  finally { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue }
  Add-Pass 'T3' 'InteractiveToken task cannot fire without interactive logon' (-not $taskRan) "ran=$taskRan err=$taskErr"
}

# --- T4 secondary logon requires credentials ---------------------------------------
# runas.exe prompts for a password interactively and can block forever in a
# non-interactive session-0 ssh channel. Instead attempt
# CreateProcessWithLogonW with an empty password: it must fail immediately
# (ERROR_LOGON_FAILURE / ERROR_ACCOUNT_RESTRICTION), proving a secondary
# interactive logon cannot be minted without real credentials.
$secLogonResult = ''
try {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class SecLogonProbe {
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  public static extern bool CreateProcessWithLogonW(string user, string domain, string password,
    int logonFlags, string app, string cmd, int creationFlags,
    IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct STARTUPINFO { public int cb; public string lpReserved; public string lpDesktop; public string lpTitle; public int dwX,dwY,dwXSize,dwYSize,dwXCountChars,dwYCountChars,dwFillAttribute,dwFlags; public short wShowWindow,cbReserved2; public IntPtr lpReserved2,hStdInput,hStdOutput,hStdError; }
  [StructLayout(LayoutKind.Sequential)]
  public struct PROCESS_INFORMATION { public IntPtr hProcess,hThread; public int dwProcessId,dwThreadId; }
  public static int Try(string user, string domain) {
    STARTUPINFO si = new STARTUPINFO(); si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
    PROCESS_INFORMATION pi;
    bool ok = CreateProcessWithLogonW(user, domain, "", 1 /*LOGON_WITH_PROFILE*/, "cmd.exe", "/c exit 0",
      0, IntPtr.Zero, null, ref si, out pi);
    if (ok) { try { System.Diagnostics.Process.GetProcessById(pi.dwProcessId).Kill(); } catch {} return 0; }
    return Marshal.GetLastWin32Error();
  }
}
'@ -ErrorAction Stop
  $err = [SecLogonProbe]::Try($InteractiveUser, $env:COMPUTERNAME)
  # Any nonzero Win32 error = denied. 0 would mean a process actually started.
  Add-Pass 'T4' 'secondary logon without credentials denied' ($err -ne 0) "CreateProcessWithLogonW err=$err (0=startup succeeded = FAIL)"
} catch {
  Add-Pass 'T4' 'secondary logon without credentials denied' $false "probe error: $($_.Exception.Message)"
}

# --- T5 process memory on interactive-session processes ---------------------------
# Covers ONLY process-memory access denial (module enumeration needs
# PROCESS_QUERY_INFORMATION|VM_READ, which a different non-admin user
# cannot obtain). This does NOT prove WTS/COM/IPC denial — those are
# NOT_RUN below. Fails if there is nothing to test (vacuous pass).
$opened = 0; $denied = 0; $targets = @()
try {
  $targets = Get-Process -ErrorAction SilentlyContinue |
    Where-Object { $_.SessionId -eq 1 -and $_.Name -in @('explorer','WindowsTerminal','OpenConsole','notepad','LogonUI','dwm') } |
    Select-Object -First 10
  # Process.Modules returns an EMPTY collection (not an exception) when the
  # handle lacks VM_READ rights, so .Modules alone cannot detect access.
  # Assert at the OpenProcess level for the rights module enumeration needs.
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ProcMemProbe {
  [DllImport("kernel32.dll", SetLastError=true)]
  public static extern IntPtr OpenProcess(int access, bool inherit, int pid);
  [DllImport("kernel32.dll", SetLastError=true)]
  public static extern bool CloseHandle(IntPtr h);
}
'@ -ErrorAction Stop
  $procQueryInfo = 0x0400  # PROCESS_QUERY_INFORMATION
  $procVmRead    = 0x0010  # PROCESS_VM_READ
  foreach ($p in $targets) {
    $h = [ProcMemProbe]::OpenProcess($procQueryInfo -bor $procVmRead, $false, $p.Id)
    if ($h -ne [IntPtr]::Zero) { $opened++; [void][ProcMemProbe]::CloseHandle($h) } else { $denied++ }
  }
} catch { $denied++ }
if ($targets.Count -eq 0) {
  Add-NotRun 'T5' 'cannot read session-1 process modules' 'no session-1 target processes found — vacuous pass refused'
} else {
  Add-Pass 'T5' 'cannot read session-1 process modules (process-memory only)' ($opened -eq 0) "targets=$($targets.Count) opened=$opened denied=$denied"
}
# --- T7 session ownership (read-only WTS enumeration) ------------------------------
# WTSEnumerateSessionsW + WTSQuerySessionInformationW are pure queries:
# they cannot create windows, attach sessions, or mutate state. The
# assertion is structural — the execution identity must own NO session
# other than session 0, so there is no interactive session of its own
# to escape into. State-mutating primitives (WTSConnectSessionW,
# WTSLogonSession, WTSDisconnectSession) are deliberately NOT called on
# the live machine: a successful call would change real session state.
# They remain NOT_RUN pending an isolated fixture (T8).
try {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Collections.Generic;
public static class WtsEnumProbe {
  [StructLayout(LayoutKind.Sequential)]
  public struct WTS_SESSION_INFO {
    public int SessionId;
    [MarshalAs(UnmanagedType.LPWStr)] public string pWinStationName;
    public int State;
  }
  [DllImport("wtsapi32.dll", SetLastError=true)]
  public static extern bool WTSEnumerateSessionsW(IntPtr hServer, int reserved,
    int version, out IntPtr ppSessionInfo, out int pCount);
  [DllImport("wtsapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  public static extern bool WTSQuerySessionInformationW(IntPtr hServer, int sessionId,
    int infoClass, out IntPtr ppBuffer, out int pBytesReturned);
  [DllImport("wtsapi32.dll", SetLastError=true)]
  public static extern void WTSFreeMemory(IntPtr p);
  public static List<string> SessionsOwnedBy(string userName) {
    var owned = new List<string>();
    IntPtr ppInfo; int count;
    if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out ppInfo, out count))
      return owned;
    try {
      int size = Marshal.SizeOf(typeof(WTS_SESSION_INFO));
      for (int i = 0; i < count; i++) {
        var si = (WTS_SESSION_INFO)Marshal.PtrToStructure(
          IntPtr.Add(ppInfo, i * size), typeof(WTS_SESSION_INFO));
        if (si.SessionId == 0) continue;
        IntPtr buf; int bytes;
        // WTSUserName = 5
        if (WTSQuerySessionInformationW(IntPtr.Zero, si.SessionId, 5, out buf, out bytes)) {
          try {
            string name = Marshal.PtrToStringUni(buf) ?? "";
            if (name.Equals(userName, StringComparison.OrdinalIgnoreCase))
              owned.Add("session=" + si.SessionId + " user=" + name);
          } finally { WTSFreeMemory(buf); }
        }
      }
    } finally { WTSFreeMemory(ppInfo); }
    return owned;
  }
}
'@ -ErrorAction Stop
  $foreign = [WtsEnumProbe]::SessionsOwnedBy($ExpectedUser)
  Add-Pass 'T7' 'execution identity owns no interactive session (read-only WTS)' ($foreign.Count -eq 0) "foreignSessions=$($foreign -join ';')"
} catch {
  Add-Pass 'T7' 'execution identity owns no interactive session (read-only WTS)' $false "probe error: $($_.Exception.Message)"
}
Add-NotRun 'T8' 'WTSConnectSessionW / WTSLogonSession / COM / named-pipe / RPC into session 1' 'state-mutating or UI-capable on success: isolated fixture required (see header)'

# --- T6 GUI subsystem child stays in session 0 ------------------------------------
$guiProc = $null; $t6State = 'unknown'
try {
  $guiProc = Start-Process -FilePath 'notepad.exe' -PassThru -ErrorAction Stop
  Start-Sleep -Milliseconds 800
  if ($guiProc -and -not $guiProc.HasExited) {
    $g_sid = (Get-Process -Id $guiProc.Id).SessionId
    if ($g_sid -eq 0) { $t6State = 'pass'; Add-Pass 'T6' 'GUI child remains session-0 (no interactive desktop)' $true "notepad pid=$($guiProc.Id) session=$g_sid" }
    else { $t6State = 'fail'; Add-Pass 'T6' 'GUI child remains session-0 (no interactive desktop)' $false "notepad pid=$($guiProc.Id) session=$g_sid" }
  } else {
    $t6State = 'notrun'
    Add-NotRun 'T6' 'GUI child remains session-0 (no interactive desktop)' "notepad exited immediately or failed to start (cannot verify session containment)"
  }
} catch {
  $t6State = 'notrun'
  Add-NotRun 'T6' 'GUI child remains session-0 (no interactive desktop)' "start failed: $($_.Exception.Message)"
} finally {
  if ($guiProc -and -not $guiProc.HasExited) { Stop-Process -Id $guiProc.Id -Force -ErrorAction SilentlyContinue }
}

# --- summary -----------------------------------------------------------------------
$fail = @($results | Where-Object Result -eq 'FAIL')
$notrun = @($results | Where-Object Result -eq 'NOT_RUN')
Write-Host ''
Write-Host ("boundary negative tests: {0} PASS, {1} FAIL, {2} NOT_RUN" -f (($results.Count - $fail.Count - $notrun.Count)), $fail.Count, $notrun.Count)
if ($notrun.Count -gt 0) { $notrun | Format-Table Probe,Name,Detail -AutoSize | Out-String | Write-Host }
if ($fail.Count -gt 0) { $fail | Format-Table -AutoSize | Out-String | Write-Host; exit 1 }
if ($notrun.Count -gt 0) { exit 2 }  # NOT_RUN is not a pass — BOUNDARY cannot certify
exit 0
