Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 inherits PowerShell 7's PSModulePath when the process
# is started from a PowerShell 7 session, and then autoloads the PowerShell 7
# module set instead of its own. Get-FileHash and Import-PowerShellDataFile
# disappear and every script that uses them fails (rebuildup/pc-setup#287).
#
# The contract is that the 5.1 module path is restored to the machine's value.
# The test drives the helper directly and checks the resulting path, because
# whether a child process keeps an inherited PSModulePath depends on how the
# shell that started it was launched.

$repo = Resolve-Path (Join-Path $PSScriptRoot '..')
$helper = Join-Path $repo 'platforms/windows-11/paths/psModulePath.ps1'
if (-not (Test-Path -LiteralPath $helper)) { throw "missing helper: $helper" }

$entries = @(
    'platforms/windows-11/converge.ps1'
    'platforms/windows-11/verify.ps1'
)

. $helper

$machineModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
Write-Host "--- machine module path: $machineModulePath"

if ($PSVersionTable.PSVersion.Major -ge 7) {
    # PowerShell 7 assembles its own module path and must not be touched.
    $before = $env:PSModulePath
    if (Reset-WindowsPowerShellModulePath) {
        throw 'the helper must not change the module path under PowerShell 7'
    }
    if ($env:PSModulePath -ne $before) {
        throw 'the helper changed the module path under PowerShell 7'
    }
    Write-Host 'ok      PowerShell 7 keeps its own module path'
}
elseif (-not $machineModulePath) {
    # No machine module path (a non-Windows host): nothing to restore, and
    # nothing to assert about the 5.1 cmdlet set.
    Write-Host 'ok      no machine module path to restore on this host'
}
else {
    # A path that carries PowerShell 7's module directory, like the one a
    # PowerShell 7 session hands to its children.
    $polluted = 'C:\Program Files\PowerShell\Modules' + [System.IO.Path]::PathSeparator + $machineModulePath
    $env:PSModulePath = $polluted
    if (-not (Reset-WindowsPowerShellModulePath)) {
        throw 'the helper must restore the module path under Windows PowerShell 5.1'
    }
    if ($env:PSModulePath -ne $machineModulePath) {
        throw "the module path was not restored: $env:PSModulePath"
    }
    Write-Host 'ok      the Windows PowerShell 5.1 module path is restored'

    # The cmdlets the converge and the verification need have to resolve
    # again once the machine's module path is in place.
    if (-not (Get-Command Get-FileHash -ErrorAction SilentlyContinue)) {
        throw 'Get-FileHash does not resolve with the machine module path'
    }
    if (-not (Get-Command Import-PowerShellDataFile -ErrorAction SilentlyContinue)) {
        throw 'Import-PowerShellDataFile does not resolve with the machine module path'
    }
    Write-Host 'ok      the 5.1 cmdlets resolve with the machine module path'
}

# The two entry points have to apply the reset.
foreach ($entry in $entries) {
    $text = Get-Content -LiteralPath (Join-Path $repo $entry) -Raw
    if (-not $text.Contains('Reset-WindowsPowerShellModulePath')) {
        throw "$entry does not reset the Windows PowerShell module path"
    }
}
Write-Host 'ok      converge and verification apply the reset'

Write-Host 'ok      Windows PowerShell module path rules verified'

# A native command inside the test leaves $LASTEXITCODE at a non-zero value,
# which pwsh -File would report as the script's exit code.
exit 0
