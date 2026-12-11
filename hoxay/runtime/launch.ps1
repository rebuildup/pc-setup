# Launch the stable hoxay desktop app (Windows 11).
#
# Idempotent: if the app is already running it is simply activated. No
# bridge, port or browser is involved — the app embeds the bridge in its
# Main process and connects to herdr directly (native or WSL socket path
# resolved inside the app).
$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path (Split-Path $Here -Parent) "state.ps1")

Move-LegacyHoxayStateDir
$StateDir = Resolve-HoxayStateDir
$CurrentFile = Join-Path $StateDir "current"
$AppFile = Join-Path $StateDir "current_app"

function Log($msg) { Write-Host "[hoxay] $msg" }
function Die($msg) { Write-Host "[hoxay] ERROR: $msg" -ForegroundColor Red; exit 1 }

if (-not (Test-Path $CurrentFile)) { Die "no install found; run install.ps1 first" }
$name = (Get-Content $CurrentFile -Raw).Trim()
$release = Join-Path $StateDir "releases\$name"
$exe = ""
if (Test-Path $AppFile) { $exe = (Get-Content $AppFile -Raw).Trim() }
if (-not $exe -or -not (Test-Path $exe)) {
  $Flavor = Resolve-HoxayFlavor -Fallback "electron"
  $exe = Get-BuiltExecutable $release -Flavor $Flavor
}
if (-not $exe) { Die "release $name has no built app; reinstall" }

$processName = Get-ProcessName $exe
$running = Get-Process -Name $processName -ErrorAction SilentlyContinue
if ($running) {
  Log "already running; activating"
} else {
  Start-Process $exe
}
Log "launched $name ($exe)"
