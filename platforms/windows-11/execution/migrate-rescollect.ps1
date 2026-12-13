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
  post-check below, not assumed.

  What it does:
    1. exports the existing task definition to a backup XML (restore
       artifact, kept machine-local under .tmp-520/task-backups)
    2. registers `\res-collect-s0` via `schtasks /np` (S4U = session 0,
       no stored password), every 4 min, LeastPrivilege, action =
       mise shim res.exe collect (stable path, no cmd/vbs)
    3. leaves the legacy `res-collect` task Disabled (does not delete)
    4. post-check: runs the task once and reports LastTaskResult +
       resources.sqlite3 mtime so DPAPI/credential failure is visible

  Rollback: Disable-ScheduledTask '\res-collect-s0'; the legacy task
  definition is untouched (re-enable it manually if needed).

.EXAMPLE
  .\migrate-res-collect.ps1
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
  [string]$TaskName = 'res-collect',
  [string]$NewTaskName = 'res-collect-s0',
  [string]$ResExe = "$env:LOCALAPPDATA\mise\shims\res.exe",
  [string]$BackupDir = 'C:\Users\rebui\src\pc-setup\.tmp-520\task-backups'
)

$ErrorActionPreference = 'Stop'

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
if (-not (Test-Admin)) { throw 'must run elevated (local admin) — S4U task registration requires it' }
if (-not (Test-Path -LiteralPath $ResExe)) { throw "res.exe shim not found: $ResExe" }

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

# 2. register session-0 S4U task --------------------------------------------------
# schtasks /np = S4U logon (session 0, no stored password). /sc minute /mo 4
# reproduces the original PT4M cadence without PS5.1 trigger quirks.
$user = "$env:USERDOMAIN\$env:USERNAME"
$tr = '"' + $ResExe + '" collect'
if ($PSCmdlet.ShouldProcess("\$NewTaskName (S4U, $tr every 4min)", 'register session-0 task')) {
  & schtasks.exe /create /tn "\$NewTaskName" /tr $tr /sc minute /mo 4 `
    /ru $user /np /rl limited /f | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "schtasks /create failed (exit=$LASTEXITCODE)" }
  Write-Host "registered \$NewTaskName (S4U -> session 0, every 4 min)"
}

# 3. post-check: single run + evidence ------------------------------------------------
if ($PSCmdlet.ShouldProcess('\res-collect-s0', 'run once for verification')) {
  Start-ScheduledTask -TaskName $NewTaskName
  Start-Sleep -Seconds 5
  $info = Get-ScheduledTaskInfo -TaskName $NewTaskName
  $db = "$env:LOCALAPPDATA\res\resources.sqlite3"
  $dbAge = if (Test-Path $db) { ((Get-Date) - (Get-Item $db).LastWriteTime).TotalMinutes } else { -1 }
  Write-Host "LastTaskResult=$($info.LastTaskResult)  sqlite3 age(min)=$([math]::Round($dbAge,1))"
  if ($info.LastTaskResult -ne 0) {
    Write-Warning "task result non-zero — res.exe may need credentials unavailable under S4U (DPAPI). Check res.exe requirements; rollback: Disable-ScheduledTask '$NewTaskName'"
  } else {
    Write-Host 'session-0 res-collect verified. Legacy res-collect remains Disabled (delete via #528 approval if desired).'
  }
}
