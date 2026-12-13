#requires -Version 5.1
<#
.SYNOPSIS
  Arm the session-0 managed-execution route (pc-setup#529 / dotfiles#357).

.DESCRIPTION
  ADMIN REQUIRED. Run ONCE from an elevated shell AFTER
  provision-identity.ps1 has created svc-agent. Writes the trusted
  admission material the dotfiles launcher (script/agent/session0.ts)
  reads at the fixed path C:\ProgramData\pc-setup\exec-identity\armed.json:

    armed.json    — ssh config path, host alias, expected svc-agent SID,
                    remote entry path, bun path, optional secrets env file
    ssh_config    — dedicated `agent-exec` Host: User svc-agent, dedicated
                    IdentityFile, pinned UserKnownHostsFile,
                    StrictHostKeyChecking yes, IdentitiesOnly yes
    known_hosts   — pinned host key for 127.0.0.1:22 (from -HostKeyLine
                    or copied from an existing known_hosts entry)
    bun.exe       — copy of the bun binary svc-agent can execute
    secrets.env   — OPTIONAL: copied from -SecretsEnvFile with ACL
                    restricted to svc-agent/SYSTEM/Administrators
                    (e.g. INFISICAL_TOKEN for the session-0 Machine
                    Identity; see infisical-machine-identity.md)

  It also grants svc-agent Read&Execute on the dotfiles repo root so the
  remote entry (script/agent-remote.ts) and its modules are reachable.

  The interactive user's management ssh config (~/.ssh/config,
  device-windows alias, id_ed25519_devices) is NOT touched — the
  management route and the agent-exec route stay separate.

  Idempotent: re-running rewrites the same files. -Disarm removes the
  armed.json admission file (boundary returns to unarmed = legacy local
  execution) and leaves the rest for manual cleanup.

.EXAMPLE
  .\arm-session0.ps1 -IdentityKeyPrivate ~\.ssh\id_agent_exec `
                     -IdentityKeyPublic ~\.ssh\id_agent_exec.pub `
                     -DotfilesRoot C:\Users\rebui\src\dotfiles
.EXAMPLE
  .\arm-session0.ps1 -Disarm
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
  [string]$IdentityName = 'svc-agent',
  [string]$ExecDir = 'C:\ProgramData\pc-setup\exec-identity',
  [string]$IdentityKeyPrivate = '',
  [string]$IdentityKeyPublic = '',
  [string]$DotfilesRoot = 'C:\Users\rebui\src\dotfiles',
  [string]$BunExe = "$env:USERPROFILE\.bun\bin\bun.exe",
  [string]$HostKeyLine = '',
  [string]$KnownHostsSource = "$env:USERPROFILE\.ssh\known_hosts",
  [string]$SecretsEnvFile = '',
  [switch]$Disarm
)

$ErrorActionPreference = 'Stop'

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
if (-not (Test-Admin)) { throw 'must run elevated (local admin)' }

$ArmedFile   = Join-Path $ExecDir 'armed.json'
$SshConfig   = Join-Path $ExecDir 'ssh_config'
$KnownHosts  = Join-Path $ExecDir 'known_hosts'
$BunTarget   = Join-Path $ExecDir 'bun.exe'
$SecretsTarget = Join-Path $ExecDir 'secrets.env'
$SshAlias    = 'agent-exec'

if ($Disarm) {
  if (Test-Path $ArmedFile) {
    if ($PSCmdlet.ShouldProcess($ArmedFile, 'disarm session-0 exec route')) {
      Remove-Item $ArmedFile -Force
      Write-Host "removed $ArmedFile — launcher returns to unarmed (legacy local) behavior"
    }
  } else { Write-Host 'not armed' }
  return
}

# --- preconditions ---------------------------------------------------------------
$user = Get-LocalUser -Name $IdentityName -ErrorAction SilentlyContinue
if (-not $user) { throw "user $IdentityName not found — run provision-identity.ps1 first" }
$stateFile = Join-Path $ExecDir "$IdentityName.state.json"
if (-not (Test-Path $stateFile)) { throw "no state file $stateFile — $IdentityName was not created by provision-identity.ps1" }
$sid = $user.SID.Value

if ([string]::IsNullOrWhiteSpace($IdentityKeyPrivate) -or [string]::IsNullOrWhiteSpace($IdentityKeyPublic)) {
  throw 'IdentityKeyPrivate and IdentityKeyPublic are required (dedicated agent keypair; NOT the management id_ed25519_devices)'
}
foreach ($k in @($IdentityKeyPrivate, $IdentityKeyPublic)) {
  if (-not (Test-Path -LiteralPath $k)) { throw "key file not found: $k" }
}
$pubLine = (Get-Content $IdentityKeyPublic | Where-Object { $_ -match '\S' } | Select-Object -First 1).Trim()
if ($pubLine -notmatch '^(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/=]+') {
  throw "IdentityKeyPublic does not look like a public key: $IdentityKeyPublic"
}

$remoteEntry = Join-Path $DotfilesRoot 'script\agent-remote.ts'
if (-not (Test-Path -LiteralPath $remoteEntry)) { throw "remote entry not found: $remoteEntry (check -DotfilesRoot)" }
if (-not (Test-Path -LiteralPath $BunExe)) { throw "bun not found: $BunExe" }

# The dedicated pubkey must match what provision-identity installed for
# svc-agent, otherwise ssh auth will fail at certification time.
$profile = (Get-Content $stateFile -Raw | ConvertFrom-Json).profilePath
$akFile = Join-Path $profile '.ssh\authorized_keys'
if (Test-Path -LiteralPath $akFile) {
  $installed = (Get-Content $akFile | Where-Object { $_ -match '\S' } | Select-Object -First 1).Trim()
  if ($installed -ne $pubLine) {
    throw "public key does not match svc-agent authorized_keys ($akFile) — provision and arm must use the same dedicated keypair"
  }
} else {
  throw "authorized_keys missing at $akFile — re-run provision-identity.ps1"
}

# --- host key pinning ---------------------------------------------------------------
if (-not $HostKeyLine) {
  # Copy the 127.0.0.1:22 entry from an existing known_hosts file.
  $candidates = @($KnownHostsSource, "$env:USERPROFILE\.ssh\pc520_known_hosts") |
    Where-Object { Test-Path -LiteralPath $_ }
  foreach ($kh in $candidates) {
    $line = Get-Content $kh | Where-Object { $_ -match '^\[?127\.0\.0\.1\]?:(22)\s' } | Select-Object -First 1
    if ($line) { $HostKeyLine = $line.Trim(); break }
  }
}
if (-not $HostKeyLine) {
  throw 'no host key for 127.0.0.1:22 — pass -HostKeyLine "[127.0.0.1]:22 <type> <base64>" or ensure a known_hosts entry exists'
}

# --- write admission material ---------------------------------------------------------
New-Item -ItemType Directory -Path $ExecDir -Force | Out-Null

if ($PSCmdlet.ShouldProcess($SshConfig, 'write dedicated agent-exec ssh config')) {
  @"
# Managed by pc-setup arm-session0.ps1 — do not edit by hand.
# Dedicated session-0 execution route (pc-setup#529). Separate from the
# management `device-windows` alias in the user ssh config.
Host $SshAlias
    HostName 127.0.0.1
    Port 22
    User $IdentityName
    IdentityFile $IdentityKeyPrivate
    IdentitiesOnly yes
    UserKnownHostsFile $KnownHosts
    StrictHostKeyChecking yes
    BatchMode yes
"@ | Set-Content $SshConfig -Encoding ascii
}

if ($PSCmdlet.ShouldProcess($KnownHosts, 'write pinned known_hosts')) {
  Set-Content $KnownHosts -Value $HostKeyLine -Encoding ascii
}

if ($PSCmdlet.ShouldProcess($BunTarget, 'stage bun.exe for svc-agent')) {
  Copy-Item -LiteralPath $BunExe -Destination $BunTarget -Force
}

# svc-agent + SYSTEM + Administrators only on everything under ExecDir.
$acl = Get-Acl $ExecDir
$acl.SetAccessRuleProtection($true, $false)
foreach ($r in @($acl.Access)) { $acl.RemoveAccessRule($r) | Out-Null }
foreach ($who in @("*$($user.SID.Value)", 'NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators', "*$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)")) {
  $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
    $who, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
  $acl.AddAccessRule($rule)
}
Set-Acl $ExecDir $acl

# Grant svc-agent Read&Execute on the dotfiles repo so agent-remote.ts and
# its module tree are reachable inside session 0.
if ($PSCmdlet.ShouldProcess($DotfilesRoot, 'grant svc-agent RX on dotfiles repo')) {
  & icacls.exe $DotfilesRoot /grant "${IdentityName}:(OI)(CI)RX" /T /Q | Out-Null
  if ($LASTEXITCODE -ne 0) { Write-Warning "icacls grant returned $LASTEXITCODE — verify svc-agent can read $DotfilesRoot" }
}

# Optional secrets env (e.g. INFISICAL_TOKEN). Copied with svc-agent-only
# read ACL; the interactive user is deliberately NOT granted access.
$secretsTarget = ''
if ($SecretsEnvFile) {
  if (-not (Test-Path -LiteralPath $SecretsEnvFile)) { throw "SecretsEnvFile not found: $SecretsEnvFile" }
  if ($PSCmdlet.ShouldProcess($SecretsTarget, 'stage secrets env for svc-agent')) {
    Copy-Item -LiteralPath $SecretsEnvFile -Destination $SecretsTarget -Force
    $sacl = Get-Acl $SecretsTarget
    $sacl.SetAccessRuleProtection($true, $false)
    foreach ($r in @($sacl.Access)) { $sacl.RemoveAccessRule($r) | Out-Null }
    foreach ($who in @("*$($user.SID.Value)", 'NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
      $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $who, 'FullControl', 'None', 'None', 'Allow')
      $sacl.AddAccessRule($rule)
    }
    Set-Acl $SecretsTarget $sacl
    $secretsTarget = $SecretsTarget
    Write-Host "staged secrets env (svc-agent-only ACL)"
  }
}

$armed = [ordered]@{
  version        = 1
  armedUtc       = (Get-Date).ToUniversalTime().ToString('o')
  sshConfigPath  = $SshConfig
  sshAlias       = $SshAlias
  expectedSid    = $sid
  expectedUser   = "$env:COMPUTERNAME\$IdentityName"
  remoteEntry    = $remoteEntry
  bunPath        = $BunTarget
  secretsEnvFile = $secretsTarget
}
if ($PSCmdlet.ShouldProcess($ArmedFile, 'write armed.json admission file')) {
  $armed | ConvertTo-Json | Set-Content $ArmedFile -Encoding utf8
}

Write-Host ''
Write-Host "armed: $ArmedFile"
Write-Host "  alias=$SshAlias user=$IdentityName sid=$sid"
Write-Host "  remoteEntry=$remoteEntry"
Write-Host "  bunPath=$BunTarget secretsEnv=$(if ($secretsTarget) { $secretsTarget } else { 'none' })"
Write-Host ''
Write-Host 'NEXT:'
Write-Host "  1. verify route: ssh -F `"$SshConfig`" $SshAlias `"`"$BunTarget`" `"`"$remoteEntry`" ping`"`""
Write-Host '  2. certify: .\certify-session0.ps1 -User svc-agent -BoundaryIdentity svc-agent -SshKey <agent-key>'
Write-Host '  3. dotfiles launcher picks this up automatically on win32 exec routes (no env flag)'
Write-Host '  4. disarm: .\arm-session0.ps1 -Disarm'
