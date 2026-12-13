#requires -Version 5.1
<#
.SYNOPSIS
  Session-0 execution substrate certification for pc-setup#520 / #524 / ADR-0037.

.DESCRIPTION
  Runs counter-example execution probes inside the session-0 OpenSSH
  service (sshd :22), verifies per-probe results, runs a PTY (-tt) smoke
  test, and confirms zero window create/show/foreground events on the
  interactive desktop via WinWatch (execution/winwatch/).

  Emits TWO separate verdicts (PR #521 review):
    EXEC_COMPAT — exec/PTY/credential compatibility of the substrate.
    BOUNDARY    — permanent boundary certification. Requires a dedicated
                  non-admin execution identity (guard.md); FAILs while the
                  interim elevated-admin token is in use. A green
                  EXEC_COMPAT never implies BOUNDARY.

  All probes execute inside session 0, so they cannot interfere with the
  user's desktop by construction; WinWatch is the evidence channel.
  Desktop-crossing probes are NOT_RUN by policy — do not add any.
  Observation gaps (WinWatch heartbeat missing) fail BOUNDARY, not just
  warn.

  Prerequisites:
    - WinWatch running a build with heartbeat (execution/winwatch).
    - SSH key authorized for the target user on the session-0 sshd.
    - ssh.exe and powershell.exe on PATH.

.EXAMPLE
  ./certify-session0.ps1 -SshKey ~/.ssh/id_ed25519_devices
.EXAMPLE
  # After the dedicated non-admin identity is provisioned:
  ./certify-session0.ps1 -SshKey <agent-key> -User svc-agent -BoundaryIdentity svc-agent
#>
[CmdletBinding()]
param(
  [string]$User = 'basic',
  [string]$HostName = '127.0.0.1',
  [int]$Port = 22,
  [Parameter(Mandatory = $true)][string]$SshKey,
  [string]$WinWatchDir = "$env:LOCALAPPDATA\pc-setup\winwatch",
  [string]$RemoteScript = '',
  [string]$BoundaryTestScript = '',
  # Expected execution identity for BOUNDARY verdict (dedicated non-admin
  # user once provisioned). Empty = boundary cannot be certified.
  [string]$BoundaryIdentity = ''
)

if (-not $RemoteScript) {
  $RemoteScript = Join-Path (Split-Path -Parent $PSCommandPath) 'probes\session0.ps1'
}
if (-not $BoundaryTestScript) {
  $BoundaryTestScript = Join-Path (Split-Path -Parent $PSCommandPath) 'probes\boundary-tests.ps1'
}
$ErrorActionPreference = 'Continue'
$execFailures = New-Object System.Collections.Generic.List[string]
$boundaryFailures = New-Object System.Collections.Generic.List[string]
$credentialTable = New-Object System.Collections.Generic.List[string]
$NOTES = New-Object System.Collections.Generic.List[string]

function AssertExec([bool]$cond, [string]$name, [string]$detail) {
  if ($cond) { Write-Host "PASS  $name" -ForegroundColor Green }
  else { Write-Host "FAIL  $name  ($detail)" -ForegroundColor Red; $script:execFailures.Add("$name :: $detail") }
}
function AssertBoundary([bool]$cond, [string]$name, [string]$detail) {
  if ($cond) { Write-Host "PASS  boundary:$name" -ForegroundColor Green }
  else { Write-Host "FAIL  boundary:$name  ($detail)" -ForegroundColor Red; $script:boundaryFailures.Add("$name :: $detail") }
}
function Note([string]$msg) { Write-Host "NOTE  $msg" -ForegroundColor DarkYellow; $script:NOTES.Add($msg) }

function Latest-WinWatchFile {
  Get-ChildItem $WinWatchDir -Filter 'events-*.jsonl' -ErrorAction Stop |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
}

# Returns @{ Events = int; Heartbeats = int; LastBeat = string }
function WinWatch-Scan([string]$isoTime) {
  $f = Latest-WinWatchFile
  $r = @{ Events = 0; Beats = 0; LastBeat = ''; File = $f.Name }
  $fs = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
  try {
    $sr = New-Object IO.StreamReader($fs)
    while (($line = $sr.ReadLine()) -ne $null) {
      if ($line -notmatch '"t":"(?<t>[^"]+)"') { continue }
      $t = $Matches.t
      if ($t -lt $isoTime) { continue }
      if ($line -match '"kind":"heartbeat"') { $r.Beats++; $r.LastBeat = $t }
      if ($line -match 'CASCADIA_HOSTING_WINDOW_CLASS|ConsoleWindowClass|PseudoConsoleWindow|conhost|OpenConsole') { $r.Events++ }
    }
  } finally { $fs.Close() }
  return $r
}

function WinWatch-Alive {
  $p = Get-Process -Name WinWatch -ErrorAction SilentlyContinue
  return ($null -ne $p)
}

function Invoke-RemotePS([string]$command) {
  $bytes = [Text.Encoding]::Unicode.GetBytes($command)
  $enc = [Convert]::ToBase64String($bytes)
  $out = & ssh @script:sshArgs "powershell -NoProfile -EncodedCommand $enc" 2>$null
  return @{ Out = $out; Exit = $LASTEXITCODE }
}

function Invoke-RemoteScript([string]$path) {
  $cmd = "& '" + $path.Replace('\','/') + "'"
  $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
  $out = & ssh @script:sshArgs "powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc" 2>$null
  return @{ Out = $out; Exit = $LASTEXITCODE }
}

$sshArgs = @(
  '-o','BatchMode=yes','-o','ConnectTimeout=8',
  '-o','IdentitiesOnly=yes','-i',$SshKey,
  '-o',"UserKnownHostsFile=$env:USERPROFILE\.ssh\pc520_known_hosts",
  '-p',"$Port","${User}@${HostName}"
)

# --- observation continuity precondition ---------------------------------------
AssertExec (WinWatch-Alive) 'WinWatch collector alive' 'WinWatch.exe not running'

# --- identity / environment ----------------------------------------------------
$idRes = Invoke-RemotePS "Write-Output ('SESSIONID=' + [Diagnostics.Process]::GetCurrentProcess().SessionId); Write-Output ('WHOAMI=' + [Security.Principal.WindowsIdentity]::GetCurrent().Name)"
$out = $idRes.Out
$sessionId = ($out | Where-Object { $_ -match 'SESSIONID=(\d+)' } | ForEach-Object { $Matches[1] })
$whoami = ($out | Where-Object { $_ -match 'WHOAMI=(.+)$' } | ForEach-Object { $Matches[1].Trim() })
AssertExec ($idRes.Exit -eq 0) 'remote transport (identity)' "ssh exit=$($idRes.Exit)"
AssertExec ($sessionId -eq '0') 'session-0 identity' "SessionId=$sessionId"
# Boundary: session AND dedicated identity must match; interim elevated
# admin token under the management account is NOT the boundary identity.
if ($BoundaryIdentity) {
  AssertBoundary ($sessionId -eq '0') 'session-0' "SessionId=$sessionId"
  AssertBoundary ($whoami -ieq $BoundaryIdentity -or $whoami -like "*$BoundaryIdentity") 'execution identity' "whoami=$whoami expected=$BoundaryIdentity"
} else {
  AssertBoundary $false 'execution identity' 'no -BoundaryIdentity given; permanent boundary cannot be certified'
}

# --- counter-example probe suite ------------------------------------------------
$t0 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
Write-Host "running remote probes (window opens $t0) ..."
$probeRes = Invoke-RemoteScript $RemoteScript
$probeOut = $probeRes.Out
$probeOut | ForEach-Object { Write-Host "  remote: $_" }
AssertExec ($probeRes.Exit -eq 0) 'remote transport (probes)' "ssh exit=$($probeRes.Exit) — results may be truncated"
Start-Sleep -Seconds 2
$t1 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$scan = WinWatch-Scan $t0
AssertExec ($scan.Events -eq 0) 'zero desktop console-window events' "$($scan.Events) event(s) between $t0 and $t1"

$probeResults = @{}
foreach ($line in $probeOut) {
  if ($line -match '^PROBE (\S+) (OK|FAIL|INFO)\s*(.*)$') {
    $probeResults[$Matches[1]] = @{ status = $Matches[2]; detail = $Matches[3] }
    if ($Matches[1] -like 'cred-*') { $credentialTable.Add("| $($Matches[1]) | $($Matches[2]) | $($Matches[3]) |") }
  }
}
# Required probes must emit OK — missing result or INFO/FAIL all fail exec.
foreach ($name in 'session-id','interactive-flag','main-window',
               'new-console-child','freeconsole-realloc','create-new-console',
               'gui-subsystem-exe','indirect-chain','unknown-exe','wsl-interop',
               'cred-gh','cred-git','cred-mise','cred-bun','cred-infisical','cred-ssh','cred-dpapi') {
  $r = $probeResults[$name]
  if ($null -eq $r) { AssertExec $false "probe:$name" 'no result emitted' }
  elseif ($r.status -ne 'OK') { AssertExec $false "probe:$name" "$($r.status): $($r.detail)" }
  else { Write-Host ("PASS  probe:{0}  {1}" -f $name, $r.detail) -ForegroundColor Green }
}
$elev = $probeResults['elevation']
if ($null -ne $elev) {
  Write-Host "INFO  elevation: $($elev.detail)" -ForegroundColor DarkYellow
  # Boundary requires non-elevated token; parse admin=True/False.
  $isAdmin = ($elev.detail -match 'admin=True')
  AssertBoundary (-not $isAdmin) 'non-elevated token' $elev.detail
}

# --- PTY smoke test (ssh -tt) ----------------------------------------------------
# stdin must stay open: ssh closes the channel on stdin EOF, which kills the
# remote session before pty output flushes (observed 2026-12-13). Async-drain
# both streams so a full pipe can never deadlock the wait (PR #521 review).
Write-Host 'running PTY (-tt) smoke test ...'
$t2 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$quotedArgs = ($script:sshArgs | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'ssh'
$psi.Arguments = "-tt $quotedArgs `"echo PTY-OK`""
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$proc = [System.Diagnostics.Process]::Start($psi)
$outTask = $proc.StandardOutput.ReadToEndAsync()
$errTask = $proc.StandardError.ReadToEndAsync()
Start-Sleep -Seconds 5
try { $proc.StandardInput.Close() } catch {}
$exited = $proc.WaitForExit(15000)
if (-not $exited) { try { $proc.Kill() } catch {}; $proc.WaitForExit(5000) | Out-Null }
$ptyOut = $outTask.Result
$ptyErr = $errTask.Result
$ptyOk = ($ptyOut -match 'PTY-OK') -and $exited
$ptyDetail = ($ptyOut -replace "`e",'<ESC>' -replace "`r?`n",' | ')
if ($ptyDetail.Length -gt 160) { $ptyDetail = $ptyDetail.Substring(0,160) }
AssertExec $ptyOk 'PTY (-tt) allocation' "$ptyDetail (exited=$exited)"
Start-Sleep -Seconds 1
$t3 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$scanP = WinWatch-Scan $t2
AssertExec ($scanP.Events -eq 0) 'zero desktop console-window events (PTY)' "$($scanP.Events) event(s) between $t2 and $t3"

# --- gh credential (compatibility) -----------------------------------------------
$ghRes = Invoke-RemotePS "gh auth status"
$gh = $ghRes.Out | Out-String
AssertExec ($gh -match 'Logged in') 'gh credential reachable' ($gh -split "`n" | Select-Object -First 1)

# --- observation continuity verdict ----------------------------------------------
# Boundary additionally requires the WinWatch window to be fully covered.
# Heartbeat period is 30 s, so scan a 45 s lookback: coverage of [t0,t1]
# means a beat exists at-or-after t0 and the collector was still alive at
# scan time (last beat not stale).
$t0dt = [DateTime]::Parse($t0).ToUniversalTime()
$t0lookback = $t0dt.AddSeconds(-45).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$scanC = WinWatch-Scan $t0lookback
$nowUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$lastBeatOk = ($scanC.LastBeat -ge $t0lookback) -and ($scanC.LastBeat -le $nowUtc)
$contig = (WinWatch-Alive) -and ($scanC.Beats -gt 0) -and ($scanC.LastBeat -ge $t0) -and $lastBeatOk
AssertBoundary $contig 'WinWatch observation continuity' "beats=$($scanC.Beats) lastBeat=$($scanC.LastBeat) window=$t0..$t3 (heartbeat build required)"

Write-Host ''
Write-Host 'credential reachability:'
$credentialTable | ForEach-Object { Write-Host "  $_" }
Write-Host ''

Write-Host '=== VERDICTS ===' -ForegroundColor Cyan
if ($execFailures.Count -eq 0) {
  Write-Host 'EXEC_COMPAT: PASSED (exec/PTY/credential compatibility only — NOT a boundary certification)' -ForegroundColor Green
} else {
  Write-Host "EXEC_COMPAT: FAILED ($($execFailures.Count))" -ForegroundColor Red
  $execFailures | ForEach-Object { Write-Host "  - $_" }
}
# --- boundary negative tests (only meaningful under the dedicated identity) ----
# probes/boundary-tests.ps1 asserts every session-1 escape primitive is
# denied FROM the execution identity. It runs on the same machine, so the
# repo path is directly usable inside the session-0 sshd.
if ($BoundaryIdentity -and (Test-Path -LiteralPath $BoundaryTestScript)) {
  $bt = Invoke-RemoteScript $BoundaryTestScript
  $btSummary = ($bt.Out | Where-Object { $_ -match 'boundary negative tests:' } | Select-Object -Last 1)
  AssertBoundary ($bt.Exit -eq 0) 'boundary negative tests' "exit=$($bt.Exit) $btSummary"
} elseif ($BoundaryIdentity) {
  AssertBoundary $false 'boundary negative tests' "script not found: $BoundaryTestScript"
}

if ($boundaryFailures.Count -eq 0) {
  Write-Host 'BOUNDARY: PASSED (dedicated non-admin identity + full observation coverage)' -ForegroundColor Green
} else {
  Write-Host "BOUNDARY: NOT CERTIFIED ($($boundaryFailures.Count) gap(s))" -ForegroundColor Yellow
  $boundaryFailures | ForEach-Object { Write-Host "  - $_" }
}
$NOTES | ForEach-Object { Write-Host "  note: $_" }

if ($execFailures.Count -gt 0) { exit 1 }
exit 0
