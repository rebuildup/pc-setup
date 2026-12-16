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

  STAGING vs ACTIVATION (pc-setup PR #521 review — certification-gated):
    Default run  -> STAGING ONLY. Writes armed.json + ssh_config +
                    known_hosts + bun.exe + optional secrets.env and
                    tightens the ExecDir ACL, but does NOT write
                    boundary.json. With no policy file the dotfiles
                    launcher stays in legacy mode — the production
                    route is NOT enabled. Safe to run before
                    certification; staging does not change behavior.
    -Activate    -> PRODUCTION ARMING, gated on certification evidence.
                    Requires -VerdictFile pointing at a
                    certify-session0.ps1 verdict JSON that shows
                    execCompat.passed AND boundary.passed for THIS
                    identity on THIS host. Only then is
                    boundary.json {"state":"armed"} written, which is
                    what flips the launcher to session-0 relocation.
                    Also writes the HKLM deployment marker
                    (HKLM\SOFTWARE\pc-setup\exec-identity\Deployed=1)
                    so a later loss of C:\ProgramData\pc-setup fails
                    CLOSED in the launcher instead of silently
                    reopening the legacy session-1 route (pc-setup#550).
    -Disarm      -> SAFE STOP. Writes boundary.json {"state":"halted"}
                    and removes armed.json. Exec routes REFUSE (exit
                    42) — never a legacy fallback. Re-arm via -Activate.
                    The deployment marker is kept (boundary still
                    deployed, safe-stopped).
    -Retire      -> explicit admin decommission. Removes boundary.json,
                    armed.json AND the HKLM deployment marker,
                    returning the launcher to legacy local execution.
                    The ONLY path back to legacy.

  TRUSTED POLICY ACL: everything under $ExecDir is ACL'd so the
  interactive user gets ReadAndExecute only — armed.json,
  boundary.json and ssh_config cannot be rewritten by an unelevated
  process (a writable admission file would let a session-1 process
  redirect the "trusted" route).

.EXAMPLE
  .\arm-session0.ps1 -IdentityKeyPrivate ~\.ssh\id_agent_exec `
                     -IdentityKeyPublic ~\.ssh\id_agent_exec.pub `
                     -DotfilesRoot C:\Users\rebui\src\dotfiles
  # staging only — production route stays legacy until:
.EXAMPLE
  .\arm-session0.ps1 -Activate -VerdictFile C:\...\certify-verdict-<ts>.json
.EXAMPLE
  .\arm-session0.ps1 -Disarm    # safe stop (exec refuses)
.EXAMPLE
  .\arm-session0.ps1 -Retire    # return to legacy (admin decommission)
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
  # Probe scripts certify-session0.ps1 runs inside session 0 via ssh.
  # Staged under $ExecDir\probes (RX for svc-agent) so the remote side
  # never reads the interactive user's tree. '' = auto-detect
  # ..\probes next to this script; 'none' = skip staging.
  [string]$ProbesDir = '',
  [switch]$Disarm,
  [switch]$Retire,
  # Production arming: only with a passing certify-session0 verdict.
  [switch]$Activate,
  [string]$VerdictFile = ''
)

$ErrorActionPreference = 'Stop'

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
if (-not (Test-Admin)) { throw 'must run elevated (local admin)' }

$ArmedFile   = Join-Path $ExecDir 'armed.json'
$PolicyFile  = Join-Path $ExecDir 'boundary.json'
$DeployedKey = 'HKLM:\SOFTWARE\pc-setup\exec-identity'
$SshConfig   = Join-Path $ExecDir 'ssh_config'
$KnownHosts  = Join-Path $ExecDir 'known_hosts'
$BunTarget   = Join-Path $ExecDir 'bun.exe'
$SecretsTarget = Join-Path $ExecDir 'secrets.env'
$SshAlias    = 'agent-exec'

if ($Retire) {
  # Explicit admin decommission — the ONLY way back to legacy local
  # execution. Removes the policy marker, the admission file, and the
  # HKLM deployment marker; only then does the launcher observe
  # "never deployed" again.
  foreach ($f in @($PolicyFile, $ArmedFile)) {
    if (Test-Path $f) {
      if ($PSCmdlet.ShouldProcess($f, 'retire session-0 exec route (return to legacy)')) {
        Remove-Item $f -Force
      }
    }
  }
  # Remove the HKLM deployment marker too — without it the launcher
  # would read "policy absent + deployed" as halted and refuse forever.
  if ($PSCmdlet.ShouldProcess($DeployedKey, 'remove deployment marker (return to legacy)')) {
    Remove-ItemProperty -Path $DeployedKey -Name 'Deployed' -ErrorAction SilentlyContinue
    if (-not (Get-Item $DeployedKey -ErrorAction SilentlyContinue).Property) {
      Remove-Item $DeployedKey -Force -ErrorAction SilentlyContinue
    }
  }
  Write-Host 'retired: boundary.json + armed.json + deployment marker removed — launcher returns to legacy local execution'
  Write-Host 'note: ssh_config/known_hosts/bun.exe/secrets.env left in place; remove manually if unwanted'
  return
}

if ($Disarm) {
  # SAFE STOP, not legacy fallback: policy -> halted, admission removed.
  # Exec routes refuse (exit 42) until re-armed or explicitly retired.
  New-Item -ItemType Directory -Path $ExecDir -Force | Out-Null
  $halted = [ordered]@{
    version   = 1
    state     = 'halted'
    haltedUtc = (Get-Date).ToUniversalTime().ToString('o')
    reason    = 'disarm via arm-session0.ps1 -Disarm'
  }
  if ($PSCmdlet.ShouldProcess($PolicyFile, 'write halted boundary policy (safe stop)')) {
    # BOM-less UTF-8: the dotfiles launcher parses these files with
    # JSON.parse, which rejects the BOM that PS5.1 Set-Content utf8
    # emits (pc-setup#550 — armed boundaries read as halted).
    [IO.File]::WriteAllText($PolicyFile, ($halted | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
    # The halted marker must be just as tamper-resistant as the armed
    # one: write only by SYSTEM/Admins, read by everyone else. Without
    # this a first-run -Disarm on a default-ACL directory could leave a
    # user-deletable policy file (delete -> "legacy" -> bypass).
    $pacl = Get-Acl $PolicyFile
    $pacl.SetAccessRuleProtection($true, $false)
    foreach ($r in @($pacl.Access)) { $pacl.RemoveAccessRule($r) | Out-Null }
    foreach ($who in @('NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
      $pacl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        $who, 'FullControl', 'None', 'None', 'Allow')))
    }
    $pacl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
      'NT AUTHORITY\Authenticated Users', 'ReadAndExecute', 'None', 'None', 'Allow')))
    Set-Acl $PolicyFile $pacl
  }
  if (Test-Path $ArmedFile) {
    if ($PSCmdlet.ShouldProcess($ArmedFile, 'remove admission file (safe stop)')) {
      Remove-Item $ArmedFile -Force
    }
  }
  Write-Host "halted: $PolicyFile state=halted — exec routes now REFUSE (exit 42), no legacy fallback"
  Write-Host '  re-arm: .\arm-session0.ps1 -Activate -VerdictFile <certify-verdict.json>   retire to legacy: .\arm-session0.ps1 -Retire'
  return
}

if ($Activate) {
  # PRODUCTION ARMING — gated on certification evidence. The policy
  # marker is the ONLY thing that flips the launcher to session-0
  # relocation, so it is written exclusively here, after verifying a
  # passing certify-session0 verdict for THIS identity on THIS host.
  if (-not $VerdictFile) { throw '-Activate requires -VerdictFile <certify-verdict-*.json>' }
  if (-not (Test-Path -LiteralPath $VerdictFile)) { throw "verdict file not found: $VerdictFile" }
  if (-not (Test-Path -LiteralPath $ArmedFile)) {
    throw "no admission file $ArmedFile — run staging arm first (default invocation)"
  }
  $verdict = Get-Content -LiteralPath $VerdictFile -Raw | ConvertFrom-Json
  $problems = New-Object System.Collections.Generic.List[string]
  if (-not $verdict.execCompat -or -not $verdict.execCompat.passed) { $problems.Add('execCompat.passed != true') }
  if (-not $verdict.boundary -or -not $verdict.boundary.requested -or -not $verdict.boundary.passed) { $problems.Add('boundary.passed != true (or not requested)') }
  if ($verdict.boundaryIdentity -ne $IdentityName) { $problems.Add("boundaryIdentity='$($verdict.boundaryIdentity)' != '$IdentityName'") }
  if ($verdict.user -ne $IdentityName) { $problems.Add("verdict.user='$($verdict.user)' != '$IdentityName'") }
  if ($verdict.host -ne $env:COMPUTERNAME) { $problems.Add("verdict.host='$($verdict.host)' != '$env:COMPUTERNAME'") }
  if ($problems.Count -gt 0) {
    throw ("refusing to arm: verdict does not certify this boundary`n  - " + ($problems -join "`n  - ") + "`nverdict: $VerdictFile")
  }
  $policy = [ordered]@{
    version      = 1
    state        = 'armed'
    activatedUtc = (Get-Date).ToUniversalTime().ToString('o')
    identity     = $IdentityName
    verdictFile  = (Resolve-Path -LiteralPath $VerdictFile).Path
  }
  if ($PSCmdlet.ShouldProcess($PolicyFile, 'write boundary.json policy (state=armed) — ENABLES session-0 relocation')) {
    [IO.File]::WriteAllText($PolicyFile, ($policy | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
  }
  # Deployment marker outside ProgramData: proves to the launcher that
  # the boundary was deployed even if exec-identity is later deleted,
  # so the absent-policy path fails closed instead of legacy (pc-setup#550).
  if ($PSCmdlet.ShouldProcess("$DeployedKey\Deployed", 'write deployment marker (fail-closed on policy loss)')) {
    New-Item -Path $DeployedKey -Force | Out-Null
    New-ItemProperty -Path $DeployedKey -Name 'Deployed' -Value 1 -PropertyType DWord -Force | Out-Null
  }
  Write-Host "ACTIVATED: $PolicyFile state=armed — managed exec routes now relocate to session-0"
  Write-Host "  evidence: $VerdictFile"
  return
}

# --- preconditions ---------------------------------------------------------------
$user = Get-LocalUser -Name $IdentityName -ErrorAction SilentlyContinue
if (-not $user) { throw "user $IdentityName not found — run provision-identity.ps1 first" }
$stateFile = Join-Path $ExecDir "$IdentityName.state.json"
if (-not (Test-Path $stateFile)) { throw "no state file $stateFile — $IdentityName was not created by provision-identity.ps1" }
$sid = $user.SID.Value
# "*SID" ACL identities can fail to translate for freshly created
# accounts; use the NTAccount form for svc-agent rules.
$svcNtAccount = ([System.Security.Principal.SecurityIdentifier]::new($sid)).Translate([System.Security.Principal.NTAccount]).Value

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
    # Port 22 is the ssh default, so known_hosts stores it as a plain
    # "127.0.0.1" entry; ":22"-suffixed and bracketed forms are also valid.
    # Explicit non-22 ports (e.g. [127.0.0.1]:2223) must NOT match.
    $line = Get-Content $kh | Where-Object { $_ -match '^\[?127\.0\.0\.1\]?(?::22)?\s' } | Select-Object -First 1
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

# Stage the certification probe scripts. certify-session0.ps1 executes
# these inside session 0 over ssh; keeping a stale copy here would run
# outdated boundary checks, so re-stage on every arm run (idempotent).
if ($ProbesDir -ne 'none') {
  if (-not $ProbesDir) {
    $ProbesDir = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\probes'))
  }
  $probeFiles = @('session0.ps1', 'boundary-tests.ps1')
  $missing = @($probeFiles | Where-Object { -not (Test-Path -LiteralPath (Join-Path $ProbesDir $_)) })
  if ($missing) {
    Write-Warning "probe scripts not found in $ProbesDir (missing: $($missing -join ', ')) — certification will use whatever is already staged"
  } else {
    $probeTarget = Join-Path $ExecDir 'probes'
    if ($PSCmdlet.ShouldProcess($probeTarget, 'stage session-0 probe scripts')) {
      New-Item -ItemType Directory -Path $probeTarget -Force | Out-Null
      foreach ($pf in $probeFiles) {
        Copy-Item -LiteralPath (Join-Path $ProbesDir $pf) -Destination (Join-Path $probeTarget $pf) -Force
      }
      # svc-agent reads them over ssh; ensure RX explicitly (the dir may
      # predate the ExecDir ACL hardening below).
      & icacls.exe $probeTarget /grant "${IdentityName}:(OI)(CI)RX" /T /Q | Out-Null
    }
  }
}

# Trusted-policy ACL: the admission/policy material must NOT be writable
# by the interactive user — a session-1 process that could rewrite
# armed.json/ssh_config could redirect the "trusted" route (e.g. via a
# crafted ssh_config PermitLocalCommand). Grants:
#   SYSTEM / Administrators : FullControl (provisioning + admin ops)
#   svc-agent                : ReadAndExecute (remote entry reads
#                              armed.json/boundary.json/secrets.env)
#   interactive user        : ReadAndExecute only (launcher + local ssh
#                              read the files; cannot modify them)
$acl = Get-Acl $ExecDir
$acl.SetAccessRuleProtection($true, $false)
foreach ($r in @($acl.Access)) { $acl.RemoveAccessRule($r) | Out-Null }
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
  $svcNtAccount, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
$interactiveNt = ([Security.Principal.WindowsIdentity]::GetCurrent().User).Translate([Security.Principal.NTAccount]).Value
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
  $interactiveNt, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
foreach ($who in @('NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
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
    foreach ($who in @($svcNtAccount, 'NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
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
  [IO.File]::WriteAllText($ArmedFile, ($armed | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
}

# NOTE: boundary.json (the production policy marker) is intentionally
# NOT written here. Staging leaves the launcher in legacy mode; only
# `-Activate -VerdictFile <passing certify verdict>` flips state=armed.
# If a policy file already exists (armed or halted), staging preserves
# it untouched.

Write-Host ''
Write-Host "staged: $ArmedFile (admission material only — production route NOT enabled)"
Write-Host "  alias=$SshAlias user=$IdentityName sid=$sid"
Write-Host "  remoteEntry=$remoteEntry"
Write-Host "  bunPath=$BunTarget secretsEnv=$(if ($secretsTarget) { $secretsTarget } else { 'none' })"
Write-Host ''
Write-Host 'NEXT:'
Write-Host "  1. staging verify: .\certify-session0.ps1 -User $IdentityName -SshKey <agent-key>   (EXEC_COMPAT)"
Write-Host "  2. boundary certify: .\certify-session0.ps1 -User $IdentityName -BoundaryIdentity $IdentityName -SshKey <agent-key> -FixtureResultFile <fixture-test-output.txt>   (BOUNDARY; T3/T8 need fixture evidence)"
Write-Host "  3. PRODUCTION arm (only after BOUNDARY PASSED): .\arm-session0.ps1 -Activate -VerdictFile <certify-verdict-*.json>"
Write-Host '  4. safe stop (exec refuses, NO legacy fallback): .\arm-session0.ps1 -Disarm'
Write-Host '  5. retire to legacy local exec (admin decommission): .\arm-session0.ps1 -Retire'
