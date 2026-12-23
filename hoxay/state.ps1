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

# Product flavor: electron (web fallback, the Windows canonical path per
# hoxay ADR-0040 §4 / #744), native (GPUI shell) or cpui (the CPUI backend,
# rebuildup/hoxay#1007, rebuildup/pc-setup#394). Resolution order mirrors
# install.sh: explicit request, HOXAY_FLAVOR env, the recorded
# $STATE_DIR/flavor, then the fallback. Unlike macOS there is no fresh-
# install native default on Windows — the GPUI Windows leg is unverified
# (hoxay#744) and Electron stays canonical until it lands.
function Resolve-HoxayFlavor {
    param(
        [string]$Requested = "",
        [string]$Fallback = "electron"
    )
    $flavor = $Requested
    if (-not $flavor) { $flavor = $env:HOXAY_FLAVOR }
    if (-not $flavor) {
        $flavorFile = Join-Path (Resolve-HoxayStateDir) "flavor"
        if (Test-Path $flavorFile) { $flavor = (Get-Content $flavorFile -Raw).Trim() }
    }
    if (-not $flavor) { $flavor = $Fallback }
    if ($flavor -notin @("electron", "native", "cpui")) {
        throw "unknown hoxay flavor: $flavor (expected electron, native or cpui)"
    }
    return $flavor
}

# Print the built executable of a release checkout (nothing when the release
# has no build output). electron-builder writes
# `release/win-unpacked/<product>.exe`; the product name comes from the
# release's package.json, so a pre-rename release resolves to herdr-t3.exe.
# Native flavors write `native-dist.noindex/<bundle>/`: `hoxay-windows-x64`
# (GPUI) ships `hoxay.exe`, `hoxay-cpui-windows-x64` (CPUI) ships
# `hoxay-cpui.exe` which install.ps1 normalizes to the product name
# `hoxay.exe` (rebuildup/hoxay#1117).
function Get-BuiltExecutable {
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseDir,
        [string]$Flavor = "electron"
    )

    if ($Flavor -eq "native" -or $Flavor -eq "cpui") {
        $bundle = if ($Flavor -eq "cpui") { "hoxay-cpui-windows-x64" } else { "hoxay-windows-x64" }
        $dist = Join-Path $ReleaseDir "native-dist.noindex\$bundle"
        if (-not (Test-Path $dist)) { return $null }
        # Prefer the normalized product exe; fall back to the raw cargo
        # output name so an unnormalized tree still resolves.
        foreach ($name in @("hoxay.exe", "hoxay-cpui.exe", "herdr-ui.exe")) {
            $candidate = Join-Path $dist $name
            if (Test-Path $candidate) { return $candidate }
        }
        $fallback = Get-ChildItem -Path $dist -Filter "*.exe" -File |
            Select-Object -First 1
        if ($fallback) { return $fallback.FullName }
        return $null
    }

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

function Get-HoxayProcess {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    $path = Convert-Path -LiteralPath $ExePath -ErrorAction SilentlyContinue
    if (-not $path) { return }

    $name = [IO.Path]::GetFileNameWithoutExtension($path)
    Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object {
        [string]::Equals($_.Path, $path, [StringComparison]::OrdinalIgnoreCase)
    }
}

# Print the flavor a built executable belongs to based on its location
# (empty when the path matches no known layout).
function Get-HoxayExeFlavor {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    if ($ExePath -match 'native-dist\.noindex\\hoxay-cpui-windows-x64\\') { return "cpui" }
    if ($ExePath -match 'native-dist\.noindex\\hoxay-windows-x64\\') { return "native" }
    if ($ExePath -match 'release\\win-unpacked\\') { return "electron" }
    return ""
}

# Print the commit a managed exe reports via `<exe> --version` (JSON
# "commit" field); nothing when the exe does not report one or cannot
# be launched. This probes the on-disk binary — a launch-adapter
# substitute for the running process's own build identity — so callers
# must also require a live verified pid on that exe path
# (rebuildup/pc-setup#584 audit; mirrors managed_running_commit in the
# POSIX lifecycle).
function Get-HoxayExeCommit {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) { return $null }
    $out = ""
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { $out = (& $ExePath --version 2>$null | Out-String) } finally { $ErrorActionPreference = $prevEap }
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
    if ($out -match '"commit"\s*:\s*"([0-9a-fA-F]{40})"') { return $Matches[1].ToLower() }
    return $null
}

# Managed hoxay process names: the current product exe plus the pre-rename
# and CPUI build output names (rebuildup/hoxay#1606).
$HoxayManagedProcessNames = @("hoxay", "herdr-t3", "hoxay-cpui")

# Print the managed hoxay processes still running (empty when none).
function Get-HoxayManagedProcesses {
    return @(Get-Process -Name $HoxayManagedProcessNames -ErrorAction SilentlyContinue)
}

# Print the managed hoxay processes whose executable lives under this
# state dir's releases root. A same-named process outside the managed
# root — another HOXAY_STATE_DIR fixture, a dev build — is a different
# install and must never be signalled by lifecycle operations
# (rebuildup/pc-setup#584).
function Get-HoxayProcessesInStateDir {
    param([Parameter(Mandatory = $true)][string]$StateDir)
    $sep = [IO.Path]::DirectorySeparatorChar
    $alt = [IO.Path]::AltDirectorySeparatorChar
    $root = (Join-Path $StateDir "releases").TrimEnd($sep, $alt) + $sep
    return @(Get-HoxayManagedProcesses | Where-Object {
        $exe = Get-HoxayProcessPath $_
        $exe -and $exe.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)
    })
}

# Print the executable path of a process (empty when unreadable).
function Get-HoxayProcessPath {
    param($Process)
    try { return $Process.Path } catch { return $null }
}

# Print the process creation identity — executable path plus start time
# — or nothing when either cannot be read. PID+path alone cannot
# distinguish a recycled PID running the same executable; the start
# time separates generations (rebuildup/pc-setup#584 re-audit).
function Get-HoxayProcessIdentity {
    param($Process)
    $path = Get-HoxayProcessPath $Process
    if (-not $path) { return $null }
    $started = $null
    try { $started = $Process.StartTime } catch { return $null }
    if (-not $started) { return $null }
    return [pscustomobject]@{ Path = $path; StartedTicks = $started.Ticks }
}

# Stop the given hoxay processes: graceful close first, force after the
# grace window. Callers decide WHICH processes may be stopped — the
# staged-update contract (rebuildup/hoxay#1606) never kills the user's
# running app without explicit consent.
#
# Identity is the (pid, exe-path, start-time) triple captured by the
# caller. Every signal re-resolves the pid AND re-verifies the full
# identity immediately before acting: a recycled PID — even one running
# the same executable — is a different generation and is never
# signalled. Each check is tri-state: 'alive' (identity confirmed),
# 'replaced'/'exited' (the original is gone), or 'unknown' (a process
# exists at the pid but its identity cannot be confirmed). 'unknown' is
# always a survivor — an unreadable identity is never treated as a
# successful stop (rebuildup/pc-setup#584 re-audit).
function Stop-HoxayProcesses {
    param([array]$Processes)
    $expected = @{}
    foreach ($p in @($Processes)) {
        $id = Get-HoxayProcessIdentity $p
        if ($id) { $expected[$p.Id] = $id }
    }
    $verify = {
        param($proc)
        $live = @(Get-Process -Id $proc.Id -ErrorAction SilentlyContinue) | Select-Object -First 1
        if (-not $live) { return @{ State = "exited" } }
        $liveId = Get-HoxayProcessIdentity $live
        $exp = $expected[$proc.Id]
        if (-not $liveId -or -not $exp) { return @{ State = "unknown"; Process = $live } }
        if ($liveId.Path -ne $exp.Path -or $liveId.StartedTicks -ne $exp.StartedTicks) {
            return @{ State = "replaced" }
        }
        return @{ State = "alive"; Process = $live }
    }
    $targets = @()
    $survivors = @()
    foreach ($p in @($Processes)) {
        $s = & $verify $p
        if ($s.State -eq "alive") { $targets += $s.Process }
        elseif ($s.State -eq "unknown") { $survivors += $p }
    }
    if ($targets.Count -eq 0) { return $survivors }
    foreach ($p in $targets) {
        Write-Host "[hoxay] stopping running $($p.ProcessName) (pid $($p.Id))"
        $s = & $verify $p
        if ($s.State -eq "alive") { try { $s.Process.CloseMainWindow() | Out-Null } catch { } }
    }
    $pending = @($targets)
    for ($i = 0; $i -lt 25 -and $pending.Count -gt 0; $i++) {
        $next = @()
        foreach ($p in $pending) {
            $s = & $verify $p
            if ($s.State -eq "alive") { $next += $p }
            elseif ($s.State -eq "unknown") { $survivors += $p }
        }
        $pending = @($next)
        if ($pending.Count -gt 0) { Start-Sleep -Milliseconds 200 }
    }
    foreach ($p in $pending) {
        $s = & $verify $p
        if ($s.State -eq "alive") {
            Write-Host "[hoxay] force stopping $($p.ProcessName) (pid $($p.Id))"
            Stop-Process -Id $s.Process.Id -Force -ErrorAction SilentlyContinue
        }
    }
    Start-Sleep -Seconds 1
    foreach ($p in $pending) {
        $s = & $verify $p
        if ($s.State -eq "alive" -or $s.State -eq "unknown") { $survivors += $p }
    }
    return $survivors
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
