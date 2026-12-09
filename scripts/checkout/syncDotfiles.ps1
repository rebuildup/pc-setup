# Converge the machine-global dotfiles checkout onto the target ref.
#
# Windows counterpart of scripts/checkout/syncDotfiles.sh. The two have to behave the
# same way, because the same checkout is the machine-global dotfiles state on
# every OS:
#
#   * the checkout is cloned into ~/.dotfiles when it does not exist yet;
#   * a path that exists but is not a git checkout is never overwritten;
#   * an unexpected origin is refused;
#   * a checkout with local changes is refused, never reset or stashed;
#   * the checkout is moved onto the target ref (main) before it is
#     fast-forwarded, so a checkout that was left on a release branch still
#     converges (rebuildup/pc-setup#283).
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

# Move onto the target ref before merging. A checkout that was left on a
# release branch cannot fast-forward to origin/main, and without the switch it
# would fail on every run.
& git -C $DotfilesDir show-ref --verify --quiet "refs/heads/$Ref"
if ($LASTEXITCODE -eq 0) {
    & git -C $DotfilesDir switch $Ref
}
else {
    & git -C $DotfilesDir switch --track -c $Ref "origin/$Ref"
}
if ($LASTEXITCODE -ne 0) { Stop-WithError "git switch to $Ref failed with exit code $LASTEXITCODE" }

& git -C $DotfilesDir merge --ff-only "origin/$Ref"
if ($LASTEXITCODE -ne 0) { Stop-WithError "git fast-forward failed with exit code $LASTEXITCODE" }

$linkScript = Join-Path $DotfilesDir 'script\link.ps1'
if (-not (Test-Path -LiteralPath $linkScript)) {
    Stop-WithError "dotfiles link script is unavailable after sync: $linkScript"
}
