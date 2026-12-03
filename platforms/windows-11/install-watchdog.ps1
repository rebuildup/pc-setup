# Install, refresh, or remove the unattended recovery watchdog scheduled tasks
# (ADR-0036). Same interface as install-converge.ps1.
#
#   install-watchdog.ps1                        install or refresh
#   install-watchdog.ps1 -Uninstall             remove the tasks
#   install-watchdog.ps1 -WatchdogScript P      run P instead of the resolved copy
#   install-watchdog.ps1 -IntervalSeconds N     repeat interval (default 300)
#
# Two tasks are registered, split by privilege lane:
#   pc-setup-watchdog        Highest / Interactive — network, Tailscale, sshd
#   pc-setup-watchdog-user   Limited  / Interactive — herdr server ensure only
#
# The Highest task cannot be registered from a non-elevated shell, so the
# install itself requires one elevated run; afterwards everything is
# unattended. The herdr server must stay unelevated (unelevated clients could
# not control an elevated server), which is why it has its own Limited task.
#
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [string]$WatchdogScript,
    [ValidateRange(60, 3600)]
    [int]$IntervalSeconds = 300,
    # Register only the Limited herdr lane; no elevation needed. The System
    # lane still requires an elevated install.
    [switch]$UserOnly
)

$ErrorActionPreference = 'Stop'

$taskSystem = 'pc-setup-watchdog'
$taskUser = 'pc-setup-watchdog-user'
$marker = 'managed-by: rebuildup/pc-setup platforms/windows-11/install-watchdog.ps1'

function Stop-WithError {
    param([string]$Message)
    [Console]::Error.WriteLine($Message)
    exit 1
}

function Test-ManagedTask {
    param($Task)
    return ($null -ne $Task) -and ([string]$Task.Description).Contains($marker)
}

function Get-ManagedTask {
    param([string]$Name)
    Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
}

if (-not $env:LOCALAPPDATA) { Stop-WithError 'LOCALAPPDATA is not set; cannot place the pc-setup state directory.' }
$userId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
if (-not $userId) { Stop-WithError 'could not determine the current Windows identity.' }

$isElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if ($Uninstall) {
    foreach ($name in @($taskSystem, $taskUser)) {
        $existing = Get-ManagedTask $name
        if ($null -eq $existing) { Write-Host "not installed: $name"; continue }
        if (-not (Test-ManagedTask $existing)) { Stop-WithError "refusing to remove unmanaged scheduled task: $name" }
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Write-Host "removed scheduled task $name"
    }
    exit 0
}

# --- Resolve the watchdog script -------------------------------------------
# Preferred source is the converge deployment checkout, so later main updates
# reach the task automatically. The working checkout is a fallback for first
# deployment before the change has merged.
$deployDir = Join-Path (Join-Path $env:LOCALAPPDATA 'pc-setup') 'deploy'
$deployWinDir = Join-Path (Join-Path $deployDir 'platforms') 'windows-11'
$deployScript = Join-Path $deployWinDir 'watchdog.ps1'

if (-not $WatchdogScript) {
    if ((Test-Path -LiteralPath (Join-Path $deployDir '.git')) -and (Test-Path -LiteralPath $deployScript)) {
        $WatchdogScript = $deployScript
    } else {
        $WatchdogScript = Join-Path $PSScriptRoot 'watchdog.ps1'
        Write-Host "warning: deployment checkout has no watchdog.ps1 yet; task will run $WatchdogScript"
        Write-Host '         After merge, re-run this installer to repoint at the deploy checkout.'
    }
}
if (-not (Test-Path -LiteralPath $WatchdogScript)) { Stop-WithError "watchdog script not found: $WatchdogScript" }
$WatchdogScript = (Resolve-Path -LiteralPath $WatchdogScript).Path
$watchdogDir = Split-Path -Parent $WatchdogScript
$configPath = Join-Path $watchdogDir 'watchdog.psd1'
if (-not (Test-Path -LiteralPath $configPath)) { Stop-WithError "watchdog config not found next to script: $configPath" }

# --- Privilege check --------------------------------------------------------
if (-not $UserOnly -and -not $isElevated) {
    Stop-WithError @"
install-watchdog.ps1 must run from an elevated shell (RunLevel Highest task).
Re-run from an Administrator PowerShell:

    pwsh -NoProfile -ExecutionPolicy Bypass -File "$PSCommandPath"

To install only the unelevated herdr lane now, pass -UserOnly.
"@
}

foreach ($name in @($taskSystem, $taskUser)) {
    $existing = Get-ManagedTask $name
    if ($null -ne $existing -and -not (Test-ManagedTask $existing)) {
        Stop-WithError "refusing to overwrite unmanaged scheduled task: $name"
    }
}

$logDir = Join-Path (Join-Path $env:LOCALAPPDATA 'pc-setup') 'state\logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 15)

$logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
$repeatTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) `
    -RepetitionInterval (New-TimeSpan -Seconds $IntervalSeconds) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

function Register-WatchdogTask {
    param(
        [string]$Name,
        [string]$Scope,
        [switch]$Highest
    )
    $argument = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $WatchdogScript + '" -Scope ' + $Scope
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argument
    $runLevel = if ($Highest) { 'Highest' } else { 'Limited' }
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel $runLevel
    Register-ScheduledTask -TaskName $Name -Action $action `
        -Trigger @($logonTrigger, $repeatTrigger) -Settings $settings -Principal $principal `
        -Description $marker -Force | Out-Null
}

if (-not $UserOnly) {
    Register-WatchdogTask -Name $taskSystem -Scope 'System' -Highest
    Write-Host "installed scheduled task $taskSystem (Highest, scope System, interval ${IntervalSeconds}s)"
} else {
    Write-Host "-UserOnly: skipping $taskSystem (needs an elevated install)"
}

Register-WatchdogTask -Name $taskUser -Scope 'Herdr'
Write-Host "installed scheduled task $taskUser (Limited, scope Herdr, interval ${IntervalSeconds}s)"

# First-line service recovery independent of the watchdog: SCM restarts a
# crashed sshd/Tailscale service with bounded backoff. Setting the same values
# again is idempotent. Requires elevation; skipped under -UserOnly.
if (-not $UserOnly) {
    foreach ($svc in @('sshd', 'Tailscale')) {
        $svcInfo = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if ($null -eq $svcInfo) { Write-Host "note: service $svc not present; sc failure skipped"; continue }
        & sc.exe failure $svc reset= 86400 actions= restart/5000/restart/15000/restart/60000 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "configured SCM failure actions for $svc (restart 5s/15s/60s, reset 24h)"
        } else {
            Write-Host "warning: sc.exe failure $svc exited $LASTEXITCODE"
        }
    }
}

Write-Host ''
Write-Host 'Running one detection pass (-Check, no remediation)...'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $WatchdogScript -Scope All -Check
$checkCode = $LASTEXITCODE
Write-Host "check exit code: $checkCode (0 healthy, 1 unhealthy, 3 deferred)"
Write-Host 'Status report: ' (Join-Path $env:LOCALAPPDATA 'pc-setup\state\watchdog\status.json')
exit 0
