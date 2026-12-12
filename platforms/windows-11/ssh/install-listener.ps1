# Install, refresh, or remove the user-level herdr SSH listener (win-sshd).
#
#   install-listener.ps1              deploy payload + register tasks
#   install-listener.ps1 -Uninstall   remove tasks (payload left in place)
#
# What it manages (all per-user, no elevation):
#   %USERPROFILE%\.ssh\win-sshd\           sshd_config, authorized_keys, host key,
#                                        start-sshd.ps1, console-janitor.ps1,
#                                        SshConsoleJanitor.cs, logs
#   %USERPROFILE%\.local\bin\              HerdrBridgeWrapper.exe,
#                                        ConsoleWindow.dll, SshConsoleJanitor.dll/.exe
#   Scheduled tasks (current user, ONLOGON + hardened):
#     HerdrSshListener      -> start-sshd.ps1 (sshd -D on tailnet IP:22222)
#     HerdrConsoleJanitor   -> console-janitor.ps1
#
# Port ownership contract (rebuildup/pc-setup#514): tailnet IP:22222 belongs
# to THIS listener exclusively. tailscale serve must never map 22222 — the
# service sshd on port 22 is the elevated admin lane and is a different
# endpoint. The watchdog ssh-listener lane reports a tailscaled-owned 22222
# as a conflict for operator resolution.
#
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param([switch]$Uninstall)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$payloadDir = Join-Path $scriptDir 'payload'
$configDir = Join-Path $env:USERPROFILE '.ssh\win-sshd'
$binDir = Join-Path $env:USERPROFILE '.local\bin'
$port = 22222
$marker = 'managed-by: rebuildup/pc-setup platforms/windows-11/ssh/install-listener.ps1'
$userId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
if (-not $userId) { throw 'could not determine the current Windows identity.' }

$taskSpecs = @(
    @{ Name = 'HerdrSshListener'; Script = 'start-sshd.ps1' },
    @{ Name = 'HerdrConsoleJanitor'; Script = 'console-janitor.ps1' }
)

function Get-ManagedTask {
    param([string]$Name)
    Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
}

function Test-ManagedTask {
    param($Task)
    if ($null -eq $Task) { return $false }
    return ([string]$Task.Description).Contains($marker)
}

if ($Uninstall) {
    foreach ($spec in $taskSpecs) {
        $task = Get-ManagedTask -Name $spec.Name
        if ($null -ne $task -and -not (Test-ManagedTask $task)) {
            throw "refusing to remove unmanaged scheduled task: $($spec.Name)"
        }
        Unregister-ScheduledTask -TaskName $spec.Name -Confirm:$false -ErrorAction SilentlyContinue
        Write-Host "removed scheduled task $($spec.Name)"
    }
    exit 0
}

# --- preflight -------------------------------------------------------------

$tailscale = Get-Command tailscale -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $tailscale) { throw 'tailscale CLI not found; the listener binds the tailnet IPv4.' }
$tsIp = (& $tailscale.Source ip -4 2>$null | Select-Object -First 1)
if (-not $tsIp -or $tsIp -notmatch '^\d+\.\d+\.\d+\.\d+$') { throw 'could not resolve tailscale IPv4.' }

$sshd = 'C:\Windows\System32\OpenSSH\sshd.exe'
if (-not (Test-Path -LiteralPath $sshd)) { throw "OpenSSH sshd not found at $sshd" }

New-Item -ItemType Directory -Force -Path $configDir, $binDir | Out-Null

# --- render config ---------------------------------------------------------

$render = {
    param([string]$TemplatePath, [string]$OutputPath)
    $text = Get-Content -LiteralPath $TemplatePath -Raw
    $text = $text.Replace('__TAILSCALE_IPV4__', $tsIp)
    $text = $text.Replace('__CONFIG_DIR__', ($configDir -replace '\\', '/'))
    $text = $text.Replace('__USERNAME__', ($env:USERNAME))
    $text = $text.Replace('__WRAPPER_EXE__', ($binDir -replace '\\', '/') + '/HerdrBridgeWrapper.exe')
    Set-Content -LiteralPath $OutputPath -Value $text -Encoding ascii -NoNewline
}

& $render (Join-Path $payloadDir 'sshd_config') (Join-Path $configDir 'sshd_config')
& $render (Join-Path $payloadDir 'authorized_keys') (Join-Path $configDir 'authorized_keys')

foreach ($f in @('start-sshd.ps1', 'console-janitor.ps1', 'SshConsoleJanitor.cs')) {
    Copy-Item -LiteralPath (Join-Path $payloadDir $f) -Destination (Join-Path $configDir $f) -Force
}

# --- host key (generate once, never overwrite) ------------------------------

$hostKey = Join-Path $configDir 'host_ed25519'
if (-not (Test-Path -LiteralPath $hostKey)) {
    $keygen = Get-ChildItem 'C:\Windows\System32\OpenSSH\ssh-keygen.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $keygen) { throw 'ssh-keygen.exe not found' }
    & $keygen.FullName -t ed25519 -f $hostKey -N '""' -C 'win-sshd herdr listener' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'host key generation failed' }
    Write-Host "generated host key $hostKey"
}

# --- compile payloads --------------------------------------------------------

$csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { throw "csc.exe not found at $csc" }

function Invoke-Csc {
    param([string]$Source, [string]$OutFile, [string[]]$ExtraArgs)
    $tmp = "$OutFile.new"
    $args = @('/nologo') + $ExtraArgs + @("/out:$tmp") + @($Source)
    & $csc @args | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tmp)) {
        throw "csc failed for $Source"
    }
    if (Test-Path -LiteralPath $OutFile) {
        Remove-Item -LiteralPath "$OutFile.old" -Force -ErrorAction SilentlyContinue
        Move-Item -LiteralPath $OutFile -Destination "$OutFile.old" -Force
    }
    Move-Item -LiteralPath $tmp -Destination $OutFile -Force
}

Invoke-Csc -Source (Join-Path $payloadDir 'HerdrBridgeWrapper.cs') `
    -OutFile (Join-Path $binDir 'HerdrBridgeWrapper.exe') -ExtraArgs @('/target:winexe')
Invoke-Csc -Source (Join-Path $payloadDir 'SshConsoleJanitor.cs') `
    -OutFile (Join-Path $binDir 'SshConsoleJanitor.dll') -ExtraArgs @('/target:library')
Invoke-Csc -Source (Join-Path $payloadDir 'SshConsoleJanitor.cs') `
    -OutFile (Join-Path $binDir 'SshConsoleJanitor.exe') -ExtraArgs @('/target:exe')

# ConsoleWindow.dll is only needed as a precompiled fast path; the payload
# scripts compile it in-memory when absent. Skip building it here.

# --- scheduled tasks ---------------------------------------------------------

$logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
$repeatTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes 5) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

# Hardened against the historical failure mode (task killed and never
# restarted): no battery limits, no execution cap, restart on failure, the
# periodic trigger is the watchdog, IgnoreNew prevents a second listener.
$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 5 `
    -RestartInterval (New-TimeSpan -Minutes 1)

$principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited

foreach ($spec in $taskSpecs) {
    $scriptPath = Join-Path $configDir $spec.Script
    if (-not (Test-Path -LiteralPath $scriptPath)) { throw "payload script missing: $scriptPath" }
    $existing = Get-ManagedTask -Name $spec.Name
    if ($null -ne $existing -and -not (Test-ManagedTask $existing)) {
        throw "refusing to adopt unmanaged scheduled task: $($spec.Name)"
    }
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '"')
    Register-ScheduledTask -TaskName $spec.Name -Action $action `
        -Trigger @($logonTrigger, $repeatTrigger) -Settings $settings -Principal $principal `
        -Description $marker -Force | Out-Null
    Write-Host "installed scheduled task $($spec.Name) -> $scriptPath"
}

Write-Host "ssh listener installed: ${tsIp}:$port (config: $configDir)"
