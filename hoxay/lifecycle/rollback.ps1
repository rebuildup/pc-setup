# Roll back the stable hoxay app to the previously selected release.
# Pointer flip only — no rebuild. Quit and relaunch the app to apply.
$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path (Split-Path $Here -Parent) "state.ps1")
. (Join-Path (Split-Path $Here -Parent) "runtime/shortcut.ps1")

Move-LegacyHoxayStateDir
$StateDir = Resolve-HoxayStateDir
$CurrentFile = Join-Path $StateDir "current"
$PrevFile = Join-Path $StateDir "previous"
$AppFile = Join-Path $StateDir "current_app"

if (-not (Test-Path $PrevFile)) { Write-Host "[hoxay] no previous release recorded" -ForegroundColor Red; exit 1 }
$Flavor = Resolve-HoxayFlavor -Fallback "electron"
$prev = (Get-Content $PrevFile -Raw).Trim()
$prevDir = Join-Path $StateDir "releases\$prev"
$prevExe = Get-BuiltExecutable $prevDir -Flavor $Flavor
# The superseded release may predate a flavor switch; prefer the recorded
# flavor but fall back to whichever artifact the checkout actually has
# (same contract as rollback.sh).
if (-not $prevExe) {
  foreach ($f in @("electron", "native", "cpui")) {
    if ($f -eq $Flavor) { continue }
    $prevExe = Get-BuiltExecutable $prevDir -Flavor $f
    if ($prevExe) { break }
  }
}
if (-not $prevExe) { Write-Host "[hoxay] previous release $prev has no built app" -ForegroundColor Red; exit 1 }
$prevFlavor = Get-HoxayExeFlavor $prevExe
if (-not $prevFlavor) { $prevFlavor = $Flavor }
$prevCurrent = if (Test-Path $CurrentFile) { (Get-Content $CurrentFile -Raw).Trim() } else { $null }
$prevApp = if (Test-Path $AppFile) { (Get-Content $AppFile -Raw).Trim() } else { $null }
$prevShortcut = Get-HoxayShortcutTarget
$prevFlavorFile = Join-Path $StateDir "flavor"
$prevFlavorContent = if (Test-Path $prevFlavorFile) { (Get-Content $prevFlavorFile -Raw).Trim() } else { $null }

try {
  Set-Content $CurrentFile $prev
  Set-Content $AppFile $prevExe
  Set-Content (Join-Path $StateDir "flavor") $prevFlavor
  Set-HoxayShortcut -ExePath $prevExe
  Remove-LegacyHoxayShortcut -ExePath $prevExe
} catch {
  if ($null -ne $prevCurrent) { Set-Content $CurrentFile $prevCurrent } else { Remove-Item $CurrentFile -Force -ErrorAction SilentlyContinue }
  if ($null -ne $prevApp) { Set-Content $AppFile $prevApp } else { Remove-Item $AppFile -Force -ErrorAction SilentlyContinue }
  if ($null -ne $prevFlavorContent) { Set-Content $prevFlavorFile $prevFlavorContent } else { Remove-Item $prevFlavorFile -Force -ErrorAction SilentlyContinue }
  if ($prevShortcut) { try { Set-HoxayShortcut -ExePath $prevShortcut } catch { } }
  Write-Host "[hoxay] shortcut update failed; previous selection restored" -ForegroundColor Red
  exit 1
}
Write-Host "[hoxay] rolled back to $prev ($prevExe, $prevFlavor); relaunch the app to apply"
