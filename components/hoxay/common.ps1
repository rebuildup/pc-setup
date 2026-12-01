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

# Product flavor: `electron` (Electron bundle, web fallback) or `native`
# (the GPUI shell bundled by hoxay's scripts/build-native.ts). The flavor is
# recorded in $STATE_DIR/flavor at install time so update/verify/rollback
# follow the installed backend instead of silently switching. A missing
# flavor file means a legacy install, which is always electron.
function Get-HoxayFlavor {
    param([Parameter(Mandatory = $true)][string]$StateDir)
    $flavorFile = Join-Path $StateDir "flavor"
    if (Test-Path $flavorFile) {
        $flavor = (Get-Content $flavorFile -Raw).Trim()
        if ($flavor) { return $flavor }
    }
    return "electron"
}

# Resolve the flavor an install should build, mirroring install.sh's
# precedence: explicit -Flavor argument, HOXAY_FLAVOR env, the recorded
# install flavor, then the fallback — native for a fresh install (no
# `current` pointer), electron for a legacy managed install that predates
# flavor recording.
function Resolve-HoxayInstallFlavor {
    param(
        [string]$Flavor = "",
        [Parameter(Mandatory = $true)][string]$StateDir
    )

    $fallback = "electron"
    if (-not (Test-Path (Join-Path $StateDir "current"))) { $fallback = "native" }

    $resolved = $Flavor
    if (-not $resolved) { $resolved = $env:HOXAY_FLAVOR }
    if (-not $resolved) {
        $flavorFile = Join-Path $StateDir "flavor"
        if (Test-Path $flavorFile) { $resolved = (Get-Content $flavorFile -Raw).Trim() }
    }
    if (-not $resolved) { $resolved = $fallback }
    if ($resolved -ne "electron" -and $resolved -ne "native") {
        throw "unknown flavor: $resolved (expected electron or native)"
    }
    return $resolved
}

# Print the built executable of a release checkout (nothing when the release
# has no build output). electron-builder writes
# `release/win-unpacked/<product>.exe`; the product name comes from the
# release's package.json, so a pre-rename release resolves to herdr-t3.exe.
# The native flavor writes `native-dist/hoxay-windows-x64/hoxay.exe`
# (hoxay scripts/build-native.ts). An optional -Flavor restricts the lookup
# so a checkout carrying both outputs cannot pick the wrong artifact; with
# no flavor the electron output wins, matching built_app_of on POSIX.
function Get-BuiltExecutable {
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseDir,
        [string]$Flavor = ""
    )

    if ($Flavor -eq "native") {
        return Get-NativeBuiltExecutable $ReleaseDir
    }

    $unpacked = Join-Path $ReleaseDir "release\win-unpacked"
    if (Test-Path $unpacked) {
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
    }
    if ($Flavor -eq "electron") { return $null }
    return Get-NativeBuiltExecutable $ReleaseDir
}

# Print the native (GPUI) executable of a release checkout, or nothing when
# the checkout has no native build output.
function Get-NativeBuiltExecutable {
    param([Parameter(Mandatory = $true)][string]$ReleaseDir)
    $nativeDir = Join-Path $ReleaseDir "native-dist\hoxay-windows-x64"
    if (-not (Test-Path $nativeDir)) { return $null }
    $native = Get-ChildItem -Path $nativeDir -Filter "*.exe" -File |
        Select-Object -First 1
    if ($native) { return $native.FullName }
    return $null
}

# Print the process name of an executable (herdr-t3.exe -> herdr-t3).
function Get-ProcessName {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    return [System.IO.Path]::GetFileNameWithoutExtension($ExePath)
}
