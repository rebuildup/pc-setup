Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Behavioural check for scripts/checkout/syncDotfiles.ps1, the Windows counterpart of
# scripts/checkout/syncDotfiles.sh. The rules that matter are the preflight
# refusals (rebuildup/pc-setup#537): a linked git worktree, a dirty checkout,
# and a checkout on an unexpected ref are all refused rather than repaired —
# converge must never switch the deployment checkout's branch behind the
# operator's back (the failure mode behind rebuildup/dotfiles#375).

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

    # A checkout left on another branch is refused, not switched: converge
    # verifies the contract ref instead of moving the deployment checkout
    # (rebuildup/pc-setup#537; supersedes the #283 auto-switch).
    & git -C $checkout checkout --quiet -b 'release/res-integration'
    Set-Content -LiteralPath (Join-Path $checkout 'release.txt') -Value 'release'
    & git -C $checkout add -A
    & git -C $checkout -c user.email='ci@example.invalid' -c user.name='CI' commit --quiet -m 'release'
    & git -C $checkout push --quiet origin 'release/res-integration'
    if ($LASTEXITCODE -ne 0) { throw 'could not push the release branch' }

    $wrongRefCode = Invoke-Sync -DotfilesDir $checkout -RepoUrl $originUrl
    if ($wrongRefCode -eq 0) { throw 'a checkout on an unexpected ref must be refused' }
    $branch = (& git -C $checkout symbolic-ref --quiet --short HEAD).Trim()
    if ($branch -ne 'release/res-integration') {
        throw "the refused checkout was moved to '$branch'; converge must not switch branches"
    }
    Write-Host 'ok      a checkout on an unexpected ref is refused and left in place'

    # Back on main the same checkout converges normally.
    & git -C $checkout checkout --quiet main
    & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $syncScript `
        -DotfilesDir $checkout -RepoUrl $originUrl -Ref 'main' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "syncDotfiles.ps1 exited $LASTEXITCODE" }

    $local = (& git -C $checkout rev-parse HEAD).Trim()
    $remote = (& git -C $checkout rev-parse 'origin/main').Trim()
    if ($local -ne $remote) { throw 'the checkout was not fast-forwarded to origin/main' }
    Write-Host 'ok      a checkout on the contract ref fast-forwards to origin/main'

    # A checkout ahead of origin/main is refused, not treated as converged:
    # merge --ff-only would report "Already up to date" while the deployment
    # carries commits the distribution source does not have
    # (rebuildup/pc-setup#537).
    Set-Content -LiteralPath (Join-Path $checkout 'ahead.txt') -Value 'ahead'
    & git -C $checkout add -A
    & git -C $checkout -c user.email='ci@example.invalid' -c user.name='CI' commit --quiet -m 'ahead'
    $aheadHead = (& git -C $checkout rev-parse HEAD).Trim()
    $aheadCode = Invoke-Sync -DotfilesDir $checkout -RepoUrl $originUrl
    if ($aheadCode -eq 0) { throw 'an ahead checkout must not be treated as converged' }
    $afterAhead = (& git -C $checkout rev-parse HEAD).Trim()
    if ($afterAhead -ne $aheadHead) { throw 'the refused ahead checkout was modified' }
    Write-Host 'ok      an ahead checkout is refused and left unchanged'

    # A diverged checkout — local commits plus a newer origin/main — is
    # refused the same way, again without being modified.
    & git -C $checkout reset --quiet --hard 'origin/main'
    Set-Content -LiteralPath (Join-Path $checkout 'local-side.txt') -Value 'local'
    & git -C $checkout add -A
    & git -C $checkout -c user.email='ci@example.invalid' -c user.name='CI' commit --quiet -m 'local-side'
    Set-Content -LiteralPath (Join-Path $seed 'origin-side.txt') -Value 'origin'
    & git -C $seed add -A
    & git -C $seed -c user.email='ci@example.invalid' -c user.name='CI' commit --quiet -m 'origin-side'
    & git -C $seed push --quiet $originUrl main
    if ($LASTEXITCODE -ne 0) { throw 'could not advance origin/main' }
    $divergedHead = (& git -C $checkout rev-parse HEAD).Trim()
    $divergedCode = Invoke-Sync -DotfilesDir $checkout -RepoUrl $originUrl
    if ($divergedCode -eq 0) { throw 'a diverged checkout must not be treated as converged' }
    $afterDiverged = (& git -C $checkout rev-parse HEAD).Trim()
    if ($afterDiverged -ne $divergedHead) { throw 'the refused diverged checkout was modified' }
    Write-Host 'ok      a diverged checkout is refused and left unchanged'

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

    # A linked git worktree is refused: it is ticket development, never the
    # deployment checkout (rebuildup/pc-setup#537).
    $worktree = Join-Path $root 'dotfiles-worktree'
    & git -C $checkout worktree add --quiet --detach $worktree main
    if ($LASTEXITCODE -ne 0) { throw 'could not create the linked worktree' }
    $worktreeCode = Invoke-Sync -DotfilesDir $worktree -RepoUrl $originUrl
    if ($worktreeCode -eq 0) { throw 'a linked git worktree must be refused' }
    Write-Host 'ok      a linked git worktree is refused'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'ok      dotfiles sync rules verified'

# A native command inside the test leaves $LASTEXITCODE at the refusal path's
# exit code, which pwsh -File would report as the script's exit code.
exit 0
