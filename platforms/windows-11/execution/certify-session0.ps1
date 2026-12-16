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
  [switch]$AllowInteractiveTaskProbe,
  # Path to a previously collected `secedit /export /areas USER_RIGHTS`
  # .inf file. Lets an operator run certification unelevated: collect the
  # export once via a single elevated command, then certify against it.
  # The file must be fresh for the run — stale policy is stale evidence.
  [string]$UserRightsExport = '',
  # Credential/exec probe names allowed to be non-OK without failing
  # EXEC_COMPAT, for substrates that are structurally unavailable to the
  # identity (e.g. 'cred-dpapi' for pubkey-ssh identities that never receive
  # a logon password). Every exemption is recorded verbatim in the verdict
  # JSON and printed — nothing is silently skipped. Do NOT use this to
  # paper over a probe that should pass.
  [string[]]$StructuralProbeExemptions = @(),
  # Path to boundary-tests.ps1 -FixtureMode output captured inside the
  # isolated fixture VM (fixture-build.md). Fixture PASS results for the
  # probes that are NOT_RUN on the production host (T3 InteractiveToken,
  # T8 session-1 escape set) are bound into the BOUNDARY verdict ONLY
  # after the live identity/LSA/session checks pass — the fixture proves
  # the OS primitive denies the escape; production facts prove the
  # identity posture matches the equivalence table. Any fixture FAIL or
  # missing coverage keeps BOUNDARY uncertified. The file's SHA-256 is
  # recorded in the verdict JSON.
  [string]$FixtureResultFile = ''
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
$notRunProbes = New-Object System.Collections.Generic.List[object]
$fixtureEvidence = $null

function AssertExec([bool]$cond, [string]$name, [string]$detail) {
  if ($cond) { Write-Host "PASS  $name" -ForegroundColor Green }
  else { Write-Host "FAIL  $name  ($detail)" -ForegroundColor Red; $script:execFailures.Add("$name :: $detail") }
}
function AssertBoundary([bool]$cond, [string]$name, [string]$detail) {
  if ($cond) { Write-Host "PASS  boundary:$name" -ForegroundColor Green }
  else { Write-Host "FAIL  boundary:$name  ($detail)" -ForegroundColor Red; $script:boundaryFailures.Add("$name :: $detail") }
}
function Note([string]$msg) { Write-Host "NOTE  $msg" -ForegroundColor DarkYellow; $script:NOTES.Add($msg) }

# Parses one '[T3] PASS: name — detail' probe line. Probe id and status are
# ASCII and survive every encoding hop; the ' — ' separator does NOT —
# boundary-tests.ps1 has no BOM so PS5.1 reads it as ANSI, the remote
# console re-encodes the mojibake, and -FixtureResultFile is decoded as
# ANSI again. The strict form splits name/detail; the tolerant fallback
# keeps the whole remainder so fixture evidence still parses. Coverage
# decisions use Probe/Result only, so a merged name/detail is cosmetic.
function ConvertTo-ProbeResult([string]$line, [string]$source) {
  if ($line -match '^\[(T\d+[a-z]?)\]\s+(PASS|FAIL|NOT_RUN):\s*(.+?)\s+—\s+(.*)$') {
    return [pscustomobject]@{ Probe = $Matches[1]; Result = $Matches[2]; Name = $Matches[3]; Detail = $Matches[4]; Source = $source }
  }
  if ($line -match '^\[(T\d+[a-z]?)\]\s+(PASS|FAIL|NOT_RUN):\s*(.+?)\s*$') {
    return [pscustomobject]@{ Probe = $Matches[1]; Result = $Matches[2]; Name = $Matches[3]; Detail = ''; Source = $source }
  }
  return $null
}

# Scans EVERY events-*.jsonl file written since $sinceIso (rotation-safe:
# not just the latest file). Returns per-kind counts and console-class
# event count plus heartbeat statistics over the window.
function WinWatch-Scan([string]$sinceIso) {
  $r = @{ Events = 0; ConsoleEvents = 0; Beats = 0; LastBeat = '';
          FirstBeat = ''; MaxBeatGapSec = 0; Files = @() }
  $beats = New-Object System.Collections.Generic.List[datetime]
  $files = Get-ChildItem $WinWatchDir -Filter 'events-*.jsonl' -ErrorAction Stop |
    Where-Object { $_.LastWriteTimeUtc -ge ([DateTime]::Parse($sinceIso).ToUniversalTime().AddMinutes(-5)) }
  if (-not $files) {
    # The mtime pre-filter is only a rotation optimization — beat/event
    # selection is gated by content timestamps below. An empty result is
    # also the signature of a transient directory-enumeration miss (seen
    # live: fresh heartbeat file invisible to Get-ChildItem for >90s), so
    # fall back to every events file rather than report a vacuous window.
    $files = @(Get-ChildItem $WinWatchDir -Filter 'events-*.jsonl' -ErrorAction Stop)
    if (-not $files -and (WinWatch-Alive)) {
      # Enumeration itself came back empty — one bounded retry covers a
      # transient miss without masking a genuinely dead collector (which
      # still fails on beats=0 below).
      Start-Sleep -Seconds 35
      $files = @(Get-ChildItem $WinWatchDir -Filter 'events-*.jsonl' -ErrorAction Stop)
    }
  }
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

# Bounded ssh invocation. Observed on this host: an ssh exec channel to the
# execution identity can intermittently fail to close after the remote
# command exits (remote side shows no surviving process), leaving ssh.exe
# blocked forever. A certification run must not hang on that, so every
# remote call runs under a timeout; a timed-out attempt is retried once.
function Invoke-SshBounded([string[]]$argv, [int]$timeoutSec) {
  $argLine = ($argv | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = 'ssh'
  $psi.Arguments = $argLine
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $proc = [System.Diagnostics.Process]::Start($psi)
  # Async drains: a remote command emitting >pipe-buffer output must not
  # deadlock against our own WaitForExit.
  $outTask = $proc.StandardOutput.ReadToEndAsync()
  $errTask = $proc.StandardError.ReadToEndAsync()
  if (-not $proc.WaitForExit($timeoutSec * 1000)) {
    try { $proc.Kill() } catch {}
    $errHead = (($errTask.Result -split "`r?`n" | Where-Object { $_ -ne '' }) | Select-Object -First 1)
    return @{ Out = @($outTask.Result -split "`r?`n" | Where-Object { $_ -ne '' }); Err = $errHead; Exit = -1; TimedOut = $true }
  }
  $proc.WaitForExit()
  $out = @($outTask.Result -split "`r?`n" | Where-Object { $_ -ne '' })
  $errHead = (($errTask.Result -split "`r?`n" | Where-Object { $_ -ne '' }) | Select-Object -First 1)
  $code = $proc.ExitCode
  $proc.Dispose()
  return @{ Out = $out; Err = $errHead; Exit = $code; TimedOut = $false }
}

function Invoke-RemotePS([string]$command, [int]$timeoutSec = 60) {
  $bytes = [Text.Encoding]::Unicode.GetBytes($command)
  $enc = [Convert]::ToBase64String($bytes)
  $argv = $script:sshArgs + @("powershell -NoProfile -EncodedCommand $enc")
  $r = Invoke-SshBounded $argv $timeoutSec
  if ($r.TimedOut) { Write-Host '  (remote call timed out — retrying once)' -ForegroundColor DarkYellow; $r = Invoke-SshBounded $argv $timeoutSec }
  return @{ Out = $r.Out; Err = $r.Err; Exit = $r.Exit }
}

function Invoke-RemoteScript([string]$path, [string]$extraArgs = '', [int]$timeoutSec = 300) {
  $cmd = "& '" + $path.Replace('\','/') + "'" + $(if ($extraArgs) { ' ' + $extraArgs } else { '' })
  $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
  $argv = $script:sshArgs + @("powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc")
  $r = Invoke-SshBounded $argv $timeoutSec
  if ($r.TimedOut) { Write-Host '  (remote script timed out — retrying once)' -ForegroundColor DarkYellow; $r = Invoke-SshBounded $argv $timeoutSec }
  return @{ Out = $r.Out; Err = $r.Err; Exit = $r.Exit }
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
AssertExec ($idRes.Exit -eq 0) 'remote transport (identity)' "ssh exit=$($idRes.Exit) err=$($idRes.Err)"
AssertExec ($sessionId -eq '0') 'session-0 identity' "SessionId=$sessionId"

# --- counter-example probe suite ------------------------------------------------
Write-Host "running remote probes (window opens $t0) ..."
$probeRes = Invoke-RemoteScript $RemoteScript
$probeOut = $probeRes.Out
$probeOut | ForEach-Object { Write-Host "  remote: $_" }
AssertExec ($probeRes.Exit -eq 0) 'remote transport (probes)' "ssh exit=$($probeRes.Exit) err=$($probeRes.Err) — results may be truncated"
Start-Sleep -Seconds 2
$scan = WinWatch-Scan $t0
if ($scan.Files.Count -eq 0 -and (WinWatch-Alive)) {
  # Same transient as the continuity scan: an empty file set makes the
  # zero-console-events assertion vacuous. Wait one heartbeat period and
  # rescan once so the check actually covers the window.
  Write-Host '  (scan saw no event files — waiting one heartbeat period and rescanning)'
  Start-Sleep -Seconds 35
  $scan = WinWatch-Scan $t0
}
AssertExec ($scan.Files.Count -gt 0) 'WinWatch scan coverage' 'no events-*.jsonl file written in window — zero-event result would be vacuous'
AssertExec ($scan.ConsoleEvents -eq 0) 'zero desktop console-window events' "$($scan.ConsoleEvents) console-class event(s) between $t0 and now (all event files)"

$probeResults = @{}
foreach ($line in $probeOut) {
  if ($line -match '^PROBE (\S+) (OK|FAIL|INFO)\s*(.*)$') {
    $probeResults[$Matches[1]] = @{ status = $Matches[2]; detail = $Matches[3] }
    if ($Matches[1] -like 'cred-*') { $credentialTable.Add("| $($Matches[1]) | $($Matches[2]) | $($Matches[3]) |") }
  }
}
# Required probes must emit OK — missing result or INFO/FAIL all fail exec.
# Explicitly exempted structural probes still print their real status but
# do not fail EXEC_COMPAT; the exemption is recorded in the verdict.
$execExemptions = New-Object System.Collections.Generic.List[string]
foreach ($name in 'session-id','interactive-flag','main-window',
               'new-console-child','freeconsole-realloc','create-new-console',
               'gui-subsystem-exe','indirect-chain','unknown-exe','wsl-interop',
               'cred-gh','cred-git','cred-mise','cred-bun','cred-infisical','cred-ssh','cred-dpapi') {
  $r = $probeResults[$name]
  $label = "probe:$name"
  if ($StructuralProbeExemptions -contains $name -and $null -ne $r -and $r.status -ne 'OK') {
    $execExemptions.Add("$label ($($r.status): $($r.detail))")
    Write-Host ("EXEMPT {0}  {1} — structural, see verdict" -f $label, $r.detail) -ForegroundColor Magenta
    continue
  }
  if ($null -eq $r) { AssertExec $false $label 'no result emitted' }
  elseif ($r.status -ne 'OK') { AssertExec $false $label "$($r.status): $($r.detail)" }
  else { Write-Host ("PASS  {0}  {1}" -f $label, $r.detail) -ForegroundColor Green }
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
  # Parse per-probe results for the machine-readable verdict. Probe ids may
  # carry a letter suffix (T8a..T8f fixture sub-probes, T1b style splits).
  foreach ($line in $bt.Out) {
    $pr = ConvertTo-ProbeResult $line 'live'
    if ($null -ne $pr) { $boundaryResults.Add($pr) }
  }
  $btSummary = ($bt.Out | Where-Object { $_ -match 'boundary negative tests:' } | Select-Object -Last 1)
  # The remote exit code is unreliable over this ssh channel (observed
  # 0/1/2 for identical NOT_RUN outcomes), so the suite's own summary
  # line is the authoritative result: FAIL>0 fails, NOT_RUN>0 defers to
  # fixture evidence, otherwise the suite passed.
  $btFail = -1; $btNotRun = -1
  if ($btSummary -match '(\d+)\s+PASS,\s*(\d+)\s+FAIL,\s*(\d+)\s+NOT_RUN') {
    $btFail = [int]$Matches[2]; $btNotRun = [int]$Matches[3]
  }
  if ($btFail -lt 0) {
    AssertBoundary $false 'boundary negative tests' "unparseable suite summary (exit=$($bt.Exit)) $btSummary"
  } elseif ($btFail -gt 0) {
    AssertBoundary $false 'boundary negative tests' "FAIL probes present (exit=$($bt.Exit)) $btSummary"
  } elseif ($btNotRun -gt 0 -and -not $FixtureResultFile) {
    AssertBoundary $false 'boundary negative tests' "NOT_RUN probes present, no -FixtureResultFile (exit=$($bt.Exit)) $btSummary"
  } elseif ($btNotRun -gt 0) {
    Write-Host "  boundary: NOT_RUN probes deferred pending fixture evidence: $btSummary" -ForegroundColor DarkYellow
  } else {
    AssertBoundary $true 'boundary negative tests' "exit=$($bt.Exit) $btSummary"
  }
  foreach ($r in $boundaryResults) {
    if ($r.Result -eq 'FAIL') {
      AssertBoundary $false "probe:$($r.Probe)" "FAIL: $($r.Name) — $($r.Detail)"
    } elseif ($r.Result -eq 'NOT_RUN') {
      $notRunProbes.Add($r)
    }
  }
} elseif ($BoundaryIdentity) {
  AssertBoundary $false 'boundary negative tests' "script not found: $BoundaryTestScript"
}

# --- fixture-bound evidence for live NOT_RUN probes -------------------------------
# The production host cannot run desktop-crossing probes (T3 InteractiveToken,
# T8 session-1 escape set) — by policy they are NOT_RUN live. The isolated
# fixture VM runs the same suite with -FixtureMode; a PASS there proves the
# OS primitive denies the escape for an equivalent non-admin session-0
# identity. This section binds that evidence: every live NOT_RUN probe must
# be covered by fixture PASS results or BOUNDARY stays uncertified.
if ($BoundaryIdentity -and $FixtureResultFile) {
  if (-not (Test-Path -LiteralPath $FixtureResultFile)) {
    AssertBoundary $false 'fixture evidence' "-FixtureResultFile not found: $FixtureResultFile"
  } else {
    $fxLines = Get-Content -LiteralPath $FixtureResultFile
    $fxHash = (Get-FileHash -LiteralPath $FixtureResultFile -Algorithm SHA256).Hash
    $fxResults = New-Object System.Collections.Generic.List[object]
    foreach ($line in $fxLines) {
      $pr = ConvertTo-ProbeResult $line 'fixture'
      if ($null -ne $pr) { $fxResults.Add($pr) }
    }
    if ($fxResults.Count -eq 0) {
      AssertBoundary $false 'fixture evidence' "no probe results parsed from $FixtureResultFile"
    } else {
      foreach ($r in $fxResults) {
        $boundaryResults.Add([pscustomobject]@{ Probe = $r.Probe; Result = $r.Result; Name = $r.Name; Detail = $r.Detail; Source = 'fixture' })
        Write-Host "  boundary(fixture): [$($r.Probe)] $($r.Result): $($r.Name) — $($r.Detail)"
      }
      # Any fixture FAIL is a boundary failure regardless of coverage.
      foreach ($r in $fxResults) {
        if ($r.Result -eq 'FAIL') {
          AssertBoundary $false "fixture-probe:$($r.Probe)" "FAIL: $($r.Name) — $($r.Detail)"
        }
      }
      $fixtureEvidence = [ordered]@{
        file   = $FixtureResultFile
        sha256 = $fxHash
        probes = @($fxResults | ForEach-Object { $_ })
      }
      # Coverage rule: live 'T8' NOT_RUN is satisfied by fixture T8a..T8f
      # all PASS (fixture emits the escape set as sub-probes); every other
      # live NOT_RUN probe needs a same-id fixture PASS.
      foreach ($nr in $notRunProbes) {
        $covered = $false; $how = ''
        if ($nr.Probe -eq 'T8') {
          $need = @('T8a','T8b','T8c','T8d','T8e','T8f')
          $got = @($fxResults | Where-Object { $need -contains $_.Probe })
          $covered = ($got.Count -eq $need.Count) -and -not @($got | Where-Object { $_.Result -ne 'PASS' })
          $how = 'fixture T8a-f'
        } else {
          $fx = @($fxResults | Where-Object { $_.Probe -eq $nr.Probe })
          $covered = ($fx.Count -gt 0) -and ($fx[0].Result -eq 'PASS')
          $how = "fixture $($nr.Probe)"
        }
        if ($covered) {
          AssertBoundary $true "probe:$($nr.Probe) (fixture-bound)" "live NOT_RUN covered by $how PASS — equivalence per fixture-build.md"
        } else {
          AssertBoundary $false "probe:$($nr.Probe)" "live NOT_RUN and no fixture PASS coverage ($how) — BOUNDARY cannot certify"
        }
      }
    }
  }
} elseif ($BoundaryIdentity -and $notRunProbes.Count -gt 0) {
  foreach ($nr in $notRunProbes) {
    AssertBoundary $false "probe:$($nr.Probe)" "NOT_RUN live and no -FixtureResultFile supplied — BOUNDARY cannot certify"
  }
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
    $infFile = $null
    if ($UserRightsExport) {
      if (Test-Path -LiteralPath $UserRightsExport) {
        $infFile = $UserRightsExport
      } else {
        AssertBoundary $false 'LSA logon-rights policy' "-UserRightsExport not found: $UserRightsExport"
      }
    } else {
      $infFile = Join-Path $env:TEMP ("secedit-ur-{0}.inf" -f $PID)
      & secedit.exe /export /areas USER_RIGHTS /cfg $infFile /quiet 2>$null | Out-Null
      $infOk = ($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $infFile)
      if (-not $infOk) {
        AssertBoundary $false 'LSA logon-rights policy' "secedit /export USER_RIGHTS failed (exit=$LASTEXITCODE) — run elevated or pass -UserRightsExport"
        $infFile = $null
      }
    }
    if ($null -ne $infFile) {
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
        if (-not $UserRightsExport) {
          Remove-Item -LiteralPath $infFile -Force -ErrorAction SilentlyContinue
        }
      }
    }

    # Privileged-group exclusion: the execution identity must not be a
    # member of Administrators or Remote Desktop Users (both would
    # re-open session-1 primitives regardless of LSA deny rights).
    foreach ($grp in @('Administrators', 'Remote Desktop Users')) {
      # A group that does not exist on this machine cannot contain the
      # identity — absence is the desired state, not an enumeration gap.
      $groupExists = $null -ne (Get-LocalGroup -Name $grp -ErrorAction SilentlyContinue)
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
if ($scanC.Beats -eq 0 -and (WinWatch-Alive)) {
  # Observed intermittently: the scan can race the heartbeat flush/file
  # visibility and see zero beats while WinWatch is alive. Wait one full
  # heartbeat period and rescan once — a genuinely dead collector still
  # fails on the second scan.
  Write-Host '  (zero beats on first scan — waiting one heartbeat period and rescanning)'
  Start-Sleep -Seconds 35
  $scanC = WinWatch-Scan $t0
}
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
  # The certified machine, not the ssh target: -HostName defaults to
  # 127.0.0.1 while arm-session0.ps1 -Activate binds the verdict to
  # $env:COMPUTERNAME. Recording the target here would make every verdict
  # unarmable.
  host           = $env:COMPUTERNAME
  boundaryIdentity = $BoundaryIdentity
  execCompat     = @{ passed = ($execFailures.Count -eq 0); failures = @($execFailures)
                      structuralExemptions = @($execExemptions) }
  boundary       = @{ requested = [bool]$BoundaryIdentity; passed = ($boundaryFailures.Count -eq 0 -and [bool]$BoundaryIdentity);
                     failures = @($boundaryFailures); probeResults = @($boundaryResults | ForEach-Object { $_ })
                     fixtureEvidence = $fixtureEvidence }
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
if ($execExemptions.Count -gt 0) {
  Write-Host "EXEC_COMPAT: $($execExemptions.Count) structural probe exemption(s) applied:" -ForegroundColor Magenta
  $execExemptions | ForEach-Object { Write-Host "  - $_" }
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
