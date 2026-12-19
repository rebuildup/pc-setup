# Single elevated entry point for Windows 11 machine-wide setup steps.
#
# Runs all Administrator-required steps in one elevated PowerShell session so
# bootstrap.ps1 only prompts UAC once:
#   1. Windows OpenSSH Server capability (required by user-level HerdrSshListener)
#   2. Keyboard Scancode Map (HKLM) via keyboard\applyScancodeMap.ps1 -Apply
#   3. Unattended recovery watchdog (SYSTEM + User tasks) via monitor\installWatchdog.ps1
#
# Usage:
#   applyElevated.ps1           # run directly (requires an elevated shell)
#   applyElevated.ps1 -Elevate  # self-relaunch once via UAC if not elevated
#
# Windows PowerShell 5.1 and PowerShell 7 compatible. Pure ASCII.
[CmdletBinding()]
param(
    [switch]$Elevate,
    [string]$LogFile = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 launched from a PowerShell 7 session inherits pwsh's
# PSModulePath, hiding 5.1 modules (Get-Acl, Import-PowerShellDataFile, etc.).
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $machineModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
    if ($machineModulePath) { $env:PSModulePath = $machineModulePath }
}

function Test-IsElevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsElevated)) {
    if (-not $Elevate) {
        throw 'Administrator privileges are required. Re-run in an elevated PowerShell or pass -Elevate.'
    }

    Write-Host '==> Requesting a single UAC elevation for OpenSSH Server, Scancode Map, and Watchdog setup...'
    $shellExe = (Get-Command powershell.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $logDir = Join-Path $env:LOCALAPPDATA 'pc-setup\state\logs'
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    $logFile = Join-Path $logDir 'apply-elevated.log'
    if (Test-Path -LiteralPath $logFile) { Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue }
    $argsList = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', ('"' + $PSCommandPath + '"'),
        '-LogFile', ('"' + $logFile + '"')
    )
    $proc = Start-Process -FilePath $shellExe -ArgumentList $argsList -Verb RunAs -Wait -PassThru
    if (Test-Path -LiteralPath $logFile) {
        Get-Content -LiteralPath $logFile | ForEach-Object { Write-Host $_ }
    }
    if ($proc.ExitCode -ne 0) {
        throw "Elevated Windows setup exited with code $($proc.ExitCode)."
    }
    exit 0
}

if ($LogFile) {
    try { Start-Transcript -Path $LogFile -Force | Out-Null } catch { }
}

$winDir = Split-Path -Parent $PSScriptRoot
$scancodeScript = Join-Path $winDir 'keyboard\applyScancodeMap.ps1'
$watchdogScript = Join-Path $winDir 'monitor\installWatchdog.ps1'
$sshdPath = 'C:\Windows\System32\OpenSSH\sshd.exe'
$failures = New-Object System.Collections.Generic.List[string]

if (-not (Test-Path -LiteralPath $sshdPath)) {
    Write-Host '==> Installing Windows OpenSSH Server capability (for HerdrSshListener)'
    try {
        Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
        if (-not (Test-Path -LiteralPath $sshdPath)) {
            throw "OpenSSH.Server capability completed but $sshdPath is still absent."
        }
        Write-Host "ok      OpenSSH Server installed ($sshdPath)"
    }
    catch {
        Write-Warning "OpenSSH Server install failed: $($_.Exception.Message)"
        [void]$failures.Add('openssh-server')
    }
}
else {
    Write-Host "ok      OpenSSH Server already present ($sshdPath)"
}

if (Test-Path -LiteralPath $scancodeScript) {
    Write-Host '==> Applying Windows Keyboard Scancode Map (Onishi + F1/CapsLock)'
    try {
        & $scancodeScript -Apply
    }
    catch {
        Write-Warning "Scancode Map apply failed: $($_.Exception.Message)"
        [void]$failures.Add('scancode-map')
    }
}

if (Test-Path -LiteralPath $watchdogScript) {
    Write-Host '==> Installing unattended recovery watchdog tasks'
    try {
        & $watchdogScript
    }
    catch {
        Write-Warning "Watchdog install failed: $($_.Exception.Message)"
        [void]$failures.Add('watchdog')
    }
}

if ($failures.Count -gt 0) {
    if ($LogFile) { try { Stop-Transcript | Out-Null } catch { } }
    throw "Elevated setup completed with failures: $($failures -join ', ')"
}

Write-Host 'Elevated Windows setup complete. Reboot Windows once for Scancode Map to take effect.'
if ($LogFile) { try { Stop-Transcript | Out-Null } catch { } }
