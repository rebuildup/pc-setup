#requires -Version 5.1
<#
.SYNOPSIS
  Open an interactive session-0 shell from a session-1 frontend terminal.

.DESCRIPTION
  ADR-0037 §2 / pc-setup#525: the human-facing terminal stays in session 1
  (Windows Terminal tab, herdr pane view, etc.) while the execution body —
  shell, agent/harness, and all descendants — runs inside the session-0
  OpenSSH service (sshd :22). ConPTY is allocated by sshd inside session 0;
  it is a transport mechanism, not the isolation boundary (session
  isolation is).

  The destination is fixed to the canonical `device-windows` entry from
  the dotfiles devices.conf (tailnet endpoint, port 22, dedicated device
  key, host-key verified via devices_known_hosts). There is no parameter
  that can redirect the connection to an uncertified endpoint — falling
  back to another route is prohibited by ADR-0037.

  Before opening the interactive shell, a non-interactive preflight
  verifies the remote side is really session 0 under the expected
  execution identity. While the interim elevated-admin token is in use
  the preflight reports it as a warning, not a failure (see guard.md).

.EXAMPLE
  pwsh platforms/windows-11/execution/attach-session0.ps1
#>
[CmdletBinding()]
param(
  # Expected remote identity for the preflight check (whoami name or
  # suffix). Defaults to the interim management account; update to the
  # dedicated execution identity once provisioned (guard.md).
  [string]$ExpectedIdentity = 'basic'
)

$ErrorActionPreference = 'Stop'
$Destination = 'device-windows'   # canonical; not parameterizable by design

# --- preflight: verify session-0 + identity on the certified endpoint -------
$pre = & ssh -o BatchMode=yes -o ConnectTimeout=8 $Destination `
  "powershell -NoProfile -Command `"Write-Output ('SESSIONID=' + [Diagnostics.Process]::GetCurrentProcess().SessionId); Write-Output ('WHOAMI=' + [Security.Principal.WindowsIdentity]::GetCurrent().Name)`"" 2>$null
$sessionId = ($pre | Where-Object { $_ -match 'SESSIONID=(\d+)' } | ForEach-Object { $Matches[1] })
$whoami = ($pre | Where-Object { $_ -match 'WHOAMI=(.+)$' } | ForEach-Object { $Matches[1].Trim() })
if ($LASTEXITCODE -ne 0 -or $sessionId -ne '0') {
  Write-Error "preflight failed: not a session-0 endpoint (ssh exit=$LASTEXITCODE session=$sessionId). Refusing to open an unattested interactive shell."
}
if (-not ($whoami -like "*$ExpectedIdentity*")) {
  Write-Warning "remote identity '$whoami' does not match expected '$ExpectedIdentity' — continuing because session-0 was verified, but this may be the interim elevated token (see guard.md)."
} else {
  Write-Host "preflight OK: session-0 shell as $whoami" -ForegroundColor Green
}

# --- interactive attach -------------------------------------------------------
& ssh -tt $Destination
exit $LASTEXITCODE
