# hoxay stable install — desktop app (Windows 11).
#
# Installs a verified release of rebuildup/hoxay into the managed state dir
# as an independent per-ref checkout, builds the app once (electron-builder
# win-unpacked for `electron`, `native:pack` for `native`/`cpui`), and only
# then selects it. A failed install or update never disturbs the selected
# release.
#
# Usage: install.ps1 [-Ref <ref>] [-Flavor electron|native|cpui] [-Native|-Electron]
#                    [-StageOnly] [-AllowRestart] [-NoBuild]
#   -StageOnly: clone/checkout/build/verify the release and record it as the
#           pending update — never stop a running app, never flip the
#           current/previous pointers or the Start Menu shortcut. This is
#           the staging half of the user-applied update flow
#           (rebuildup/hoxay#1606); `update.ps1 -Apply` performs the swap.
#   -AllowRestart (or $env:HOXAY_ALLOW_RESTART=1): consent to stop and
#           replace a running managed app. Without it, activating a
#           release while hoxay is running is refused — agents and dev
#           scripts must never kill the user's everyday app on their own.
#   -NoBuild: reuse an already-built release checkout (used by
#           update.ps1 -Apply after -StageOnly built it).
param(
    [string]$Ref = "",
    [string]$Flavor = "",
    [switch]$Native,
    [switch]$Electron,
    [switch]$StageOnly,
    [switch]$AllowRestart,
    [switch]$NoBuild
)

$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path (Split-Path $Here -Parent) "state.ps1")
. (Join-Path (Split-Path $Here -Parent) "runtime/shortcut.ps1")

$RepoUrl = "https://github.com/rebuildup/hoxay.git"
Move-LegacyHoxayStateDir
$StateDir = Resolve-HoxayStateDir

# Flavor selection mirrors install.sh: -Flavor/HOXAY_FLAVOR/the recorded
# $STATE_DIR/flavor, then the fallback. The Windows fallback stays electron
# — the GPUI Windows leg is unverified (hoxay#744) and CPUI is an explicit
# choice (rebuildup/pc-setup#394, rebuildup/hoxay#1202).
if ($Native) { $Flavor = "native" }
if ($Electron) { $Flavor = "electron" }
$Flavor = Resolve-HoxayFlavor -Requested $Flavor -Fallback "electron"
$ReleasesDir = Join-Path $StateDir "releases"
$CurrentFile = Join-Path $StateDir "current"
$AppFile = Join-Path $StateDir "current_app"
$LogDir = Join-Path $StateDir "logs"
New-Item -ItemType Directory -Force -Path $ReleasesDir, $LogDir | Out-Null

function Log($msg) { Write-Host "[hoxay] $msg" }
function Die($msg) { Write-Host "[hoxay] ERROR: $msg" -ForegroundColor Red; exit 1 }

if (-not $Ref) {
  # Stable release tags only: a prerelease tag like v1.1.0-rc.1 would fail
  # the [version] cast below and must never win auto-selection.
  $tags = git ls-remote --tags $RepoUrl "refs/tags/v*" |
    ForEach-Object { ($_ -split "/")[-1] } | Where-Object { $_ -match '^v\d+\.\d+\.\d+$' }
  $Ref = $tags | Sort-Object { [version]($_.TrimStart('v')) } | Select-Object -Last 1
  if (-not $Ref) { Die "no stable v* tag found on $RepoUrl" }
}
if ($Ref -match '^v[0-9]') {
  git ls-remote --exit-code --tags $RepoUrl "refs/tags/$Ref" | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "tag $Ref not found on $RepoUrl" }
} elseif ($Ref -notmatch '^[0-9a-f]{40}$') {
  Die "ref must be a v* tag or a full 40-char SHA (got: $Ref)"
}

$name = $Ref -replace '[/\\:]', '_'
$target = Join-Path $ReleasesDir $name

# The app runs from the release directory, so a running instance FROM THIS
# release locks the executable the build replaces and electron-builder
# fails (observed on a real Windows host: `update.ps1` over a running
# install). Processes running from OTHER release dirs are never touched —
# the staged-update contract (rebuildup/hoxay#1606) keeps the user's
# running app alive; switching the selected release while one is running
# needs explicit consent checked before the pointer flip below. The app
# owns no herdr session — panes, agents and workspaces live in herdr.
#
# This check MUST run before clone/checkout: `git checkout` rewrites the
# files the running executable maps, so refusing or stopping only after
# the checkout would already have mutated the live install
# (rebuildup/pc-setup#584 audit — StageOnly refusal left post-checkout
# state).
$managedRunning = @(Get-HoxayProcessesInStateDir -StateDir $StateDir)
$targetSep = [IO.Path]::DirectorySeparatorChar
$targetRoot = $target.TrimEnd('\', '/') + $targetSep
$runningHere = @($managedRunning | Where-Object {
    $exePath = Get-HoxayProcessPath $_
    $exePath -and $exePath.StartsWith($targetRoot, [System.StringComparison]::OrdinalIgnoreCase)
})
if ($runningHere.Count -gt 0) {
    # Staging never modifies the running app or the selected release —
    # not even with consent or HOXAY_ALLOW_RESTART (rebuildup/pc-setup#584).
    # A stage over the release the app is running from cannot replace
    # its files, so it fails instead of stopping the app.
    if ($StageOnly) {
        Die "hoxay is running from $target; staging would replace its files. Stop the app first, or apply with update.ps1 -Apply."
    }
    if (-not $AllowRestart -and $env:HOXAY_ALLOW_RESTART -ne "1") {
        Die "hoxay is running from $target; refusing to stop it. Pass -AllowRestart to consent, or stage with update.ps1 and apply with update.ps1 -Apply."
    }
    $stoppedLeft = @(Stop-HoxayProcesses -Processes $runningHere)
    if ($stoppedLeft.Count -gt 0) {
        Die "failed to stop hoxay processes running from $target (pids: $($stoppedLeft.Id -join ', '))"
    }
}

# StageOnly must never write into the selected release: clone/checkout and
# the build rewrite the bytes the installed app runs from even while it is
# stopped, and the runningHere check above only covers the running case.
# Refuse staging when the target IS the current release before anything
# touches it (rebuildup/pc-setup#584 audit).
if ($StageOnly -and (Test-Path $CurrentFile)) {
    $currentName = (Get-Content $CurrentFile -Raw).Trim()
    if ($currentName -eq $name) {
        Die "staging $name would rewrite the currently selected release; choose a different ref or reinstall directly"
    }
}

if (-not (Test-Path (Join-Path $target ".git"))) {
  Log "cloning $Ref into $target"
  git clone --quiet $RepoUrl $target
} else {
  # The repository was renamed. A clone made before the rename still points
  # at the old URL, which only redirects, so keep the managed origin canonical.
  git -C $target remote set-url origin $RepoUrl
  git -C $target fetch --quiet --tags origin
}
git -C $target checkout --quiet $Ref
if ($LASTEXITCODE -ne 0) { Die "git checkout $Ref failed in $target" }
$commit = (git -C $target rev-parse HEAD).Trim()

if (-not $NoBuild) {
Log "building $name ($commit)"

# `mise install --locked` must see only the checkout's own mise.toml /
# mise.lock. On managed machines the user-global config pins
# machine-global tools that are absent from the repo lockfile and fails
# --locked installs (rebuildup/pc-setup#245). Point the global config at
# an empty file and ignore the user config locations; the data dir
# (installs, trust) is untouched.
$miseEmptyGlobal = Join-Path $StateDir "mise-empty-global.toml"
New-Item -ItemType File -Force -Path $miseEmptyGlobal | Out-Null
# MISE_IGNORED_CONFIG_PATHS uses the OS path separator (';' on Windows,
# ':' on Unix) since mise v2026.4.15.
$ignored = @(
  (Join-Path $env:USERPROFILE ".config\mise"),
  (Join-Path $env:APPDATA "mise"),
  (Join-Path $env:USERPROFILE ".tool-versions")
) -join ";"
if ($env:MISE_IGNORED_CONFIG_PATHS) { $ignored = "$ignored;$env:MISE_IGNORED_CONFIG_PATHS" }
# The isolation is for the build only: the caller's session keeps its own
# mise configuration after the script returns.
# `native:pack` shells out to `bash` for the libghostty-vt ensure step
# (scripts/build/native.ts). On machines with WSL installed,
# System32\bash.exe (WSL) wins PATH and cannot run the checkout's bash
# script — put Git Bash first for the build instead.
function Use-GitBash {
    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { return }
    $gitRoot = Split-Path (Split-Path $git.Source -Parent) -Parent
    $bash = Join-Path $gitRoot "bin\bash.exe"
    if (-not (Test-Path $bash)) { return }
    $binDir = Split-Path $bash -Parent
    if (($env:PATH -split ';')[0] -ine $binDir) {
        $env:PATH = "$binDir;$env:PATH"
        Log "git bash first on PATH for native build: $binDir"
    }
}

$prevMiseGlobal = $env:MISE_GLOBAL_CONFIG_FILE
$prevMiseIgnored = $env:MISE_IGNORED_CONFIG_PATHS
$prevPath = $env:PATH
$env:MISE_GLOBAL_CONFIG_FILE = $miseEmptyGlobal
$env:MISE_IGNORED_CONFIG_PATHS = $ignored

# Non-interactive callers (the CPUI app's in-app "Prepare update"
# button, scheduled tasks) carry a bare PATH: no `mise` on PATH and
# no %LOCALAPPDATA%\mise\shims, so the checkout's bun/cargo/zig cannot
# resolve — and its mise.toml is untrusted on first sight, which makes
# `mise install` refuse it (rebuildup/pc-setup#565). Resolve mise,
# trust the checkout and put the shims dir on PATH for the build;
# machines without mise keep the inherited PATH and the previous
# behavior. A `mise` function (test doubles, user wrappers) counts as
# resolved — bare `mise` invocations keep reaching it.
$miseOnPath = $null -ne (Get-Command mise -ErrorAction SilentlyContinue | Select-Object -First 1) `
    -or $null -ne (Get-Item Function:\mise -ErrorAction SilentlyContinue)
$miseExe = $null
if (-not $miseOnPath -and $env:LOCALAPPDATA) {
    foreach ($candidate in @(
        (Join-Path $env:LOCALAPPDATA "mise\bin\mise.exe"),
        (Join-Path $env:USERPROFILE ".local\bin\mise.exe")
    )) {
        if (Test-Path $candidate) { $miseExe = $candidate; break }
    }
}
if ($env:LOCALAPPDATA) {
    $miseShims = Join-Path $env:LOCALAPPDATA "mise\shims"
    if ((Test-Path $miseShims) -and (($env:PATH -split ';') -notcontains $miseShims)) {
        $env:PATH = "$miseShims;$env:PATH"
    }
}
# Trust runs while $ErrorActionPreference is still Stop: Windows
# PowerShell 5.1 turns native stderr into a terminating error, and mise
# writes progress to stderr — relax the preference for the call and
# judge it by exit code. A Function:\mise test double does not set
# $LASTEXITCODE, so the status check applies to native invocations only
# (rebuildup/pc-setup#584 audit).
$miseIsFunction = $null -ne (Get-Item Function:\mise -ErrorAction SilentlyContinue)
$trustEap = $ErrorActionPreference
$ErrorActionPreference = "Continue"
$trustFailed = $false
try {
    if ($miseOnPath) { mise trust $target 2>&1 | Out-Null }
    elseif ($miseExe) { & $miseExe trust $target 2>&1 | Out-Null }
    if (-not $miseIsFunction -and $LASTEXITCODE -ne 0) { $trustFailed = $true }
} finally { $ErrorActionPreference = $trustEap }
if ($trustFailed) { Die "mise trust failed for $target" }

Push-Location $target
try {
  # Windows PowerShell 5.1 turns a native command's stderr into a
  # terminating error while $ErrorActionPreference is Stop, and mise
  # writes its banner to stderr (rebuildup/pc-setup#257). Run the native
  # build steps with the preference relaxed and with stderr folded into
  # stdout, and judge them by their exit code.
  $ErrorActionPreference = "Continue"
  if ($miseExe -and -not $miseOnPath) { & $miseExe install --locked 2>&1 | Out-Null }
  else { mise install --locked 2>&1 | Out-Null }
  if ($LASTEXITCODE -ne 0) { Die "mise install failed" }
  bun install --frozen-lockfile 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "bun install failed" }
  if ($Flavor -eq "electron") {
    $env:CSC_IDENTITY_AUTO_DISCOVERY = "false"
    bun run desktop:pack 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Die "electron-builder failed" }
  } else {
    # Native shells: scripts/build/native.ts builds herdr-ui (GPUI) or
    # ui-cpui (--ui cpui, hoxay#1007) into native-dist.noindex/. Requires
    # the Rust toolchain the repo mise.toml pins and Git Bash for the
    # libghostty-vt ensure step.
    Use-GitBash
    if ($Flavor -eq "cpui") {
      bun run native:pack -- --ui cpui 2>&1 | Out-Null
    } else {
      bun run native:pack 2>&1 | Out-Null
    }
    if ($LASTEXITCODE -ne 0) { Die "$Flavor build failed" }
  }
} finally {
  Pop-Location
  if ($null -eq $prevMiseGlobal) { Remove-Item Env:MISE_GLOBAL_CONFIG_FILE -ErrorAction SilentlyContinue }
  else { $env:MISE_GLOBAL_CONFIG_FILE = $prevMiseGlobal }
  if ($null -eq $prevMiseIgnored) { Remove-Item Env:MISE_IGNORED_CONFIG_PATHS -ErrorAction SilentlyContinue }
  else { $env:MISE_IGNORED_CONFIG_PATHS = $prevMiseIgnored }
  $env:PATH = $prevPath
}
} # end if (-not $NoBuild)

$exe = Get-BuiltExecutable $target -Flavor $Flavor
if (-not $exe) { Die "no built $Flavor app under $target" }

# Native bundles carry a VERSION.txt `ui=` marker; a mismatch means the
# build resolved a different backend than requested.
if ($Flavor -ne "electron") {
  $versionFile = Join-Path (Split-Path -Parent $exe) "VERSION.txt"
  $uiLine = if (Test-Path $versionFile) {
    Get-Content $versionFile | Where-Object { $_ -like "ui=*" } | Select-Object -First 1
  }
  if ($uiLine -ne "ui=$Flavor") { Die "built app flavor marker mismatch: expected ui=$Flavor, got '$uiLine'" }
}

# The build stages a fresh hoxay-cpui.exe even for a reinstall. Promote it
# over the previous managed hoxay.exe after validating the bundle marker.
# Under -NoBuild (e.g. update.ps1 -Apply after -StageOnly), promotion already
# happened during staging so only the normalized hoxay.exe may remain.
if ($Flavor -eq "cpui") {
  $bundleDir = Split-Path -Parent $exe
  $rawExe = Join-Path $bundleDir "hoxay-cpui.exe"
  $normalized = Join-Path $bundleDir "hoxay.exe"
  if (Test-Path -LiteralPath $rawExe -PathType Leaf) {
    if (Test-Path -LiteralPath $normalized) {
      [IO.File]::Replace($rawExe, $normalized, [NullString]::Value)
    } else {
      Rename-Item -LiteralPath $rawExe -NewName "hoxay.exe"
    }
    $exe = $normalized
    Log "normalized cpui executable to $exe"
  } elseif (-not $NoBuild) {
    Die "new CPUI executable missing: $rawExe"
  }
}

if ($StageOnly) {
    # Staged update (rebuildup/hoxay#1606): the release is checked out,
    # built and verified, but nothing running or installed is touched —
    # no process stop beyond a same-release rebuild lock, no pointer or
    # shortcut flip, no plugin converge. `update.ps1 -Apply` performs the
    # swap when the user chooses "update & restart".
    $pendingFile = Join-Path $StateDir "pending"
    Set-Content -Path $pendingFile -Value "name=$name`ncommit=$commit`nflavor=$Flavor`n" -NoNewline
    Log "staged $name ($commit, $Flavor) -> $target"
    Log "the running app was not touched; apply with: update.ps1 -Apply"
    exit 0
}

# Switching the selected release while a managed app is running is the
# user's explicit choice only (rebuildup/hoxay#1606). The staged update
# flow reaches this point through `update.ps1 -Apply`, which passes
# -AllowRestart as that consent; a direct install.ps1 run needs the flag
# (or HOXAY_ALLOW_RESTART=1) itself. Re-scan here: the pre-build snapshot
# is stale after a long build, and a process started meanwhile still
# counts (rebuildup/pc-setup#584 audit).
$managedRunningNow = @(Get-HoxayProcessesInStateDir -StateDir $StateDir)
if ($managedRunningNow.Count -gt 0 -and -not $AllowRestart -and $env:HOXAY_ALLOW_RESTART -ne "1") {
    Die "hoxay is running; refusing to switch the installed release without consent. Stage with update.ps1 and apply with update.ps1 -Apply, or pass -AllowRestart."
}

$prevCurrent = if (Test-Path $CurrentFile) { (Get-Content $CurrentFile -Raw).Trim() } else { $null }
$prevApp = if (Test-Path $AppFile) { (Get-Content $AppFile -Raw).Trim() } else { $null }
$prevShortcut = Get-HoxayShortcutTarget
$FlavorFile = Join-Path $StateDir "flavor"
$prevFlavorContent = if (Test-Path $FlavorFile) { (Get-Content $FlavorFile -Raw).Trim() } else { $null }

try {
  Set-Content $CurrentFile $name
  Set-Content $AppFile $exe
  Set-Content $FlavorFile $Flavor
  Set-HoxayShortcut -ExePath $exe
  Remove-LegacyHoxayShortcut -ExePath $exe
} catch {
  if ($null -ne $prevCurrent) { Set-Content $CurrentFile $prevCurrent } else { Remove-Item $CurrentFile -Force -ErrorAction SilentlyContinue }
  if ($null -ne $prevApp) { Set-Content $AppFile $prevApp } else { Remove-Item $AppFile -Force -ErrorAction SilentlyContinue }
  if ($null -ne $prevFlavorContent) { Set-Content $FlavorFile $prevFlavorContent } else { Remove-Item $FlavorFile -Force -ErrorAction SilentlyContinue }
  if ($prevShortcut) { try { Set-HoxayShortcut -ExePath $prevShortcut } catch { } }
  Die "shortcut registration failed; previous selection restored"
}
Log "installed $name ($commit, $flavor) -> $exe"

# Record the superseded release for rollback and prune stale generations.
# update.ps1 delegates here and repeats both steps idempotently; direct
# install.ps1 runs hit the same accumulation otherwise (rebuildup/hoxay#977).
# `previous` is written before pruning so the superseded release is never
# deleted first (rebuildup/pc-setup#477).
$prevFile = Join-Path $StateDir "previous"
if ($prevCurrent -and $prevCurrent -ne $name) {
  Set-Content -Path $prevFile -Value "$prevCurrent`n" -NoNewline
}
try {
  Invoke-HoxayReleasePrune -StateDir $StateDir
} catch {
  Write-Warning "hoxay release prune failed (will retry on next install/update): $($_.Exception.Message)"
}

# Converge the pinned hoxay-plugins set on this host (pc-setup#511).
# pluginSet.ps1 is local-only; remote SSH targets are converged from the
# POSIX lifecycle (pluginSet.sh --all). Best-effort: plugin failures must
# not roll back a successful app install.
$pluginSet = Join-Path (Split-Path $Here -Parent) "runtime/pluginSet.ps1"
if (Test-Path $pluginSet) {
  try {
    & $pluginSet
    if ($LASTEXITCODE -ne 0) { Write-Warning "plugin converge incomplete (exit $LASTEXITCODE). Run hoxay/runtime/pluginSet.ps1" }
  } catch {
    Write-Warning "plugin converge failed: $($_.Exception.Message)"
  }
} else {
  Write-Warning "runtime/pluginSet.ps1 missing. Plugin convergence skipped."
}
