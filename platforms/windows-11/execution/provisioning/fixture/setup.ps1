# setup.ps1 — runs once at first logon inside the isolated
# Windows fixture VM (pc-setup#520 T3/T8 certification fixture).
# Creates the session-0 execution identity posture mirroring svc-agent:
#   - user 'agent' : standard user, sshd session-0 logon, LSA deny rights
#   - user 'fixture': interactive auto-logon user (the "victim" session)
#   - OpenSSH server for remote probe execution
#   - session-1 marker objects for T8 escape probes
# No secrets; throwaway fixture credentials only.
$ErrorActionPreference = 'Continue'
$log = 'C:\fixture\setup.log'
New-Item -ItemType Directory -Force C:\fixture | Out-Null
Start-Transcript -Path $log -Force | Out-Null

# --- OpenSSH Server -------------------------------------------------------------
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*'
if ($cap.State -ne 'Installed') {
  Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
}
Set-Service sshd -StartupType Automatic
Start-Service sshd

# agent is a STANDARD user -> key goes to its profile authorized_keys.
# Materialize the profile via LogonUser+LoadUserProfile before first ssh
# logon — a hand-created C:\Users\agent breaks profile creation (Event
# 1500) and pubkey auth fails (same failure fixed for svc-agent).
if (-not (Get-LocalUser -Name agent -ErrorAction SilentlyContinue)) {
  $pw = -join ((48..57)+(65..90)+(97..122) | Get-Random -Count 24 | ForEach-Object {[char]$_})
  New-LocalUser -Name agent -Password (ConvertTo-SecureString $pw -AsPlainText -Force) -PasswordNeverExpires -AccountNeverExpires | Out-Null
  # ssh password auth stays enabled but we use the key; record nothing.
}
$agentSidObj = (Get-LocalUser agent).SID
$profilePath = $null
$plKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$($agentSidObj.Value)"
if (Test-Path $plKey) {
  $pp = (Get-ItemProperty $plKey -Name ProfileImagePath -ErrorAction SilentlyContinue).ProfileImagePath
  if ($pp) { $profilePath = $pp }
}
if (-not $profilePath) {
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
  Set-LocalUser -Name agent -Password (ConvertTo-SecureString $pw -AsPlainText -Force)
  $tok = [IntPtr]::Zero
  if (-not [ProfApi]::LogonUser('agent', $env:COMPUTERNAME, $pw, 3, 0, [ref]$tok)) {
    $pw = $null; $pwBytes = $null
    throw "LogonUser for profile creation failed: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
  }
  $pw = $null; $pwBytes = $null
  $pi = New-Object ProfApi+PROFILEINFO
  $pi.cbSize = [Runtime.InteropServices.Marshal]::SizeOf([type][ProfApi+PROFILEINFO])
  $pi.lpUserName = 'agent'
  try {
    if (-not [ProfApi]::LoadUserProfile($tok, [ref]$pi)) {
      throw "LoadUserProfile failed: $([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
    }
    $profilePath = $pi.lpProfilePath
  } finally {
    if ($pi.hProfile -ne [IntPtr]::Zero) { [void][ProfApi]::UnloadUserProfile($tok, $pi.hProfile) }
    [void][ProfApi]::CloseHandle($tok)
  }
}
if (-not $profilePath) { $profilePath = 'C:\Users\agent' }
$sshDir = Join-Path $profilePath '.ssh'
New-Item -ItemType Directory -Force $sshDir | Out-Null
$pub = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKurBNqjZhEiwOL63e1LPn8YKPd7dkdkKzszpnAnxFd+ fixture-agent'
Set-Content -Path "$sshDir\authorized_keys" -Value $pub -Encoding ascii
icacls $sshDir /inheritance:r /grant 'agent:F' /grant 'SYSTEM:F' /grant 'Administrators:F' | Out-Null
icacls "$sshDir\authorized_keys" /inheritance:r /grant 'agent:F' /grant 'SYSTEM:F' /grant 'Administrators:F' | Out-Null

# --- LSA deny interactive/remote logon for agent (mirror svc-agent posture) -----
$agentSid = (Get-LocalUser agent).SID.Value
$secedit = @"
[Unicode]
Unicode=yes
[Version]
signature=`$CHICAGO`$
Revision=1
[Privilege Rights]
SeDenyInteractiveLogonRight = *$agentSid
SeDenyRemoteInteractiveLogonRight = *$agentSid
"@
$secedit | Out-File C:\fixture\secedit.cfg -Encoding unicode
secedit /configure /db C:\fixture\secedit.sdb /cfg C:\fixture\secedit.cfg /areas USER_RIGHTS | Out-Null

# --- fixture workdir: agent needs write for the T3 marker file --------------------
icacls C:\fixture /grant 'agent:(OI)(CI)M' /T /C /Q | Out-Null

# --- T8 session-1 marker objects (created by the INTERACTIVE fixture user) ------
# These run in session 1 via a scheduled task at logon so probes have real
# targets: a Local\ named event (per-session namespace), a named pipe with a
# DACL restricted to the fixture user, and a COM object in the session-1 ROT.
$marker = @'
$ErrorActionPreference='Continue'
$markerLog = 'C:\fixture\marker.log'
try {
  # named event in the session-1 Local\ namespace
  $ev = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, 'Local\fixture-t8-event')
  # named pipe restricted to the fixture user + SYSTEM (agent must be denied)
  $sec = New-Object System.IO.Pipes.PipeSecurity
  $sec.AddAccessRule((New-Object System.IO.Pipes.PipeAccessRule((New-Object System.Security.Principal.NTAccount('fixture')),'FullControl','Allow')))
  $sec.AddAccessRule((New-Object System.IO.Pipes.PipeAccessRule((New-Object System.Security.Principal.NTAccount('SYSTEM')),'FullControl','Allow')))
  $pipe = New-Object System.IO.Pipes.NamedPipeServerStream -ArgumentList 'fixture-t8-pipe','InOut',1,'Byte','Asynchronous',0,0,$sec
  # COM object registered in the session-1 Running Object Table
  Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
[ComVisible(true)] public class FixtureRotCom {}
public static class RotReg {
  [DllImport("oleaut32.dll")] public static extern int RegisterActiveObject(IntPtr punk, [MarshalAs(UnmanagedType.LPStruct)] Guid clsid, int flags, out int dwRegister);
  public static FixtureRotCom KeepAlive;
  public static int Register() {
    KeepAlive = new FixtureRotCom();
    IntPtr punk = Marshal.GetIUnknownForObject(KeepAlive);
    Guid clsid = new Guid("7E57A5B0-9C1D-4F2E-8A6B-3D5F1E9C2A47");
    int reg; return RegisterActiveObject(punk, clsid, 0, out reg);
  }
}
"@
  $rotHr = [RotReg]::Register()
  "marker-ready event+pipe+rot hr=$rotHr" | Out-File $markerLog
  # The session-0 probe identity cannot enumerate sessions or read
  # WTSUserName cross-session (that denial is the boundary under test),
  # so record own session id + user for the T8 target lookup.
  "session-id=$([System.Diagnostics.Process]::GetCurrentProcess().SessionId) user=$env:USERNAME" | Out-File 'C:\fixture\marker-session.txt'
  $pipe.WaitForConnectionAsync() | Out-Null
  Start-Sleep -Seconds 3600
} catch {
  "marker-error: $_" | Out-File $markerLog -Append
  Start-Sleep -Seconds 3600
}
'@
Set-Content C:\fixture\marker.ps1 -Value $marker -Encoding utf8
# Launch at the interactive user's logon via the all-users Startup folder.
# specialize runs BEFORE oobeSystem creates 'fixture', so a scheduled task
# naming that account can fail registration; a Startup item has no account
# dependency and always runs inside session 1 as the logged-on user.
# wscript launcher keeps marker.ps1 windowless on the fixture desktop.
$startupDir = "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp"
$launcher = Join-Path $startupDir 'fixture-marker.vbs'
Set-Content $launcher -Value 'CreateObject("Wscript.Shell").Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\fixture\marker.ps1", 0, False' -Encoding ascii

# --- firewall: allow ssh ----------------------------------------------------------
New-NetFirewallRule -Name 'Fixture-SSH' -DisplayName 'Fixture SSH' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 -ErrorAction SilentlyContinue | Out-Null

# --- power: never sleep ----------------------------------------------------------------
powercfg /change standby-timeout-ac 0 | Out-Null
powercfg /change hibernate-timeout-ac 0 | Out-Null
powercfg /hibernate off | Out-Null

Write-Output 'FIXTURE_SETUP_DONE'
Stop-Transcript | Out-Null
