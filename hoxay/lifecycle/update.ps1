# Update the stable hoxay install (Windows 11).
# Selects the newest v* tag (or -Ref), installs it, and records the
# superseded release for rollback. Failed updates keep the current release.
param([string]$Ref = "", [string]$Flavor = "")

$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path (Split-Path $Here -Parent) "state.ps1")

Move-LegacyHoxayStateDir
$StateDir = Resolve-HoxayStateDir
$CurrentFile = Join-Path $StateDir "current"
$PrevFile = Join-Path $StateDir "previous"

$prev = ""
if (Test-Path $CurrentFile) { $prev = (Get-Content $CurrentFile -Raw).Trim() }

& (Join-Path $Here "install.ps1") -Ref $Ref -Flavor $Flavor
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

if ($prev) {
  $cur = (Get-Content $CurrentFile -Raw).Trim()
  if ($cur -ne $prev) { Set-Content -Path $PrevFile -Value "$prev`n" -NoNewline }
}

# Only after `previous` is recorded: older releases have no rollback value
# (rebuildup/pc-setup#353). Prune is best-effort: the switch and `previous`
# are already done, so a deletion failure warns instead of failing the
# completed update (rebuildup/pc-setup#358).
try {
    Invoke-HoxayReleasePrune -StateDir $StateDir
} catch {
    Write-Warning "hoxay release prune failed (will retry on next update): $($_.Exception.Message)"
}
