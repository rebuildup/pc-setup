$ErrorActionPreference = "Stop"
$repo = (Resolve-Path (Join-Path $PSScriptRoot "../../..")).Path
Get-ChildItem (Join-Path $repo "hoxay") -Recurse -Filter "*.ps1" | ForEach-Object {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ($errors -join "`n") }
}
$root = Join-Path ([IO.Path]::GetTempPath()) ("hoxay-lifecycle-" + [guid]::NewGuid())
$oldState = $env:HOXAY_STATE_DIR
$oldSocket = $env:HERDR_SOCKET
$oldProfile = $env:USERPROFILE
$oldAppData = $env:APPDATA
$env:USERPROFILE = Join-Path $root "user"
$env:APPDATA = Join-Path $root "appdata"
$env:HOXAY_STATE_DIR = Join-Path $root "state"
$env:HERDR_SOCKET = Join-Path $root "herdr-test.sock"
$ref = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
$release = Join-Path (Join-Path $env:HOXAY_STATE_DIR "releases") $ref
$bundle = Join-Path (Join-Path $release "native-dist.noindex") "hoxay-cpui-windows-x64"
$managed = Join-Path $bundle "hoxay.exe"
$raw = Join-Path $bundle "hoxay-cpui.exe"
$other = Join-Path (Join-Path $root "other") "hoxay.exe"
$fixture = @{ Processes = @(); Launches = @(); Shortcut = ""; FailBuild = $false;
    GitHeadOverride = ""; UnstoppableIds = @(); SpawnOnLaunch = $false;
    CommitSha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    ExeCommitOverride = $null; GitCalls = @() }

function New-FakeProcess($processId, $name, $path) {
    $process = [pscustomobject]@{
        Id = $processId; ProcessName = $name; Path = $path
        HasExited = $false; Closed = $false; Killed = $false
    }
    $process | Add-Member -MemberType ScriptMethod -Name CloseMainWindow -Value {
        $this.Closed = $true
        return $false
    }
    return $process
}

function Get-Process {
    param($Name, $Id, $ErrorAction)
    if ($null -ne $Id) {
        return $fixture.Processes | Where-Object { $_.Id -in $Id -and -not $_.HasExited }
    }
    $fixture.Processes | Where-Object { $_.ProcessName -in $Name -and -not $_.HasExited }
}
function Stop-Process {
    param($Id, $InputObject, [switch]$Force, $ErrorAction)
    $targets = @()
    if ($null -ne $InputObject) { $targets += @($InputObject) }
    if ($null -ne $Id) { $targets += @($fixture.Processes | Where-Object { $_.Id -in $Id }) }
    foreach ($t in $targets) {
        if ($t.Id -in $fixture.UnstoppableIds) { continue }
        $t.Killed = $true
        $t.HasExited = $true
    }
}
function Start-Sleep { param($Milliseconds, $Seconds) }
function Start-Process($FilePath) {
    $fixture.Launches += $FilePath
    if ($fixture.SpawnOnLaunch) {
        $fixture.Processes += (New-FakeProcess (900 + $fixture.Launches.Count) "hoxay" $FilePath)
    }
}
function Get-Command {
    param($Name, $ErrorAction)
    Microsoft.PowerShell.Core\Get-Command $Name -CommandType Application -ErrorAction $ErrorAction | Select-Object -First 1
}
function git {
    $global:LASTEXITCODE = 0
    $fixture.GitCalls = @($fixture.GitCalls) + @($args -join " ")
    if ($args -contains "rev-parse") {
        # Read through $fixture: callers' $Ref parameters shadow $ref
        # (PowerShell names are case-insensitive).
        if ($fixture.GitHeadOverride) { $fixture.GitHeadOverride } else { $fixture.CommitSha }
    }
}
function mise { $global:LASTEXITCODE = 0 }
function bun {
    if ($args -contains "native:pack") {
        if ($fixture.FailBuild) {
            $global:LASTEXITCODE = 1
            return
        }
        $output = Join-Path (Join-Path (Get-Location).Path "native-dist.noindex") "hoxay-cpui-windows-x64"
        New-Item -ItemType Directory -Force -Path $output | Out-Null
        Set-Content -LiteralPath (Join-Path $output "hoxay-cpui.exe") -Value "new package"
        Set-Content -LiteralPath (Join-Path $output "VERSION.txt") -Value "ui=cpui"
    }
    $global:LASTEXITCODE = 0
}

try {
    New-Item -ItemType Directory -Force -Path $root, $bundle, (Join-Path $release ".git") | Out-Null
    Copy-Item (Join-Path $repo "hoxay") -Destination $root -Recurse
    $hoxay = Join-Path $root "hoxay"
    # The fixture exe is a text file, not a runnable binary, so the real
    # `<exe> --version` commit probe cannot execute it. Append a mock to
    # the COPIED state.ps1 (later definition wins for every script that
    # dot-sources it) returning the fixture commit — the same seam the
    # git/mise/bun function mocks already use
    # (rebuildup/pc-setup#584).
    Add-Content -LiteralPath (Join-Path $hoxay "state.ps1") -Value @'
function Get-HoxayExeCommit {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    if ($fixture.ExeCommitOverride) { return $fixture.ExeCommitOverride }
    return $fixture.CommitSha
}
'@
    $install = Join-Path (Join-Path $hoxay "lifecycle") "install.ps1"
    $launch = Join-Path (Join-Path $hoxay "runtime") "launch.ps1"
    $verify = Join-Path $hoxay "verify.ps1"
    # Keep shortcuts and plugin convergence inside the fixture.
    Set-Content -LiteralPath (Join-Path (Join-Path $hoxay "runtime") "shortcut.ps1") -Value @'
$script:LegacyHoxayShortcutPath = Join-Path $env:HOXAY_STATE_DIR "unused.lnk"
function Set-HoxayShortcut($ExePath) { $fixture.Shortcut = $ExePath }
function Get-HoxayShortcutTarget { return $fixture.Shortcut }
function Remove-LegacyHoxayShortcut($ExePath) { }
'@
    Set-Content -LiteralPath (Join-Path (Join-Path $hoxay "runtime") "pluginSet.ps1") -Value 'exit 0'
    Set-Content -LiteralPath $env:HERDR_SOCKET -Value ""
    Set-Content -LiteralPath $managed -Value "old package"
    Set-Content -LiteralPath $raw -Value "legacy package"
    $selected = New-FakeProcess 101 "hoxay" $managed.ToUpperInvariant()
    $legacy = New-FakeProcess 102 "hoxay-cpui" $raw
    $outside = New-FakeProcess 103 "hoxay" $other
    $unreadable = New-FakeProcess 104 "hoxay" $null
    # A same-named process under a DIFFERENT managed state dir — another
    # install's app must survive every lifecycle operation here
    # (rebuildup/pc-setup#584).
    $foreign = New-FakeProcess 105 "hoxay" (Join-Path (Join-Path (Join-Path (Join-Path $root "foreign-state") "releases") "cccccccccccccccccccccccccccccccccccccccc") "native-dist.noindex/hoxay-cpui-windows-x64/hoxay.exe")
    $fixture.Processes = @($selected, $legacy, $outside, $unreadable, $foreign)

    & $install -Ref $ref -Flavor cpui -AllowRestart
    if ($LASTEXITCODE -ne 0 -or -not $selected.Closed -or -not $legacy.Closed -or
        -not $selected.Killed -or -not $legacy.Killed) {
        throw "The installer did not stop the two executables in the rebuilt bundle."
    }
    if ($outside.Closed -or $outside.Killed -or $unreadable.Closed -or $unreadable.Killed -or
        $foreign.Closed -or $foreign.Killed) {
        throw "The installer touched an unrelated, foreign-managed or unidentified process."
    }
    if ((Get-Content -LiteralPath $managed -Raw).Trim() -ne "new package" -or
        (Test-Path -LiteralPath $raw) -or
        (Get-Content -LiteralPath (Join-Path $env:HOXAY_STATE_DIR "current_app") -Raw).Trim() -ne $managed) {
        throw "The fresh build did not replace the previously selected CPUI executable."
    }

    & $launch
    if ($fixture.Launches.Count -ne 1 -or $fixture.Launches[0] -ne $managed) {
        throw "An unrelated process prevented launch of the selected release."
    }
    & $verify -Live
    if ($LASTEXITCODE -ne 1) { throw "Live verification accepted an unrelated process." }

    $selected.HasExited = $false
    & $launch
    if ($fixture.Launches.Count -ne 1) { throw "The selected executable launched twice." }
    $global:LASTEXITCODE = 0
    & $verify -Live
    if ($LASTEXITCODE -ne 0) { throw "Live verification rejected the selected executable." }

    $nextRef = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    $nextRelease = Join-Path (Join-Path $env:HOXAY_STATE_DIR "releases") $nextRef
    New-Item -ItemType Directory -Force -Path (Join-Path $nextRelease ".git") | Out-Null
    $selected.Closed = $false
    $selected.Killed = $false
    $current = Join-Path $env:HOXAY_STATE_DIR "current"
    $update = Join-Path (Join-Path $hoxay "lifecycle") "update.ps1"
    $fixture.FailBuild = $true
    & $update -Ref $nextRef
    if ($LASTEXITCODE -ne 1 -or $selected.Closed -or $selected.Killed -or
        (Get-Content -LiteralPath $current -Raw).Trim() -ne $ref) {
        throw "A failed update disturbed the selected release."
    }
    $fixture.FailBuild = $false
    # Staged update by default (rebuildup/hoxay#1606): builds and records pending
    # without stopping the running app or flipping pointers.
    & $update -Ref $nextRef
    if ($LASTEXITCODE -ne 0 -or $selected.Closed -or $selected.Killed -or
        (Get-Content -LiteralPath $current -Raw).Trim() -ne $ref -or
        -not (Test-Path -LiteralPath (Join-Path $env:HOXAY_STATE_DIR "pending"))) {
        throw "A staged update disturbed the running release or missed the pending marker."
    }

    # Stage must never touch the running app — not even for the release it
    # runs from, and not even with restart consent in the environment
    # (rebuildup/pc-setup#584).
    $oldAllowRestart = $env:HOXAY_ALLOW_RESTART
    $env:HOXAY_ALLOW_RESTART = "1"
    $gitCallsBefore = $fixture.GitCalls.Count
    & $install -Ref $ref -Flavor cpui -StageOnly
    $env:HOXAY_ALLOW_RESTART = $oldAllowRestart
    if ($LASTEXITCODE -eq 0 -or $selected.Closed -or $selected.Killed) {
        throw "StageOnly stopped the running app it was staging over."
    }
    if ($fixture.GitCalls.Count -ne $gitCallsBefore) {
        throw "StageOnly refusal ran git clone/checkout mutations before refusing."
    }

    # A pending marker whose recorded commit no longer matches the staged
    # checkout must fail apply before anything is touched.
    $fixture.GitHeadOverride = "d" * 40
    & $update -Apply
    $fixture.GitHeadOverride = ""
    if ($LASTEXITCODE -eq 0 -or (Get-Content -LiteralPath $current -Raw).Trim() -ne $ref) {
        throw "Apply accepted a pending marker with a mismatched commit."
    }

    # A staged exe whose embedded commit identity does not match the
    # pending marker must fail apply before anything is touched
    # (rebuildup/pc-setup#584 — real EXE SHA, not just checkout HEAD).
    $fixture.ExeCommitOverride = "e" * 40
    & $update -Apply
    $fixture.ExeCommitOverride = $null
    if ($LASTEXITCODE -eq 0 -or (Get-Content -LiteralPath $current -Raw).Trim() -ne $ref) {
        throw "Apply accepted a staged exe with a mismatched commit identity."
    }

    # Explicit -Apply performs the swap and restarts the running app.
    # SpawnOnLaunch makes the relaunched process observable so apply can
    # verify the selected executable actually came up.
    $fixture.SpawnOnLaunch = $true
    & $update -Apply
    if ($LASTEXITCODE -ne 0 -or -not $selected.Closed -or -not $selected.Killed -or
        (Get-Content -LiteralPath $current -Raw).Trim() -ne $nextRef -or
        (Get-Content -LiteralPath (Join-Path $env:HOXAY_STATE_DIR "previous") -Raw).Trim() -ne $ref) {
        throw "Apply did not switch releases or stop the previous running app."
    }
    if ($foreign.Closed -or $foreign.Killed) {
        throw "Apply signalled a process outside this managed state dir."
    }

    # A relaunch that exits non-zero is an explicit apply failure, not a
    # silent "applied" (rebuildup/pc-setup#584).
    $launchPath = Join-Path (Join-Path $hoxay "runtime") "launch.ps1"
    Set-Content -LiteralPath $launchPath -Value "exit 3"
    & $update -Apply
    if ($LASTEXITCODE -eq 0) {
        throw "Apply reported success although the relaunch failed."
    }

    # A managed process that survives the stop attempt fails the apply
    # explicitly instead of being reported as applied. The process must
    # live under the CURRENT selected release — only the approved set
    # correlated to the release being replaced may be stopped
    # (rebuildup/pc-setup#584).
    $stubbornPath = Join-Path (Join-Path (Join-Path (Join-Path (Join-Path $env:HOXAY_STATE_DIR "releases") $nextRef) "native-dist.noindex") "hoxay-cpui-windows-x64") "hoxay.exe"
    $stubborn = New-FakeProcess 106 "hoxay" $stubbornPath
    $fixture.Processes += $stubborn
    $fixture.UnstoppableIds = @(106)
    & $update -Apply
    $fixture.UnstoppableIds = @()
    $fixture.Processes = @($fixture.Processes | Where-Object { $_.Id -ne 106 })
    if ($LASTEXITCODE -eq 0) {
        throw "Apply reported success although a managed process could not be stopped."
    }

    # Stop-HoxayProcesses identity contract (rebuildup/pc-setup#584):
    # a recycled PID must never be signalled on stale identity, and a
    # live process whose identity cannot be confirmed must surface as a
    # survivor — never a vacuous "all stopped".
    . (Join-Path $hoxay "state.ps1")
    $recycleOld = New-FakeProcess 201 "hoxay" $managed
    $recycleOld.HasExited = $true
    $recycleNew = New-FakeProcess 201 "hoxay" $other
    $ghost = New-FakeProcess 202 "hoxay" $null
    $fixture.Processes += @($recycleOld, $recycleNew, $ghost)
    try {
        $left = @(Stop-HoxayProcesses -Processes @($recycleOld))
        if ($left.Count -ne 1 -or $recycleNew.Killed -or $recycleNew.Closed) {
            throw "A recycled PID was signalled or not reported as a survivor."
        }
        $leftGhost = @(Stop-HoxayProcesses -Processes @($ghost))
        if ($leftGhost.Count -ne 1) {
            throw "An unidentifiable process was dropped instead of reported as a survivor."
        }
    } finally {
        $fixture.Processes = @($fixture.Processes | Where-Object { $_.Id -notin @(201, 202) })
    }

    $global:LASTEXITCODE = 0
    & (Join-Path (Join-Path $hoxay "lifecycle") "rollback.ps1")
    if ($LASTEXITCODE -ne 0 -or (Get-Content -LiteralPath $current -Raw).Trim() -ne $ref -or
        $fixture.Shortcut -ne $managed) {
        throw "Rollback did not restore the previous managed executable."
    }
    Write-Host "Windows hoxay lifecycle contract passed."
} finally {
    $env:HOXAY_STATE_DIR = $oldState
    $env:HERDR_SOCKET = $oldSocket
    $env:USERPROFILE = $oldProfile
    $env:APPDATA = $oldAppData
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
