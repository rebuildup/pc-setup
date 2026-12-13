#requires -Version 5.1
<#
.SYNOPSIS
  Migrate `res-collect` (rebuildup/res resource telemetry, PT4M) from an
  InteractiveToken session-1 task to a session-0 S4U task
  (pc-setup#526 / ADR-0037 / task-reclamation.md).

.DESCRIPTION
  ADMIN REQUIRED. Run ONCE from an elevated shell. Idempotent.

  The current task launches `wscript run-hidden.vbs` -> `cmd /c res
  collect` under InteractiveToken: the cmd console is post-hoc hidden
  (non-compliant route, currently Disabled since containment). res.exe
  is a local telemetry collector (writes %LOCALAPPDATA%\res\
  resources.sqlite3); it does not use DPAPI, so the S4U constraint
  (no DPAPI master key) does not apply — but this is verified by the
  post-checks below, not assumed.

  What it does:
    1. exports the existing task definition to a backup XML (restore
       artifact, kept machine-local under the backup dir)
    2. verifies any pre-existing `\res-collect-s0` is OUR task (action +
       principal match); refuses to overwrite a foreign task
    3. registers `\res-collect-s0` via `schtasks /np` (S4U = session 0,
       no stored password), every 4 min, LeastPrivilege, action =
       res.exe collect (stable path, no cmd/vbs)
    4. leaves the legacy `res-collect` task Disabled (does not delete,
       does NOT re-enable it on rollback — the legacy route is the
       non-compliant one)
    5. post-checks: waits for run completion, asserts LastTaskResult,
       principal (S4U + expected user), and reports resources.sqlite3
       mtime delta as execution evidence

  On post-check failure the new task is Disabled again (safe stop);
  the legacy task stays Disabled — rollback never resurrects the
  dangerous route.

  Rollback: Disable-ScheduledTask '\res-collect-s0'. To restore
  telemetry you must re-enable the legacy task MANUALLY after
  re-certifying it — this script will not do that for you.

.EXAMPLE
  .\migrate-rescollect.ps1
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
  [string]$TaskName = 'res-collect',
  [string]$NewTaskName = 'res-collect-s0',
  [string]$ResExe = "$env:LOCALAPPDATA\mise\shims\res.exe",
  [string]$BackupDir = 'C:\Users\rebui\src\pc-setup\.tmp-520\task-backups',
  [int]$RunTimeoutSec = 120
)

$ErrorActionPreference = 'Stop'

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
if (-not (Test-Admin)) { throw 'must run elevated (local admin) — S4U task registration requires it' }
if (-not (Test-Path -LiteralPath $ResExe)) { throw "res.exe shim not found: $ResExe" }

$user = "$env:USERDOMAIN\$env:USERNAME"
$db = "$env:LOCALAPPDATA\res\resources.sqlite3"

# 1. backup existing definition -------------------------------------------------
New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
  $xml = Export-ScheduledTask -TaskName $TaskName
  $xml | Out-File (Join-Path $BackupDir "$TaskName.xml") -Encoding utf8
  Write-Host "backed up \$TaskName -> $BackupDir\$TaskName.xml (state=$($existing.State))"
} else {
  Write-Warning "task \$TaskName not found; continuing with fresh registration"
}

# 2. ownership check: a pre-existing \res-collect-s0 must be OUR task -----------
$prior = Get-ScheduledTask -TaskName $NewTaskName -ErrorAction SilentlyContinue
if ($prior) {
  $priorAction = ($prior.Actions | Select-Object -First 1).Execute
  $priorLogon  = $prior.Principal.LogonType
  $priorUser   = $prior.Principal.UserId
  $ours = ($priorAction -ieq $ResExe -or $priorAction -like "*$ResExe*") -and
          ($priorLogon -eq 'S4U') -and ($priorUser -ieq $user)
  if (-not $ours) {
    throw "task \$NewTaskName already exists and does NOT match this migration (action=$priorAction logon=$priorLogon user=$priorUser) — refusing to overwrite a foreign task"
  }
  Write-Host "\$NewTaskName already exists as our S4U task — re-registering idempotently"
}

# 3. register session-0 S4U task --------------------------------------------------
# schtasks /np = S4U logon (session 0, no stored password). /sc minute /mo 4
# reproduces the original PT4M cadence without PS5.1 trigger quirks.
$tr = '"' + $ResExe + '" collect'
if ($PSCmdlet.ShouldProcess("\$NewTaskName (S4U, $tr every 4min)", 'register session-0 task')) {
  # /f only reached after ownership check above proved the task is ours
  # (or absent). Never overwrite a foreign task.
  & schtasks.exe /create /tn "\$NewTaskName" /tr $tr /sc minute /mo 4 `
    /ru $user /np /rl limited /f | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "schtasks /create failed (exit=$LASTEXITCODE)" }
  Write-Host "registered \$NewTaskName (S4U -> session 0, every 4 min)"
}

# 4. post-checks -------------------------------------------------------------------
function Stop-MigratedTask([string]$why) {
  Write-Warning "$why — disabling \$NewTaskName (safe stop). Legacy res-collect remains Disabled; it is NOT re-enabled automatically."
  Disable-ScheduledTask -TaskName $NewTaskName -ErrorAction SilentlyContinue | Out-Null
}

$dbMtimeBefore = if (Test-Path $db) { (Get-Item $db).LastWriteTimeUtc } else { [datetime]::MinValue }

if ($PSCmdlet.ShouldProcess('\res-collect-s0', 'run once for verification')) {
  $info0 = Get-ScheduledTask -TaskName $NewTaskName
  Write-Host "principal: user=$($info0.Principal.UserId) logon=$($info0.Principal.LogonType) runlevel=$($info0.Principal.RunLevel)"
  if ($info0.Principal.LogonType -ne 'S4U' -or $info0.Principal.UserId -ine $user) {
    Stop-MigratedTask "principal mismatch (expected S4U/$user)"
    throw 'post-check failed: wrong principal on migrated task'
  }

  Start-ScheduledTask -TaskName $NewTaskName
  # Wait for completion: state returns to Ready (or 0 for one-shot run).
  $deadline = (Get-Date).AddSeconds($RunTimeoutSec)
  $done = $false
  while ((Get-Date) -lt $deadline) {
    $t = Get-ScheduledTask -TaskName $NewTaskName
    $i = Get-ScheduledTaskInfo -TaskName $NewTaskName
    if ($t.State -ne 'Running' -and $i.LastRunTime -gt (Get-Date).AddMinutes(-2)) { $done = $true; break }
    Start-Sleep -Seconds 2
  }
  $info = Get-ScheduledTaskInfo -TaskName $NewTaskName
  $dbMtimeAfter = if (Test-Path $db) { (Get-Item $db).LastWriteTimeUtc } else { [datetime]::MinValue }
  $dbDeltaMin = if ($dbMtimeAfter -gt $dbMtimeBefore) { [math]::Round(($dbMtimeAfter - $dbMtimeBefore).TotalMinutes, 2) } else { 0 }
  Write-Host "completed=$done LastTaskResult=$($info.LastTaskResult) LastRun=$($info.LastRunTime) sqlite3 delta(min)=$dbDeltaMin"

  if (-not $done) { Stop-MigratedTask 'run did not complete within timeout'; throw 'post-check failed: task did not complete' }
  if ($info.LastTaskResult -ne 0) {
    Stop-MigratedTask "LastTaskResult=$($info.LastTaskResult) (res.exe may need credentials unavailable under S4U)"
    throw "post-check failed: LastTaskResult=$($info.LastTaskResult)"
  }
  Write-Host 'session-0 res-collect verified (S4U principal, result=0). Legacy res-collect remains Disabled (delete via #528 approval if desired).'
}
