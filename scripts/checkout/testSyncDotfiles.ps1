Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Behavioural check for scripts/checkout/syncDotfiles.ps1, the Windows counterpart of
# scripts/checkout/syncDotfiles.sh. The rule that matters is the branch switch: a
# machine-global dotfiles checkout that was left on a release branch has to be
# moved onto main before it is fast-forwarded, otherwise every converge run
# fails and the dotfiles state is never adopted (rebuildup/pc-setup#283).

$repo = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$syncScript = Join-Path $repo 'scripts\checkout\syncDotfiles.ps1'

# The sync reports a refusal on stderr. Windows PowerShell turns a native
# command's stderr into a terminating error while the preference is Stop, so
# the refusal path is exercised with the preference relaxed and judged by the
# exit code instead.
function Invoke-Sync {
    param(
        [Parameter(Mandatory)][string]$DotfilesDir,
        [Parameter(Mandatory)][string]$RepoUrl
    )
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $syncScript `
            -DotfilesDir $DotfilesDir -RepoUrl $RepoUrl -Ref 'main' *> $null
        return $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }
}

# The script under test is a Windows entry point, but the test itself has to
# run wherever the repository's CI runs. pwsh is preferred; Windows PowerShell
# is the fallback for a machine that only has it.
$pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue
if ($pwsh) { $shell = $pwsh.Source }
elseif ($windowsPowerShell) { $shell = $windowsPowerShell.Source }
else { throw 'neither pwsh nor powershell.exe is available' }

$root = Join-Path ([System.IO.Path]::GetTempPath()) "pc-setup-sync-dotfiles-$([guid]::NewGuid())"
$origin = Join-Path $root 'origin'
$checkout = Join-Path $root 'dotfiles'

try {
    New-Item -ItemType Directory -Force -Path $root | Out-Null

    # A repository that looks like the dotfiles checkout: the link script has
    # to exist, because the sync refuses a checkout without it.
    $seed = Join-Path $root 'seed'
    New-Item -ItemType Directory -Force -Path (Join-Path $seed 'script') | Out-Null
    Set-Content -LiteralPath (Join-Path $seed 'script\link.ps1') -Value '# link'
    Set-Content -LiteralPath (Join-Path $seed 'script\link.sh') -Value '# link'
    & git -C $seed init --quiet --initial-branch=main
    & git -C $seed config user.email 'ci@example.invalid'
    & git -C $seed config user.name 'CI'
    & git -C $seed add -A
    & git -C $seed commit --quiet -m 'seed'
    & git -C $seed clone --quiet --bare . $origin
    if ($LASTEXITCODE -ne 0) { throw 'could not create the origin repository' }

    # The origin URL has to be comparable with what git stores. A local path is
    # stored with forward slashes, so the test uses the same spelling.
    $originUrl = ($origin -replace '\\', '/')

    & git clone --quiet --branch main --single-branch $originUrl $checkout
    if ($LASTEXITCODE -ne 0) { throw 'could not clone the origin repository' }

    # A release branch that the checkout is left on.
    & git -C $checkout checkout --quiet -b 'release/res-integration'
    Set-Content -LiteralPath (Join-Path $checkout 'release.txt') -Value 'release'
    & git -C $checkout add -A
    & git -C $checkout -c user.email='ci@example.invalid' -c user.name='CI' commit --quiet -m 'release'
    & git -C $checkout push --quiet origin 'release/res-integration'
    if ($LASTEXITCODE -ne 0) { throw 'could not push the release branch' }

    & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $syncScript `
        -DotfilesDir $checkout -RepoUrl $originUrl -Ref 'main' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "syncDotfiles.ps1 exited $LASTEXITCODE" }

    $branch = (& git -C $checkout symbolic-ref --quiet --short HEAD).Trim()
    if ($branch -ne 'main') { throw "the checkout is on '$branch', expected main" }

    $local = (& git -C $checkout rev-parse HEAD).Trim()
    $remote = (& git -C $checkout rev-parse 'origin/main').Trim()
    if ($local -ne $remote) { throw 'the checkout was not fast-forwarded to origin/main' }
    Write-Host 'ok      a checkout left on a release branch converges onto main'

    # A checkout with local changes is refused, and the change is preserved.
    $marker = Join-Path $checkout 'local-change.txt'
    Set-Content -LiteralPath $marker -Value 'local'
    $dirtyCode = Invoke-Sync -DotfilesDir $checkout -RepoUrl $originUrl
    if ($dirtyCode -eq 0) { throw 'a dirty checkout must not be updated automatically' }
    if (-not (Test-Path -LiteralPath $marker)) { throw 'the local change was discarded' }
    Write-Host 'ok      a dirty checkout is refused and its changes are preserved'

    # A checkout that is not a git repository is never overwritten.
    $notARepo = Join-Path $root 'not-a-repo'
    New-Item -ItemType Directory -Force -Path $notARepo | Out-Null
    Set-Content -LiteralPath (Join-Path $notARepo 'keep.txt') -Value 'keep'
    $notARepoCode = Invoke-Sync -DotfilesDir $notARepo -RepoUrl $originUrl
    if ($notARepoCode -eq 0) { throw 'a non-git path must be refused' }
    if (-not (Test-Path -LiteralPath (Join-Path $notARepo 'keep.txt'))) {
        throw 'the non-git path was overwritten'
    }
    Write-Host 'ok      a non-git path is refused and left untouched'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'ok      dotfiles sync rules verified'

# A native command inside the test leaves $LASTEXITCODE at the refusal path's
# exit code, which pwsh -File would report as the script's exit code.
exit 0
