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
. (Join-Path $Here "common.ps1")
. (Join-Path $Here "shortcut.ps1")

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
Log "building $name ($commit)"

Push-Location $target
try {
  mise install --locked | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "mise install failed" }
  bun install --frozen-lockfile | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "bun install failed" }
  $env:CSC_IDENTITY_AUTO_DISCOVERY = "false"
  bun run desktop:pack | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "electron-builder failed" }
} finally { Pop-Location }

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
