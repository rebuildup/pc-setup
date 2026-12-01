# Update the stable hoxay install (Windows 11).
# Selects the newest v* tag (or -Ref), installs it, and records the
# superseded release for rollback. Failed updates keep the current release.
# All arguments forward to install.ps1: a ref, or a flavor switch such as
# `-Flavor native` (the recorded flavor is kept otherwise).
param([string]$Ref = "", [string]$Flavor = "")

$ErrorActionPreference = "Stop"

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $Here "common.ps1")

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
