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
$prevExe = Get-BuiltExecutable (Join-Path $StateDir "releases\$prev") -Flavor $Flavor
if (-not $prevExe) { Write-Host "[hoxay] previous release $prev has no built $Flavor app" -ForegroundColor Red; exit 1 }
$prevCurrent = if (Test-Path $CurrentFile) { (Get-Content $CurrentFile -Raw).Trim() } else { $null }
$prevApp = if (Test-Path $AppFile) { (Get-Content $AppFile -Raw).Trim() } else { $null }
$prevShortcut = Get-HoxayShortcutTarget

try {
  Set-Content $CurrentFile $prev
  Set-Content $AppFile $prevExe
  Set-HoxayShortcut -ExePath $prevExe
  Remove-LegacyHoxayShortcut -ExePath $prevExe
} catch {
  if ($null -ne $prevCurrent) { Set-Content $CurrentFile $prevCurrent } else { Remove-Item $CurrentFile -Force -ErrorAction SilentlyContinue }
  if ($null -ne $prevApp) { Set-Content $AppFile $prevApp } else { Remove-Item $AppFile -Force -ErrorAction SilentlyContinue }
  if ($prevShortcut) { try { Set-HoxayShortcut -ExePath $prevShortcut } catch { } }
  Write-Host "[hoxay] shortcut update failed; previous selection restored" -ForegroundColor Red
  exit 1
}
Write-Host "[hoxay] rolled back to $prev ($prevExe); relaunch the app to apply"
