# Contract test for the win-sshd listener module (Issue #514).
# Static checks only: never starts sshd, never touches scheduled tasks.
# Safe on CI (windows-latest) and non-Windows hosts.
#
#   testSshListenerContract.ps1 [-Quiet]
#
# Exit codes: 0 all checks passed, 1 contract violation, 2 internal error.
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param([switch]$Quiet)

$ErrorActionPreference = 'Continue'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$sshDir = Join-Path (Split-Path -Parent $scriptDir) 'ssh'
$installer = Join-Path $sshDir 'install-listener.ps1'
$payloadDir = Join-Path $sshDir 'payload'

$failures = New-Object System.Collections.ArrayList
function Pass($msg) { if (-not $Quiet) { Write-Host "PASS  $msg" } }
function Fail($msg) { [void]$failures.Add($msg); Write-Host "FAIL  $msg" }

foreach ($f in @($installer,
    (Join-Path $payloadDir 'sshd_config'),
    (Join-Path $payloadDir 'authorized_keys'),
    (Join-Path $payloadDir 'start-sshd.ps1'),
    (Join-Path $payloadDir 'console-janitor.ps1'),
    (Join-Path $payloadDir 'SshConsoleJanitor.cs'),
    (Join-Path $payloadDir 'HerdrBridgeWrapper.cs'))) {
    if (-not (Test-Path -LiteralPath $f)) { Fail "missing: $f" }
}
if ($failures.Count -gt 0) { exit 1 }

$installText = Get-Content -LiteralPath $installer -Raw
$sshdConfig = Get-Content -LiteralPath (Join-Path $payloadDir 'sshd_config') -Raw
$authKeys = Get-Content -LiteralPath (Join-Path $payloadDir 'authorized_keys') -Raw

# Port ownership contract: the listener is the sole owner of tailnet:22222.
if ($sshdConfig -notmatch 'Port 22222') { Fail 'sshd_config does not declare Port 22222' }
else { Pass 'sshd_config declares port 22222' }
if ($sshdConfig -notmatch 'ListenAddress __TAILSCALE_IPV4__') { Fail 'sshd_config must bind the tailnet IPv4 via template placeholder' }
else { Pass 'sshd_config binds tailnet IPv4 placeholder' }
if ($sshdConfig -match 'PasswordAuthentication yes|PermitRootLogin yes') { Fail 'sshd_config weakens auth' }
else { Pass 'sshd_config keeps pubkey-only auth' }

# authorized_keys must force every key through the wrapper and stay templated.
if ($authKeys -notmatch 'command="__WRAPPER_EXE__"') { Fail 'authorized_keys entries lack the forced-command wrapper' }
else { Pass 'authorized_keys forces commands through wrapper' }
if ($authKeys -match 'AAAAC3') { } # pubkeys present is expected
$keyLines = @($authKeys -split "`r?`n" | Where-Object { $_ -match '^\s*command=' })
if ($keyLines.Count -lt 1) { Fail 'authorized_keys has no key entries' }
else { Pass "authorized_keys carries $($keyLines.Count) device key(s)" }

# Installer: per-user tasks, hardened settings, host key never overwritten,
# refuses unmanaged task names.
if ($installText -notmatch 'HerdrSshListener' -or $installText -notmatch 'HerdrConsoleJanitor') { Fail 'installer does not register both tasks' }
else { Pass 'installer registers HerdrSshListener + HerdrConsoleJanitor' }
if ($installText -notmatch 'RunLevel Limited') { Fail 'installer must register Limited principal' }
else { Pass 'installer registers Limited principal' }
if ($installText -notmatch 'RestartCount 5') { Fail 'installer lacks RestartOnFailure hardening' }
else { Pass 'installer hardens tasks (restart on failure)' }
if ($installText -notmatch 'refusing to adopt unmanaged') { Fail 'installer must refuse unmanaged task names' }
else { Pass 'installer refuses unmanaged task names' }
if ($installText -match 'host_ed25519.*-Force|Force.*host_ed25519') { Fail 'installer must not overwrite an existing host key' }
else { Pass 'installer preserves existing host key' }
if ($installText -notmatch 'managed-by: rebuildup/pc-setup') { Fail 'installer lacks managed-by marker' }
else { Pass 'installer carries managed-by marker' }

# Payload scripts must not hardcode a specific user profile.
foreach ($name in @('start-sshd.ps1', 'console-janitor.ps1')) {
    $text = Get-Content -LiteralPath (Join-Path $payloadDir $name) -Raw
    if ($text -match 'C:\\Users\\') { Fail "$name hardcodes a user profile path" }
    else { Pass "$name uses portable paths" }
}
$cs = Get-Content -LiteralPath (Join-Path $payloadDir 'SshConsoleJanitor.cs') -Raw
if ($cs -match 'C:\\Users\\') { Fail 'SshConsoleJanitor.cs hardcodes a user profile path' }
else { Pass 'SshConsoleJanitor.cs has no user-specific paths' }

if ($failures.Count -gt 0) {
    Write-Host ("FAILED: {0} check(s)" -f $failures.Count)
    exit 1
}
Write-Host 'all ssh listener contract checks passed'
exit 0
