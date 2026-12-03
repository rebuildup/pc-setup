# Install, refresh, or remove the unattended recovery watchdog scheduled tasks
# and its privilege-protected deployment (ADR-0036). Same interface as
# install-converge.ps1.
#
#   install-watchdog.ps1                        install or refresh
#   install-watchdog.ps1 -Uninstall             remove the tasks and deployment
#   install-watchdog.ps1 -WatchdogScript P      deploy/run P instead of the resolved copy
#   install-watchdog.ps1 -IntervalSeconds N     repeat interval (default 180)
#
# Two tasks are registered, split by privilege lane:
#   pc-setup-watchdog        SYSTEM / ServiceAccount — network, Tailscale, sshd.
#                            Runs at startup and on interval whether or not any
#                            user is logged on (login-independent recovery).
#   pc-setup-watchdog-user   Limited / Interactive  — herdr server ensure. Bound
#                            to the user logon by design: the herdr server is a
#                            user-session process and unelevated clients must
#                            be able to control it.
#
# The executed watchdog.ps1 + watchdog.psd1 are deployed to
# %ProgramData%\pc-setup\watchdog\ so the tasks do not depend on any working
# checkout. ProgramData grants read/execute to users but write only to
# administrators, so the deployed contract is protected from unelevated
# tampering. State lives in %ProgramData%\pc-setup\state\watchdog (System
# lane) and %LOCALAPPDATA%\pc-setup\state\watchdog (Herdr lane).
#
# The SYSTEM task cannot be registered from a non-elevated shell, so the
# install itself requires one elevated run; afterwards everything is
# unattended. Re-run this installer after watchdog.ps1/watchdog.psd1 changes
# to refresh the deployed copy.
#
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [string]$WatchdogScript,
    [ValidateRange(60, 3600)]
    [int]$IntervalSeconds = 180,
    # Register only the Limited herdr lane; no elevation needed. The System
    # lane still requires an elevated install.
    [switch]$UserOnly
)

$ErrorActionPreference = 'Stop'

$taskSystem = 'pc-setup-watchdog'
$taskUser = 'pc-setup-watchdog-user'
$marker = 'managed-by: rebuildup/pc-setup platforms/windows-11/install-watchdog.ps1'

$deployDir = Join-Path $env:ProgramData 'pc-setup\watchdog'
$deployScript = Join-Path $deployDir 'watchdog.ps1'
$deployConfig = Join-Path $deployDir 'watchdog.psd1'
$programDataRoot = Join-Path $env:ProgramData 'pc-setup'
$stateSystemDir = Join-Path $programDataRoot 'state\watchdog'
$stateUserDir = Join-Path (Join-Path $env:LOCALAPPDATA 'pc-setup') 'state\watchdog'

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

# ProgramData lets any interactive user create folders at its root, so a
# user-created pc-setup directory would be user-owned and the "protected"
# deployment could be renamed or replaced by that user. Pin the root to
# Administrators/SYSTEM full control and Users read+execute so the deployed
# contract cannot be tampered with from an unelevated session.
function Protect-ProgramDataRoot {
    param([string]$Path)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    $acl = Get-Acl -LiteralPath $Path
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) { [void]$acl.RemoveAccessRuleSpecific($rule) }
    foreach ($identity in @('NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    $readRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        'BUILTIN\Users', 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($readRule)
    Set-Acl -LiteralPath $Path -AclObject $acl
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
    if ($isElevated -and (Test-Path -LiteralPath $deployDir)) {
        Remove-Item -LiteralPath $deployDir -Recurse -Force
        Write-Host "removed deployment directory $deployDir"
    } elseif (Test-Path -LiteralPath $deployDir) {
        Write-Host "note: $deployDir kept (removal needs an elevated uninstall)"
    }
    exit 0
}

# --- Resolve the source watchdog script --------------------------------------
# The elevated install deploys the resolved copy into %ProgramData% and points
# both tasks at the deployed copy. -UserOnly cannot write ProgramData, so it
# reuses an existing deployment or falls back to the working checkout.
$sourceScript = $null
$sourceConfig = $null

if ($WatchdogScript) {
    if (-not (Test-Path -LiteralPath $WatchdogScript)) { Stop-WithError "watchdog script not found: $WatchdogScript" }
    $sourceScript = (Resolve-Path -LiteralPath $WatchdogScript).Path
    $sourceConfig = Join-Path (Split-Path -Parent $sourceScript) 'watchdog.psd1'
} elseif ((Test-Path -LiteralPath $deployScript) -and (Test-Path -LiteralPath $deployConfig)) {
    $sourceScript = $deployScript
    $sourceConfig = $deployConfig
} else {
    $candidate = Join-Path $PSScriptRoot 'watchdog.ps1'
    if (Test-Path -LiteralPath $candidate) {
        $sourceScript = (Resolve-Path -LiteralPath $candidate).Path
        $sourceConfig = Join-Path (Split-Path -Parent $sourceScript) 'watchdog.psd1'
        if ($UserOnly) {
            Write-Host "warning: no deployed copy at $deployDir; herdr task will run the working checkout copy."
            Write-Host '         Re-run this installer elevated to deploy to ProgramData.'
        }
    }
}
if (-not $sourceScript) { Stop-WithError 'watchdog.ps1 not found next to this installer and no deployed copy exists.' }
if (-not (Test-Path -LiteralPath $sourceConfig)) { Stop-WithError "watchdog config not found next to script: $sourceConfig" }

# --- Deploy to the privilege-protected location -------------------------------
$taskScript = $sourceScript
if (-not $UserOnly) {
    if (-not $isElevated) {
        Stop-WithError @"
install-watchdog.ps1 must run from an elevated shell (SYSTEM task + ProgramData deploy).
Re-run from an Administrator PowerShell:

    pwsh -NoProfile -ExecutionPolicy Bypass -File "$PSCommandPath"

To install only the unelevated herdr lane now, pass -UserOnly.
"@
    }
    Protect-ProgramDataRoot -Path $programDataRoot
    New-Item -ItemType Directory -Force -Path $deployDir | Out-Null
    Copy-Item -LiteralPath $sourceScript -Destination $deployScript -Force
    Copy-Item -LiteralPath $sourceConfig -Destination $deployConfig -Force
    # Pin the ACL on the deployment and System state dirs themselves: the
    # root pin only covers dirs created afterwards, and a pre-existing
    # user-owned dir would keep its loose ACL. The cached WatchdogMemTrim.dll
    # lives in the state dir and is LoadFrom'd by the SYSTEM task — a
    # user-writable state dir would be a privilege-escalation vector.
    Protect-ProgramDataRoot -Path $deployDir
    Protect-ProgramDataRoot -Path $stateSystemDir
    $taskScript = $deployScript
    Write-Host "deployed watchdog to $deployDir"
} elseif ((Test-Path -LiteralPath $deployScript) -and (Test-Path -LiteralPath $deployConfig)) {
    $taskScript = $deployScript
}
if (-not (Test-Path -LiteralPath $taskScript)) { Stop-WithError "watchdog script not found: $taskScript" }
$taskScript = (Resolve-Path -LiteralPath $taskScript).Path

foreach ($name in @($taskSystem, $taskUser)) {
    $existing = Get-ManagedTask $name
    if ($null -ne $existing -and -not (Test-ManagedTask $existing)) {
        Stop-WithError "refusing to overwrite unmanaged scheduled task: $name"
    }
}

if (-not $UserOnly) {
    New-Item -ItemType Directory -Force -Path $stateSystemDir | Out-Null
}
New-Item -ItemType Directory -Force -Path $stateUserDir | Out-Null
$logDir = Join-Path (Join-Path $env:LOCALAPPDATA 'pc-setup') 'state\logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 15)

# System lane: runs as SYSTEM from boot onward, independent of any logon.
$startupTrigger = New-ScheduledTaskTrigger -AtStartup
$repeatTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) `
    -RepetitionInterval (New-TimeSpan -Seconds $IntervalSeconds) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

# Herdr lane: bound to the user logon; the herdr server is a user-session
# process and must stay unelevated for unelevated clients to control it.
$logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
$herdrRepeatTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) `
    -RepetitionInterval (New-TimeSpan -Seconds $IntervalSeconds) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

# Event-driven wake for the System lane (ADR-0036 §7): besides the periodic
# tick, run a check soon after events that precede or signal an outage —
# network connect/disconnect (NetworkProfile 10000/10001) and unexpected
# service termination (SCM 7034). Event triggers need the Task Scheduler
# CIM class; if unavailable the install continues with polling triggers only.
$eventTriggers = @()
try {
    $eventTriggerClass = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskEventTrigger'
    foreach ($spec in @(
        @{ Log = 'Microsoft-Windows-NetworkProfile/Operational'; Query = '*[System[(EventID=10000 or EventID=10001)]]' },
        @{ Log = 'System'; Query = '*[System[Provider[@Name="Service Control Manager"] and EventID=7034]]' }
    )) {
        $subscription = '<QueryList><Query Id="0" Path="' + $spec.Log + '"><Select Path="' + $spec.Log + '">' + $spec.Query + '</Select></Query></QueryList>'
        $eventTriggers += New-CimInstance -CimClass $eventTriggerClass -ClientOnly -Property @{
            Enabled = $true
            Subscription = $subscription
        }
    }
    Write-Host ("event triggers prepared: {0}" -f ($eventTriggers.Count))
} catch {
    Write-Host ("warning: event triggers unavailable ({0}); polling triggers only" -f $_.Exception.Message)
    $eventTriggers = @()
}

function Register-WatchdogTask {
    param(
        [string]$Name,
        [string]$Scope,
        [string]$StateDir,
        [object[]]$Triggers,
        [object]$Principal
    )
    $argument = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $taskScript + '" -Scope ' + $Scope + ' -StateDir "' + $StateDir + '"'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argument
    Register-ScheduledTask -TaskName $Name -Action $action `
        -Trigger $Triggers -Settings $settings -Principal $Principal `
        -Description $marker -Force | Out-Null
}

if (-not $UserOnly) {
    $systemPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-WatchdogTask -Name $taskSystem -Scope 'System' -StateDir $stateSystemDir `
        -Triggers (@($startupTrigger, $repeatTrigger) + $eventTriggers) -Principal $systemPrincipal
    Write-Host "installed scheduled task $taskSystem (SYSTEM, scope System, interval ${IntervalSeconds}s, state $stateSystemDir)"
} else {
    Write-Host "-UserOnly: skipping $taskSystem (needs an elevated install)"
}

$userPrincipal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
Register-WatchdogTask -Name $taskUser -Scope 'Herdr' -StateDir $stateUserDir `
    -Triggers @($logonTrigger, $herdrRepeatTrigger) -Principal $userPrincipal
Write-Host "installed scheduled task $taskUser (Limited, scope Herdr, interval ${IntervalSeconds}s, state $stateUserDir)"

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
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $taskScript -Scope All -Check -StateDir $stateUserDir
$checkCode = $LASTEXITCODE
Write-Host "check exit code: $checkCode (0 healthy, 1 unhealthy, 3 deferred)"
Write-Host 'Status report: ' (Join-Path $stateUserDir 'status.json')
exit 0
