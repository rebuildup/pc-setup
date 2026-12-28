[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$SourceConfig = Join-Path $RepoRoot '.mise.global.toml'
$SourceLock = if ($env:PC_SETUP_MISE_SOURCE_LOCK_FILE) {
    $env:PC_SETUP_MISE_SOURCE_LOCK_FILE
}
else {
    Join-Path $RepoRoot 'mise.global.lock'
}
$TargetConfig = if ($env:MISE_GLOBAL_CONFIG_FILE) {
    $env:MISE_GLOBAL_CONFIG_FILE
}
else {
    Join-Path $HOME '.config\mise\config.toml'
}
$TargetLock = if ($env:MISE_GLOBAL_LOCK_FILE) {
    $env:MISE_GLOBAL_LOCK_FILE
}
else {
    # mise names a lockfile after the config file it belongs to:
    # `mise.<env>.toml` becomes `mise.<env>.lock`, and everything else,
    # including the default `config.toml`, becomes `mise.lock`.
    # `<config>.lock` is never read, so linking there would leave `--locked`
    # without a lockfile once the update train publishes mise.global.lock.
    $targetConfigName = Split-Path -Leaf $TargetConfig
    $lockName = if ($targetConfigName -like 'mise.*.toml') {
        [System.IO.Path]::ChangeExtension($targetConfigName, '.lock')
    }
    elseif ($targetConfigName -like '*.local.toml') {
        'mise.local.lock'
    }
    else {
        'mise.lock'
    }
    Join-Path (Split-Path -Parent $TargetConfig) $lockName
}
$ManagedMarker = '# Managed by rebuildup/pc-setup.'

if (-not (Test-Path -LiteralPath $SourceConfig)) {
    throw "missing global mise source: $SourceConfig"
}

$targetDir = Split-Path -Parent $TargetConfig
New-Item -ItemType Directory -Path $targetDir -Force | Out-Null

# The protection rules for the config target live in mise-config-target.ps1 so
# they can be exercised directly (scripts/toolchain/testMiseConfigTarget.ps1).
. (Join-Path $PSScriptRoot 'miseConfigTarget.ps1')

# A config that already holds content is only overwritten when this repository
# wrote it (the managed marker). A zero-length file holds no user content at
# all: it is the residue of an interrupted write, and refusing to touch it
# would leave the machine without any machine-global config and without a way
# to get one back, because every later run would refuse as well (issue #281).
Assert-MiseConfigOverwritable -Path $TargetConfig -ManagedMarker $ManagedMarker | Out-Null

# Windows-only rewrites of the shared machine-global config live in
# scripts/toolchain/windowsMiseConfig.ps1 so CI can exercise them directly.
. (Join-Path $PSScriptRoot 'windowsMiseConfig.ps1')

# aube reads user settings from here; the path resolution lives in
# windowsMiseConfig.ps1 so the apply and the verify always address the same
# file. The file is not owned by this repository: only the top-level
# `nodeLinker` key is enforced, and every other setting is preserved.
$AubeConfig = Get-AubeConfigPath
$AubeConfigDir = Split-Path -Parent $AubeConfig

$existingSource = Get-Command src -ErrorAction SilentlyContinue
if ($existingSource) {
    $miseData = if ($env:MISE_DATA_DIR) { $env:MISE_DATA_DIR } else { Join-Path $env:LOCALAPPDATA 'mise' }
    $shim = [IO.Path]::GetFullPath((Join-Path $miseData 'shims/src.exe'))
    $managedSource = & mise -C $HOME which src 2>$null
    if ($existingSource.CommandType -ne 'Application' -or $LASTEXITCODE -ne 0 -or $managedSource -notmatch '[\\/]installs[\\/]http-src[\\/]' -or
        ([IO.Path]::GetFullPath($existingSource.Source) -notin @([IO.Path]::GetFullPath($managedSource), $shim))) {
        throw "src already exists outside managed Source, preserving $($existingSource.Source)"
    }
}
$targetContent = ConvertTo-WindowsMiseConfig -Text ([System.IO.File]::ReadAllText($SourceConfig))

# The managed marker only proves who wrote the file first. Local edits made
# after that (a tool pinned to another backend, an extra package) would be lost
# by the overwrite below, so keep a timestamped copy whenever content changes.
if (Test-Path -LiteralPath $TargetConfig) {
    $existingContent = [System.IO.File]::ReadAllText($TargetConfig)
    if ($existingContent -ne $targetContent) {
        $backup = "$TargetConfig.pc-setup-backup-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item -LiteralPath $TargetConfig -Destination $backup -Force
        Write-Host "backup  $backup"
    }
}

# Write atomically. WriteAllText truncates before it writes, so an interrupted
# run (scheduled task killed, machine suspended, power loss) leaves a
# zero-length machine-global config behind. Every mise shim then fails with
# "No version is set for shim: ..." and the marker guard above refuses to
# repair the file, which is how this machine ended up without any
# machine-global config at all (issue #281). Writing a sibling file first and
# replacing the target as a whole leaves the target either the old content or
# the new content, never a partial write.
Write-MiseConfigAtomic -Path $TargetConfig -Content $targetContent
Write-Host "synced  $TargetConfig <- $SourceConfig"

# mise installs `npm:` tools with its embedded aube, whose isolated linker
# creates junctions under node_modules. Windows RedirectionGuard refuses to
# traverse user-created junctions, so a tool installs successfully and then
# fails to resolve its optional dependency at startup (devin's
# devin-win32-x64, dsh's dsh-app-boot). The hoisted linker writes real
# directories and keeps aube's supply-chain checks active. Render this before
# the install below so the first install already uses it.
$existingAube = if (Test-Path -LiteralPath $AubeConfig) {
    [System.IO.File]::ReadAllText($AubeConfig)
}
else {
    ''
}
$aubeContent = Set-WindowsAubeNodeLinker -Text $existingAube
$aubeLinkerChanged = $false
if ($aubeContent -ne $existingAube) {
    New-Item -ItemType Directory -Path $AubeConfigDir -Force | Out-Null
    Write-MiseConfigAtomic -Path $AubeConfig -Content $aubeContent
    Write-Host "synced  $AubeConfig"
    $aubeLinkerChanged = $true
}

# The backup files above are kept per content change, which made the config
# directory grow without bound (26 files in one month on the audited machine).
# Keep the most recent ones and drop the rest, so the residue does not
# accumulate again (issue #281).
foreach ($pruned in (Remove-StaleMiseConfigBackups -Path $TargetConfig -Keep 5)) {
    Write-Host "pruned  $pruned"
}

if (Test-Path -LiteralPath $SourceLock) {
    # Copy atomically for the same reason the config is written atomically: a
    # truncated lock breaks `mise install --locked` for every tool it covers.
    Copy-MiseFileAtomic -Source $SourceLock -Destination $TargetLock
    Write-Host "synced  $TargetLock <- $SourceLock"

    # The lock references its dependency sidecars by a path relative to the
    # lock file (`aube = { path = ".mise/locks/mise.global/<tool>/<version>" }`).
    # On POSIX the lock is a symlink into the repository, so mise resolves those
    # paths against the repository root and finds them. Windows copies the lock
    # instead, so mise resolves them against the copy's directory and every
    # locked install fails with "dependency sidecar ... path not found". Copy
    # the sidecar tree next to the lock to keep both platforms equivalent.
    $SourceSidecars = Join-Path $RepoRoot '.mise'
    $TargetSidecars = Join-Path (Split-Path -Parent $TargetLock) '.mise'
    if (Test-Path -LiteralPath $SourceSidecars) {
        if (Test-Path -LiteralPath $TargetSidecars) {
            Remove-Item -LiteralPath $TargetSidecars -Recurse -Force
        }
        Copy-Item -LiteralPath $SourceSidecars -Destination $TargetSidecars -Recurse -Force
        Write-Host "synced  $TargetSidecars <- $SourceSidecars"
    }
}
elseif (Test-Path -LiteralPath $TargetLock) {
    Remove-Item -LiteralPath $TargetLock -Force
}

# A plain `mise install` resolves every rolling selector (`latest`, `stable`)
# again and rewrites the lock it installs from. The GitHub-token bootstrap
# below and the main install both run `mise install`, so without this every
# apply would replace the committed lock with a freshly re-locked one before
# `--locked` is ever consulted, and the machine would end up installing a
# different tool set from the one this repository pins. MISE_LOCKED=1 makes
# mise treat the lock as read-only for the rest of the run; converge.ps1 sets
# it for the same reason. Only applied when a lock was actually synced, because
# a machine with no committed lock has to be allowed to create one.
$previousMiseLocked = $env:MISE_LOCKED
if (Test-Path -LiteralPath $TargetLock) {
    $env:MISE_LOCKED = '1'
}

function Prepare-MiseGitHubAuth {
    if ($env:MISE_GITHUB_TOKEN -or $env:GITHUB_API_TOKEN -or $env:GITHUB_TOKEN) {
        Write-Host 'ok      mise GitHub authentication provided by environment'
        return
    }

    Push-Location $HOME
    # Windows PowerShell 5.1 turns a native command's stderr into a
    # terminating NativeCommandError while $ErrorActionPreference is 'Stop'.
    # mise reports its progress on stderr, so every native call below has to
    # run with the preference relaxed and is judged by its exit code instead.
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # `mise install gh` here is only a bootstrap step for the token lookup.
        # It must not re-lock: a plain `mise install` resolves every `latest`
        # again and rewrites the machine-global lock with all-platform entries,
        # so the `--locked` install below would then resolve from the rewritten
        # file instead of the committed one. MISE_LOCKED=1 makes this run, and
        # the install below, consume the committed lock unchanged.
        & mise install gh
        if ($LASTEXITCODE -ne 0) {
            throw "failed to install gh before GitHub-backed mise tools (exit $LASTEXITCODE)"
        }

        & mise exec gh -- gh auth status --hostname github.com *> $null
        if ($LASTEXITCODE -ne 0) {
            Write-Host 'GitHub authentication is required before GitHub-backed tool installation.'
            & mise exec gh -- gh auth login --hostname github.com --git-protocol https --web
            if ($LASTEXITCODE -ne 0) {
                throw "GitHub authentication failed (exit $LASTEXITCODE)"
            }
        }

        $token = (& mise exec gh -- gh auth token --hostname github.com)
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
            throw 'gh authentication succeeded but no GitHub token could be resolved for mise.'
        }

        $env:MISE_GITHUB_TOKEN = $token.Trim()
        Remove-Variable token
        Write-Host 'ok      mise GitHub authentication prepared from gh'
    }
    finally {
        $ErrorActionPreference = $previousPreference
        Pop-Location
    }
}

Prepare-MiseGitHubAuth

Push-Location $HOME
$previousPreference = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $installArgs = @('install')
    if (Test-Path -LiteralPath $TargetLock) {
        $installArgs += '--locked'
        Write-Host 'ok      using committed mise global lock'
    }

    & mise @installArgs
    $installExitCode = $LASTEXITCODE
}
finally {
    $ErrorActionPreference = $previousPreference
    Pop-Location
}

if ($installExitCode -ne 0) {
    exit $installExitCode
}

# A linker change only reaches an already-installed tool through a reinstall.
# `mise install` reports a present npm: tool as installed and never re-links
# it, so the broken isolated layout survives the config change and the tool
# keeps failing at run time (`devin --version` -> "the devin-win32-x64
# package is not installed"). Reinstall the declared npm: tools so the machine
# this script converges is the machine that runs (ADR-0025).
if ($aubeLinkerChanged) {
    # The home directory, not the caller's: a project directory carries its
    # own mise config, and the tool that resolves there is the project's one,
    # not the machine-global one this script manages.
    Push-Location $HOME
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        foreach ($npmKey in (Get-MiseNpmToolKeys -Path $SourceConfig)) {
            # Only a tool that is already installed needs the repair; a tool the
            # install above has just created is already linked with the hoisted
            # linker.
            $installedPath = (& mise where $npmKey 2>$null)
            if ($LASTEXITCODE -ne 0 -or -not $installedPath) { continue }

            $reinstallArgs = @('install')
            if (Test-Path -LiteralPath $TargetLock) { $reinstallArgs += '--locked' }
            $reinstallArgs += @('--force', $npmKey)

            & mise @reinstallArgs
            $reinstallExitCode = $LASTEXITCODE
            if ($reinstallExitCode -ne 0) {
                throw "failed to reinstall $npmKey with the hoisted aube linker (exit $reinstallExitCode)"
            }
            Write-Host "reinstalled  $npmKey with the hoisted aube linker"
        }
    }
    finally {
        $ErrorActionPreference = $previousPreference
        Pop-Location
    }
}

if (Test-Path -LiteralPath $TargetLock) {
    & mise -C $HOME exec -- node (Join-Path $PSScriptRoot 'forge/sourceCli.mjs')
    if ($LASTEXITCODE -ne 0) { throw 'Source signature or installation failed' }
    & mise -C $HOME reshim
    if ($LASTEXITCODE -ne 0) { throw 'Source reshim failed' }
} else {
    Write-Warning 'Source requires the committed global lock, skipping launcher setup'
}
Write-Host 'Machine-global mise tools are installed.'
Write-Host 'Native Windows dotfiles linking is applied by platforms/windows-11/converge.ps1 via dotfiles script/link.ps1.'

# Restore the caller's MISE_LOCKED only on a successful run; on failure the
# script exits above and the process ends, so nothing leaks into the caller.
if ($null -eq $previousMiseLocked) {
    Remove-Item Env:\MISE_LOCKED -ErrorAction SilentlyContinue
}
else {
    $env:MISE_LOCKED = $previousMiseLocked
}
