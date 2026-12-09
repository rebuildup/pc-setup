# Contract test for the guard-adopt step in converge.ps1
# (rebuildup/pc-setup#421). Dot-sources converge.ps1, stubs `bun`, and checks
# that Invoke-GuardAdopt maps the structured GUARD_SYNC_RESULT line to the
# recorded step status. Mirrors scripts/testGuardAdopt.sh on POSIX.
#
# Usage: pwsh -NoProfile -File platforms/windows-11/tests/testGuardAdopt.ps1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('guard-adopt-ps1-' + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

$failures = 0
function Note($m) { Write-Host $m }
function Bad($m) { Write-Host ('FAIL  ' + $m); $script:failures++ }
function Good($m) { Write-Host ('ok    ' + $m) }

# Fixture dotfiles checkout: only guard-sync.ts presence matters.
$dotfiles = Join-Path $tmp 'dotfiles'
New-Item -ItemType Directory -Path (Join-Path $dotfiles 'script') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $dotfiles 'script' 'guard-sync.ts') -Value '// fixture' -Encoding UTF8

# converge.ps1 param defaults resolve LOCALAPPDATA/USERPROFILE; provide
# stand-ins so dot-sourcing works off Windows too.
$env:LOCALAPPDATA = $tmp
$env:USERPROFILE = $tmp

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'converge.ps1')

$script:DeployOk = $true
$script:DotfilesReady = $true
$DotfilesDir = $dotfiles
$script:LogFile = Join-Path $tmp 'converge.log'
$script:Steps.Clear()

function global:bun {
    param([Parameter(ValueFromRemainingArguments = $true)]$Rest)
    $mode = $env:GUARD_SYNC_STUB_MODE
    if (-not $mode) { $mode = 'ok' }
    switch ($mode) {
        'ok'        { 'GUARD_SYNC_RESULT {"status":"ok","changed":true}'; return }
        'pending'   { 'GUARD_SYNC_RESULT {"status":"pending","reason":"stub pending"}'; return }
        'busy'      { 'GUARD_SYNC_RESULT {"status":"busy","reason":"stub busy"}'; return }
        'unmanaged' { 'GUARD_SYNC_RESULT {"status":"unmanaged","reason":"stub unmanaged"}'; return }
        'error'     { 'GUARD_SYNC_RESULT {"status":"error","reason":"stub failure"}'; return }
        'noresult'  { 'no structured result'; return }
        'crash'     { 'guard-sync crashed'; return }
        default     { Write-Error "unknown mode $mode"; exit 2 }
    }
}

function Invoke-Case {
    param([string]$Mode, [string]$Want)
    $env:GUARD_SYNC_STUB_MODE = $Mode
    $script:Steps.Clear()
    Invoke-GuardAdopt
    $got = @($script:Steps | Where-Object { $_.step -eq 'guard-adopt' } | Select-Object -Last 1).status
    if ($got -eq $Want) { Good "$Mode -> guard-adopt $got" }
    else { Bad "$Mode -> guard-adopt $got (want $Want)" }
}

Invoke-Case 'ok'        'ok'
Invoke-Case 'pending'   'skipped'
Invoke-Case 'busy'      'skipped'
Invoke-Case 'unmanaged' 'skipped'
Invoke-Case 'error'     'error'
Invoke-Case 'noresult'  'error'
Invoke-Case 'crash'     'error'

# dotfiles side not merged -> explicit skip.
$env:GUARD_SYNC_STUB_MODE = 'ok'
$script:Steps.Clear()
Rename-Item -LiteralPath (Join-Path $dotfiles 'script' 'guard-sync.ts') -NewName 'guard-sync.ts.bak'
Invoke-GuardAdopt
$got = @($script:Steps | Where-Object { $_.step -eq 'guard-adopt' } | Select-Object -Last 1).status
if ($got -eq 'skipped') { Good 'guard-sync.ts missing -> guard-adopt skipped' }
else { Bad "guard-sync.ts missing -> guard-adopt $got (want skipped)" }
Rename-Item -LiteralPath (Join-Path $dotfiles 'script' 'guard-sync.ts.bak') -NewName 'guard-sync.ts'

# deploy not converged -> skip regardless of stub output.
$script:DeployOk = $false
$script:Steps.Clear()
Invoke-GuardAdopt
$got = @($script:Steps | Where-Object { $_.step -eq 'guard-adopt' } | Select-Object -Last 1).status
if ($got -eq 'skipped') { Good 'deploy not ok -> guard-adopt skipped' }
else { Bad "deploy not ok -> guard-adopt $got (want skipped)" }
$script:DeployOk = $true

# dotfiles sync/link did not converge -> skip even with DeployOk set.
$script:DotfilesReady = $false
$script:Steps.Clear()
Invoke-GuardAdopt
$got = @($script:Steps | Where-Object { $_.step -eq 'guard-adopt' } | Select-Object -Last 1).status
if ($got -eq 'skipped') { Good 'dotfiles not ready -> guard-adopt skipped' }
else { Bad "dotfiles not ready -> guard-adopt $got (want skipped)" }
$script:DotfilesReady = $true

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($failures -gt 0) { Note "$failures contract check(s) failed"; exit 1 }
Note 'all guard-adopt contract checks passed'
