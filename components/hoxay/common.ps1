# Shared helpers for the hoxay stable component (Windows 11).
#
# Dot-source this file. The component manages exactly one product at a time;
# the built executable keeps the name the build produced (hoxay.exe for v0.8.0
# and later, herdr-t3.exe for v0.7.0 and earlier), so a pre-rename and a
# post-rename build can coexist while the Start Menu shortcut tracks the
# selected one.

# The managed state dir was renamed together with the product (pc-setup
# ADR-0030). An explicit override always wins; the legacy variable stays
# readable so an existing machine keeps working without editing its shell.
function Resolve-HoxayStateDir {
    if ($env:HOXAY_STATE_DIR) { return $env:HOXAY_STATE_DIR }
    return (Join-Path $env:LOCALAPPDATA "hoxay")
}

function Get-LegacyHoxayStateDir {
    if ($env:HERDR_T3_STATE_DIR) { return $env:HERDR_T3_STATE_DIR }
    return (Join-Path $env:LOCALAPPDATA "herdr-t3")
}

# One-time rename of the managed state dir. The release checkouts and the
# current/previous pointers move with it, so rolling back to a pre-rename
# release still works without a rebuild.
function Move-LegacyHoxayStateDir {
    if ($env:HOXAY_STATE_DIR) { return }
    $legacy = Get-LegacyHoxayStateDir
    $current = Resolve-HoxayStateDir
    if ($legacy -eq $current) { return }
    if (Test-Path $current) { return }
    if (-not (Test-Path $legacy)) { return }
    Move-Item -LiteralPath $legacy -Destination $current
    # `current_app` holds an absolute path into the moved directory —
    # rewrite it, or the pointer keeps addressing the old location.
    $appFile = Join-Path $current "current_app"
    if (Test-Path $appFile) {
        $app = (Get-Content $appFile -Raw).Trim()
        if ($app -and $app.StartsWith($legacy, [System.StringComparison]::OrdinalIgnoreCase)) {
            Set-Content -Path $appFile -Value ("$current" + $app.Substring($legacy.Length))
        }
    }
    Write-Host "[hoxay] state dir renamed: $legacy -> $current"
}

# Print the built executable of a release checkout (nothing when the release
# has no build output). electron-builder writes
# `release/win-unpacked/<product>.exe`; the product name comes from the
# release's package.json, so a pre-rename release resolves to herdr-t3.exe.
function Get-BuiltExecutable {
    param([Parameter(Mandatory = $true)][string]$ReleaseDir)

    $unpacked = Join-Path $ReleaseDir "release\win-unpacked"
    if (-not (Test-Path $unpacked)) { return $null }

    $package = Join-Path $ReleaseDir "package.json"
    if (Test-Path $package) {
        $meta = Get-Content $package -Raw | ConvertFrom-Json
        if ($meta.name) {
            $expected = Join-Path $unpacked "$($meta.name).exe"
            if (Test-Path $expected) { return $expected }
        }
    }

    $fallback = Get-ChildItem -Path $unpacked -Filter "*.exe" -File |
        Where-Object { $_.Name -notlike "Uninstall*" } |
        Select-Object -First 1
    if ($fallback) { return $fallback.FullName }
    return $null
}

# Print the process name of an executable (herdr-t3.exe -> herdr-t3).
function Get-ProcessName {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    return [System.IO.Path]::GetFileNameWithoutExtension($ExePath)
}

# Releases accumulate one directory per update and rollback only ever needs
# `current` and `previous`, so drop everything else (rebuildup/pc-setup#353).
# Release dirs are reproducible build output, not user data. Call only after
# the previous pointer is recorded.
function Invoke-HoxayReleasePrune {
    param([Parameter(Mandatory = $true)][string]$StateDir)
    $current = ""
    $previous = ""
    $currentFile = Join-Path $StateDir "current"
    $previousFile = Join-Path $StateDir "previous"
    if (Test-Path $currentFile) { $current = (Get-Content $currentFile -Raw).Trim() }
    if (Test-Path $previousFile) { $previous = (Get-Content $previousFile -Raw).Trim() }
    $releasesDir = Join-Path $StateDir "releases"
    if (-not (Test-Path $releasesDir)) { return }
    foreach ($dir in Get-ChildItem -Path $releasesDir -Directory) {
        if ($dir.Name -eq $current -or $dir.Name -eq $previous) { continue }
        Remove-Item -Path $dir.FullName -Recurse -Force
        Write-Host "[hoxay] pruned stale release $($dir.Name)"
    }
}
