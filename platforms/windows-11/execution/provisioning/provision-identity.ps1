#requires -Version 5.1
<#
.SYNOPSIS
  Provision the dedicated non-admin execution identity for the session-0
  managed-execution boundary (pc-setup#529 / guard.md / ADR-0037).

.DESCRIPTION
  ADMIN REQUIRED. Run ONCE from an elevated shell. Idempotent; rollback is
  scoped to resources this script provably created (recorded in a state
  file). Creates a local user that:

    - is NOT in Administrators (Medium IL token only)
    - is DENIED interactive and Remote-Desktop logon at the OS level via
      LSA account rights (SeDenyInteractiveLogonRight,
      SeDenyRemoteInteractiveLogonRight). Network logon (sshd) and batch
      logon are unaffected, so ssh-key execution still works while the
      InteractiveToken scheduled-task escape (T3) and any console/RDP
      logon are dead-ended by the OS, not by convention.
    - authenticates to session-0 sshd via a DEDICATED public key file
      supplied by the operator (-AuthorizedKeyFile). Management keys
      (id_ed25519_devices etc.) are never reused or copied.

  The script does NOT: store any password, copy DPAPI blobs or credential
  stores, modify the management identity (`basic`), change sshd_config,
  or touch the devices registry. Credential seeding under the new
  identity is a separate owner-assisted step (guard.md checklist).

  SAFETY: if a local user with -IdentityName already exists and was NOT
  created by this script (no matching state file), the script refuses to
  modify it. It never deletes a pre-existing account.

.EXAMPLE
  # elevated PowerShell — dedicated keypair generated beforehand:
  ssh-keygen -t ed25519 -f ~\.ssh\id_agent_svc -N ''
  .\provision-identity.ps1 -AuthorizedKeyFile ~\.ssh\id_agent_svc.pub

.EXAMPLE
  .\provision-identity.ps1 -Rollback
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
  [string]$IdentityName = 'svc-agent',
  [string]$AuthorizedKeyFile = '',
  [switch]$Rollback
)

$ErrorActionPreference = 'Stop'

$StateDir  = 'C:\ProgramData\pc-setup\exec-identity'
$StateFile = Join-Path $StateDir "$IdentityName.state.json"
$Marker    = 'pc-setup#529 session-0 execution identity'

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) { throw 'must run elevated (local admin)' }

# --- LSA helpers: apply/verify per-account logon rights ----------------------
$LsaSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class LsaRights {
  [StructLayout(LayoutKind.Sequential)]
  struct LSA_OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public int Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
  [StructLayout(LayoutKind.Sequential)]
  struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }

  [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern uint LsaOpenPolicy(IntPtr SystemName, ref LSA_OBJECT_ATTRIBUTES ObjectAttributes, int DesiredAccess, out IntPtr PolicyHandle);
  [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr ObjectHandle);
  [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern uint LsaAddAccountRights(IntPtr PolicyHandle, IntPtr AccountSid, LSA_UNICODE_STRING[] UserRights, int CountOfRights);
  [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern uint LsaRemoveAccountRights(IntPtr PolicyHandle, IntPtr AccountSid, bool AllRights, LSA_UNICODE_STRING[] UserRights, int CountOfRights);
  [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern uint LsaEnumerateAccountRights(IntPtr PolicyHandle, IntPtr AccountSid, out IntPtr UserRights, out int CountOfRights);
  [DllImport("advapi32.dll")] static extern uint LsaFreeMemory(IntPtr Buffer);

  const int POLICY_LOOKUP_NAMES = 0x00000800;
  const int POLICY_CREATE_ACCOUNT = 0x00000010;
  const int POLICY_VIEW_LOCAL_INFORMATION = 0x00000001;
  static IntPtr Policy;
  static string[] RightNames = new string[] {
    "SeDenyInteractiveLogonRight",
    "SeDenyRemoteInteractiveLogonRight"
  };

  static LSA_UNICODE_STRING ToUS(string s) {
    var us = new LSA_UNICODE_STRING();
    us.Buffer = Marshal.StringToHGlobalUni(s);
    us.Length = (ushort)(s.Length * 2);
    us.MaximumLength = (ushort)(us.Length + 2);
    return us;
  }
  static void FreeUS(LSA_UNICODE_STRING us) { if (us.Buffer != IntPtr.Zero) Marshal.FreeHGlobal(us.Buffer); }

  public static void Open() {
    var oa = new LSA_OBJECT_ATTRIBUTES();
    oa.Length = Marshal.SizeOf(typeof(LSA_OBJECT_ATTRIBUTES));
    uint st = LsaOpenPolicy(IntPtr.Zero, ref oa, POLICY_LOOKUP_NAMES | POLICY_CREATE_ACCOUNT | POLICY_VIEW_LOCAL_INFORMATION, out Policy);
    if (st != 0) throw new Exception("LsaOpenPolicy failed: 0x" + st.ToString("X8"));
  }
  public static void Close() { if (Policy != IntPtr.Zero) { LsaClose(Policy); Policy = IntPtr.Zero; } }

  public static void SetRights(IntPtr sidPtr, bool grant) {
    var us = new LSA_UNICODE_STRING[RightNames.Length];
    for (int i = 0; i < RightNames.Length; i++) us[i] = ToUS(RightNames[i]);
    try {
      uint st = grant
        ? LsaAddAccountRights(Policy, sidPtr, us, us.Length)
        : LsaRemoveAccountRights(Policy, sidPtr, true, null, 0);
      if (st != 0) throw new Exception("Lsa rights op failed: 0x" + st.ToString("X8"));
    } finally { foreach (var u in us) FreeUS(u); }
  }

  public static List<string> GetRights(IntPtr sidPtr) {
    IntPtr buf; int count;
    uint st = LsaEnumerateAccountRights(Policy, sidPtr, out buf, out count);
    if (st != 0) throw new Exception("LsaEnumerateAccountRights failed: 0x" + st.ToString("X8"));
    var names = new List<string>();
    try {
      int stride = Marshal.SizeOf(typeof(LSA_UNICODE_STRING));
      for (int i = 0; i < count; i++) {
        var us = (LSA_UNICODE_STRING)Marshal.PtrToStructure(IntPtr.Add(buf, i * stride), typeof(LSA_UNICODE_STRING));
        names.Add(Marshal.PtrToStringUni(us.Buffer, us.Length / 2));
      }
    } finally { LsaFreeMemory(buf); }
    return names;
  }
}
'@
Add-Type -TypeDefinition $LsaSource -Language CSharp

# LSA account-rights APIs take a native SID pointer (not a string).
$SidSource = @'
using System;
using System.Runtime.InteropServices;
public static class SidPtr {
  [DllImport("advapi32.dll")] public static extern bool ConvertStringSidToSid(string StringSid, out IntPtr Sid);
  [DllImport("kernel32.dll")] public static extern IntPtr LocalFree(IntPtr hMem);
  public static IntPtr FromString(string sid) {
    IntPtr p;
    if (!ConvertStringSidToSid(sid, out p)) throw new Exception("ConvertStringSidToSid failed");
    return p;
  }
}
'@
Add-Type -TypeDefinition $SidSource -Language CSharp

function Read-State {
  if (Test-Path $StateFile) { return Get-Content $StateFile -Raw | ConvertFrom-Json }
  return $null
}
function Write-State($state) {
  New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
  $state | ConvertTo-Json | Set-Content $StateFile -Encoding utf8
}

function Get-ProfilePath([string]$Name) {
  $sid = (Get-LocalUser -Name $Name).SID.Value
  $key = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid"
  if (Test-Path $key) {
    $p = (Get-ItemProperty $key -Name ProfileImagePath -ErrorAction SilentlyContinue).ProfileImagePath
    if ($p) { return $p }
  }
  return "C:\Users\$Name"
}

# --- rollback -------------------------------------------------------------------
if ($Rollback) {
  $state = Read-State
  $user  = Get-LocalUser -Name $IdentityName -ErrorAction SilentlyContinue
  if ($user -and $state -and $state.sid -eq $user.SID.Value) {
    if ($PSCmdlet.ShouldProcess("user $IdentityName", 'rollback: remove execution identity created by this script')) {
      [LsaRights]::Open()
      try {
        $sp = [SidPtr]::FromString($state.sid)
        try { [LsaRights]::SetRights($sp, $false) } finally { [SidPtr]::LocalFree($sp) | Out-Null }
      } finally { [LsaRights]::Close() }
      Remove-LocalUser -Name $IdentityName
      Write-Host "removed local user $IdentityName (SID $($state.sid))"
    }
  } elseif ($user) {
    throw "rollback refused: $IdentityName exists (SID $($user.SID.Value)) but no matching state file — refusing to delete a pre-existing account"
  } else {
    Write-Host "user $IdentityName not present"
  }
  # Remove only the authorized_keys file/dir this script wrote.
  $profile = if ($state -and $state.profilePath) { $state.profilePath } else { Get-ProfilePath $IdentityName }
  $akDir = Join-Path $profile '.ssh'
  $akFile = Join-Path $akDir 'authorized_keys'
  if (Test-Path $akFile) {
    $other = Get-ChildItem $akDir -Force | Where-Object Name -ne 'authorized_keys'
    if (-not $other -and $state -and $state.keySha256 -and
        ((Get-FileHash $akFile -Algorithm SHA256).Hash -eq $state.keySha256)) {
      if ($PSCmdlet.ShouldProcess($akFile, 'rollback: remove authorized_keys written by this script')) {
        Remove-Item $akFile -Force
        if (-not (Get-ChildItem $akDir -Force)) { Remove-Item $akDir -Force }
        Write-Host "removed authorized_keys"
      }
    } else {
      Write-Warning "authorized_keys at $akFile does not match recorded hash or dir holds other files — leaving for manual review"
    }
  }
  if ($state) { Remove-Item $StateFile -Force }
  Write-Host 'rollback complete. Management route (basic) untouched.'
  return
}

# --- preconditions ---------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($AuthorizedKeyFile)) {
  throw 'AuthorizedKeyFile is required: path to a DEDICATED agent .pub file (generate a NEW keypair; do not reuse id_ed25519_devices).'
}
if (-not (Test-Path $AuthorizedKeyFile)) { throw "AuthorizedKeyFile not found: $AuthorizedKeyFile" }
$keyLines = @(Get-Content $AuthorizedKeyFile | Where-Object { $_ -match '\S' })
if ($keyLines.Count -ne 1) { throw "authorized_keys file must contain exactly one non-empty line (got $($keyLines.Count))" }
$AuthorizedKeyPub = $keyLines[0].Trim()
if ($AuthorizedKeyPub -notmatch '^(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/=]+( .+)?$') {
  throw 'key line is not a recognized single public key'
}
$keySha256 = (Get-FileHash $AuthorizedKeyFile -Algorithm SHA256).Hash

# --- existing-user guard -----------------------------------------------------------
$existing = Get-LocalUser -Name $IdentityName -ErrorAction SilentlyContinue
$state    = Read-State
if ($existing -and (-not $state -or $state.sid -ne $existing.SID.Value)) {
  throw "user $IdentityName already exists (SID $($existing.SID.Value)) and was not created by this script — refusing to modify a pre-existing account"
}

# --- create user -------------------------------------------------------------------
if (-not $existing) {
  if ($PSCmdlet.ShouldProcess("user $IdentityName", 'create non-admin local user')) {
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $pw = [Convert]::ToBase64String($bytes) + '!aA1'
    $secure = ConvertTo-SecureString $pw -AsPlainText -Force
    New-LocalUser -Name $IdentityName -Password $secure -PasswordNeverExpires `
      -UserMayNotChangePassword -AccountNeverExpires -Description $Marker | Out-Null
    Write-Host "created local user $IdentityName (not in Administrators)"
  }
} else {
  Write-Host "user $IdentityName already exists (created by this script) — ensuring desired state"
}
$user = Get-LocalUser -Name $IdentityName
$sidPtr = $null
[void][SidPtr]::FromString($user.SID.Value)  # validate SID conversion works

# Hard guarantee: strip Administrators membership if somehow present.
$admins = Get-LocalGroupMember -Group 'Administrators' -ErrorAction SilentlyContinue |
  Where-Object { $_.SID.Value -eq $user.SID.Value }
foreach ($m in $admins) {
  if ($PSCmdlet.ShouldProcess("Administrators\$($m.Name)", 'remove execution identity from Administrators')) {
    Remove-LocalGroupMember -Group 'Administrators' -Member $m.Name
    Write-Host "removed $($m.Name) from Administrators"
  }
}

# --- OS-enforced logon denial ---------------------------------------------------------
# Deny interactive + RDP; network (sshd) and batch logon stay permitted.
[LsaRights]::Open()
try {
  $sp = [SidPtr]::FromString($user.SID.Value)
  try {
    if ($PSCmdlet.ShouldProcess("$IdentityName", 'deny interactive + RDP logon (OS-enforced)')) {
      [LsaRights]::SetRights($sp, $true)
      $have = [LsaRights]::GetRights($sp)
      foreach ($r in @('SeDenyInteractiveLogonRight', 'SeDenyRemoteInteractiveLogonRight')) {
        if ($have -notcontains $r) { throw "post-check failed: $r not present on $IdentityName" }
      }
      Write-Host "applied+verified deny logon rights on $IdentityName"
    }
  } finally { [SidPtr]::LocalFree($sp) | Out-Null }
} finally { [LsaRights]::Close() }

# --- ensure a real profile exists -------------------------------------------------------
# sshd resolves ~/.ssh/authorized_keys through the user's profile path; a
# local user that has never logged on has no profile and pubkey auth fails
# (or the session stalls in profile load). LoadUserProfile needs a token,
# so the throwaway password is reset in-memory, used once for a NETWORK
# logon, then discarded — nothing is persisted.
$profilePath = $null
$plKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$($user.SID.Value)"
if (Test-Path $plKey) {
  $pp = (Get-ItemProperty $plKey -Name ProfileImagePath -ErrorAction SilentlyContinue).ProfileImagePath
  if ($pp) { $profilePath = $pp }
}
if (-not $profilePath) {
  if ($PSCmdlet.ShouldProcess("$IdentityName profile", 'create user profile via LoadUserProfile')) {
    $profSrc = @'
using System;
using System.Runtime.InteropServices;
public static class ProfApi {
  [DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  public static extern bool LogonUser(string user, string domain, string pass, int logonType, int logonProvider, out IntPtr token);
  [DllImport("userenv.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  public static extern bool LoadUserProfile(IntPtr hToken, ref PROFILEINFO pi);
  [DllImport("userenv.dll", SetLastError=true)]
  public static extern bool UnloadUserProfile(IntPtr hToken, IntPtr hProfile);
  [DllImport("kernel32.dll", SetLastError=true)]
  public static extern bool CloseHandle(IntPtr h);
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct PROFILEINFO {
    public int cbSize; public int dwFlags; public string lpUserName;
    public string lpProfilePath; public string lpDefaultPath;
    public string lpServerName; public string lpPolicyPath; public IntPtr hProfile;
  }
}
'@
    Add-Type -TypeDefinition $profSrc
    $pwBytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($pwBytes)
    $pw = [Convert]::ToBase64String($pwBytes) + '!aA1'
    Set-LocalUser -Name $IdentityName -Password (ConvertTo-SecureString $pw -AsPlainText -Force)
    $tok = [IntPtr]::Zero
    if (-not [ProfApi]::LogonUser($IdentityName, $env:COMPUTERNAME, $pw, 3, 0, [ref]$tok)) {
      $pw = $null
      throw "LogonUser for profile creation failed: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
    }
    $pw = $null; $pwBytes = $null
    $pi = New-Object ProfApi+PROFILEINFO
    $pi.cbSize = [Runtime.InteropServices.Marshal]::SizeOf([type][ProfApi+PROFILEINFO])
    $pi.lpUserName = $IdentityName
    try {
      if (-not [ProfApi]::LoadUserProfile($tok, [ref]$pi)) {
        throw "LoadUserProfile failed: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
      }
      $profilePath = $pi.lpProfilePath
      Write-Host "created profile: $profilePath"
    } finally {
      if ($pi.hProfile -ne [IntPtr]::Zero) { [void][ProfApi]::UnloadUserProfile($tok, $pi.hProfile) }
      [void][ProfApi]::CloseHandle($tok)
    }
  }
}
if (-not $profilePath) { $profilePath = Get-ProfilePath $IdentityName }

# --- state (early) ---------------------------------------------------------------------
# Persist ownership evidence BEFORE the .ssh/ACL section: all fields are
# already known, and if a later step fails (e.g. a transient SAM/LSA
# replication lag on the fresh SID), a re-run must recognize this account
# as script-created instead of refusing it as pre-existing.
Write-State ([ordered]@{
  script      = 'provision-identity.ps1'
  marker      = $Marker
  sid         = $user.SID.Value
  profilePath = $profilePath
  keySha256   = $keySha256
  createdUtc  = (Get-Date).ToUniversalTime().ToString('o')
})

# The fresh SID can lag in SAM/LSA replication; authorization APIs that
# translate "*SID" identity references fail with IdentityNotMapped even
# after the SID itself resolves, so ACL rules must use the NTAccount
# form. Wait for the translation, then keep the account name for rules.
$svcNtAccount = $null
$deadline = (Get-Date).AddSeconds(30)
while ($true) {
  try {
    $svcNtAccount = ([System.Security.Principal.SecurityIdentifier]::new($user.SID.Value)).Translate([System.Security.Principal.NTAccount]).Value
    break
  } catch {
    if ((Get-Date) -ge $deadline) { throw "SID $($user.SID.Value) still not resolvable after 30s: $($_.Exception.Message)" }
    Start-Sleep -Seconds 2
  }
}

# --- ssh authorized_keys (real profile path, restricted ACL) ---------------------------
$sshDir  = Join-Path $profilePath '.ssh'
$akFile  = Join-Path $sshDir 'authorized_keys'
if ($PSCmdlet.ShouldProcess($akFile, 'write authorized_keys (dedicated agent key)')) {
  New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
  # Restrict ACL on dir and file: identity + SYSTEM + Administrators only.
  $acl = Get-Acl $sshDir
  $acl.SetAccessRuleProtection($true, $false)
  foreach ($r in @($acl.Access)) { $acl.RemoveAccessRule($r) | Out-Null }
  foreach ($who in @($svcNtAccount, 'NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
      $who, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($rule)
  }
  Set-Acl $sshDir $acl
  Set-Content -Path $akFile -Value $AuthorizedKeyPub -Encoding ascii
  $fakl = Get-Acl $akFile
  $fakl.SetAccessRuleProtection($true, $false)
  foreach ($r in @($fakl.Access)) { $fakl.RemoveAccessRule($r) | Out-Null }
  foreach ($who in @($svcNtAccount, 'NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
      $who, 'FullControl', 'None', 'None', 'Allow')
    $fakl.AddAccessRule($rule)
  }
  Set-Acl $akFile $fakl
  Write-Host "wrote authorized_keys for $IdentityName (profile: $profilePath)"
}

# --- post-checks -------------------------------------------------------------------------
$inAdmin = (Get-LocalGroupMember -Group 'Administrators' -ErrorAction SilentlyContinue |
  Where-Object { $_.SID.Value -eq $user.SID.Value }).Count -gt 0
Write-Host ''
Write-Host "user=$IdentityName sid=$($user.SID.Value) admin=$inAdmin profile=$profilePath"
if ($inAdmin) { throw "post-check failed: $IdentityName is still in Administrators" }
Write-Host ''
Write-Host 'NEXT (manual, owner-assisted — see guard.md checklist):'
Write-Host "  1. from an admin shell: ssh -i <agent-key> $IdentityName@127.0.0.1 'whoami /groups'  # expect Medium IL, no Administrators"
Write-Host '  2. negative tests from the new identity (WTS/task/runas denials; interactive/RDP logon should now fail at OS level)'
Write-Host '  3. credential seeding decision (DPAPI is per-user; do NOT copy stores)'
Write-Host "  4. certify: .\certify-session0.ps1 -User $IdentityName -BoundaryIdentity $IdentityName -SshKey <agent-key>"
Write-Host '  5. rollback if needed: .\provision-identity.ps1 -Rollback'
