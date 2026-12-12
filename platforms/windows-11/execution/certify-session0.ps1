#requires -Version 5.1
<#
.SYNOPSIS
  Session-0 execution substrate certification probes for pc-setup#520 / ADR-0037.

.DESCRIPTION
  Runs counter-example execution probes inside the session-0 OpenSSH
  service (sshd :22) and verifies that none of them produce window
  create/show/foreground events on the interactive desktop, as observed
  by WinWatch (platforms/windows-11/execution/winwatch/).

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
  [string]$RemoteScript = "$PSScriptRoot\session0-probes.ps1"
)

$ErrorActionPreference = 'Continue'
$failures = New-Object System.Collections.Generic.List[string]

function Assert([bool]$cond, [string]$name, [string]$detail) {
  if ($cond) { Write-Host "PASS  $name" -ForegroundColor Green }
  else { Write-Host "FAIL  $name  ($detail)" -ForegroundColor Red; $script:failures.Add("$name :: $detail") }
}

function Latest-WinWatchFile {
  Get-ChildItem $WinWatchDir -Filter 'events-*.jsonl' -ErrorAction Stop |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
}

function WinWatch-EventsSince([string]$isoTime) {
  $f = Latest-WinWatchFile
  $count = 0
  # WinWatch keeps the file open; open with FileShare.ReadWrite.
  $fs = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
  try {
    $sr = New-Object IO.StreamReader($fs)
    while (($line = $sr.ReadLine()) -ne $null) {
      if ($line -match '"t":"(?<t>[^"]+)"' -and $Matches.t -ge $isoTime) { $count++ }
    }
  } finally { $fs.Close() }
  return $count
}

function Invoke-RemotePS([string]$command) {
  $bytes = [Text.Encoding]::Unicode.GetBytes($command)
  $enc = [Convert]::ToBase64String($bytes)
  & ssh @script:sshArgs "powershell -NoProfile -EncodedCommand $enc" 2>$null
}

$sshArgs = @(
  '-o','BatchMode=yes','-o','ConnectTimeout=8',
  '-o','IdentitiesOnly=yes','-i',$SshKey,
  '-o',"UserKnownHostsFile=$env:USERPROFILE\.ssh\pc520_known_hosts",
  '-p',"$Port","${User}@${HostName}"
)

# --- Probe 1: session identity + environment -------------------------------
$out = Invoke-RemotePS "Write-Output ('SESSIONID=' + [Diagnostics.Process]::GetCurrentProcess().SessionId); Write-Output ('PROFILE=' + `$env:USERPROFILE)"
$sessionId = ($out | Where-Object { $_ -match 'SESSIONID=(\d+)' } | ForEach-Object { $Matches[1] })
Assert ($sessionId -eq '0') 'session-0 identity' "SessionId=$sessionId"

# --- Probe 2: counter-example execution set ---------------------------------
$t0 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
Write-Host "running remote probes (window: $t0) ..."
Invoke-RemotePS "& '$RemoteScript'" | ForEach-Object { Write-Host "  remote: $_" }
Start-Sleep -Seconds 2
$t1 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$events = WinWatch-EventsSince $t0
Assert ($events -eq 0) 'zero desktop window events' "$events event(s) between $t0 and $t1"

# --- Probe 3: credential reachability (informational) -----------------------
$gh = Invoke-RemotePS "gh auth status" | Out-String
Assert ($gh -match 'Logged in') 'gh credential reachable' ($gh -split "`n" | Select-Object -First 1)

Write-Host ''
if ($failures.Count -gt 0) {
  Write-Host "CERTIFICATION FAILED: $($failures.Count) check(s)" -ForegroundColor Red
  $failures | ForEach-Object { Write-Host "  - $_" }
  exit 1
}
Write-Host 'CERTIFICATION PASSED' -ForegroundColor Green
exit 0
