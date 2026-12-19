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

# Windows PowerShell 5.1 launched from a PowerShell 7 session inherits pwsh's
# PSModulePath, hiding Get-Acl and Import-PowerShellDataFile.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $machineModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
    if ($machineModulePath) { $env:PSModulePath = $machineModulePath }
}

$taskSystem = 'pc-setup-watchdog'
$taskUser = 'pc-setup-watchdog-user'
$marker = 'managed-by: rebuildup/pc-setup platforms/windows-11/monitor/installWatchdog.ps1'
# Tasks registered by the previous installer location carry the old marker;
# accept both so refresh and -Uninstall keep working, and let
# Register-ScheduledTask migrate the Description (and action path) to the
# current layout.
$markers = @($marker, 'managed-by: rebuildup/pc-setup platforms/windows-11/install-watchdog.ps1')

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
    if ($null -eq $Task) { return $false }
    $desc = [string]$Task.Description
    return (@($markers | Where-Object { $desc.Contains($_) }).Count -gt 0)
}

function Get-ManagedTask {
    param([string]$Name)
    Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
}

# Deployment contract hardening (ADR-0036). The SYSTEM task executes the
# deployed watchdog.ps1 and LoadFrom's the cached WatchdogMemTrim.dll, so the
# deployment must be unmodifiable from any non-elevated session. Three
# properties are enforced, not assumed:
#
#   1. Owner: the owner of a directory can always rewrite its DACL, so pinning
#      rules without fixing ownership leaves the contract one WRITE_DAC away
#      from tampering. Every managed directory is re-owned to SYSTEM.
#   2. DACL: after pinning, no Allow rule may grant a non-admin principal
#      destructive rights (delete/modify/permissions/ownership). Users keep
#      ReadAndExecute only.
#   3. Path chain + reparse points: a junction/symlink or a user-owned /
#      user-writable ancestor above the deployment lets an unelevated user
#      redirect or replace the whole subtree regardless of leaf ACLs. Every
#      existing ancestor is verified before anything is written.
#
# Pre-existing artifacts are never reused: the deploy directory is recreated
# outright and any stale WatchdogMemTrim.dll in the state dir is deleted, so
# a foreign file with a user-writable DACL cannot survive into the contract.

$script:ManagedDirOwner = 'NT AUTHORITY\SYSTEM'
$script:TrustedOwnerSids = @('S-1-5-18', 'S-1-5-32-544')  # SYSTEM, Administrators
$script:UntrustedPrincipalPatterns = @(
    'BUILTIN\Users', 'Everyone', 'NT AUTHORITY\Authenticated Users',
    'NT AUTHORITY\INTERACTIVE'
)
# Rights that let a principal destroy or re-permission existing content.
# Only leaf rights are listed: composite values like Modify/FullControl would
# make the mask match every grant. Create/append rights are excluded on
# purpose — %ProgramData% grants Users "create folders" by OS design and that
# is exactly why the managed subtree is pinned; it does not weaken the
# contract because users still cannot delete or re-permission it.
$script:UntrustedWriteMask = [int]([System.Security.AccessControl.FileSystemRights]::Delete -bor
    [System.Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
    [System.Security.AccessControl.FileSystemRights]::ChangePermissions -bor
    [System.Security.AccessControl.FileSystemRights]::TakeOwnership)

function Test-IsReparsePoint {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    return (([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Get-OwnerSid {
    param([string]$Path)
    $acl = Get-Acl -LiteralPath $Path
    return $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
}

function Test-DaclGrantsUntrustedWrite {
    param([string]$Path)
    $acl = Get-Acl -LiteralPath $Path
    foreach ($rule in @($acl.Access)) {
        if ($rule.AccessControlType -ne 'Allow') { continue }
        # InheritOnly ACEs (such as stock Windows C:\ "Authenticated Users:
        # Modify, Subfolders and files only" and ProgramData CREATOR OWNER) do
        # not apply to the directory itself; protected managed subtrees block
        # inheritance explicitly.
        if (([int]$rule.PropagationFlags -band [int][System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
        $id = [string]$rule.IdentityReference.Value
        $untrusted = $false
        foreach ($pat in $script:UntrustedPrincipalPatterns) {
            if ($id -ieq $pat -or $id -imatch [regex]::Escape($pat)) { $untrusted = $true; break }
        }
        # Any user principal that is not a well-known group also counts.
        if (-not $untrusted -and $id -notmatch '^(NT AUTHORITY|BUILTIN)\\') { $untrusted = $true }
        if (-not $untrusted) { continue }
        if ((([int]$rule.FileSystemRights) -band $script:UntrustedWriteMask) -ne 0) { return $true }
    }
    return $false
}

# Verify one existing directory: not a reparse point, owned by a trusted
# principal, and no DACL write grant to untrusted identities.
function Assert-TrustedDirectory {
    param([string]$Path, [string]$What)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if (Test-IsReparsePoint -Path $Path) {
        Stop-WithError "$What is a reparse point (junction/symlink): $Path — refusing to deploy through it"
    }
    $owner = Get-OwnerSid -Path $Path
    $trustedInstaller = $null
    try { $trustedInstaller = (New-Object System.Security.Principal.NTAccount('NT SERVICE\TrustedInstaller')).Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { }
    $trusted = ($script:TrustedOwnerSids -contains $owner) -or ($null -ne $trustedInstaller -and $owner -eq $trustedInstaller)
    if (-not $trusted) {
        Stop-WithError "$What owner '$owner' is not SYSTEM/Administrators/TrustedInstaller: $Path — refusing to reuse an untrusted directory"
    }
    if (Test-DaclGrantsUntrustedWrite -Path $Path) {
        Stop-WithError "$What DACL grants destructive rights to a non-admin principal: $Path — refusing to reuse an untrusted directory"
    }
}

# Walk every existing ancestor of $Path (inclusive of $Path itself when it
# exists) up to the volume root. Any reparse point, foreign owner, or
# untrusted write grant breaks the deployment contract.
function Assert-TrustedPathChain {
    param([string]$Path, [string]$What)
    $current = $Path
    while (-not [string]::IsNullOrEmpty($current)) {
        Assert-TrustedDirectory -Path $current -What $What
        $parent = Split-Path -Parent $current
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $current) { break }
        $current = $parent
    }
}

# Pin owner + DACL on a managed directory: owner -> SYSTEM (an owner can
# always rewrite the DACL, so rules alone are not a boundary), protection
# enabled, all inherited/existing rules removed, SYSTEM+Administrators
# Full, Users ReadAndExecute only.
function Protect-ManagedDirectory {
    param([string]$Path)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    $acl = Get-Acl -LiteralPath $Path
    try {
        $acl.SetOwner((New-Object System.Security.Principal.NTAccount $script:ManagedDirOwner))
    } catch {
        Stop-WithError "could not set owner on $Path to $($script:ManagedDirOwner): $($_.Exception.Message)"
    }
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

# The copy source must live outside the deploy dir: the switch renames the
# deploy dir, which would move the source out from under the copy (and a
# delete-first flow would destroy it outright).
function Assert-SourceOutsideDeployment {
    param([string]$DeployDir, [string[]]$SourcePaths)
    $deployFull = [IO.Path]::GetFullPath($DeployDir).TrimEnd('\') + '\'
    foreach ($src in @($SourcePaths)) {
        if ([string]::IsNullOrEmpty($src)) { continue }
        $srcFull = [IO.Path]::GetFullPath($src)
        if ($srcFull.StartsWith($deployFull, [StringComparison]::OrdinalIgnoreCase)) {
            Stop-WithError "copy source is inside the deployment dir: $src — refusing (self-delete)"
        }
    }
}

# Verify a staged deployment before it is switched in: both artifacts must
# exist and be valid (ps1 parses, psd1 imports).
function Assert-StagedDeployment {
    param([string]$StagingDir)
    $stagedScript = Join-Path $StagingDir 'watchdog.ps1'
    $stagedConfig = Join-Path $StagingDir 'watchdog.psd1'
    foreach ($name in @('watchdog.ps1', 'watchdog.psd1')) {
        if (-not (Test-Path -LiteralPath (Join-Path $StagingDir $name))) {
            Stop-WithError "staged deployment missing $name"
        }
    }
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($stagedScript, [ref]$null, [ref]$errs)
    if ($errs.Count -gt 0) { Stop-WithError "staged watchdog.ps1 has $($errs.Count) parse errors" }
    try { [void](Import-PowerShellDataFile -LiteralPath $stagedConfig -ErrorAction Stop) }
    catch { Stop-WithError "staged watchdog.psd1 failed to import: $($_.Exception.Message)" }
}

# Switch the verified staging dir into place by rename: the old deployment
# is moved aside first and restored if the switch fails, so a failed
# redeploy never leaves the watchdog without a deployment.
function Invoke-DeploySwitch {
    param([string]$DeployDir, [string]$StagingDir)
    $backupDir = "$DeployDir.rollback"
    if (Test-Path -LiteralPath $backupDir) { Remove-Item -LiteralPath $backupDir -Recurse -Force }
    $hadOld = Test-Path -LiteralPath $DeployDir
    if ($hadOld) { Move-Item -LiteralPath $DeployDir -Destination $backupDir }
    try {
        Move-Item -LiteralPath $StagingDir -Destination $DeployDir
    } catch {
        if ($hadOld -and (Test-Path -LiteralPath $backupDir)) {
            Move-Item -LiteralPath $backupDir -Destination $DeployDir
        }
        if (Test-Path -LiteralPath $StagingDir) {
            Remove-Item -LiteralPath $StagingDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw
    }
    if ($hadOld -and (Test-Path -LiteralPath $backupDir)) {
        Remove-Item -LiteralPath $backupDir -Recurse -Force
    }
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
} elseif (-not $UserOnly) {
    # Elevated deploy: the source is the working checkout (or -WatchdogScript),
    # never the deployment being replaced — reading from inside the deploy
    # dir would let the switch destroy its own source.
    $candidate = Join-Path $PSScriptRoot 'watchdog.ps1'
    if (Test-Path -LiteralPath $candidate) {
        $sourceScript = (Resolve-Path -LiteralPath $candidate).Path
        $sourceConfig = Join-Path (Split-Path -Parent $sourceScript) 'watchdog.psd1'
    }
} elseif ((Test-Path -LiteralPath $deployScript) -and (Test-Path -LiteralPath $deployConfig)) {
    $sourceScript = $deployScript
    $sourceConfig = $deployConfig
} else {
    $candidate = Join-Path $PSScriptRoot 'watchdog.ps1'
    if (Test-Path -LiteralPath $candidate) {
        $sourceScript = (Resolve-Path -LiteralPath $candidate).Path
        $sourceConfig = Join-Path (Split-Path -Parent $sourceScript) 'watchdog.psd1'
        Write-Host "warning: no deployed copy at $deployDir; herdr task will run the working checkout copy."
        Write-Host '         Re-run this installer elevated to deploy to ProgramData.'
    }
}
if (-not $sourceScript) { Stop-WithError 'watchdog.ps1 not found next to this installer; pass -WatchdogScript or deploy an elevated copy first.' }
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
    # Verify the whole ancestor chain before writing anything: no reparse
    # point, foreign owner, or untrusted write grant may sit above the
    # deployment — the SYSTEM task executes from here.
    Assert-TrustedPathChain -Path $programDataRoot -What 'pc-setup deployment root'
    Protect-ManagedDirectory -Path $programDataRoot
    Assert-TrustedPathChain -Path $deployDir -What 'watchdog deployment'
    # The copy source must live outside the deployment — the switch renames
    # the deploy dir, which would move or destroy the source.
    Assert-SourceOutsideDeployment -DeployDir $deployDir -SourcePaths @($sourceScript, $sourceConfig)
    # Stage into a sibling dir, pin its ACL, verify contents, then switch by
    # rename. The old deployment stays in place until the verified staging
    # dir takes its name; a failed switch rolls back to the old deployment.
    $stagingDir = "$deployDir.staging"
    Assert-TrustedPathChain -Path $stagingDir -What 'watchdog staging'
    if (Test-Path -LiteralPath $stagingDir) { Remove-Item -LiteralPath $stagingDir -Recurse -Force }
    New-Item -ItemType Directory -Path $stagingDir | Out-Null
    Copy-Item -LiteralPath $sourceScript -Destination (Join-Path $stagingDir 'watchdog.ps1')
    Copy-Item -LiteralPath $sourceConfig -Destination (Join-Path $stagingDir 'watchdog.psd1')
    $silentSrc = Join-Path $PSScriptRoot 'SilentExec.cs'
    $csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if ((Test-Path -LiteralPath $silentSrc) -and (Test-Path -LiteralPath $csc)) {
        & $csc /nologo /target:winexe ("/out:" + (Join-Path $stagingDir 'SilentExec.exe')) $silentSrc | Out-Null
    }
    Protect-ManagedDirectory -Path $stagingDir
    Assert-StagedDeployment -StagingDir $stagingDir
    Invoke-DeploySwitch -DeployDir $deployDir -StagingDir $stagingDir
    # The cached WatchdogMemTrim.dll lives in the System state dir and is
    # LoadFrom'd by the SYSTEM task — a user-writable state dir or a stale
    # user-owned DLL would be a privilege-escalation vector. Pin the state
    # root and state dir (owner -> SYSTEM, Users read+execute only) and
    # delete any pre-existing DLL so untrusted code is never reused.
    $stateRootDir = Split-Path -Parent $stateSystemDir
    Assert-TrustedPathChain -Path $stateSystemDir -What 'watchdog system state'
    New-Item -ItemType Directory -Force -Path $stateRootDir | Out-Null
    Protect-ManagedDirectory -Path $stateRootDir
    New-Item -ItemType Directory -Force -Path $stateSystemDir | Out-Null
    Protect-ManagedDirectory -Path $stateSystemDir
    $staleDll = Join-Path $stateSystemDir 'WatchdogMemTrim.dll'
    if (Test-Path -LiteralPath $staleDll) {
        Remove-Item -LiteralPath $staleDll -Force
        Write-Host "removed stale cached DLL $staleDll (will be recompiled by a healthy tick)"
    }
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
        [object]$Principal,
        [string]$SilentLauncher = ''
    )
    $psArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $taskScript + '" -Scope ' + $Scope + ' -StateDir "' + $StateDir + '"'
    if ($SilentLauncher -and (Test-Path -LiteralPath $SilentLauncher)) {
        $action = New-ScheduledTaskAction -Execute $SilentLauncher -Argument ('powershell.exe ' + $psArgs)
    }
    else {
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $psArgs
    }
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

$userSilentExe = Join-Path $deployDir 'SilentExec.exe'
if (-not (Test-Path -LiteralPath $userSilentExe)) {
    $localBin = Join-Path $env:LOCALAPPDATA 'pc-setup\bin'
    $localSilentExe = Join-Path $localBin 'SilentExec.exe'
    $silentSrc = Join-Path $PSScriptRoot 'SilentExec.cs'
    $csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $localSilentExe) -and (Test-Path -LiteralPath $silentSrc) -and (Test-Path -LiteralPath $csc)) {
        New-Item -ItemType Directory -Force -Path $localBin | Out-Null
        & $csc /nologo /target:winexe ("/out:" + $localSilentExe) $silentSrc | Out-Null
    }
    if (Test-Path -LiteralPath $localSilentExe) { $userSilentExe = $localSilentExe }
}
$userPrincipal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
Register-WatchdogTask -Name $taskUser -Scope 'Herdr' -StateDir $stateUserDir `
    -Triggers @($logonTrigger, $herdrRepeatTrigger) -Principal $userPrincipal -SilentLauncher $userSilentExe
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
