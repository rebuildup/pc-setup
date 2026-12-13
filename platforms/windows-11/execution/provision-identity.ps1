#requires -Version 5.1
<#
.SYNOPSIS
  Provision the dedicated non-admin execution identity for the session-0
  managed-execution boundary (pc-setup#529 / guard.md / ADR-0037).

.DESCRIPTION
  ADMIN REQUIRED. Run ONCE from an elevated shell. Idempotent and
  rollback-able. Creates a local user that:
    - is NOT in Administrators (Medium IL token only)
    - has NO interactive logon session by policy of use — ssh network
      logon only (see guard.md: the no-interactive-logon property is what
      dead-ends the InteractiveToken scheduled-task escape)
    - authenticates to session-0 sshd via a DEDICATED public key supplied
      by the operator (management keys such as id_ed25519_devices are
      never reused or copied)

  The script does NOT: store any password, copy DPAPI blobs or credential
  stores, modify the management identity (`basic`), change sshd_config,
  or touch the devices registry. Credential seeding under the new
  identity is a separate owner-assisted step (guard.md checklist).

.EXAMPLE
  # elevated PowerShell:
  .\provision-execution-identity.ps1 -AuthorizedKeyPub (Get-Content ~\.ssh\id_agent.pub)

.EXAMPLE
  .\provision-execution-identity.ps1 -Rollback
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
  [string]$IdentityName = 'svc-agent',
  [string]$AuthorizedKeyPub = '',
  [switch]$Rollback
)

$ErrorActionPreference = 'Stop'

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) { throw 'must run elevated (local admin)' }

if ($Rollback) {
  if ($PSCmdlet.ShouldProcess("user $IdentityName", 'rollback: remove execution identity')) {
    if (Get-LocalUser -Name $IdentityName -ErrorAction SilentlyContinue) {
      Remove-LocalUser -Name $IdentityName
      Write-Host "removed local user $IdentityName"
    } else { Write-Host "user $IdentityName not present" }
    $profile = "C:\Users\$IdentityName"
    if (Test-Path $profile) {
      # Profile may contain the .ssh authorized_keys; remove the whole
      # profile dir only if it holds nothing but ssh material.
      $extra = Get-ChildItem $profile -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne '.ssh' }
      if (-not $extra) {
        Remove-Item $profile -Recurse -Force
        Write-Host "removed profile dir $profile"
      } else {
        Write-Warning "profile $profile contains non-ssh data; remove manually after review"
      }
    }
    Write-Host 'rollback complete. Management route (basic) untouched.'
  }
  return
}

if ([string]::IsNullOrWhiteSpace($AuthorizedKeyPub)) {
  throw 'AuthorizedKeyPub is required: pass the CONTENT of a dedicated agent .pub file (generate a NEW keypair; do not reuse id_ed25519_devices).'
}
$AuthorizedKeyPub = $AuthorizedKeyPub.Trim()
if ($AuthorizedKeyPub -notmatch '^(ssh-|ecdsa-|sk-)[A-Za-z0-9+/=]+ ') {
  throw 'AuthorizedKeyPub does not look like a single public key line'
}

# --- create user ---------------------------------------------------------------
if (-not (Get-LocalUser -Name $IdentityName -ErrorAction SilentlyContinue)) {
  if ($PSCmdlet.ShouldProcess("user $IdentityName", 'create non-admin local user')) {
    # Random password, never stored anywhere; pubkey-only ssh auth.
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $pw = [Convert]::ToBase64String($bytes) + '!aA1'
    $secure = ConvertTo-SecureString $pw -AsPlainText -Force
    New-LocalUser -Name $IdentityName -Password $secure -PasswordNeverExpires `
      -UserMayNotChangePassword -AccountNeverExpires -Description 'pc-setup#529 session-0 execution identity (non-admin, ssh pubkey only)' | Out-Null
    Write-Host "created local user $IdentityName (not in Administrators)"
  }
} else {
  Write-Host "user $IdentityName already exists — ensuring non-admin membership"
}

# Hard guarantee: strip Administrators membership if somehow present.
$admins = Get-LocalGroupMember -Group 'Administrators' -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -like "*$IdentityName" -or $_.SID.Value -eq (Get-LocalUser $IdentityName).SID.Value }
foreach ($m in $admins) {
  if ($PSCmdlet.ShouldProcess("Administrators\$($m.Name)", 'remove execution identity from Administrators')) {
    Remove-LocalGroupMember -Group 'Administrators' -Member $m.Name
    Write-Host "removed $($m.Name) from Administrators"
  }
}

# --- ssh authorized_keys --------------------------------------------------------
$sshDir = "C:\Users\$IdentityName\.ssh"
$akFile = Join-Path $sshDir 'authorized_keys'
if ($PSCmdlet.ShouldProcess($akFile, 'write authorized_keys (dedicated agent key)')) {
  New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
  # ACL: only the identity, SYSTEM, Administrators.
  $acl = Get-Acl $sshDir
  $acl.SetAccessRuleProtection($true, $false)
  foreach ($r in @($acl.Access)) { $acl.RemoveAccessRule($r) | Out-Null }
  $sid = (Get-LocalUser $IdentityName).SID
  foreach ($who in @("*$sid", 'NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
      $who, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($rule)
  }
  Set-Acl $sshDir $acl
  Set-Content -Path $akFile -Value $AuthorizedKeyPub -Encoding ascii
  Write-Host "wrote authorized_keys for $IdentityName"
}

# --- post-checks -----------------------------------------------------------------
$user = Get-LocalUser $IdentityName
$inAdmin = (Get-LocalGroupMember -Group 'Administrators' -ErrorAction SilentlyContinue |
  Where-Object { $_.SID.Value -eq $user.SID.Value }).Count -gt 0
Write-Host ''
Write-Host "user=$IdentityName admin=$inAdmin expires=$($user.PasswordExpires)"
if ($inAdmin) { throw "post-check failed: $IdentityName is still in Administrators" }
Write-Host ''
Write-Host 'NEXT (manual, owner-assisted — see guard.md checklist):'
Write-Host "  1. from an admin shell: ssh $IdentityName@127.0.0.1 'whoami /groups'  # expect Medium IL, no Administrators"
Write-Host '  2. negative tests from the new identity (WTS/task/runas denials)'
Write-Host '  3. credential seeding decision (DPAPI is per-user; do NOT copy stores)'
Write-Host '  4. certify: .\certify-session0.ps1 -User svc-agent -BoundaryIdentity svc-agent -SshKey <agent-key>'
Write-Host '  5. rollback if needed: .\provision-execution-identity.ps1 -Rollback'
