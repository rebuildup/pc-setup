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
    Log "staged $stagedName; hoxay was not touched"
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

$pendingName = ""; $pendingFlavor = ""; $pendingCommit = ""
foreach ($line in (Get-Content $PendingFile)) {
    if ($line -like "name=*") { $pendingName = $line.Substring(5) }
    elseif ($line -like "flavor=*") { $pendingFlavor = $line.Substring(7) }
    elseif ($line -like "commit=*") { $pendingCommit = $line.Substring(7) }
}
if (-not $pendingName -or -not $pendingFlavor -or -not $pendingCommit) { Die "pending marker is malformed: $PendingFile" }

# The staged release must still be at the commit the stage recorded — a
# moved tag or a manual checkout invalidates the pending update
# (rebuildup/pc-setup#584).
$releaseDir = Join-Path (Join-Path $StateDir "releases") $pendingName
if (-not (Test-Path (Join-Path $releaseDir ".git"))) { Die "staged release missing: $releaseDir" }
$head = ""
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try { $head = "$((git -C $releaseDir rev-parse HEAD 2>&1) | Select-Object -First 1)".Trim() } finally { $ErrorActionPreference = $prevEAP }
if ($LASTEXITCODE -ne 0 -or -not $head -or $head -notmatch '^[0-9a-f]{40}$') { Die "cannot resolve HEAD of staged release $releaseDir" }
if ($head -ne $pendingCommit) { Die "pending commit mismatch: stage recorded $pendingCommit but $releaseDir is at $head" }

# Checkout HEAD alone does not prove the built artifact: the staged
# executable itself must report the commit the stage recorded
# (rebuildup/pc-setup#584 audit — "実 EXE SHA" verification). Electron
# bundles expose no --version commit; they are verified by exe-path
# identity only, matching the POSIX lifecycle.
$stagedExe = Get-BuiltExecutable -ReleaseDir $releaseDir -Flavor $pendingFlavor
if (-not $stagedExe) { Die "no built $pendingFlavor executable under $releaseDir" }
if ($pendingFlavor -ne "electron") {
    $stagedCommit = Get-HoxayExeCommit -ExePath $stagedExe
    if (-not $stagedCommit) { Die "cannot read commit identity from staged exe $stagedExe" }
    if ($stagedCommit -ne $pendingCommit) {
        Die "staged exe reports commit $stagedCommit, expected $pendingCommit ($stagedExe)"
    }
}

# Remember whether the user had THIS managed install's app open: -Apply
# restarts it only in that case ("update & restart", never a surprise
# launch). The approved set is correlated to the CURRENT selected
# release — the app actually being replaced — never every process under
# the state dir: staged or superseded release processes are not consent
# targets and are never counted or signalled
# (rebuildup/pc-setup#584 audit).
$currentFile = Join-Path $StateDir "current"
$currentName = if (Test-Path $currentFile) { (Get-Content $currentFile -Raw).Trim() } else { "" }
$approved = @()
if ($currentName) {
    $currentRoot = (Join-Path (Join-Path $StateDir "releases") $currentName).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $approved = @(Get-HoxayProcessesInStateDir -StateDir $StateDir | Where-Object {
        $exe = Get-HoxayProcessPath $_
        $exe -and $exe.StartsWith($currentRoot, [System.StringComparison]::OrdinalIgnoreCase)
    })
}
$wasRunning = $approved.Count -gt 0

# -Apply is the explicit consent to stop and replace the running app.
# -NoBuild reuses the checkout -StageOnly already built; -AllowRestart is
# the consent install.ps1 requires before flipping pointers while a
# managed app runs.
& $install -Ref $pendingName -Flavor $pendingFlavor -NoBuild -AllowRestart
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

if ($wasRunning) {
    # The pre-update process is still running from its old release dir;
    # stop only the approved set captured above — processes correlated
    # to the release being replaced — then relaunch the newly selected
    # build. Stop or relaunch failure is an explicit non-success — never
    # reported as applied (rebuildup/pc-setup#584).
    $left = @(Stop-HoxayProcesses -Processes $approved)
    if ($left.Count -gt 0) {
        Die "apply incomplete: managed hoxay processes still running (pids: $($left.Id -join ', ')); pointers were switched — stop them and relaunch manually"
    }
    # Snapshot the pids already on the selected executable BEFORE the
    # relaunch: restart proof below requires a pid absent from this set.
    # A process that was already running the selected exe — or a recycled
    # pid — is not evidence that THIS apply restarted the app
    # (rebuildup/pc-setup#584 re-audit).
    $appFile = Join-Path $StateDir "current_app"
    $expectedExe = if (Test-Path $appFile) { (Get-Content $appFile -Raw).Trim() } else { "" }
    $preLaunchPids = @{}
    if ($expectedExe) {
        Get-HoxayProcess $expectedExe | ForEach-Object { $preLaunchPids[$_.Id] = $true }
    }
    $launch = Join-Path (Split-Path $Here -Parent) "runtime/launch.ps1"
    if (-not (Test-Path $launch)) { Die "apply incomplete: runtime/launch.ps1 missing; start hoxay manually" }
    & $launch
    if ($LASTEXITCODE -ne 0) { Die "apply incomplete: relaunch failed (exit $LASTEXITCODE); start hoxay manually" }
    # The relaunched process must be the newly selected executable AND a
    # pid that did not exist before the launch — an unrelated same-named
    # process or a pre-existing one does not count as a successful
    # restart.
    $relaunched = $false
    for ($i = 0; $i -lt 20; $i++) {
        $fresh = @()
        if ($expectedExe) {
            $fresh = @(Get-HoxayProcess $expectedExe | Where-Object { -not $preLaunchPids.ContainsKey($_.Id) })
        }
        if ($fresh.Count -gt 0) { $relaunched = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $relaunched) { Die "apply incomplete: no NEW managed hoxay process is running the selected executable $expectedExe" }
    # Restart identity: a live pid on the selected exe is necessary but
    # not sufficient — the exe itself must still report the pending
    # commit (rebuildup/pc-setup#584 audit — "新規 restart identity").
    if ($pendingFlavor -ne "electron") {
        $runCommit = Get-HoxayExeCommit -ExePath $expectedExe
        if ($runCommit -ne $pendingCommit) {
            Die "apply incomplete: running exe reports commit '$runCommit', expected $pendingCommit"
        }
    }
}
Log "applied $pendingName; roll back with: rollback.ps1"
