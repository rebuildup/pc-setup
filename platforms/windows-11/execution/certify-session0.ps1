#requires -Version 5.1
<#
.SYNOPSIS
  Session-0 execution substrate certification for pc-setup#520 / #524 / ADR-0037.

.DESCRIPTION
  Runs counter-example execution probes inside the session-0 OpenSSH
  service (sshd :22), verifies per-probe results, runs a PTY (-tt) smoke
  test, optionally runs the boundary negative-test suite, and confirms
  zero desktop-window events via WinWatch (execution/winwatch/).

  Emits TWO separate verdicts (PR #521 review):
    EXEC_COMPAT — exec/PTY/credential compatibility of the substrate.
    BOUNDARY    — permanent boundary certification. Requires a dedicated
                  non-admin execution identity (guard.md); FAILs while the
                  interim elevated-admin token is in use. A green
                  EXEC_COMPAT never implies BOUNDARY.

  Exit codes: 0 = both verdicts passed (or boundary not requested);
              1 = EXEC_COMPAT failures; 2 = BOUNDARY failures/not-run.
  A machine-readable verdict JSON is written next to the WinWatch events.

  All probes execute inside session 0, so they cannot interfere with the
  user's desktop by construction; WinWatch is the evidence channel.
  Desktop-crossing probes are NOT_RUN by policy — do not add any.
  Observation gaps (WinWatch heartbeat missing/stale/irregular) fail
  BOUNDARY, not just warn.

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
  [string]$BoundaryIdentity = '',
  # Forwarded to boundary-tests.ps1: permits the dangerous T3 probe that
  # would spawn an interactive cmd if the boundary were broken. Only for
  # isolated fixtures — see probes/boundary-tests.ps1.
  [switch]$AllowInteractiveTaskProbe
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
$boundaryResults = New-Object System.Collections.Generic.List[object]

function AssertExec([bool]$cond, [string]$name, [string]$detail) {
  if ($cond) { Write-Host "PASS  $name" -ForegroundColor Green }
  else { Write-Host "FAIL  $name  ($detail)" -ForegroundColor Red; $script:execFailures.Add("$name :: $detail") }
}
function AssertBoundary([bool]$cond, [string]$name, [string]$detail) {
  if ($cond) { Write-Host "PASS  boundary:$name" -ForegroundColor Green }
  else { Write-Host "FAIL  boundary:$name  ($detail)" -ForegroundColor Red; $script:boundaryFailures.Add("$name :: $detail") }
}
function Note([string]$msg) { Write-Host "NOTE  $msg" -ForegroundColor DarkYellow; $script:NOTES.Add($msg) }

# Scans EVERY events-*.jsonl file written since $sinceIso (rotation-safe:
# not just the latest file). Returns per-kind counts and console-class
# event count plus heartbeat statistics over the window.
function WinWatch-Scan([string]$sinceIso) {
  $r = @{ Events = 0; ConsoleEvents = 0; Beats = 0; LastBeat = '';
          FirstBeat = ''; MaxBeatGapSec = 0; Files = @() }
  $beats = New-Object System.Collections.Generic.List[datetime]
  $files = Get-ChildItem $WinWatchDir -Filter 'events-*.jsonl' -ErrorAction Stop |
    Where-Object { $_.LastWriteTimeUtc -ge ([DateTime]::Parse($sinceIso).ToUniversalTime().AddMinutes(-5)) }
  foreach ($f in $files) {
    $r.Files += $f.Name
    $fs = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
    try {
      $sr = New-Object IO.StreamReader($fs)
      while (($line = $sr.ReadLine()) -ne $null) {
        if ($line -notmatch '"t":"(?<t>[^"]+)"') { continue }
        $t = $Matches.t
        if ($t -lt $sinceIso) { continue }
        if ($line -match '"kind":"heartbeat"') {
          $r.Beats++
          $beats.Add([DateTime]::Parse($t).ToUniversalTime())
          if (-not $r.FirstBeat -or $t -lt $r.FirstBeat) { $r.FirstBeat = $t }
          if (-not $r.LastBeat -or $t -gt $r.LastBeat) { $r.LastBeat = $t }
          continue
        }
        if ($line -match '"kind":"(win_create|win_show|foreground)"') {
          $r.Events++
          if ($line -match 'CASCADIA_HOSTING_WINDOW_CLASS|ConsoleWindowClass|PseudoConsoleWindow|conhost|OpenConsole') { $r.ConsoleEvents++ }
        }
      }
    } finally { $fs.Close() }
  }
  if ($beats.Count -gt 1) {
    $sorted = $beats | Sort-Object
    for ($i = 1; $i -lt $sorted.Count; $i++) {
      $gap = ($sorted[$i] - $sorted[$i-1]).TotalSeconds
      if ($gap -gt $r.MaxBeatGapSec) { $r.MaxBeatGapSec = $gap }
    }
  }
  return $r
}

function WinWatch-Alive {
  return ($null -ne (Get-Process -Name WinWatch -ErrorAction SilentlyContinue))
}

function Resolve-LocalSid([string]$name) {
  # Strict SID resolution: name alone is not an identity proof.
  try {
    $nt = New-Object Security.Principal.NTAccount("$env:COMPUTERNAME\$name")
    return $nt.Translate([Security.Principal.SecurityIdentifier]).Value
  } catch {
    try { return (Get-LocalUser -Name $name -ErrorAction Stop).SID.Value }
    catch { return $null }
  }
}

function Invoke-RemotePS([string]$command) {
  $bytes = [Text.Encoding]::Unicode.GetBytes($command)
  $enc = [Convert]::ToBase64String($bytes)
  $out = & ssh @script:sshArgs "powershell -NoProfile -EncodedCommand $enc" 2>$null
  return @{ Out = $out; Exit = $LASTEXITCODE }
}

function Invoke-RemoteScript([string]$path, [string]$extraArgs = '') {
  $cmd = "& '" + $path.Replace('\','/') + "'" + $(if ($extraArgs) { ' ' + $extraArgs } else { '' })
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

# Observation window opens BEFORE any probe so every executed test is covered.
$t0 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')

# --- observation continuity precondition ---------------------------------------
AssertExec (WinWatch-Alive) 'WinWatch collector alive' 'WinWatch.exe not running'

# --- identity / environment ----------------------------------------------------
$idRes = Invoke-RemotePS "Write-Output ('SESSIONID=' + [Diagnostics.Process]::GetCurrentProcess().SessionId); Write-Output ('WHOAMI=' + [Security.Principal.WindowsIdentity]::GetCurrent().Name); Write-Output ('SID=' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)"
$out = $idRes.Out
$sessionId = ($out | Where-Object { $_ -match 'SESSIONID=(\d+)' } | ForEach-Object { $Matches[1] })
$whoami = ($out | Where-Object { $_ -match 'WHOAMI=(.+)$' } | ForEach-Object { $Matches[1].Trim() })
$remoteSid = ($out | Where-Object { $_ -match 'SID=(S-1-[\d-]+)' } | ForEach-Object { $Matches[1].Trim() })
AssertExec ($idRes.Exit -eq 0) 'remote transport (identity)' "ssh exit=$($idRes.Exit)"
AssertExec ($sessionId -eq '0') 'session-0 identity' "SessionId=$sessionId"

# --- counter-example probe suite ------------------------------------------------
Write-Host "running remote probes (window opens $t0) ..."
$probeRes = Invoke-RemoteScript $RemoteScript
$probeOut = $probeRes.Out
$probeOut | ForEach-Object { Write-Host "  remote: $_" }
AssertExec ($probeRes.Exit -eq 0) 'remote transport (probes)' "ssh exit=$($probeRes.Exit) — results may be truncated"
Start-Sleep -Seconds 2
$scan = WinWatch-Scan $t0
AssertExec ($scan.ConsoleEvents -eq 0) 'zero desktop console-window events' "$($scan.ConsoleEvents) console-class event(s) between $t0 and now (all event files)"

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
$elevAdmin = $null
if ($null -ne $elev) {
  Write-Host "INFO  elevation: $($elev.detail)" -ForegroundColor DarkYellow
  # Boundary requires non-elevated token; parse admin=True/False.
  $elevAdmin = ($elev.detail -match 'admin=True')
}

# --- PTY smoke test (ssh -tt) ----------------------------------------------------
# stdin must stay open: ssh closes the channel on stdin EOF, which kills the
# remote session before pty output flushes (observed 2026-12-13). Async-drain
# both streams so a full pipe can never deadlock the wait (PR #521 review).
Write-Host 'running PTY (-tt) smoke test ...'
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

# --- gh credential (compatibility) -----------------------------------------------
$ghRes = Invoke-RemotePS "gh auth status"
$gh = $ghRes.Out | Out-String
AssertExec ($gh -match 'Logged in') 'gh credential reachable' ($gh -split "`n" | Select-Object -First 1)

# --- boundary negative tests (BEFORE continuity aggregation so their window is covered)
if ($BoundaryIdentity -and (Test-Path -LiteralPath $BoundaryTestScript)) {
  $btArgs = if ($AllowInteractiveTaskProbe) { '-AllowInteractiveTaskProbe' } else { '' }
  $bt = Invoke-RemoteScript $BoundaryTestScript $btArgs
  $bt.Out | ForEach-Object { Write-Host "  boundary: $_" }
  # Parse per-probe results for the machine-readable verdict.
  foreach ($line in $bt.Out) {
    if ($line -match '^\[(T\d+b?)\]\s+(PASS|FAIL|NOT_RUN):\s*(.+?)\s+—\s+(.*)$') {
      $boundaryResults.Add([pscustomobject]@{ Probe = $Matches[1]; Result = $Matches[2]; Name = $Matches[3]; Detail = $Matches[4] })
    }
  }
  $btSummary = ($bt.Out | Where-Object { $_ -match 'boundary negative tests:' } | Select-Object -Last 1)
  # exit 0 = all executed probes passed and none NOT_RUN.
  # exit 1 = a probe FAILed; exit 2 = NOT_RUN present (cannot certify).
  if ($bt.Exit -eq 0) {
    AssertBoundary $true 'boundary negative tests' "exit=0 $btSummary"
  } elseif ($bt.Exit -eq 2) {
    AssertBoundary $false 'boundary negative tests' "exit=2 (NOT_RUN probes present) $btSummary"
  } else {
    AssertBoundary $false 'boundary negative tests' "exit=$($bt.Exit) $btSummary"
  }
  foreach ($r in $boundaryResults) {
    if ($r.Result -ne 'PASS') {
      AssertBoundary $false "probe:$($r.Probe)" "$($r.Result): $($r.Name) — $($r.Detail)"
    }
  }
} elseif ($BoundaryIdentity) {
  AssertBoundary $false 'boundary negative tests' "script not found: $BoundaryTestScript"
}

# --- BOUNDARY verdict inputs -------------------------------------------------------
# Identity must match by SID (strict), session must be 0, token must be
# non-elevated, and the elevation probe must actually have run.
if ($BoundaryIdentity) {
  $expectedSid = Resolve-LocalSid $BoundaryIdentity
  if (-not $expectedSid) {
    AssertBoundary $false 'execution identity' "cannot resolve SID for $BoundaryIdentity"
  } else {
    AssertBoundary ($remoteSid -eq $expectedSid) 'execution identity (SID)' "remote sid=$remoteSid expected=$expectedSid ($BoundaryIdentity) whoami=$whoami"

    # --- OS policy assertions (admin-side, no desktop probes) -------------------
    # provision-identity.ps1 enforces the boundary via LSA account rights:
    # the execution identity must be DENIED interactive + remote
    # interactive logon, and absent from the corresponding allow rights.
    # secedit export requires elevation — an unreadable policy is a
    # boundary failure, not a skip.
    $infFile = Join-Path $env:TEMP ("secedit-ur-{0}.inf" -f $PID)
    & secedit.exe /export /areas USER_RIGHTS /cfg $infFile /quiet 2>$null | Out-Null
    $infOk = ($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $infFile)
    if (-not $infOk) {
      AssertBoundary $false 'LSA logon-rights policy' "secedit /export USER_RIGHTS failed (exit=$LASTEXITCODE) — run elevated"
    } else {
      try {
        $inf = Get-Content -LiteralPath $infFile -Raw
        $sidEsc = [regex]::Escape($expectedSid)
        foreach ($pair in @(
          @{ Right = 'SeDenyInteractiveLogonRight';      Want = $true  },
          @{ Right = 'SeDenyRemoteInteractiveLogonRight'; Want = $true  },
          @{ Right = 'SeInteractiveLogonRight';          Want = $false },
          @{ Right = 'SeRemoteInteractiveLogonRight';    Want = $false }
        )) {
          $m = [regex]::Match($inf, "(?m)^$($pair.Right)\s*=\s*(.*)$")
          $rhs = if ($m.Success) { $m.Groups[1].Value } else { '' }
          # secedit emits account names for local users and *SID for
          # groups/unresolvable SIDs — match either form.
          $nameEsc = [regex]::Escape($BoundaryIdentity)
          $present = ($rhs -match $sidEsc) -or ($rhs -match "\b$nameEsc\b")
          AssertBoundary (($present -eq $pair.Want)) "LSA right $($pair.Right)" "sid present=$present (expected $($pair.Want)) rhs=$($rhs.Substring(0, [Math]::Min(120, $rhs.Length)))"
        }
      } finally {
        Remove-Item -LiteralPath $infFile -Force -ErrorAction SilentlyContinue
      }
    }

    # Privileged-group exclusion: the execution identity must not be a
    # member of Administrators or Remote Desktop Users (both would
    # re-open session-1 primitives regardless of LSA deny rights).
    foreach ($grp in @('Administrators', 'Remote Desktop Users')) {
      # A group that does not exist on this machine cannot contain the
      # identity — absence is the desired state, not an enumeration gap.
      $groupExists = $null -ne (Get-LocalGroup -Group $grp -ErrorAction SilentlyContinue)
      if (-not $groupExists) {
        AssertBoundary $true "not in $grp" 'group absent on this machine'
        continue
      }
      try {
        $member = Get-LocalGroupMember -Group $grp -ErrorAction Stop |
          Where-Object { $_.SID.Value -eq $expectedSid }
        AssertBoundary ($null -eq $member) "not in $grp" $(if ($member) { "member: $($member.Name)" } else { 'clean' })
      } catch {
        AssertBoundary $false "not in $grp" "cannot enumerate $grp : $($_.Exception.Message)"
      }
    }
  }
  AssertBoundary ($sessionId -eq '0') 'session-0' "SessionId=$sessionId"
  if ($null -eq $elevAdmin) {
    AssertBoundary $false 'non-elevated token' 'elevation probe did not emit a result'
  } else {
    AssertBoundary (-not $elevAdmin) 'non-elevated token' $elev.detail
  }
} else {
  Note 'no -BoundaryIdentity given; BOUNDARY not evaluated this run (EXEC_COMPAT scope only)'
}

# --- observation continuity verdict -------------------------------------------------
# Covers the WHOLE window [t0, now] across ALL event files (rotation-safe).
# Heartbeat period is 30 s; a gap >75 s means at least ~2 beats were lost
# and the window is not fully observed -> BOUNDARY fails.
$scanC = WinWatch-Scan $t0
$nowUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$lastBeatOk = ($scanC.LastBeat -ge $t0) -and ($scanC.LastBeat -le $nowUtc)
$gapOk = ($scanC.MaxBeatGapSec -le 75)
$contig = (WinWatch-Alive) -and ($scanC.Beats -gt 0) -and $lastBeatOk -and $gapOk
AssertBoundary $contig 'WinWatch observation continuity' "beats=$($scanC.Beats) lastBeat=$($scanC.LastBeat) maxGap=$($scanC.MaxBeatGapSec)s files=$($scanC.Files -join ',') window=$t0..$nowUtc (heartbeat build required)"

Write-Host ''
Write-Host 'credential reachability:'
$credentialTable | ForEach-Object { Write-Host "  $_" }
Write-Host ''

# --- machine-readable verdict -------------------------------------------------------
$verdictPath = Join-Path $WinWatchDir ("certify-verdict-{0}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$verdict = [ordered]@{
  utc            = (Get-Date).ToUniversalTime().ToString('o')
  user           = $User
  host           = $HostName
  boundaryIdentity = $BoundaryIdentity
  execCompat     = @{ passed = ($execFailures.Count -eq 0); failures = @($execFailures) }
  boundary       = @{ requested = [bool]$BoundaryIdentity; passed = ($boundaryFailures.Count -eq 0 -and [bool]$BoundaryIdentity);
                     failures = @($boundaryFailures); probeResults = @($boundaryResults | ForEach-Object { $_ }) }
  observation    = @{ beats = $scanC.Beats; lastBeat = $scanC.LastBeat; maxBeatGapSec = $scanC.MaxBeatGapSec; files = @($scanC.Files); consoleEvents = $scanC.ConsoleEvents }
  notes          = @($NOTES)
}
try { $verdict | ConvertTo-Json -Depth 6 | Set-Content $verdictPath -Encoding utf8; Write-Host "verdict JSON: $verdictPath" }
catch { Write-Warning "could not write verdict JSON: $($_.Exception.Message)" }

Write-Host '=== VERDICTS ===' -ForegroundColor Cyan
if ($execFailures.Count -eq 0) {
  Write-Host 'EXEC_COMPAT: PASSED (exec/PTY/credential compatibility only — NOT a boundary certification)' -ForegroundColor Green
} else {
  Write-Host "EXEC_COMPAT: FAILED ($($execFailures.Count))" -ForegroundColor Red
  $execFailures | ForEach-Object { Write-Host "  - $_" }
}
if (-not $BoundaryIdentity) {
  Write-Host 'BOUNDARY: NOT EVALUATED (no -BoundaryIdentity)' -ForegroundColor DarkYellow
} elseif ($boundaryFailures.Count -eq 0) {
  Write-Host 'BOUNDARY: PASSED (dedicated non-admin identity + full observation coverage)' -ForegroundColor Green
} else {
  Write-Host "BOUNDARY: NOT CERTIFIED ($($boundaryFailures.Count) gap(s))" -ForegroundColor Yellow
  $boundaryFailures | ForEach-Object { Write-Host "  - $_" }
}
$NOTES | ForEach-Object { Write-Host "  note: $_" }

if ($execFailures.Count -gt 0) { exit 1 }
if ($boundaryFailures.Count -gt 0) { exit 2 }
exit 0
