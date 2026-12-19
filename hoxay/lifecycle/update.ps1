# Update the stable hoxay install (Windows 11) — staged, then user-applied
# (rebuildup/hoxay#1606).
#
# The user's everyday app must stay independent of development and
# automation: a new release is built and staged quietly in the background,
# and the running app is only stopped, replaced and relaunched when the
# user explicitly chooses "update & restart".
#
#   update.ps1 [-Ref <ref>] [-Flavor <flavor>]   stage: resolve the ref
#           (default: newest v* tag), build it into its own release dir via
#           install.ps1 -StageOnly, and record it as pending. Never stops
#           a running app from another release, never flips the pointers.
#   update.ps1 -Apply [-Ref <ref>]               apply: perform the pending
#           staged update — stop the running app, select the new release
#           (current/previous pointers + Start Menu shortcut; rollback via
#           rollback.ps1 stays available) and relaunch the app if it was
#           running. -Apply IS the explicit user consent; passing -Ref
#           stages that ref first.
#
# Direct install.ps1 / rollback.ps1 runs that would disturb a running app
# require -AllowRestart (or $env:HOXAY_ALLOW_RESTART=1) instead.
param(
    [string]$Ref = "",
    [string]$Flavor = "",
    [switch]$Apply
)

$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path (Split-Path $Here -Parent) "state.ps1")

Move-LegacyHoxayStateDir
$StateDir = Resolve-HoxayStateDir
$PendingFile = Join-Path $StateDir "pending"

function Log($msg) { Write-Host "[hoxay] $msg" }
function Die($msg) { Write-Host "[hoxay] ERROR: $msg" -ForegroundColor Red; exit 1 }

$install = Join-Path $Here "install.ps1"

if (-not $Apply) {
    # Stage only: build the target release and record it pending. The
    # running app, the pointers and the shortcut are untouched, so this is
    # safe while hoxay is in use — and safe for agents/dev scripts.
    & $install -StageOnly -Ref $Ref -Flavor $Flavor
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    if (-not (Test-Path $PendingFile)) { Die "stage finished but no pending marker at $PendingFile" }
    $stagedName = ""
    foreach ($line in (Get-Content $PendingFile)) {
        if ($line -like "name=*") { $stagedName = $line.Substring(5) }
    }
    Log "staged $stagedName — hoxay was not touched"
    Log "when you are ready: update.ps1 -Apply"
    exit 0
}

# Apply: the explicit user choice ("update & restart"). An explicit -Ref
# re-stages first so `-Apply -Ref vX.Y.Z` is a one-shot update+restart.
if ($Ref) {
    & $install -StageOnly -Ref $Ref -Flavor $Flavor
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
if (-not (Test-Path $PendingFile)) { Die "no staged update; run update.ps1 first" }

$pendingName = ""; $pendingFlavor = ""
foreach ($line in (Get-Content $PendingFile)) {
    if ($line -like "name=*") { $pendingName = $line.Substring(5) }
    elseif ($line -like "flavor=*") { $pendingFlavor = $line.Substring(7) }
}
if (-not $pendingName -or -not $pendingFlavor) { Die "pending marker is malformed: $PendingFile" }

# Remember whether the user had the app open: -Apply restarts it only in
# that case ("update & restart", never a surprise launch).
$wasRunning = @(Get-HoxayManagedProcesses).Count -gt 0

# -Apply is the explicit consent to stop and replace the running app.
# -NoBuild reuses the checkout -StageOnly already built; -AllowRestart is
# the consent install.ps1 requires before flipping pointers while a
# managed app runs.
& $install -Ref $pendingName -Flavor $pendingFlavor -NoBuild -AllowRestart
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

if ($wasRunning) {
    # The pre-update process is still running from its old release dir;
    # stop it, then relaunch the newly selected build.
    Stop-HoxayProcesses -Processes @(Get-HoxayManagedProcesses)
    $launch = Join-Path (Split-Path $Here -Parent) "runtime/launch.ps1"
    if (Test-Path $launch) {
        & $launch
        if ($LASTEXITCODE -ne 0) { Write-Warning "relaunch failed; start hoxay manually" }
    } else {
        Write-Warning "runtime/launch.ps1 missing; start hoxay manually"
    }
}
Log "applied $pendingName; roll back with: rollback.ps1"
