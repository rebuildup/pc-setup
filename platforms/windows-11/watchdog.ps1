# Compatibility shim for the pre-monitor watchdog task path
#
# Scheduled tasks registered by older installers execute
# <checkout>\platforms\windows-11\watchdog.ps1 directly. After the watchdog
# moved to monitor\watchdog.ps1 and installs deploy to ProgramData, a checkout
# update would leave those tasks pointing at a missing file and stop Herdr
# auto-recovery. This shim forwards the same arguments to the canonical
# implementation until installWatchdog.ps1 re-registers the task action at
# the deployed copy (rebuildup/pc-setup#458 review, issue #470).
#
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param(
    [ValidateSet('System', 'Herdr', 'All')]
    [string]$Scope = 'All',
    [switch]$Check,
    [string]$ConfigPath = '',
    [string]$StateDir = ''
)

$canonical = Join-Path $PSScriptRoot 'monitor\watchdog.ps1'
if (-not (Test-Path -LiteralPath $canonical)) {
    Write-Error "canonical watchdog not found: $canonical"
    exit 2
}

$forward = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $canonical, '-Scope', $Scope)
if ($Check) { $forward += '-Check' }
if ($ConfigPath) { $forward += @('-ConfigPath', $ConfigPath) }
if ($StateDir) { $forward += @('-StateDir', $StateDir) }

& powershell.exe @forward
exit $LASTEXITCODE
