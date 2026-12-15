# Converge the machine-global dotfiles checkout onto the target ref.
#
# Windows counterpart of scripts/checkout/syncDotfiles.sh. The two have to behave the
# same way, because the same checkout is the machine-global dotfiles state on
# every OS:
#
#   * the checkout is cloned into ~/.dotfiles when it does not exist yet;
#   * a path that exists but is not a git checkout is never overwritten;
#   * a linked git worktree is refused — it is ticket development, never the
#     deployment checkout (rebuildup/dotfiles#375, rebuildup/pc-setup#537);
#   * an unexpected origin is refused;
#   * a checkout with local changes is refused, never reset or stashed;
#   * the checkout must already be on the contract ref — converge verifies
#     rather than switches, so it can never pull a release-candidate
#     deployment back onto main behind the operator's back.
#
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param(
    [string]$DotfilesDir = $(if ($env:DOTFILES_DIR) { $env:DOTFILES_DIR } else { Join-Path $HOME '.dotfiles' }),
    [string]$RepoUrl = $(if ($env:DOTFILES_REPO_URL) { $env:DOTFILES_REPO_URL } else { 'https://github.com/rebuildup/dotfiles.git' }),
    [string]$Ref = $(if ($env:DOTFILES_REF) { $env:DOTFILES_REF } else { 'main' })
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Stop-WithError {
    param([Parameter(Mandatory)][string]$Message)
    [Console]::Error.WriteLine($Message)
    exit 1
}

function Invoke-Git {
    param(
        [Parameter(Mandatory)][string]$Dir,
        [Parameter(Mandatory)][string[]]$GitArgs
    )
    $output = & git -C $Dir @GitArgs 2>&1
    $code = $LASTEXITCODE
    foreach ($line in @($output)) { Write-Host ([string]$line) }
    return $code
}

# Same test as the dotfiles deployment entries (link.ps1 Test-LinkedWorktree,
# managed_in_linked_worktree): git-dir differing from git-common-dir marks a
# linked worktree.
function Test-LinkedWorktree {
    param([Parameter(Mandatory)][string]$Dir)
    $gd = @(& git -C $Dir rev-parse --git-dir 2>$null)
    $cd = @(& git -C $Dir rev-parse --git-common-dir 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $gd -or -not $cd) { return $false }
    $resolve = {
        param($p)
        if (-not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path $Dir $p }
        [System.IO.Path]::GetFullPath($p)
    }
    $gdPath = & $resolve $gd[0]
    $cdPath = & $resolve $cd[0]
    return (-not $gdPath.Equals($cdPath, [System.StringComparison]::OrdinalIgnoreCase))
}

if (-not (Test-Path -LiteralPath $DotfilesDir)) {
    Write-Host "cloning dotfiles ($Ref) -> $DotfilesDir"
    $parent = Split-Path -Parent $DotfilesDir
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    & git clone --branch $Ref --single-branch $RepoUrl $DotfilesDir
    if ($LASTEXITCODE -ne 0) { Stop-WithError "dotfiles clone failed with exit code $LASTEXITCODE" }
    exit 0
}

if (-not (Test-Path -LiteralPath (Join-Path $DotfilesDir '.git'))) {
    Stop-WithError "refusing to overwrite non-git dotfiles path: $DotfilesDir"
}

# Preflight (rebuildup/dotfiles#375, rebuildup/pc-setup#537): a linked git
# worktree belongs to ticket development and must never be synchronized as
# the machine-global deployment checkout.
if (Test-LinkedWorktree -Dir $DotfilesDir) {
    Stop-WithError "refusing to sync a linked git worktree as the deployment checkout: $DotfilesDir"
}

$currentOrigin = (& git -C $DotfilesDir remote get-url origin 2>$null)
if ($LASTEXITCODE -ne 0 -or $currentOrigin -ne $RepoUrl) {
    Stop-WithError "existing dotfiles checkout has unexpected origin: $currentOrigin"
}

$status = (& git -C $DotfilesDir status --porcelain 2>$null)
if ($LASTEXITCODE -ne 0) {
    Stop-WithError "git status failed in $DotfilesDir"
}
if (@($status | Where-Object { $_ -ne '' }).Count -gt 0) {
    Write-Host "existing dotfiles checkout has local changes; refusing automatic update: $DotfilesDir"
    & git -C $DotfilesDir status --short
    exit 1
}

# The deployment checkout must already be on the contract ref. Converge
# verifies rather than switches: silently moving the checkout onto another
# branch is what let an hourly converge pull a release-candidate deployment
# back to main (rebuildup/dotfiles#375). A checkout on an unexpected ref is
# recorded as an error and left for a human/agent decision.
$currentRefLines = @(& git -C $DotfilesDir symbolic-ref --quiet --short HEAD 2>$null)
$currentRef = if ($LASTEXITCODE -eq 0 -and $currentRefLines.Count -gt 0) { [string]$currentRefLines[0] } else { $null }
$refMatches = ($null -ne $currentRef -and $currentRef -eq $Ref)
if (-not $refMatches) {
    $shown = if ($currentRef) { $currentRef } else { 'detached HEAD' }
    Stop-WithError "existing dotfiles checkout is on $shown, expected $Ref; refusing to switch branches automatically"
}

Write-Host "updating existing dotfiles checkout to $Ref"

$remoteTrackingRef = "refs/remotes/origin/$Ref"
$fetchRefSpec = "+refs/heads/${Ref}:$remoteTrackingRef"
$configuredFetchSpecs = @(& git -C $DotfilesDir config --get-all remote.origin.fetch)
if ($configuredFetchSpecs -notcontains $fetchRefSpec) {
    & git -C $DotfilesDir config --add remote.origin.fetch $fetchRefSpec
    if ($LASTEXITCODE -ne 0) { Stop-WithError "git remote fetch configuration failed with exit code $LASTEXITCODE" }
}

& git -C $DotfilesDir fetch origin $fetchRefSpec
if ($LASTEXITCODE -ne 0) { Stop-WithError "git fetch failed with exit code $LASTEXITCODE" }

# Checkout-scoped update lock (rebuildup/pc-setup#545, dotfiles#360):
# <gitdir>/dotfiles-update.lock serializes the checkout-MUTATING section
# against dotfiles' snippet-sync manifest transactions, which hold the
# same lock for their whole read->commit section. Directory creation is
# the atomic primitive and the owner pid gives same-host liveness: a
# live owner's lock is waited on then refused, a dead owner's lock is
# reclaimed move-aside. This is a cooperative contract between the two
# regular writers; it does not block arbitrary non-cooperative writers
# (dotfiles detects those with a pre-commit consistency check instead).
$script:CheckoutLockDir = $null

function Get-CheckoutLockOwner {
    param([Parameter(Mandatory)][string]$LockDir)
    $pidFile = Join-Path $LockDir 'pid'
    if (-not (Test-Path -LiteralPath $pidFile)) { return $null }
    $raw = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction SilentlyContinue)
    if ($null -eq $raw) { return $null }
    $trimmed = $raw.Trim()
    $parsed = 0
    if ([int]::TryParse($trimmed, [ref]$parsed)) { return $parsed }
    return $null
}

function Test-PidAlive {
    param([Parameter(Mandatory)][int]$OwnerPid)
    return ($null -ne (Get-Process -Id $OwnerPid -ErrorAction SilentlyContinue))
}

function Remove-CheckoutLockDir {
    param([Parameter(Mandatory)][string]$LockDir)
    # Move aside first so a concurrently re-acquired lock is never
    # deleted; only a directory holding nothing but the contract's pid
    # file is removed — foreign content is preserved in place.
    $aside = "$LockDir.stale.$PID.$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        Rename-Item -LiteralPath $LockDir -NewName (Split-Path -Leaf $aside) -ErrorAction Stop
    } catch {
        return
    }
    $names = @(Get-ChildItem -LiteralPath $aside -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    if (@($names | Where-Object { $_ -ne 'pid' }).Count -eq 0) {
        Remove-Item -LiteralPath $aside -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Acquire-CheckoutLock {
    param([Parameter(Mandatory)][string]$GitDir)
    $script:CheckoutLockDir = Join-Path $GitDir 'dotfiles-update.lock'
    $deadline = (Get-Date).AddSeconds(15)
    while ($true) {
        try {
            New-Item -ItemType Directory -Path $script:CheckoutLockDir -ErrorAction Stop | Out-Null
            Set-Content -LiteralPath (Join-Path $script:CheckoutLockDir 'pid') -Value $PID -Encoding ascii
            return $true
        } catch {
            # Already exists — inspect the owner below.
        }
        $owner = Get-CheckoutLockOwner -LockDir $script:CheckoutLockDir
        if ($null -eq $owner) {
            # The holder may have created the directory and not yet
            # written its pid.
            Start-Sleep -Milliseconds 300
            $owner = Get-CheckoutLockOwner -LockDir $script:CheckoutLockDir
        }
        # exec keeps the pid, so a re-executed copy finds its own lock.
        if ($owner -eq $PID) { return $true }
        if ($null -ne $owner -and (Test-PidAlive -OwnerPid $owner)) {
            if ((Get-Date) -ge $deadline) {
                [Console]::Error.WriteLine("dotfiles checkout update in progress; lock held by pid $owner ($script:CheckoutLockDir)")
                return $false
            }
            Start-Sleep -Milliseconds 300
            continue
        }
        Remove-CheckoutLockDir -LockDir $script:CheckoutLockDir
    }
}

function Release-CheckoutLock {
    if ($null -ne $script:CheckoutLockDir -and
        (Get-CheckoutLockOwner -LockDir $script:CheckoutLockDir) -eq $PID) {
        Remove-CheckoutLockDir -LockDir $script:CheckoutLockDir
    }
    $script:CheckoutLockDir = $null
}

# "Already up to date" is not convergence: a checkout ahead of (or diverged
# from) the published ref still satisfies merge --ff-only while carrying
# commits the distribution source does not have. Converge only succeeds
# when HEAD is the published commit or a strict ancestor of it — an ahead
# or diverged checkout is refused unchanged (rebuildup/pc-setup#537).
$aheadLines = @(& git -C $DotfilesDir rev-list --count "origin/$Ref..HEAD" 2>$null)
if ($LASTEXITCODE -ne 0) { Stop-WithError "git rev-list failed with exit code $LASTEXITCODE" }
$ahead = 0
if ($aheadLines.Count -gt 0) { [void][int]::TryParse([string]$aheadLines[0], [ref]$ahead) }
if ($ahead -gt 0) {
    Stop-WithError "dotfiles checkout is $ahead commit(s) ahead of origin/$Ref; refusing to treat an ahead or diverged checkout as converged: $DotfilesDir"
}

# With ahead == 0, HEAD is either the published commit or a strict ancestor,
# so only the fast-forward remains; there is no branch switch to race a
# concurrent checkout. The merge itself is the checkout-mutating section
# and runs under the shared checkout update lock.
$gitDirLines = @(& git -C $DotfilesDir rev-parse --path-format=absolute --git-dir 2>$null)
$checkoutGitDir = if ($LASTEXITCODE -eq 0 -and $gitDirLines.Count -gt 0) { [string]$gitDirLines[0] } else { $null }
if ($null -eq $checkoutGitDir) { $checkoutGitDir = Join-Path $DotfilesDir '.git' }
if (-not (Acquire-CheckoutLock -GitDir $checkoutGitDir)) { exit 1 }
& git -C $DotfilesDir merge --ff-only "origin/$Ref"
$mergeExit = $LASTEXITCODE
Release-CheckoutLock
if ($mergeExit -ne 0) { Stop-WithError "git fast-forward failed with exit code $mergeExit" }

$linkScript = Join-Path $DotfilesDir 'script\link.ps1'
if (-not (Test-Path -LiteralPath $linkScript)) {
    Stop-WithError "dotfiles link script is unavailable after sync: $linkScript"
}
