# Ensure the per-user herdr server runs as a detached daemon (Issue #513).
#
# Runs from the HerdrServer scheduled task (install-server.ps1) at logon and on
# a short repeat interval. The task itself lives inside Task Scheduler's
# kill-on-close job object, so `herdr server` started directly from the task is
# NOT a detached daemon: `herdr status server --json` reports
# detached_server_daemon=false and `herdr machine add` rejects the host.
#
# This script reproduces herdr's own daemon contract (src/platform/windows.rs,
# launch_server_daemon_command): when the launcher sits in a kill-on-close job,
# upstream spawns the server through WMI Win32_Process.Create with
# DETACHED_PROCESS. The WMI provider creates the process in session 0 outside
# every job, with no console — exactly what
# current_process_is_detached_server_daemon() requires.
#
# Two details measured on Windows 11 build 29716 (2026-12-12):
#   - CREATE_BREAKAWAY_FROM_JOB from the task fails with ERROR_ACCESS_DENIED;
#     the task job does not permit breakaway in practice, so WMI is the only
#     working escape.
#   - Spawning through the mise SHIM (`mise\shims\herdr.exe`) leaves the real
#     server with a console and detached_server_daemon stays false. The real
#     binary (`mise which herdr`) must be spawned directly.
#
# The script never stops a running server: a non-detached legacy server keeps
# its panes until an operator drains it. Stable herdr v0.9.5 has no standalone
# server-handoff command (`herdr update --handoff` only covers binary update),
# so cutover is: stop the legacy server (its panes terminate), then this
# script respawns a detached one.
# Status: 0 ok/already-detached, 2 pending cutover, 1 error.
#
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param(
    # Named herdr session to ensure. Empty = default session.
    [string]$Session = '',
    # herdr binary override; default resolves `mise which herdr` and refuses
    # shim paths.
    [string]$HerdrExe = '',
    [int]$StatusTimeoutSeconds = 20
)

$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) '..\paths\psModulePath.ps1') 2>$null

function Write-Step([string]$Message) {
    Write-Host ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message)
}

function Resolve-HerdrExe {
    param([string]$Explicit)
    if ($Explicit) {
        if (-not (Test-Path -LiteralPath $Explicit)) { throw "herdr exe not found: $Explicit" }
        return (Resolve-Path -LiteralPath $Explicit).Path
    }
    $miseWhich = Get-Command mise -ErrorAction SilentlyContinue
    if ($miseWhich) {
        $resolved = & mise which herdr 2>$null
        if ($LASTEXITCODE -eq 0 -and $resolved -and (Test-Path -LiteralPath $resolved)) {
            return $resolved
        }
    }
    $cmd = Get-Command herdr -ErrorAction SilentlyContinue
    if (-not $cmd) { throw 'herdr not found on PATH and `mise which herdr` failed' }
    $path = $cmd.Source
    if ($path -match '\\mise\\shims\\') {
        throw "resolved herdr is a mise shim ($path); run `mise which herdr` or pass -HerdrExe. Spawning the shim leaves detached_server_daemon=false (rebuildup/pc-setup#513)"
    }
    return $path
}

function Get-ServerStatusJson {
    param([string]$Exe, [string]$SessionName)
    $sessionArgs = @()
    if ($SessionName) { $sessionArgs = @('--session', $SessionName) }
    $out = & $Exe @sessionArgs status server --json 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
    try { return ($out | ConvertFrom-Json) } catch { return $null }
}

function New-DetachedServerSpawn([string]$Exe, [string]$SessionName) {
    # Mirrors herdr's WMI spawn: Win32_Process.Create with DETACHED_PROCESS.
    # WMI places the child in session 0 outside the caller's job object.
    $startup = ([wmiclass]'Win32_ProcessStartup').CreateInstance()
    $startup.Properties['CreateFlags'].Value = 8  # DETACHED_PROCESS
    $commandLine = '"' + $Exe + '"'
    if ($SessionName) { $commandLine += ' --session ' + $SessionName }
    $commandLine += ' server'
    $proc = [wmiclass]'Win32_Process'
    $result = $proc.Create($commandLine, $env:USERPROFILE, $startup)
    if ($result.ReturnValue -ne 0) {
        throw "Win32_Process.Create returned $($result.ReturnValue) for: $commandLine"
    }
    return [int]$result.ProcessId
}

$exe = Resolve-HerdrExe -Explicit $HerdrExe
$sessionArgs = @()
if ($Session) { $sessionArgs = @('--session', $Session) }

$status = Get-ServerStatusJson -Exe $exe -SessionName $Session
if ($null -eq $status -or -not $status.running) {
    $pid = New-DetachedServerSpawn -Exe $exe -SessionName $Session
    Write-Step "spawned detached herdr server pid=$pid session='$Session' exe=$exe"
    $deadline = (Get-Date).AddSeconds($StatusTimeoutSeconds)
    do {
        Start-Sleep -Seconds 2
        $status = Get-ServerStatusJson -Exe $exe -SessionName $Session
    } while ($null -eq $status -and (Get-Date) -lt $deadline)
} else {
    Write-Step "herdr server already running pid-unknown session='$Session'"
}

if ($null -eq $status) {
    Write-Step 'server did not report status in time'
    exit 1
}

$detached = $false
if ($status.capabilities -and ($status.capabilities.PSObject.Properties.Name -contains 'detached_server_daemon')) {
    $detached = [bool]$status.capabilities.detached_server_daemon
}

if ($detached) {
    Write-Step "detached_server_daemon=true session='$Session' — ok"
    exit 0
}

Write-Step "detached_server_daemon=false session='$Session' — legacy non-detached server still owns the session; cutover requires stopping it (panes terminate) then re-running this script"
exit 2
