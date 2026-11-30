Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 inherits PowerShell 7's PSModulePath when the process
# is started from a PowerShell 7 session, and then autoloads the PowerShell 7
# module set instead of its own. Get-FileHash and Import-PowerShellDataFile
# disappear and every script that uses them fails (rebuildup/pc-setup#287).
#
# The test shadows the 5.1 Utility module with an empty one, which reproduces
# the failure deterministically, and then checks that the shared helper
# restores the machine's module path.

$repo = Resolve-Path (Join-Path $PSScriptRoot '..')
$helper = Join-Path $repo 'platforms/windows-11/ps-module-path.ps1'
if (-not (Test-Path -LiteralPath $helper)) { throw "missing helper: $helper" }

$entries = @(
    'platforms/windows-11/converge.ps1'
    'platforms/windows-11/verify.ps1'
)

$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue
# The behavioural part needs a Windows PowerShell 5.1 parent: the shadowed
# module has to be what the child process autoloads, and that is only
# reproducible when the parent already runs on 5.1.
$isWindowsPowerShell = $PSVersionTable.PSVersion.Major -lt 7

$root = Join-Path ([System.IO.Path]::GetTempPath()) "pc-setup-psmodulepath-$([guid]::NewGuid())"
New-Item -ItemType Directory -Force -Path $root | Out-Null

try {
    if (-not $windowsPowerShell -or -not $isWindowsPowerShell) {
        . $helper
        if (Reset-WindowsPowerShellModulePath) {
            throw 'the helper must not change the module path under PowerShell 7'
        }
        Write-Host 'ok      PowerShell 7 keeps its own module path'

        foreach ($entry in $entries) {
            $text = Get-Content -LiteralPath (Join-Path $repo $entry) -Raw
            if (-not $text.Contains('Reset-WindowsPowerShellModulePath')) {
                throw "$entry does not reset the Windows PowerShell module path"
            }
        }
        Write-Host 'ok      converge and verification apply the reset'
        Write-Host 'ok      Windows PowerShell module path rules verified'
        return
    }

    # An empty module with the name of the 5.1 Utility module. Autoloading it
    # hides every cmdlet the real module provides.
    $shadow = Join-Path $root 'shadow/Microsoft.PowerShell.Utility'
    New-Item -ItemType Directory -Force -Path $shadow | Out-Null
    @'
@{
    ModuleVersion = '3.1.0.0'
    GUID = '00000000-0000-0000-0000-000000000000'
    RootModule = ''
    FunctionsToExport = @()
    CmdletsToExport = @()
    VariablesToExport = @()
    AliasesToExport = @()
}
'@ | Set-Content -LiteralPath (Join-Path $shadow 'Microsoft.PowerShell.Utility.psd1')

    $probe = Join-Path $root 'probe.ps1'
    @"
. '$helper'
`$changed = Reset-WindowsPowerShellModulePath
Write-Output "changed=`$changed"
if (Get-Command Get-FileHash -ErrorAction SilentlyContinue) { Write-Output 'has-hash' }
if (Get-Command Import-PowerShellDataFile -ErrorAction SilentlyContinue) { Write-Output 'has-datafile' }
"@ | Set-Content -LiteralPath $probe

    $oldModulePath = $env:PSModulePath
    $env:PSModulePath = (Join-Path $root 'shadow') + ';' + $oldModulePath

    try {
        $output = @(& $windowsPowerShell.Source -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $probe 2>&1 |
            ForEach-Object { [string]$_ })
    }
    finally {
        $env:PSModulePath = $oldModulePath
    }

    $text = ($output -join "`n")
    if ($text -notmatch 'has-hash') {
        throw "Get-FileHash is still not available after the reset:`n$text"
    }
    if ($text -notmatch 'has-datafile') {
        throw "Import-PowerShellDataFile is still not available after the reset:`n$text"
    }
    Write-Host 'ok      the Windows PowerShell 5.1 module path is restored'

    # Without the reset the same environment must not resolve the cmdlets,
    # otherwise the test above would pass without proving anything.
    $control = Join-Path $root 'control.ps1'
    @'
if (Get-Command Get-FileHash -ErrorAction SilentlyContinue) { Write-Output 'has-hash' }
'@ | Set-Content -LiteralPath $control
    $env:PSModulePath = (Join-Path $root 'shadow') + ';' + $oldModulePath
    try {
        $controlOutput = @(& $windowsPowerShell.Source -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $control 2>&1 |
            ForEach-Object { [string]$_ })
    }
    finally {
        $env:PSModulePath = $oldModulePath
    }
    if (($controlOutput -join "`n") -match 'has-hash') {
        throw 'the shadowed module did not hide Get-FileHash; the test setup is not reproducing the failure'
    }
    Write-Host 'ok      the shadowed module reproduces the failure'

    # The two entry points have to apply the reset.
    foreach ($entry in $entries) {
        $text2 = Get-Content -LiteralPath (Join-Path $repo $entry) -Raw
        if (-not $text2.Contains('Reset-WindowsPowerShellModulePath')) {
            throw "$entry does not reset the Windows PowerShell module path"
        }
    }
    Write-Host 'ok      converge and verification apply the reset'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'ok      Windows PowerShell module path rules verified'
