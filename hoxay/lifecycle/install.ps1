# hoxay stable install — native Electron app (Windows 11).
#
# Installs a verified release of rebuildup/hoxay into the managed state dir
# as an independent per-ref checkout, builds the app once with
# electron-builder (win-unpacked + NSIS installer), and only then selects
# it. A failed install or update never disturbs the selected release.
#
# Usage: install.ps1 [-Ref <ref>]
param([string]$Ref = "")

$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path (Split-Path $Here -Parent) "state.ps1")
. (Join-Path (Split-Path $Here -Parent) "runtime/shortcut.ps1")

$RepoUrl = "https://github.com/rebuildup/hoxay.git"
Move-LegacyHoxayStateDir
$StateDir = Resolve-HoxayStateDir
$ReleasesDir = Join-Path $StateDir "releases"
$CurrentFile = Join-Path $StateDir "current"
$AppFile = Join-Path $StateDir "current_app"
$LogDir = Join-Path $StateDir "logs"
New-Item -ItemType Directory -Force -Path $ReleasesDir, $LogDir | Out-Null

function Log($msg) { Write-Host "[hoxay] $msg" }
function Die($msg) { Write-Host "[hoxay] ERROR: $msg" -ForegroundColor Red; exit 1 }

# Stop a managed app that is running from a release directory. The build
# replaces the executable in place, so a running instance has to go first.
function Stop-ManagedApp {
    $names = @("hoxay", "herdr-t3")
    $running = Get-Process -Name $names -ErrorAction SilentlyContinue
    if (-not $running) { return }
    foreach ($p in $running) {
        Log "stopping running $($p.ProcessName) (pid $($p.Id))"
        try { $p.CloseMainWindow() | Out-Null } catch { }
    }
    for ($i = 0; $i -lt 25; $i++) {
        if (-not (Get-Process -Name $names -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 200
    }
    Get-Process -Name $names -ErrorAction SilentlyContinue | ForEach-Object {
        Log "force stopping $($_.ProcessName) (pid $($_.Id))"
        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 1
}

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

# The app runs from the release directory, so a running instance locks the
# executable the build replaces and electron-builder fails (observed on a
# real Windows host: `update.ps1` over a running install). The app owns no
# herdr session — panes, agents and workspaces live in herdr — so stopping
# it is safe.
Stop-ManagedApp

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
$prevMiseGlobal = $env:MISE_GLOBAL_CONFIG_FILE
$prevMiseIgnored = $env:MISE_IGNORED_CONFIG_PATHS
$env:MISE_GLOBAL_CONFIG_FILE = $miseEmptyGlobal
$env:MISE_IGNORED_CONFIG_PATHS = $ignored

Push-Location $target
try {
  # Windows PowerShell 5.1 turns a native command's stderr into a
  # terminating error while $ErrorActionPreference is Stop, and mise
  # writes its banner to stderr (rebuildup/pc-setup#257). Run the native
  # build steps with the preference relaxed and with stderr folded into
  # stdout, and judge them by their exit code.
  $ErrorActionPreference = "Continue"
  mise install --locked 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "mise install failed" }
  bun install --frozen-lockfile 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "bun install failed" }
  $env:CSC_IDENTITY_AUTO_DISCOVERY = "false"
  bun run desktop:pack 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "electron-builder failed" }
} finally {
  Pop-Location
  if ($null -eq $prevMiseGlobal) { Remove-Item Env:MISE_GLOBAL_CONFIG_FILE -ErrorAction SilentlyContinue }
  else { $env:MISE_GLOBAL_CONFIG_FILE = $prevMiseGlobal }
  if ($null -eq $prevMiseIgnored) { Remove-Item Env:MISE_IGNORED_CONFIG_PATHS -ErrorAction SilentlyContinue }
  else { $env:MISE_IGNORED_CONFIG_PATHS = $prevMiseIgnored }
}

$exe = Get-BuiltExecutable $target
if (-not $exe) { Die "no built app under $target\release\win-unpacked" }

$prevCurrent = if (Test-Path $CurrentFile) { (Get-Content $CurrentFile -Raw).Trim() } else { $null }
$prevApp = if (Test-Path $AppFile) { (Get-Content $AppFile -Raw).Trim() } else { $null }
$prevShortcut = Get-HoxayShortcutTarget

try {
  Set-Content $CurrentFile $name
  Set-Content $AppFile $exe
  Set-HoxayShortcut -ExePath $exe
  Remove-LegacyHoxayShortcut -ExePath $exe
} catch {
  if ($null -ne $prevCurrent) { Set-Content $CurrentFile $prevCurrent } else { Remove-Item $CurrentFile -Force -ErrorAction SilentlyContinue }
  if ($null -ne $prevApp) { Set-Content $AppFile $prevApp } else { Remove-Item $AppFile -Force -ErrorAction SilentlyContinue }
  if ($prevShortcut) { try { Set-HoxayShortcut -ExePath $prevShortcut } catch { } }
  Die "shortcut registration failed; previous selection restored"
}
Log "installed $name ($commit); current -> $name ($exe)"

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
    if ($LASTEXITCODE -ne 0) { Write-Warning "plugin converge incomplete (exit $LASTEXITCODE) — run hoxay/runtime/pluginSet.ps1" }
  } catch {
    Write-Warning "plugin converge failed: $($_.Exception.Message)"
  }
} else {
  Write-Warning "runtime/pluginSet.ps1 missing — plugins not converged"
}
