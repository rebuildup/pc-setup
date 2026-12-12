# Contract test for the herdr server lifecycle module (Issue #513).
# Static checks only: never starts herdr, never touches scheduled tasks or the
# real state directory. Safe on CI (windows-latest) and non-Windows hosts.
#
#   testHerdrServerContract.ps1 [-Quiet]
#
# Exit codes: 0 all checks passed, 1 contract violation, 2 internal error.
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param([switch]$Quiet)

$ErrorActionPreference = 'Continue'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$herdrDir = Join-Path (Split-Path -Parent $scriptDir) 'herdr'
$ensure = Join-Path $herdrDir 'ensure-server.ps1'
$installer = Join-Path $herdrDir 'install-server.ps1'

$failures = New-Object System.Collections.ArrayList
function Pass($msg) { if (-not $Quiet) { Write-Host "PASS  $msg" } }
function Fail($msg) { [void]$failures.Add($msg); Write-Host "FAIL  $msg" }

foreach ($f in @($ensure, $installer)) {
    if (-not (Test-Path -LiteralPath $f)) { Fail "missing: $f" }
}
if ($failures.Count -gt 0) { exit 1 }

$ensureText = Get-Content -LiteralPath $ensure -Raw
$installText = Get-Content -LiteralPath $installer -Raw

# The ensure script must reproduce herdr's detached-daemon contract: WMI spawn
# with DETACHED_PROCESS, resolved real binary (never the mise shim), and it
# must never stop a running server.
if ($ensureText -notmatch 'Win32_Process') { Fail 'ensure-server.ps1 does not use Win32_Process (WMI spawn)' }
else { Pass 'ensure-server.ps1 uses WMI Win32_Process spawn' }
if ($ensureText -notmatch 'CreateFlags.*=.*8|DETACHED_PROCESS') { Fail 'ensure-server.ps1 does not set DETACHED_PROCESS' }
else { Pass 'ensure-server.ps1 requests DETACHED_PROCESS' }
if ($ensureText -notmatch 'mise which herdr') { Fail 'ensure-server.ps1 does not resolve the real binary via `mise which herdr`' }
else { Pass 'ensure-server.ps1 resolves real herdr binary' }
if ($ensureText -match 'Stop-Process|server stop') { Fail 'ensure-server.ps1 must not stop a running server' }
else { Pass 'ensure-server.ps1 never stops the running server' }
if ($ensureText -notmatch 'detached_server_daemon') { Fail 'ensure-server.ps1 does not check detached_server_daemon' }
else { Pass 'ensure-server.ps1 verifies detached_server_daemon' }

# The installer must own the HerdrServer task name, run Limited/Interactive,
# and refuse unmanaged tasks only for -Uninstall while adopting them on install.
if ($installText -notmatch "taskName = 'HerdrServer'") { Fail 'installer does not target the HerdrServer task' }
else { Pass 'installer targets HerdrServer task' }
if ($installText -notmatch 'LogonType Interactive -RunLevel Limited') { Fail 'installer must register Interactive/Limited' }
else { Pass 'installer registers Interactive/Limited principal' }
if ($installText -notmatch 'managed-by: rebuildup/pc-setup') { Fail 'installer lacks managed-by marker' }
else { Pass 'installer carries managed-by marker' }
if ($installText -notmatch 'Adopting|adopting') { Fail 'installer must document unmanaged-task adoption' }
else { Pass 'installer documents unmanaged-task adoption' }
if ($installText -match 'herdr-server-task\.(cmd|ps1).*Remove|Remove-Item.*herdr') { Fail 'installer must not delete legacy launcher files' }
else { Pass 'installer keeps legacy launcher files for rollback' }

if ($failures.Count -gt 0) {
    Write-Host ("FAILED: {0} check(s)" -f $failures.Count)
    exit 1
}
Write-Host 'all herdr server contract checks passed'
exit 0
