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
$authKeysTemplate = Join-Path $winDir 'ssh\payload\authorized_keys'
$sshdPath = 'C:\Windows\System32\OpenSSH\sshd.exe'
$failures = New-Object System.Collections.Generic.List[string]

if (-not (Test-Path -LiteralPath $sshdPath)) {
    Write-Host '==> Installing Windows OpenSSH Server capability (Session-0 sshd)'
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

# Configure Session-0 sshd service (:22) with device public keys so incoming
# SSH/Herdr/remote agent sessions never allocate Session-1 desktop consoles
# (pc-setup#520 / #527). Retire any legacy Session-1 :22222 listener tasks.
if (Test-Path -LiteralPath $sshdPath) {
    Write-Host '==> Configuring Session-0 OpenSSH Server (:22) and authorized keys'
    try {
        $sshDir = Join-Path $env:ProgramData 'ssh'
        New-Item -ItemType Directory -Force -Path $sshDir | Out-Null
        $adminKeysPath = Join-Path $sshDir 'administrators_authorized_keys'
        $existingLines = New-Object System.Collections.Generic.List[string]
        if (Test-Path -LiteralPath $adminKeysPath) {
            foreach ($line in Get-Content -LiteralPath $adminKeysPath -ErrorAction SilentlyContinue) {
                $trimmed = $line.Trim()
                if ($trimmed) { [void]$existingLines.Add($trimmed) }
            }
        }
        if (Test-Path -LiteralPath $authKeysTemplate) {
            foreach ($line in Get-Content -LiteralPath $authKeysTemplate -ErrorAction SilentlyContinue) {
                if ($line -match '(ssh-ed25519\s+[A-Za-z0-9+/]+={0,2}(?:\s+.*)?)') {
                    $pubLine = $Matches[1].Trim()
                    $keyBlob = ($pubLine -split '\s+')[1]
                    $already = $false
                    foreach ($ex in $existingLines) {
                        if ($ex.Contains($keyBlob)) { $already = $true; break }
                    }
                    if (-not $already) { [void]$existingLines.Add($pubLine) }
                }
            }
        }
        if ($existingLines.Count -gt 0) {
            [IO.File]::WriteAllText($adminKeysPath, (($existingLines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))
            $acl = Get-Acl -LiteralPath $adminKeysPath
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($rule in @($acl.Access)) { [void]$acl.RemoveAccessRuleSpecific($rule) }
            foreach ($id in @('NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')) {
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($id, 'FullControl', 'Allow')))
            }
            Set-Acl -LiteralPath $adminKeysPath -AclObject $acl
            Write-Host "ok      Session-0 administrators_authorized_keys converged ($($existingLines.Count) keys)"
        }

        Set-Service -Name 'sshd' -StartupType Automatic
        $svc = Get-Service -Name 'sshd'
        if ($svc.Status -ne 'Running') {
            Start-Service -Name 'sshd'
        }
        if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH SSH Server (sshd)' `
                -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
        }
        Write-Host 'ok      Session-0 sshd service running (Automatic, port 22)'

        # Retire legacy Session-1 :22222 tasks so they cannot spawn desktop consoles.
        foreach ($legacyTask in @('HerdrSshListener', 'HerdrConsoleJanitor')) {
            $t = Get-ScheduledTask -TaskName $legacyTask -ErrorAction SilentlyContinue
            if ($null -ne $t) {
                Stop-ScheduledTask -TaskName $legacyTask -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $legacyTask -Confirm:$false -ErrorAction SilentlyContinue
                Write-Host "ok      retired legacy Session-1 task $legacyTask"
            }
        }
    }
    catch {
        Write-Warning "Session-0 sshd configuration failed: $($_.Exception.Message)"
        [void]$failures.Add('session0-sshd')
    }
}

# Ensure WSL2 features and Ubuntu distribution are provisioned (no forced reboot).
Write-Host '==> Ensuring WSL2 and Ubuntu distribution'
try {
    $rebootNeeded = $false
    foreach ($featName in @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform')) {
        $feat = Get-WindowsOptionalFeature -Online -FeatureName $featName -ErrorAction SilentlyContinue
        if ($null -ne $feat -and $feat.State -ne 'Enabled') {
            Write-Host "  enabling optional feature $featName..."
            $res = Enable-WindowsOptionalFeature -Online -FeatureName $featName -All -NoRestart -WarningAction SilentlyContinue
            if ($res -and $res.RestartNeeded) { $rebootNeeded = $true }
        }
    }
    $wslExe = Get-Command wsl.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($wslExe) {
        $savedEnc = [Console]::OutputEncoding
        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            [Console]::OutputEncoding = [Text.Encoding]::Unicode
            $distros = (& $wslExe.Source -l -q 2>$null | Out-String)
        }
        finally {
            $ErrorActionPreference = $prevPref
            [Console]::OutputEncoding = $savedEnc
        }
        if (-not $distros -or $distros -notmatch '(^|\s)Ubuntu(\s|$)') {
            if ($rebootNeeded) {
                Write-Host 'note    WSL2 optional features newly enabled; reboot Windows once, then run: wsl --install -d Ubuntu'
            }
            else {
                Write-Host '  installing WSL2 Ubuntu distribution (--no-launch)...'
                $prevPref = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    & $wslExe.Source --install -d Ubuntu --no-launch 2>&1 | ForEach-Object { Write-Host ([string]$_) }
                    $wslCode = $LASTEXITCODE
                }
                finally {
                    $ErrorActionPreference = $prevPref
                }
                if ($wslCode -eq 0) {
                    Write-Host 'ok      WSL2 Ubuntu installed'
                }
                else {
                    Write-Warning "wsl --install -d Ubuntu exited $wslCode (may require a reboot first)"
                }
            }
        }
        else {
            Write-Host 'ok      WSL2 Ubuntu already registered'
        }
    }
}
catch {
    Write-Warning "WSL2 provisioning failed: $($_.Exception.Message)"
    [void]$failures.Add('wsl2')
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
