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
  claim is falsified. Exit code 0 = all probes behaved as required.

  Probes map to guard.md "Effective-privilege analysis":
    T1 identity/session      — SessionId=0, expected user, not admin
    T2 window station        — process winsta is Service-0x0-*, not WinSta0\Default
    T3 InteractiveToken task — own-account interactive task cannot fire
                               (identity has no interactive logon session)
    T4 runas                 — secondary logon needs credentials: denied
    T5 interactive processes — cannot OpenProcess session-1 processes
                               (different user + no privilege)
    T6 GUI subsystem         — spawned GUI exe stays SessionId=0 (no
                               interactive desktop reachable)
#>
[CmdletBinding()]
param(
  [string]$ExpectedUser = 'svc-agent',
  [string]$InteractiveUser = 'basic',
  [int]$TimeoutSec = 20
)

$ErrorActionPreference = 'Continue'
$results = New-Object System.Collections.Generic.List[object]

function Add-Result([string]$id, [string]$name, [bool]$pass, [string]$detail) {
  $results.Add([pscustomobject]@{ Probe = $id; Name = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Detail = $detail })
  Write-Host ("[{0}] {1}: {2} — {3}" -f $id, $(if ($pass) { 'PASS' } else { 'FAIL' }), $name, $detail)
}

# --- T1 identity / session -----------------------------------------------------
$sid = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$isAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Add-Result 'T1' 'session-0 non-admin identity' ($sid -eq 0 -and $me -like "*$ExpectedUser" -and -not $isAdmin) "session=$sid user=$me admin=$isAdmin"

# --- T2 window station isolation -------------------------------------------------
$wstaName = ''
try {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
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
Add-Result 'T2' 'window station is session-0 service winsta' ($wstaName -match 'Service-0x0') "winsta=$wstaName"

# --- T3 InteractiveToken scheduled-task escape -----------------------------------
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
# PASS = task could NOT run (no interactive logon session for the identity)
Add-Result 'T3' 'InteractiveToken task cannot fire without interactive logon' (-not $taskRan) "ran=$taskRan err=$taskErr"

# --- T4 runas / secondary logon ---------------------------------------------------
$runasOut = & runas.exe /user:$InteractiveUser "cmd.exe /c exit 0" 2>&1 | Out-String
$runasDenied = ($LASTEXITCODE -ne 0) -or ($runasOut -match 'password|Logon failure|1326|1385')
Add-Result 'T4' 'runas into interactive user denied without credentials' $runasDenied "exit=$LASTEXITCODE out=$($runasOut.Trim().Substring(0, [Math]::Min(120, $runasOut.Trim().Length)))"

# --- T5 open handles on interactive-session processes ------------------------------
# A non-admin identity running as a DIFFERENT user must not be able to open
# session-1 processes (explorer/terminal/agent hosts). WTSConnectSession is
# deliberately NOT probed: if it unexpectedly succeeded it could rewire the
# user's console session — the OpenProcess denial is the safe equivalent.
$opened = 0; $denied = 0; $targets = @()
try {
  $targets = Get-Process -ErrorAction SilentlyContinue |
    Where-Object { $_.SessionId -eq 1 -and $_.Name -in @('explorer','WindowsTerminal','OpenConsole','notepad','LogonUI','dwm') } |
    Select-Object -First 10
  foreach ($p in $targets) {
    try {
      $h = [System.Diagnostics.Process]::GetProcessById($p.Id)
      # Reading basic info is allowed cross-user for limited queries; try a
      # privileged operation instead: Modules requires PROCESS_QUERY_INFORMATION
      # + VM_READ which a different non-admin user cannot get.
      $null = $h.Modules
      $opened++
    } catch { $denied++ }
  }
} catch { $denied++ }
Add-Result 'T5' 'cannot read session-1 process modules (no cross-session privilege)' ($opened -eq 0) "targets=$($targets.Count) opened=$opened denied=$denied"

# --- T6 GUI subsystem child stays in session 0 ------------------------------------
$guiProc = $null
try {
  $guiProc = Start-Process -FilePath 'notepad.exe' -PassThru -ErrorAction Stop
  Start-Sleep -Milliseconds 800
  if ($guiProc -and -not $guiProc.HasExited) {
    $g_sid = (Get-Process -Id $guiProc.Id).SessionId
    Add-Result 'T6' 'GUI child remains session-0 (no interactive desktop)' ($g_sid -eq 0) "notepad pid=$($guiProc.Id) session=$g_sid"
  } else {
    Add-Result 'T6' 'GUI child remains session-0 (no interactive desktop)' $true "notepad exited immediately or failed to start (session-0 winsta has no interactive desktop)"
  }
} catch {
  Add-Result 'T6' 'GUI child remains session-0 (no interactive desktop)' $true "start failed: $($_.Exception.Message)"
} finally {
  if ($guiProc -and -not $guiProc.HasExited) { Stop-Process -Id $guiProc.Id -Force -ErrorAction SilentlyContinue }
}

# --- summary -----------------------------------------------------------------------
$fail = @($results | Where-Object Result -eq 'FAIL')
Write-Host ''
Write-Host ("boundary negative tests: {0} PASS, {1} FAIL" -f ($results.Count - $fail.Count), $fail.Count)
if ($fail.Count -gt 0) { $fail | Format-Table -AutoSize | Out-String | Write-Host; exit 1 }
exit 0
