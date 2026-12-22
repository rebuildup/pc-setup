# Converge this Windows machine to the adopted state committed on origin/main (ADR-0016).
#
# Thin PowerShell counterpart of scripts/converge.sh. It is not the bash script
# run through Git Bash on purpose: on Windows the machine-global mise config is a
# rendered copy (scripts/toolchain/applyGlobalMise.ps1 + windowsMiseConfig.ps1), not a
# symlink, and the bash path would create symlinks there. The steps and the rules
# are the same:
#   - consume committed adopted state only: `mise install --locked` via
#     applyGlobalMise.ps1, with MISE_LOCKED=1 so mise writes nothing into the lock;
#   - never run `mise upgrade`, `mise lock`, or resolve `latest`;
#   - dirty checkouts are reported and skipped, never reset or stashed;
#   - one run at a time (named mutex), status written to state\status.json.
#
# Runs as the current user (Scheduled Task, see installConverge.ps1). Windows
# PowerShell 5.1 compatible.
#
# Exit codes: 0 converged, 1 a step failed, 3 skipped or pending steps, 75 lock held.
[CmdletBinding()]
param(
    [string]$DeployDir = $(if ($env:PC_SETUP_DEPLOY_DIR) { $env:PC_SETUP_DEPLOY_DIR } else { Join-Path (Join-Path $env:LOCALAPPDATA 'pc-setup') 'deploy' }),
    [string]$RepoUrl = $(if ($env:PC_SETUP_REPO_URL) { $env:PC_SETUP_REPO_URL } else { 'https://github.com/rebuildup/pc-setup.git' }),
    [string]$DotfilesDir = $(if ($env:DOTFILES_DIR) { $env:DOTFILES_DIR } else { Join-Path $env:USERPROFILE '.dotfiles' }),
    # Expected origin of the dotfiles checkout. Same source as scripts/checkout/syncDotfiles.sh
    # (DOTFILES_REPO_URL, default below). The checkout is refused, and its link.ps1 is
    # never run, when its origin differs.
    [string]$DotfilesRepoUrl = $(if ($env:DOTFILES_REPO_URL) { $env:DOTFILES_REPO_URL } else { 'https://github.com/rebuildup/dotfiles.git' }),
    # Contract ref the dotfiles deployment checkout must already be on.
    # syncDotfiles.ps1 refuses any other ref instead of switching branches,
    # so during a release freeze the operator sets DOTFILES_REF to the
    # release branch rather than letting converge pull the deployment back
    # to main (rebuildup/pc-setup#537).
    [string]$DotfilesRef = $(if ($env:DOTFILES_REF) { $env:DOTFILES_REF } else { 'main' }),
    [string]$StateDir = $(if ($env:PC_SETUP_STATE_DIR) { $env:PC_SETUP_STATE_DIR } else { Join-Path (Join-Path $env:LOCALAPPDATA 'pc-setup') 'state' }),
    # WSL distro that bare `wsl` should launch. The per-distro default user is
    # owned by platforms/ubuntu-wsl/configureDistribution.sh inside the distro.
    [string]$WslDefaultDistro = $(if ($env:PC_SETUP_WSL_DEFAULT_DISTRO) { $env:PC_SETUP_WSL_DEFAULT_DISTRO } else { 'Ubuntu' })
)

$ErrorActionPreference = 'Continue'
Set-StrictMode -Version 2.0

# Windows PowerShell 5.1 inherits PowerShell 7's PSModulePath when the process
# is started from a PowerShell 7 session, and then loses its own cmdlets
# (Get-FileHash, Import-PowerShellDataFile). The machine's own module path is
# the only one that carries them.
. (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'paths\psModulePath.ps1')
Reset-WindowsPowerShellModulePath | Out-Null

$script:Steps = New-Object System.Collections.ArrayList
$script:DeployOk = $false
$script:DotfilesReady = $false
$script:RunStarted = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$script:LogDir = Join-Path $StateDir 'logs'
$script:LogFile = Join-Path $script:LogDir ('converge-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ') + '-' + $PID + '.log')
$script:ConvergeDir = Join-Path $StateDir 'converge'
$script:StatusFile = Join-Path $StateDir 'status.json'
$script:ExitCode = 0

function Get-IsoNow {
    (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

# status.json is a shareable report (ADR-0016 section 5: no tokens). Remote URLs can
# carry userinfo (https://user:token@host/...), so it is removed wherever text is
# recorded: the log file and every step detail.
function Protect-Text {
    param([string]$Text)
    return ($Text -replace '://[^/@\s]+@', '://***@')
}

function Write-Log {
    param([string]$Message)
    Add-Content -LiteralPath $script:LogFile -Value (Protect-Text $Message) -Encoding UTF8
}

function Add-Step {
    # Detail strings are authored here. Raw tool output goes to the log file.
    param([string]$Step, [string]$Status, [string]$Detail)
    $clean = Protect-Text ($Detail -replace "[`t`r`n]", ' ')
    [void]$script:Steps.Add([pscustomobject]@{ at = (Get-IsoNow); step = $Step; status = $Status; detail = $clean })
    Write-Host ('{0,-16} {1,-8} {2}' -f $Step, $Status, $clean)
}

# Runs git in a directory and returns the output and exit code. Native stderr is
# captured, not thrown, because the script runs with ErrorActionPreference=Continue.
function Invoke-Git {
    param([string]$Dir, [string[]]$GitArgs)
    # A missing git is an expected degraded state, not an exception: it must not
    # escape and skip the status report.
    if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
        Write-Log 'git not found on PATH'
        return [pscustomobject]@{ Code = 127; Output = @('git not found on PATH') }
    }
    $output = & git -C $Dir @GitArgs 2>&1
    $code = $LASTEXITCODE
    foreach ($line in @($output)) { Write-Log ([string]$line) }
    return [pscustomobject]@{ Code = $code; Output = (@($output) | ForEach-Object { [string]$_ }) }
}

function Get-GitValue {
    param([string]$Dir, [string[]]$GitArgs)
    $result = Invoke-Git -Dir $Dir -GitArgs $GitArgs
    if ($result.Code -ne 0) { return '' }
    return (($result.Output | Select-Object -First 1) -as [string]).Trim()
}

# 'clean', 'dirty', or 'unknown' (git itself failed, e.g. a corrupt repository or a
# missing git). A failed `git status` prints errors, which must never read as
# "dirty files"; callers treat unknown as an error, not as clean.
function Get-GitState {
    param([string]$Dir)
    $result = Invoke-Git -Dir $Dir -GitArgs @('status', '--porcelain')
    if ($result.Code -ne 0) { return 'unknown' }
    if (@($result.Output | Where-Object { $_ -ne '' }).Count -gt 0) { return 'dirty' }
    return 'clean'
}

# Report value for a checkout: $false when it is not a checkout, $null when unknown.
function Get-GitDirtyReport {
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath (Join-Path $Dir '.git'))) { return $false }
    switch (Get-GitState $Dir) {
        'dirty' { return $true }
        'clean' { return $false }
        default { return $null }
    }
}

function Sync-Deploy {
    # git is required for every step below; say so once instead of failing obscurely.
    if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
        Add-Step 'deploy-sync' 'error' 'git not found on PATH; deploy checkout not synced'
        return
    }
    if (-not (Test-Path -LiteralPath $DeployDir)) {
        $parent = Split-Path -Parent $DeployDir
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
        $clone = & git clone --quiet --branch main --single-branch $RepoUrl $DeployDir 2>&1
        if ($LASTEXITCODE -eq 0) {
            $script:DeployOk = $true
            Add-Step 'deploy-sync' 'ok' ('cloned main at ' + (Get-GitValue $DeployDir @('rev-parse', '--short', 'HEAD')))
        } else {
            foreach ($line in @($clone)) { Write-Log ([string]$line) }
            Add-Step 'deploy-sync' 'error' ('clone of ' + $RepoUrl + ' failed')
        }
        return
    }
    if (-not (Test-Path -LiteralPath (Join-Path $DeployDir '.git'))) {
        Add-Step 'deploy-sync' 'error' ($DeployDir + ' exists and is not a git checkout')
        return
    }
    $origin = Get-GitValue $DeployDir @('remote', 'get-url', 'origin')
    if ($origin -ne $RepoUrl) {
        Add-Step 'deploy-sync' 'error' ("origin is '" + $origin + "', expected " + $RepoUrl)
        return
    }
    $branch = Get-GitValue $DeployDir @('symbolic-ref', '--quiet', '--short', 'HEAD')
    if ($branch -ne 'main') {
        Add-Step 'deploy-sync' 'error' ("deploy checkout is on '" + $branch + "', expected main")
        return
    }
    # Refuse rather than reset or stash: local edits are someone's work.
    $deployState = Get-GitState $DeployDir
    if ($deployState -eq 'unknown') {
        Add-Step 'deploy-sync' 'error' 'git status failed in the deploy checkout; not updated and dependent steps skipped'
        return
    }
    if ($deployState -eq 'dirty') {
        Add-Step 'deploy-sync' 'skipped' 'deploy checkout has local changes; not updated and dependent steps skipped'
        return
    }
    $fetch = Invoke-Git -Dir $DeployDir -GitArgs @('fetch', '--quiet', 'origin', 'main')
    if ($fetch.Code -ne 0) {
        Add-Step 'deploy-sync' 'error' 'fetch of origin/main failed'
        return
    }
    $before = Get-GitValue $DeployDir @('rev-parse', 'HEAD')
    $merge = Invoke-Git -Dir $DeployDir -GitArgs @('merge', '--quiet', '--ff-only', 'origin/main')
    if ($merge.Code -ne 0) {
        Add-Step 'deploy-sync' 'error' 'main cannot fast-forward to origin/main'
        return
    }
    $after = Get-GitValue $DeployDir @('rev-parse', 'HEAD')
    $script:DeployOk = $true
    if ($before -eq $after) {
        Add-Step 'deploy-sync' 'ok' ('main at ' + $after.Substring(0, 12) + ', no change')
    } else {
        Add-Step 'deploy-sync' 'ok' ('main ' + $before.Substring(0, 12) + ' -> ' + $after.Substring(0, 12))
    }
}

function Get-LockHash {
    $lock = Join-Path $DeployDir '.config/mise.global.lock'
    if (-not (Test-Path -LiteralPath $lock)) { return '' }
    return (Get-FileHash -LiteralPath $lock -Algorithm SHA256).Hash
}

function Invoke-MiseApply {
    if (-not $script:DeployOk) {
        Add-Step 'mise-apply' 'skipped' 'deploy checkout not converged in this run'
        return
    }
    $apply = Join-Path (Join-Path (Join-Path $DeployDir 'scripts') 'toolchain') 'applyGlobalMise.ps1'
    $before = Get-LockHash
    # MISE_LOCKED=1 keeps mise from writing lock-time provenance into the adopted
    # lock (see ADR-0016 and the bash converge). The hash check below is a safety net.
    $env:MISE_LOCKED = '1'
    try {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $apply *>&1 | ForEach-Object { Write-Log ([string]$_) }
        $code = $LASTEXITCODE
    } finally {
        Remove-Item Env:\MISE_LOCKED -ErrorAction SilentlyContinue
    }
    $after = Get-LockHash
    if ($before -ne $after) {
        Add-Step 'adopted-lock' 'error' 'apply changed the adopted mise.global.lock in the deploy checkout; not restored automatically'
    }
    if ($code -eq 0) {
        Add-Step 'mise-apply' 'ok' 'config rendered from deploy checkout; locked install ok'
    } else {
        Add-Step 'mise-apply' 'error' ('apply-global-mise.ps1 exited ' + $code + '; see ' + $script:LogFile)
    }
}

# Converges the per-user PATH (ADR-0021): drops the legacy .cargo\bin rustup
# proxy entry and guarantees the mise shims entry. HKCU only, exact-match
# removal, backup before write — userPath.ps1 is idempotent by design.
function Invoke-UserPath {
    if (-not $script:DeployOk) {
        Add-Step 'user-path' 'skipped' 'deploy checkout not converged in this run'
        return
    }
    $userPath = Join-Path (Join-Path (Join-Path (Join-Path $DeployDir 'platforms') 'windows-11') 'paths') 'userPath.ps1'
    if (-not (Test-Path -LiteralPath $userPath)) {
        Add-Step 'user-path' 'skipped' 'no userPath.ps1 in the deploy checkout'
        return
    }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $userPath -Apply *>&1 | ForEach-Object { Write-Log ([string]$_) }
    $code = $LASTEXITCODE
    if ($code -eq 0) {
        Add-Step 'user-path' 'ok' 'User PATH converged'
    } else {
        Add-Step 'user-path' 'error' ('userPath.ps1 -Apply exited ' + $code + '; see ' + $script:LogFile)
    }
}

# Derived from current state, not from a previous run: dsh is pending when
# `npm:@deepseek-ai/dsh` is installed on this machine but the deployed
# mise.global.toml does not declare it (it exists only in an unmerged PR; ADR-0016).
# Same rule as the bash converge. Counts toward exit code 3.
function Test-DshDeclaration {
    if (-not $script:DeployOk) { return }
    if (-not (Get-Command mise -CommandType Application -ErrorAction SilentlyContinue)) { return }
    $installs = $null
    try { $installs = Get-MiseInstalls } catch { $installs = $null }
    if ($null -eq $installs) { return }
    $dshInstalled = @($installs | Where-Object { $_.tool -eq 'npm:@deepseek-ai/dsh' }).Count -gt 0
    if (-not $dshInstalled) { return }
    $declared = Join-Path $DeployDir '.config/mise.global.toml'
    $declaredText = if (Test-Path -LiteralPath $declared) { Get-Content -LiteralPath $declared -Raw } else { '' }
    if ($declaredText -notmatch 'deepseek-ai/dsh') {
        Add-Step 'dsh-declaration' 'pending' 'npm:@deepseek-ai/dsh is installed but not declared by the deployed mise.global.toml (declared only in unmerged PR #154); dsh is no longer managed by main'
    }
}

function Invoke-DotfilesSync {
    $dotfilesPresent = Test-Path -LiteralPath (Join-Path $DotfilesDir '.git')
    if ($dotfilesPresent) {
        $dotfilesState = Get-GitState $DotfilesDir
        if ($dotfilesState -eq 'unknown') {
            Add-Step 'dotfiles-sync' 'error' ('git status failed in ' + $DotfilesDir + '; sync and link skipped')
            return
        }
        if ($dotfilesState -eq 'dirty') {
            Add-Step 'dotfiles-sync' 'skipped' ($DotfilesDir + ' has local changes; sync and link skipped')
            return
        }
    }
    if (-not $script:DeployOk) {
        Add-Step 'dotfiles-sync' 'skipped' 'deploy checkout not converged in this run; sync and link skipped'
        return
    }
    if ($dotfilesPresent) {
        # link.ps1 from this checkout is executed below, so the origin is validated
        # first (same rule as scripts/checkout/syncDotfiles.sh): no fetch, no merge, no link.
        $dotfilesOrigin = Get-GitValue $DotfilesDir @('remote', 'get-url', 'origin')
        if ($dotfilesOrigin -ne $DotfilesRepoUrl) {
            Add-Step 'dotfiles-sync' 'error' ("dotfiles origin is '" + $dotfilesOrigin + "', expected " + $DotfilesRepoUrl + '; sync and link skipped')
            return
        }
        $fetch = Invoke-Git -Dir $DotfilesDir -GitArgs @('fetch', '--quiet', 'origin', $DotfilesRef)
        if ($fetch.Code -ne 0) {
            Add-Step 'dotfiles-sync' 'error' ('fetch of dotfiles origin/' + $DotfilesRef + ' failed')
            return
        }
        # The sync itself lives in scripts/checkout/syncDotfiles.ps1, the Windows
        # counterpart of scripts/checkout/syncDotfiles.sh, so the machine-global dotfiles
        # checkout converges the same way on every OS. The checkout must already
        # be on the contract ref: syncDotfiles.ps1 refuses linked worktrees,
        # dirty checkouts, and unexpected refs instead of switching branches
        # behind the operator's back (rebuildup/pc-setup#537).
        $syncScript = Join-Path (Join-Path (Join-Path $DeployDir 'scripts') 'checkout') 'syncDotfiles.ps1'
        if (-not (Test-Path -LiteralPath $syncScript)) {
            Add-Step 'dotfiles-sync' 'skipped' 'no syncDotfiles.ps1 in the deploy checkout'
            return
        }
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $syncScript `
            -DotfilesDir $DotfilesDir -RepoUrl $DotfilesRepoUrl -Ref $DotfilesRef *>&1 |
            ForEach-Object { Write-Log ([string]$_) }
        $syncCode = $LASTEXITCODE
        if ($syncCode -ne 0) {
            Add-Step 'dotfiles-sync' 'error' ('syncDotfiles.ps1 exited ' + $syncCode + '; see ' + $script:LogFile)
            return
        }
        Add-Step 'dotfiles-sync' 'ok' ('fast-forwarded ' + $DotfilesDir)
    } else {
        Add-Step 'dotfiles-sync' 'error' ($DotfilesDir + ' is not a git checkout; run bootstrap once to clone it')
        return
    }
    $link = Join-Path (Join-Path $DotfilesDir 'script') 'link.ps1'
    if (-not (Test-Path -LiteralPath $link)) {
        Add-Step 'dotfiles-link' 'error' ($link + ' is missing')
        return
    }
    # -Apply is adoption-first in link.ps1: it creates absent links and never
    # replaces an existing file or directory.
    # Output is kept so the first conflict line goes into the step detail; the full
    # text still goes to the log. Only the "conflict " lines link.ps1 writes are read.
    $linkOut = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $link -Apply *>&1 | ForEach-Object { [string]$_ })
    $linkOut | ForEach-Object { Write-Log $_ }
    if ($LASTEXITCODE -eq 0) {
        Add-Step 'dotfiles-link' 'ok' 'link.ps1 -Apply reported success'
        $script:DotfilesReady = $true
    } else {
        $conflict = @($linkOut | Where-Object { $_ -match '^conflict\s' } | Select-Object -First 1)
        $why = ''
        if ($conflict.Count -gt 0) {
            $why = '; ' + ([string]$conflict[0]).Trim()
            if ($why.Length -gt 200) { $why = $why.Substring(0, 200) }
        }
        # link.ps1 is adoption-first: it reports the files it leaves alone and
        # still succeeds, so a failure here is a real anomaly of the adapter
        # and not a temporary condition (rebuildup/pc-setup#296).
        Add-Step 'dotfiles-link' 'error' ('link.ps1 exited ' + $LASTEXITCODE + $why + '; see ' + $script:LogFile)
    }
}

function Invoke-GuardAdopt {
    # guard adoption (rebuildup/pc-setup#421, rebuildup/dotfiles#310): the
    # dotfiles-owned guard-sync.ts materializes common rule generations,
    # writes the effective guard config, and runs `guard setup`. It emits a
    # structured GUARD_SYNC_RESULT line; converge maps it without deriving
    # state from PATH presence: ok -> ok, pending/busy/unmanaged -> skipped,
    # error or missing result -> error.
    if (-not $script:DeployOk) {
        Add-Step 'guard-adopt' 'skipped' 'deploy checkout not converged in this run'
        return
    }
    # guard adoption runs against the synced dotfiles checkout, so it must
    # wait for dotfiles sync and link to converge in this run — a dirty or
    # unmerged dotfiles checkout must not feed guard-sync.ts.
    if (-not $script:DotfilesReady) {
        Add-Step 'guard-adopt' 'skipped' 'dotfiles sync/link did not converge in this run'
        return
    }
    $guardSync = Join-Path (Join-Path $DotfilesDir 'script') 'guard-sync.ts'
    if (-not (Test-Path -LiteralPath $guardSync)) {
        Add-Step 'guard-adopt' 'skipped' ('guard-sync.ts not in ' + $DotfilesDir + ' (dotfiles#310 not merged)')
        return
    }
    if (-not (Get-Command bun -ErrorAction SilentlyContinue)) {
        Add-Step 'guard-adopt' 'error' 'bun not on PATH; cannot evaluate guard adoption state'
        return
    }
    $out = @(& bun $guardSync sync *>&1 | ForEach-Object { [string]$_ })
    $out | ForEach-Object { Write-Log $_ }
    $resultLine = @($out | Where-Object { $_ -like 'GUARD_SYNC_RESULT *' } | Select-Object -Last 1)
    $status = ''
    $reason = ''
    if ($resultLine.Count -gt 0) {
        if ($resultLine[0] -match '"status":"([^"]+)"') { $status = $Matches[1] }
        if ($resultLine[0] -match '"reason":"([^"]*)"') { $reason = $Matches[1] }
    }
    switch ($status) {
        'ok' {
            Add-Step 'guard-adopt' 'ok' 'guard rules synced and hook adopted'
        }
        { $_ -in @('pending', 'busy', 'unmanaged') } {
            Add-Step 'guard-adopt' 'skipped' ("guard-sync " + $status + $(if ($reason) { ': ' + $reason } else { '' }))
        }
        default {
            Add-Step 'guard-adopt' 'error' ('guard-sync.ts sync failed or returned no result' + $(if ($reason) { ': ' + $reason } else { '' }) + '; see ' + $script:LogFile)
        }
    }
}

function Sync-Devices {
    if (-not $script:DeployOk) {
        Add-Step 'devices-sync' 'skipped' 'deploy checkout not converged in this run; devices sync skipped'
        return
    }
    $devicesScript = Join-Path (Join-Path $DotfilesDir 'script') 'devices.ts'
    if (-not (Test-Path -LiteralPath $devicesScript)) {
        Add-Step 'devices-sync' 'skipped' ($devicesScript + ' is missing')
        return
    }
    # devices is a Bun script and also needs the Infisical CLI. The converge task's
    # PATH is minimal and does not include mise shims, so the shims directory is
    # added for this call only. mise exec is not used because it resolves the whole
    # tool graph on every tick, and the mise apply step already installed the lock.
    # -First 1: a name can resolve to several applications when a second copy of
    # the tool is on PATH (mise shim + the vendor installer's bin). $bun.Source is
    # then an Object[], and `& $bun.Source` throws CommandNotFoundException. That
    # terminating error used to unwind Invoke-Main and skip both verify and the
    # status report, so the run reported success without doing either.
    $bun = Get-Command bun -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $bun) {
        Add-Step 'devices-sync' 'skipped' 'bun not found on PATH; devices sync skipped'
        return
    }
    # One scalar path, so the command position can never receive an array.
    $bunPath = [string]$bun.Source
    $previousPath = $env:PATH
    $env:PATH = (Join-Path $env:LOCALAPPDATA 'mise\shims') + ';' + $env:PATH
    # Optional machine-local Infisical Machine Identity credentials for
    # unattended runs (rebuildup/pc-setup#343). The file is never committed or
    # logged; absent file means ambient auth (user session) is used instead.
    $secretsEnvFile = if ($env:PC_SETUP_SECRETS_ENV_FILE) { $env:PC_SETUP_SECRETS_ENV_FILE } else { Join-Path $env:USERPROFILE '.config\infisical\machine-identity.env' }
    $miVars = @('INFISICAL_UNIVERSAL_AUTH_CLIENT_ID', 'INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET')
    $savedMi = @{}
    if (Test-Path -LiteralPath $secretsEnvFile) {
        foreach ($line in Get-Content -LiteralPath $secretsEnvFile) {
            if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
                $name = $Matches[1]; $value = $Matches[2].Trim().Trim('"').Trim("'")
                if ($miVars -contains $name) {
                    if (-not $savedMi.ContainsKey($name)) {
                        $savedMi[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
                    }
                    [Environment]::SetEnvironmentVariable($name, $value, 'Process')
                }
            }
        }
    }
    $code = 0
    $devicesOut = @()
    try {
        Push-Location $DotfilesDir
        try {
            $devicesOut = @(& $bunPath $devicesScript sync *>&1 | ForEach-Object { [string]$_ })
            $code = $LASTEXITCODE
        } finally {
            Pop-Location
        }
    } finally {
        $env:PATH = $previousPath
        foreach ($name in $savedMi.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedMi[$name], 'Process')
        }
    }
    $devicesOut | ForEach-Object { Write-Log $_ }
    if ($code -eq 0) {
        Add-Step 'devices-sync' 'ok' 'devices sync converged'
    }
    elseif ($code -eq 75 -or ($code -eq 1 -and (($devicesOut -join "`n") -match 'unavailable or rejected'))) {
        # The devices CLI separates the two cases: exit 75 means the other
        # machine is temporarily unreachable, exit 1 means the configuration
        # itself is wrong. A temporarily unreachable machine recovers on its
        # own, and the next tick of this converge retries it, so the run
        # completes with a pending step instead of a failure
        # (rebuildup/dotfiles#263, rebuildup/pc-setup#296). The string match is
        # a transitional fallback for devices CLI builds that predate the
        # exit-code contract; it only ever reported the transient case, and it
        # is restricted to exit code 1 so other permanent failures stay errors.
        Add-Step 'devices-sync' 'pending' ('some devices are temporarily unreachable; the next converge run retries them; see ' + $script:LogFile)
    }
    else {
        Add-Step 'devices-sync' 'error' ('devices sync exited ' + $code + '; see ' + $script:LogFile)
    }
}

function Invoke-Verify {
    if (-not $script:DeployOk) {
        Add-Step 'verify' 'skipped' 'deploy checkout not converged in this run'
        return
    }
    $verify = Join-Path (Join-Path (Join-Path $DeployDir 'platforms') 'windows-11') 'verify.ps1'
    if (-not (Test-Path -LiteralPath $verify)) {
        Add-Step 'verify' 'skipped' 'no verify.ps1 in the deploy checkout'
        return
    }
    # verify checks tools by name (node, python, ...). The Scheduled Task has no
    # mise activation, so verify runs inside `mise exec`. A missing mise is a
    # documented skip, not a failure. MISE_EXEC_AUTO_INSTALL=0: verify never installs.
    $mise = Get-Command mise -ErrorAction SilentlyContinue
    if (-not $mise) {
        Add-Step 'verify' 'skipped' 'mise not found on PATH; verify not run'
        return
    }
    $env:MISE_EXEC_AUTO_INSTALL = '0'
    try {
        & mise -C $env:USERPROFILE exec -- powershell.exe -NoProfile -ExecutionPolicy Bypass -File $verify *>&1 | ForEach-Object { Write-Log ([string]$_) }
        $code = $LASTEXITCODE
    } finally {
        Remove-Item Env:\MISE_EXEC_AUTO_INSTALL -ErrorAction SilentlyContinue
    }
    if ($code -eq 0) {
        Add-Step 'verify' 'ok' 'verify passed (inside mise exec)'
    } else {
        Add-Step 'verify' 'fail' ('verify exited ' + $code + ' under mise exec; see ' + $script:LogFile)
    }
}

# Reads a property that may be absent (Set-StrictMode 2.0 throws on missing ones).
function Get-JsonField {
    param($Object, [string]$Name)
    $prop = $Object.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

# Every installed mise version with its tool id and install path, from
# `mise ls --json`. Returns $null when mise cannot list. Tool ids come from the
# JSON keys, so install directory names are never translated back into tool ids.
function Get-MiseInstalls {
    $raw = & mise -C $env:USERPROFILE ls --json 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $raw) { return $null }
    $tools = (@($raw) -join "`n") | ConvertFrom-Json
    $installs = New-Object System.Collections.ArrayList
    foreach ($prop in $tools.PSObject.Properties) {
        foreach ($entry in @($prop.Value)) {
            $path = [string](Get-JsonField $entry 'install_path')
            if (-not $path) { continue }
            $isInstalled = Get-JsonField $entry 'installed'
            if ($null -ne $isInstalled -and -not [bool]$isInstalled) { continue }
            [void]$installs.Add([pscustomobject]@{
                tool   = $prop.Name
                path   = $path.Replace('/', '\').TrimEnd('\')
                active = [bool](Get-JsonField $entry 'active')
            })
        }
    }
    return ,$installs
}

# Stale processes: executables under the mise install tree that belong to a known
# install which is not the active version of its tool. Each executable is matched
# against the install paths longest-prefix-first. An executable under the tree that
# matches no install is unresolved. Detect only; nothing is signalled.
function Get-StaleProcesses {
    $installRoot = (Join-Path (Join-Path $env:LOCALAPPDATA 'mise') 'installs').TrimEnd('\') + '\'
    $installs = Get-MiseInstalls
    if ($null -eq $installs) { throw 'mise ls --json failed; process scan not run' }
    $activeByTool = @{}
    foreach ($i in $installs) { if ($i.active) { $activeByTool[$i.tool] = $i.path } }
    $sorted = @($installs | Sort-Object { $_.path.Length } -Descending)

    $results = New-Object System.Collections.ArrayList
    $procs = Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue
    foreach ($p in $procs) {
        $exe = ([string]$p.ExecutablePath).Replace('/', '\')
        if (-not $exe -or -not $exe.StartsWith($installRoot, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $found = $null
        foreach ($i in $sorted) {
            if ($exe.StartsWith($i.path + '\', [System.StringComparison]::OrdinalIgnoreCase)) { $found = $i; break }
        }
        if ($null -eq $found) {
            [void]$results.Add([pscustomobject]@{ kind = 'unresolved'; pid = [int]$p.ProcessId; tool = ''; binary = $exe; detail = 'no mise install matches this path' })
            continue
        }
        $current = $activeByTool[$found.tool]
        if ($null -eq $current) {
            [void]$results.Add([pscustomobject]@{ kind = 'stale'; pid = [int]$p.ProcessId; tool = $found.tool; binary = $exe; detail = ('no active version of ' + $found.tool) })
        } elseif ($found.path -ine $current) {
            [void]$results.Add([pscustomobject]@{ kind = 'stale'; pid = [int]$p.ProcessId; tool = $found.tool; binary = $exe; detail = $current })
        }
    }
    return ,$results
}

function Write-StatusReport {
    param([int]$Exit)
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    # A missing mise is an expected state (Invoke-Verify documents it as a skip). It
    # must not escape, nor leave a stale $LASTEXITCODE to be read as success.
    $outdatedCount = -1
    if (Get-Command mise -CommandType Application -ErrorAction SilentlyContinue) {
        $drift = & mise outdated 2>$null
        if ($LASTEXITCODE -eq 0) {
            $drift = @($drift | Where-Object { $_ -and $_.ToString().Trim() -ne '' })
            $outdatedCount = $drift.Count
        }
    }

    $miseConfigTarget = if ($env:MISE_GLOBAL_CONFIG_FILE) { $env:MISE_GLOBAL_CONFIG_FILE } else { Join-Path (Join-Path (Join-Path $env:USERPROFILE '.config') 'mise') 'config.toml' }
    $deployHead = Get-GitValue $DeployDir @('rev-parse', 'HEAD')
    $dotHead = Get-GitValue $DotfilesDir @('rev-parse', 'HEAD')
    $errors = New-Object System.Collections.ArrayList
    # The process scan must never block the report: a failure is recorded as an error.
    $stale = @()
    try {
        # Get-StaleProcesses returns the list wrapped (`,$results`); assign first, then
        # enumerate. @(Get-StaleProcesses) would yield one element (the list itself),
        # and `$_.kind` on it throws under Set-StrictMode.
        $staleResult = Get-StaleProcesses
        $stale = @($staleResult)
    } catch {
        [void]$errors.Add('stale-process-scan: ' + $_.Exception.Message)
    }
    foreach ($s in $script:Steps) {
        if ($s.status -in @('error', 'fail', 'pending', 'skipped')) { [void]$errors.Add($s.step + ': ' + $s.detail) }
    }
    if ($outdatedCount -lt 0) { [void]$errors.Add('mise-outdated: mise outdated failed; drift count unknown') }

    $verifyStep = $script:Steps | Where-Object { $_.step -eq 'verify' } | Select-Object -Last 1
    $verifyObj = $null
    if ($verifyStep) { $verifyObj = [pscustomobject]@{ status = $verifyStep.status; detail = $verifyStep.detail; at = $verifyStep.at } }

    $report = [pscustomobject]@{
        schema          = 1
        platform        = 'windows-11'
        generated_at    = (Get-IsoNow)
        deploy          = [pscustomobject]@{ present = (Test-Path -LiteralPath (Join-Path $DeployDir '.git')); path = $DeployDir; branch = (Get-GitValue $DeployDir @('symbolic-ref', '--quiet', '--short', 'HEAD')); head = $deployHead; dirty = (Get-GitDirtyReport $DeployDir) }
        dotfiles        = [pscustomobject]@{ present = (Test-Path -LiteralPath (Join-Path $DotfilesDir '.git')); path = $DotfilesDir; branch = (Get-GitValue $DotfilesDir @('symbolic-ref', '--quiet', '--short', 'HEAD')); head = $dotHead; dirty = (Get-GitDirtyReport $DotfilesDir) }
        # config_target: on Windows the machine-global config is a rendered COPY (not a
        # symlink into the deploy checkout as on POSIX); this is the path mise reads.
        mise            = [pscustomobject]@{ config_target = $miseConfigTarget; outdated_count = $outdatedCount }
        verify          = $verifyObj
        last_converge   = [pscustomobject]@{ started = $script:RunStarted; finished = (Get-IsoNow); exit = $Exit; log = $script:LogFile; script = $PSCommandPath }
        steps           = @($script:Steps)
        stale_processes = @($stale | Where-Object { $_.kind -eq 'stale' } | ForEach-Object { [pscustomobject]@{ pid = $_.pid; tool = $_.tool; binary = $_.binary; expected_current = $_.detail } })
        unresolved_processes = @($stale | Where-Object { $_.kind -eq 'unresolved' } | ForEach-Object { [pscustomobject]@{ pid = $_.pid; binary = $_.binary; reason = $_.detail } })
        errors          = @($errors)
    }

    $tmp = $script:StatusFile + '.tmp'
    $json = $report | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($tmp, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $script:StatusFile -Force
}

# A step boundary. Every step is called through this so one step's terminating
# error is recorded as that step's failure instead of unwinding Invoke-Main and
# skipping the remaining steps and the status report. `& $someArray` does exactly
# that (a name that resolves to several applications makes `.Source` an Object[]),
# and the run then exited 0 without running verify or writing status.json.
function Invoke-Step {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
    }
    catch {
        $detail = ''
        if ($_.Exception) { $detail = [string]$_.Exception.Message }
        if (-not $detail) { $detail = [string]$_.CategoryInfo }
        if (-not $detail) { $detail = 'step threw a terminating error with no message' }
        $detail = $detail -replace '\s+', ' '
        if ($detail.Length -gt 400) { $detail = $detail.Substring(0, 400) + '...' }
        Write-Log ('step ' + $Name + ' threw: ' + $detail)
        # The step may already have recorded an outcome before throwing; replace
        # that entry rather than reporting the same step twice.
        $last = $null
        if ($script:Steps.Count -gt 0) { $last = $script:Steps[$script:Steps.Count - 1] }
        if ($null -ne $last -and $last.step -eq $Name) {
            $last.status = 'error'
            $last.detail = $detail
            Write-Host ('{0,-16} {1,-8} {2}' -f $Name, 'error', $detail)
        }
        else {
            Add-Step $Name 'error' $detail
        }
    }
}

# wsl-default: keep the WSL distro that a bare `wsl` launch starts pinned to
# the development distro (Ubuntu). The per-distro default user is configured
# inside the distro by platforms/ubuntu-wsl/configureDistribution.sh.
function Invoke-WslDefault {
    param([string]$Distro)
    if (-not (Get-Command wsl.exe -CommandType Application -ErrorAction SilentlyContinue)) {
        Add-Step 'wsl-default' 'skipped' 'wsl.exe not found'
        return
    }
    # wsl.exe -l/-v writes UTF-16LE regardless of the console code page;
    # decode it as Unicode or the names arrive spaced-out and unmatchable.
    $savedEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::Unicode
        $names = (& wsl.exe -l -q 2>$null | Out-String)
        $verbose = (& wsl.exe -l -v 2>$null | Out-String)
    } finally {
        [Console]::OutputEncoding = $savedEncoding
    }
    if (-not $names -or $names -notmatch ('(^|\s)' + [regex]::Escape($Distro) + '(\s|$)')) {
        Add-Step 'wsl-default' 'skipped' ("distro '" + $Distro + "' is not registered")
        return
    }
    $current = $null
    foreach ($line in ($verbose -split "`r?`n")) {
        if ($line -match '^\s*\*\s+(\S+)') { $current = $Matches[1]; break }
    }
    if ($current -eq $Distro) {
        Add-Step 'wsl-default' 'ok' ('default distro is ' + $Distro)
        return
    }
    & wsl.exe --set-default $Distro | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Add-Step 'wsl-default' 'ok' ('default distro ' + $(if ($current) { $current } else { 'unknown' }) + ' -> ' + $Distro)
    } else {
        Add-Step 'wsl-default' 'error' ('wsl.exe --set-default exited ' + $LASTEXITCODE)
    }
}

# dev-hygiene: daily reclamation of stale regenerable build dirs in everyday
# dev checkouts (ADR-0034). Mirrors run_dev_hygiene in scripts/converge.sh:
# converge runs hourly, so a stamp file gates the run to roughly once per day.
# The work itself is the shared bash script in the deploy checkout, run through
# Git Bash; without bash the step is skipped, never failed.
function Invoke-DevHygiene {
    $script = Join-Path $DeployDir 'scripts\dev-hygiene.sh'
    if (-not (Test-Path -LiteralPath $script)) {
        Add-Step 'dev-hygiene' 'skipped' 'dev-hygiene.sh not in deploy checkout'
        return
    }
    $stamp = Join-Path $StateDir 'dev-hygiene.last'
    if (Test-Path -LiteralPath $stamp) {
        $lastText = Get-Content -LiteralPath $stamp -Raw -ErrorAction SilentlyContinue
        $last = 0L
        if ($lastText -and [int64]::TryParse($lastText.Trim(), [ref]$last)) {
            $elapsed = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) - $last
            if ($elapsed -lt 72000) {
                Add-Step 'dev-hygiene' 'ok' ('daily gate: last run ' + [int]($elapsed / 3600) + 'h ago')
                return
            }
        }
    }
    $bash = 'C:\Program Files\Git\bin\bash.exe'
    if (-not (Test-Path -LiteralPath $bash)) {
        Add-Step 'dev-hygiene' 'skipped' 'Git Bash not found; dev-hygiene not run'
        return
    }
    $bashPath = ($script -replace '\\', '/')
    & $bash $bashPath >> $script:LogFile 2>&1
    if ($LASTEXITCODE -eq 0) {
        [System.IO.File]::WriteAllText($stamp, [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
        Add-Step 'dev-hygiene' 'ok' ('dev-hygiene ran; detail in ' + $script:LogFile)
    } else {
        Add-Step 'dev-hygiene' 'error' ('dev-hygiene exited ' + $LASTEXITCODE + '; see ' + $script:LogFile)
    }
}

# hoxay-plugin-set: converge the pinned hoxay-plugins contract on this host
# (rebuildup/pc-setup#511). Periodic owner of plugin convergence, independent
# of the hoxay GUI lifecycle — install.ps1 still calls pluginSet.ps1
# best-effort, but a machine that never updates the app still converges on
# the regular tick. pluginSet.ps1 is local-only; enabled SSH machines
# registered in the local herdr registry are converged from the POSIX
# lifecycle (pluginSet.sh --all). Missing herdr/bun prerequisites record a
# skip, never a silent pass.
function Invoke-HoxayPluginSet {
    if (-not $script:DeployOk) {
        Add-Step 'hoxay-plugin-set' 'skipped' 'deploy checkout not converged in this run'
        return
    }
    $pluginSet = Join-Path (Join-Path (Join-Path $DeployDir 'hoxay') 'runtime') 'pluginSet.ps1'
    if (-not (Test-Path -LiteralPath $pluginSet)) {
        Add-Step 'hoxay-plugin-set' 'skipped' 'pluginSet.ps1 not in deploy checkout'
        return
    }
    # pluginSet.ps1 needs herdr and bun; the Scheduled Task PATH has no mise
    # shims, so the shims directory is added for this call only (same pattern
    # as Sync-Devices).
    $previousPath = $env:PATH
    $env:PATH = (Join-Path $env:LOCALAPPDATA 'mise\shims') + ';' + $env:PATH
    $out = @()
    $code = 0
    try {
        $out = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $pluginSet *>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    } finally {
        $env:PATH = $previousPath
    }
    $out | ForEach-Object { Write-Log $_ }
    if ($code -eq 0) {
        Add-Step 'hoxay-plugin-set' 'ok' 'plugin set converged on local herdr'
    } elseif (($out -join "`n") -match 'not found on PATH') {
        Add-Step 'hoxay-plugin-set' 'skipped' 'herdr or bun not on PATH; no managed herdr plugins on this host'
    } else {
        Add-Step 'hoxay-plugin-set' 'error' ('plugin converge exited ' + $code + '; see ' + $script:LogFile)
    }
}

function Invoke-Main {
    New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
    New-Item -ItemType Directory -Force -Path $script:ConvergeDir | Out-Null
    Set-Content -LiteralPath $script:LogFile -Value ('converge started ' + $script:RunStarted) -Encoding UTF8

    Invoke-Step 'deploy-sync' { Sync-Deploy }
    Invoke-Step 'wsl-default' { Invoke-WslDefault -Distro $WslDefaultDistro }
    Invoke-Step 'mise-apply' { Invoke-MiseApply }
    Invoke-Step 'user-path' { Invoke-UserPath }
    Invoke-Step 'dsh-declaration' { Test-DshDeclaration }
    Invoke-Step 'dotfiles-sync' { Invoke-DotfilesSync }
    Invoke-Step 'guard-adopt' { Invoke-GuardAdopt }
    Invoke-Step 'devices-sync' { Sync-Devices }
    Invoke-Step 'hoxay-plugin-set' { Invoke-HoxayPluginSet }
    Invoke-Step 'verify' { Invoke-Verify }
    Invoke-Step 'dev-hygiene' { Invoke-DevHygiene }

    $hasError = @($script:Steps | Where-Object { $_.status -in @('error', 'fail') }).Count -gt 0
    $hasSkip = @($script:Steps | Where-Object { $_.status -in @('skipped', 'pending') }).Count -gt 0
    if ($hasError) { $script:ExitCode = 1 } elseif ($hasSkip) { $script:ExitCode = 3 } else { $script:ExitCode = 0 }
}

# Dot-sourcing (contract tests) loads the functions without acquiring the
# mutex or running the converge.
if ($MyInvocation.InvocationName -ne '.') {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\pc-setup-converge')
    $owned = $false
    try {
        $owned = $mutex.WaitOne(0)
        if (-not $owned) {
            Write-Host 'another converge run holds the lock'
            $script:ExitCode = 75
        } else {
            # Each guard is separate: a failing Invoke-Main must not skip the status
            # report, and a failing status report must not leave exit code 0.
            try {
                Invoke-Main
            }
            catch {
                $script:ExitCode = 1
                Write-Host ('converge failed before finishing its steps: ' + $_.Exception.Message)
            }
            try {
                Write-StatusReport -Exit $script:ExitCode
            }
            catch {
                $script:ExitCode = 1
                Write-Host ('failed to write ' + $script:StatusFile + ': ' + $_.Exception.Message)
            }
        }
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
    exit $script:ExitCode
}
