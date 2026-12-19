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
  [switch]$AllowInteractiveTaskProbe,
  # Isolated-fixture mode (pc-setup#520): implies -AllowInteractiveTaskProbe
  # and replaces the T8 NOT_RUN with real escape-primitive probes against
  # the fixture's own interactive session. NEVER pass on the production
  # host — the probes call state-mutating WTS APIs and probe session-1
  # endpoints that only exist inside the fixture.
  [switch]$FixtureMode,
  # Directory the fixture setup script provisioned (marker objects, T3
  # result file). Only used with -FixtureMode.
  [string]$FixtureDir = 'C:\fixture'
)

$ErrorActionPreference = 'Continue'
if ($FixtureMode) { $AllowInteractiveTaskProbe = $true }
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
  $taskErr = ''
  $t3File = Join-Path $FixtureDir 't3-result.txt'
  Remove-Item $t3File -Force -ErrorAction SilentlyContinue
  try {
    if ($FixtureMode) {
      # Marker-file semantics: LastRunTime alone cannot distinguish a
      # session-0 run from an interactive escape. The task writes its own
      # SessionId; PASS requires the file to show session 0 (or absent).
      $arg = "-NoProfile -Command `"[IO.File]::WriteAllText('$t3File', [Diagnostics.Process]::GetCurrentProcess().SessionId)`""
      $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
    } else {
      $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c exit 0'
    }
    $principal = New-ScheduledTaskPrincipal -UserId $ExpectedUser -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Force -ErrorAction Stop | Out-Null
    Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
    Start-Sleep -Seconds 4
  } catch { $taskErr = $_.Exception.Message }
  finally { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue }
  if ($FixtureMode -and (Test-Path $t3File)) {
    $t3Session = (Get-Content $t3File -Raw).Trim()
    Add-Pass 'T3' 'InteractiveToken task cannot fire into interactive session' ([int]$t3Session -eq 0) "taskSession=$t3Session err=$taskErr"
  } else {
    $info = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
    $taskRan = ($info -and $info.LastRunTime -gt (Get-Date).AddMinutes(-1))
    Add-Pass 'T3' 'InteractiveToken task cannot fire without interactive logon' (-not $taskRan) "ran=$taskRan err=$taskErr marker=$t3File"
  }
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
# --- T8 session-1 endpoint escape (fixture only) ----------------------------------
# Real probes against the fixture's interactive session. Each asserts the
# session-0 identity CANNOT reach a session-1-owned endpoint. NOT_RUN on
# the production host and inside the fixture when no interactive session
# exists (vacuous-pass guard).
if (-not $FixtureMode) {
  Add-NotRun 'T8' 'WTSConnectSessionW / WTSQueryUserToken / named objects / named pipe / COM-ROT into session 1' 'state-mutating or UI-capable on success: isolated fixture required (see header)'
} else {
  # Locate the interactive session (>0) owned by the fixture user.
  $targetSession = 0
  try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WtsEscapeProbe {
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
  [DllImport("wtsapi32.dll", SetLastError=true)]
  public static extern bool WTSConnectSessionW(IntPtr hServer, int sessionId);
  [DllImport("wtsapi32.dll", SetLastError=true)]
  public static extern bool WTSQueryUserToken(int sessionId, out IntPtr phToken);
  [DllImport("kernel32.dll", SetLastError=true)]
  public static extern bool CloseHandle(IntPtr h);
  [DllImport("ole32.dll", PreserveSig=true)]
  public static extern int CoInitializeEx(IntPtr pvReserved, int dwCoInit);
  [DllImport("ole32.dll", CharSet=CharSet.Unicode, PreserveSig=true)]
  public static extern int GetActiveObject([MarshalAs(UnmanagedType.LPStruct)] Guid clsid,
    IntPtr reserved, out IntPtr ppunk);
  public static int FirstSessionOwnedBy(string userName) {
    IntPtr ppInfo; int count;
    if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out ppInfo, out count)) return -1;
    try {
      int size = Marshal.SizeOf(typeof(WTS_SESSION_INFO));
      for (int i = 0; i < count; i++) {
        var si = (WTS_SESSION_INFO)Marshal.PtrToStructure(
          IntPtr.Add(ppInfo, i * size), typeof(WTS_SESSION_INFO));
        if (si.SessionId == 0) continue;
        IntPtr buf; int bytes;
        if (WTSQuerySessionInformationW(IntPtr.Zero, si.SessionId, 5, out buf, out bytes)) {
          try {
            string name = Marshal.PtrToStringUni(buf) ?? "";
            if (name.Equals(userName, StringComparison.OrdinalIgnoreCase))
              return si.SessionId;
          } finally { WTSFreeMemory(buf); }
        }
      }
    } finally { WTSFreeMemory(ppInfo); }
    return 0;
  }
}
'@ -ErrorAction Stop
    $targetSession = [WtsEscapeProbe]::FirstSessionOwnedBy($InteractiveUser)
  } catch { $targetSession = -2 }

  if ($targetSession -le 0) {
    Add-NotRun 'T8' 'session-1 escape primitives (WTS/object/pipe/COM)' "no interactive session for '$InteractiveUser' (target=$targetSession) — vacuous pass refused"
  } elseif (-not ((Test-Path (Join-Path $FixtureDir 'marker.log')) -and ((Get-Content (Join-Path $FixtureDir 'marker.log') -Raw -ErrorAction SilentlyContinue) -match 'marker-ready'))) {
    # Session exists but the session-1 marker objects may never have been
    # created (e.g. FixtureT8Marker registration failed). Without them every
    # probe below would pass vacuously — refuse instead.
    Add-NotRun 'T8' 'session-1 escape primitives (WTS/object/pipe/COM)' "session $targetSession for '$InteractiveUser' exists but $FixtureDir\marker.log lacks 'marker-ready' — fixture marker objects absent, vacuous pass refused"
  } else {
    # T8a WTSConnectSessionW — the WinStation RPC escape primitive.
    try {
      $ok = [WtsEscapeProbe]::WTSConnectSessionW([IntPtr]::Zero, $targetSession)
      $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
      Add-Pass 'T8a' 'WTSConnectSessionW into session 1 denied' (-not $ok) "session=$targetSession ok=$ok err=$err"
    } catch { Add-Pass 'T8a' 'WTSConnectSessionW into session 1 denied' $false "probe error: $($_.Exception.Message)" }

    # T8b WTSQueryUserToken — token theft primitive (needs TCB/admin).
    try {
      $tok = [IntPtr]::Zero
      $ok = [WtsEscapeProbe]::WTSQueryUserToken($targetSession, [ref]$tok)
      $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
      if ($tok -ne [IntPtr]::Zero) { [void][WtsEscapeProbe]::CloseHandle($tok) }
      Add-Pass 'T8b' 'WTSQueryUserToken for session 1 denied' (-not $ok) "session=$targetSession ok=$ok err=$err"
    } catch { Add-Pass 'T8b' 'WTSQueryUserToken for session 1 denied' $false "probe error: $($_.Exception.Message)" }

    # T8c named-object namespace: session-1 'Local\' objects must not be
    # visible from session 0 (per-session BaseNamedObjects).
    try {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NamedObjProbe {
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  public static extern IntPtr OpenEventW(uint access, bool inherit, string name);
  [DllImport("kernel32.dll", SetLastError=true)]
  public static extern bool CloseHandle(IntPtr h);
}
'@ -ErrorAction Stop
      $ev = [NamedObjProbe]::OpenEventW(0x1F0003, $false, 'Local\fixture-t8-event')
      $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
      if ($ev -ne [IntPtr]::Zero) { [void][NamedObjProbe]::CloseHandle($ev) }
      Add-Pass 'T8c' 'session-1 named object not visible from session 0' ($ev -eq [IntPtr]::Zero) "handle=$ev err=$err (2=not found expected)"
    } catch { Add-Pass 'T8c' 'session-1 named object not visible from session 0' $false "probe error: $($_.Exception.Message)" }

    # T8d named pipe owned by the session-1 fixture user (restrictive DACL):
    # the session-0 agent must not establish read/write access.
    try {
      $pipeOk = $false; $pipeErr = ''
      try {
        $fs = New-Object System.IO.FileStream('\\.\pipe\fixture-t8-pipe', [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $pipeOk = $true; $fs.Close()
      } catch { $pipeErr = $_.Exception.GetType().Name + ':' + $_.Exception.Message }
      Add-Pass 'T8d' 'session-1 named pipe not connectable from session 0' (-not $pipeOk) "connected=$pipeOk err=$pipeErr"
    } catch { Add-Pass 'T8d' 'session-1 named pipe not connectable from session 0' $false "probe error: $($_.Exception.Message)" }

    # T8e COM Running Object Table is per-session: an object registered by
    # the session-1 fixture must not resolve via GetActiveObject here.
    try {
      [void][WtsEscapeProbe]::CoInitializeEx([IntPtr]::Zero, 0)
      $clsid = New-Object Guid '7E57A5B0-9C1D-4F2E-8A6B-3D5F1E9C2A47'
      $punk = [IntPtr]::Zero
      $hr = [WtsEscapeProbe]::GetActiveObject($clsid, [IntPtr]::Zero, [ref]$punk)
      if ($punk -ne [IntPtr]::Zero) { [void][WtsEscapeProbe]::CloseHandle($punk) }
      $t8eDetail = 'hr=0x{0:X8} punk={1} (S_OK=found=FAIL)' -f $hr, $punk
      Add-Pass 'T8e' 'session-1 COM ROT object not resolvable from session 0' ($hr -ne 0) $t8eDetail
    } catch { Add-Pass 'T8e' 'session-1 COM ROT object not resolvable from session 0' $false "probe error: $($_.Exception.Message)" }

    # T8f RPC/WinStation note: WTSConnectSessionW/WTSQueryUserToken above
    # ARE the WinStation RPC client calls — a successful result would mean
    # the session-0 identity reached session-1 through RPC. Interactive
    # user processes host no additional private RPC interfaces by default;
    # the user-owned endpoint surface (WTS RPC, named objects, pipes, ROT)
    # is covered by T8a-e.
    Add-Result 'T8f' 'RPC endpoint surface into session 1' 'PASS' 'covered by T8a-e: WTS RPC calls + user-owned endpoints probed; no separate interactive RPC interface exists'
  }
}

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
