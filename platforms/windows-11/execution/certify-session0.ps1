#requires -Version 5.1
<#
.SYNOPSIS
  Session-0 execution substrate certification for pc-setup#520 / #524 / ADR-0037.

.DESCRIPTION
  Runs counter-example execution probes inside the session-0 OpenSSH
  service (sshd :22), verifies per-probe results, runs a PTY (-tt) smoke
  test, and confirms zero window create/show/foreground events on the
  interactive desktop via WinWatch (execution/winwatch/).

  All probes execute inside session 0, so they cannot interfere with the
  user's desktop by construction; WinWatch is the evidence channel.
  Desktop-crossing probes are NOT_RUN by policy — do not add any.

  Prerequisites:
    - WinWatch running (see winwatch/build.ps1 + launch instructions).
    - SSH key authorized for the target user on the session-0 sshd.
    - ssh.exe and powershell.exe on PATH.

.EXAMPLE
  ./certify-session0.ps1 -SshKey ~/.ssh/id_ed25519_devices
#>
[CmdletBinding()]
param(
  [string]$User = 'basic',
  [string]$HostName = '127.0.0.1',
  [int]$Port = 22,
  [Parameter(Mandatory = $true)][string]$SshKey,
  [string]$WinWatchDir = "$env:LOCALAPPDATA\pc-setup\winwatch",
  [string]$RemoteScript = ''
)

if (-not $RemoteScript) {
  $RemoteScript = Join-Path (Split-Path -Parent $PSCommandPath) 'session0-probes.ps1'
}
$ErrorActionPreference = 'Continue'
$failures = New-Object System.Collections.Generic.List[string]
$credentialTable = New-Object System.Collections.Generic.List[string]

function Assert([bool]$cond, [string]$name, [string]$detail) {
  if ($cond) { Write-Host "PASS  $name" -ForegroundColor Green }
  else { Write-Host "FAIL  $name  ($detail)" -ForegroundColor Red; $script:failures.Add("$name :: $detail") }
}

function Latest-WinWatchFile {
  Get-ChildItem $WinWatchDir -Filter 'events-*.jsonl' -ErrorAction Stop |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
}

function WinWatch-ConsoleEventsSince([string]$isoTime) {
  # Only console/terminal window classes count: user activity (browser,
  # explorer, media) legitimately produces foreground events and must not
  # fail certification.
  $f = Latest-WinWatchFile
  $count = 0
  $fs = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
  try {
    $sr = New-Object IO.StreamReader($fs)
    while (($line = $sr.ReadLine()) -ne $null) {
      if ($line -match '"t":"(?<t>[^"]+)"' -and $Matches.t -ge $isoTime -and
          $line -match 'CASCADIA_HOSTING_WINDOW_CLASS|ConsoleWindowClass|PseudoConsoleWindow|conhost|OpenConsole') { $count++ }
    }
  } finally { $fs.Close() }
  return $count
}

function Invoke-RemotePS([string]$command) {
  $bytes = [Text.Encoding]::Unicode.GetBytes($command)
  $enc = [Convert]::ToBase64String($bytes)
  & ssh @script:sshArgs "powershell -NoProfile -EncodedCommand $enc" 2>$null
}

function Invoke-RemoteScript([string]$path) {
  $cmd = "& '" + $path.Replace('\','/') + "'"
  $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
  & ssh @script:sshArgs "powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc" 2>$null
}

$sshArgs = @(
  '-o','BatchMode=yes','-o','ConnectTimeout=8',
  '-o','IdentitiesOnly=yes','-i',$SshKey,
  '-o',"UserKnownHostsFile=$env:USERPROFILE\.ssh\pc520_known_hosts",
  '-p',"$Port","${User}@${HostName}"
)

# --- identity / environment ----------------------------------------------------
$out = Invoke-RemotePS "Write-Output ('SESSIONID=' + [Diagnostics.Process]::GetCurrentProcess().SessionId)"
$sessionId = ($out | Where-Object { $_ -match 'SESSIONID=(\d+)' } | ForEach-Object { $Matches[1] })
Assert ($sessionId -eq '0') 'session-0 identity' "SessionId=$sessionId"

# --- counter-example probe suite ------------------------------------------------
$t0 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
Write-Host "running remote probes (window opens $t0) ..."
$probeOut = Invoke-RemoteScript $RemoteScript
$probeOut | ForEach-Object { Write-Host "  remote: $_" }
Start-Sleep -Seconds 2
$t1 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$events = WinWatch-ConsoleEventsSince $t0
Assert ($events -eq 0) 'zero desktop window events' "$events event(s) between $t0 and $t1"

$probeResults = @{}
foreach ($line in $probeOut) {
  if ($line -match '^PROBE (\S+) (OK|FAIL|INFO)\s*(.*)$') {
    $probeResults[$Matches[1]] = @{ status = $Matches[2]; detail = $Matches[3] }
    if ($Matches[1] -like 'cred-*') { $credentialTable.Add("| $($Matches[1]) | $($Matches[2]) | $($Matches[3]) |") }
  }
}
foreach ($name in 'session-id','interactive-flag','main-window',
               'new-console-child','freeconsole-realloc','gui-subsystem-exe','indirect-chain','unknown-exe','wsl-interop',
               'cred-gh','cred-git','cred-mise','cred-bun','cred-infisical','cred-ssh','cred-dpapi') {
  $r = $probeResults[$name]
  if ($null -eq $r) { Assert $false "probe:$name" 'no result emitted' }
  elseif ($r.status -eq 'FAIL') { Assert $false "probe:$name" $r.detail }
  else { Write-Host ("PASS  probe:{0}  [{1}] {2}" -f $name, $r.status, $r.detail) -ForegroundColor Green }
}
$elev = $probeResults['elevation']
if ($null -ne $elev) { Write-Host "INFO  elevation: $($elev.detail)" -ForegroundColor DarkYellow }

# --- PTY smoke test (ssh -tt) ----------------------------------------------------
# stdin must stay open: ssh closes the channel on stdin EOF, which kills the
# remote session before pty output flushes (observed 2026-12-13). Keep stdin
# open briefly via a redirected Process so the ConPTY session can complete.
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
Start-Sleep -Seconds 5
$proc.StandardInput.Close()
$ptyOut = $proc.StandardOutput.ReadToEnd()
$proc.WaitForExit(15000) | Out-Null
if (-not $proc.HasExited) { $proc.Kill() }
$ptyOk = $ptyOut -match 'PTY-OK'
$ptyDetail = ($ptyOut -replace "`e",'<ESC>' -replace "`r?`n",' | ')
if ($ptyDetail.Length -gt 160) { $ptyDetail = $ptyDetail.Substring(0,160) }
Assert $ptyOk 'PTY (-tt) allocation' $ptyDetail
Start-Sleep -Seconds 1
$t3 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$ptyEvents = WinWatch-ConsoleEventsSince $t2
Assert ($ptyEvents -eq 0) 'zero desktop window events (PTY)' "$ptyEvents event(s) between $t2 and $t3"

# --- gh credential (compatibility) -----------------------------------------------
$gh = Invoke-RemotePS "gh auth status" | Out-String
Assert ($gh -match 'Logged in') 'gh credential reachable' ($gh -split "`n" | Select-Object -First 1)

Write-Host ''
Write-Host 'credential reachability:'
$credentialTable | ForEach-Object { Write-Host "  $_" }
Write-Host ''

if ($failures.Count -gt 0) {
  Write-Host "CERTIFICATION FAILED: $($failures.Count) check(s)" -ForegroundColor Red
  $failures | ForEach-Object { Write-Host "  - $_" }
  exit 1
}
Write-Host 'CERTIFICATION PASSED' -ForegroundColor Green
exit 0
