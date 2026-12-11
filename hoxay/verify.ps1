# Verify the stable hoxay install (Windows 11).
#
# Checks: current release + built app exist, the Start Menu entry tracks the
# selected executable, and with -Live the app process is running and the
# herdr endpoint (socket or named pipe) is reachable.
param([switch]$Live)

$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $Here "state.ps1")
. (Join-Path $Here "runtime/shortcut.ps1")

Move-LegacyHoxayStateDir
$StateDir = Resolve-HoxayStateDir
$CurrentFile = Join-Path $StateDir "current"
$AppFile = Join-Path $StateDir "current_app"

function Fail($msg) { Write-Host "[hoxay] FAIL: $msg" -ForegroundColor Red; exit 1 }

if (-not (Test-Path $CurrentFile)) { Fail "not installed ($CurrentFile missing)" }
$name = (Get-Content $CurrentFile -Raw).Trim()
$release = Join-Path $StateDir "releases\$name"
if (-not (Test-Path (Join-Path $release ".git"))) { Fail "release dir missing: $release" }
$Flavor = Resolve-HoxayFlavor -Fallback "electron"
$exe = ""
if (Test-Path $AppFile) { $exe = (Get-Content $AppFile -Raw).Trim() }
if (-not $exe -or -not (Test-Path $exe)) { $exe = Get-BuiltExecutable $release -Flavor $Flavor }
if (-not $exe) { Fail "no built $Flavor app for $name ($release)" }
$commit = (git -C $release rev-parse HEAD).Trim()
Write-Host "[hoxay] installed: $name @ $($commit.Substring(0,12)) [$Flavor] -> $exe"

# Native bundles carry a VERSION.txt `ui=` marker; a mismatch means the
# selected executable belongs to a different backend than recorded.
if ($Flavor -ne "electron") {
  $versionFile = Join-Path (Split-Path -Parent $exe) "VERSION.txt"
  $uiLine = if (Test-Path $versionFile) {
    Get-Content $versionFile | Where-Object { $_ -like "ui=*" } | Select-Object -First 1
  }
  if ($uiLine -ne "ui=$Flavor") { Fail "flavor marker mismatch: recorded $Flavor, bundle says '$uiLine'" }
}

$lnk = Get-HoxayShortcutTarget
if (-not $lnk) { Fail "Start Menu shortcut missing ($script:HoxayShortcutPath)" }
if ($lnk -ne $exe) { Fail "Start Menu shortcut points to $lnk, expected $exe" }
Write-Host "[hoxay] start menu: $lnk"

# The pre-rename component created a herdr-t3.lnk. The product owns exactly
# one Start Menu entry, so a leftover legacy entry is a defect.
if (Test-Path -LiteralPath $script:LegacyHoxayShortcutPath) {
  Fail "legacy Start Menu entry still present ($script:LegacyHoxayShortcutPath)"
}

if ($Live) {
  $processName = Get-ProcessName $exe
  if (-not (Get-Process -Name $processName -ErrorAction SilentlyContinue)) { Fail "app is not running (run launch.ps1)" }
  $sock = if ($env:HERDR_SOCKET) { $env:HERDR_SOCKET } else { Join-Path $env:APPDATA "herdr\herdr.sock" }
  # Windows herdr endpoints are named pipes; Directory.Exists cannot see
  # them, so probe the pipe with a short connect instead.
  $pipeName = [System.IO.Path]::GetFileName($sock)
  $pipeUp = $false
  try {
    $pipeClient = New-Object System.IO.Pipes.NamedPipeClientPipe('.', $pipeName, [System.IO.Pipes.PipeDirection]::InOut)
    try { $pipeClient.Connect(1500); $pipeUp = $true } catch { }
    finally { $pipeClient.Dispose() }
  } catch { }
  if (-not (Test-Path $sock) -and -not $pipeUp) {
    Fail "herdr endpoint not found: $sock / \\.\pipe\$pipeName (is herdr running?)"
  }
  Write-Host "[hoxay] live: app running, herdr endpoint present: $sock"
}
