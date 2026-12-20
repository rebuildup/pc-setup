# Install, refresh, or remove the per-user Scheduled Task that keeps the herdr
# server alive as a detached daemon (Issue #513).
#
#   install-server.ps1                       install or refresh
#   install-server.ps1 -Uninstall            remove the task
#   install-server.ps1 -Interval SECONDS     repeat interval (default 300)
#
# The task runs ensure-server.ps1 at user logon and on a short repeat interval.
# It replaces the unmanaged launcher that used to live at
# C:\Users\rebui\.herdr\runtime\herdr-server-task.* — those files are left in
# place for rollback and are never executed by this installer.
#
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [ValidateRange(60, 3600)]
    [int]$Interval = 300
)

$ErrorActionPreference = 'Stop'

$taskName = 'HerdrServer'
$marker = 'managed-by: rebuildup/pc-setup platforms/windows-11/herdr/install-server.ps1'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ensureScript = Join-Path $scriptDir 'ensure-server.ps1'
if (-not (Test-Path -LiteralPath $ensureScript)) { throw "ensure-server.ps1 not found next to installer: $ensureScript" }
$userId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
if (-not $userId) { throw 'could not determine the current Windows identity.' }

function Get-ManagedTask {
    Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
}

function Test-ManagedTask {
    param($Task)
    if ($null -eq $Task) { return $false }
    return ([string]$Task.Description).Contains($marker)
}

if ($Uninstall) {
    $task = Get-ManagedTask
    if ($null -ne $task -and -not (Test-ManagedTask $task)) {
        throw "refusing to remove unmanaged scheduled task: $taskName"
    }
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "removed scheduled task $taskName"
    exit 0
}

$existing = Get-ManagedTask
if ($null -ne $existing -and -not (Test-ManagedTask $existing)) {
    # The unmanaged launcher owns this name today. Adopt the name but keep its
    # payload untouched: the old action is replaced, the old script files stay
    # for rollback, and the running server is never stopped here.
    Write-Host "adopting unmanaged scheduled task $taskName (payload replaced; .herdr\runtime files kept for rollback)"
}

$psArgs = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ensureScript + '"'
$silentBinDir = Join-Path $env:LOCALAPPDATA 'pc-setup\bin'
$silentExe = Join-Path $silentBinDir 'SilentExec.exe'
$silentSrc = Join-Path (Split-Path -Parent $scriptDir) 'monitor\SilentExec.cs'
$csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $silentExe) -and (Test-Path -LiteralPath $silentSrc) -and (Test-Path -LiteralPath $csc)) {
    New-Item -ItemType Directory -Force -Path $silentBinDir | Out-Null
    & $csc /nologo /target:winexe ("/out:" + $silentExe) $silentSrc | Out-Null
}
if (Test-Path -LiteralPath $silentExe) {
    $action = New-ScheduledTaskAction -Execute $silentExe -Argument ('powershell.exe ' + $psArgs)
}
else {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $psArgs
}

$logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
$repeatTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Seconds $Interval) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

$principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $taskName -Action $action `
    -Trigger @($logonTrigger, $repeatTrigger) -Settings $settings -Principal $principal `
    -Description $marker -Force | Out-Null

Write-Host "installed scheduled task $taskName (Limited, interval ${Interval}s, ensure=$ensureScript)"
