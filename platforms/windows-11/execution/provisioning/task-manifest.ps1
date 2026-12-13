#requires -Version 5.1
<#
.SYNOPSIS
  Build the machine-readable deletion manifest for the stale scheduled
  tasks approved under pc-setup#528 (task-reclamation.md).

.DESCRIPTION
  For every task name listed in -TaskListFile (one `schtasks /delete /tn
  "NAME" /f` line or bare name per line), the script:

    - re-reads the LIVE task definition (name, path, state, principal,
      logon type, action target) — the manifest is a point-in-time
      attestation, regenerate immediately before deletion
    - hashes the corresponding XML backup in -BackupDir (SHA256) so the
      restore artifact is bound to content, not just a filename
    - records whether the action target still exists on disk

  Output JSON contains: generatedUtc, host, tasks[], exclusions,
  restoreProcedure, credentialHandling.

  Credential handling: scheduled-task XML does NOT contain secrets, but
  action arguments may REFERENCE secret files (e.g. agent.key paths).
  Restoring a task restores references only; the referenced secret
  material is machine-local and is never exported into the manifest or
  Git. Do not commit the manifest if run with -IncludeSecrets is ever
  added — it is not, by design.

  Restore procedure (per task):
    schtasks /create /tn "<name>" /xml "<BackupDir>\<name>.xml"
  then re-verify state matches the manifest row.

.EXAMPLE
  .\task-manifest.ps1 -TaskListFile C:\Users\rebui\src\pc-setup\.tmp-520\delete-commands.txt `
                     -BackupDir C:\Users\rebui\src\pc-setup\.tmp-520\task-backups `
                     -OutFile C:\Users\rebui\src\pc-setup\.tmp-520\task-manifest.json
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$TaskListFile,
  [Parameter(Mandatory = $true)][string]$BackupDir,
  [Parameter(Mandatory = $true)][string]$OutFile
)

$ErrorActionPreference = 'Stop'

# Parse names: accept `schtasks /delete /tn "NAME" /f` or bare names.
$names = New-Object System.Collections.Generic.List[string]
foreach ($line in (Get-Content $TaskListFile)) {
  $l = $line.Trim()
  if (-not $l -or $l.StartsWith('#')) { continue }
  if ($l -match '/tn\s+"?([^"\s]+)"?') { $names.Add($Matches[1]) }
  elseif ($l -match '^\\?([A-Za-z0-9_\-\.]+)$') { $names.Add($Matches[1]) }
}
if ($names.Count -eq 0) { throw "no task names parsed from $TaskListFile" }

# Enumerate once: per-name Get-ScheduledTask -TaskName re-scans the whole
# store each call (~seconds × hundreds of tasks). Match by TaskName,
# case-insensitive, across all paths.
$allTasks = @{}
Get-ScheduledTask -ErrorAction SilentlyContinue | ForEach-Object {
  $allTasks[$_.TaskName.ToLowerInvariant()] = $_
}

$tasks = New-Object System.Collections.Generic.List[object]
$missingBackup = New-Object System.Collections.Generic.List[string]
$missingTask = New-Object System.Collections.Generic.List[string]

foreach ($name in $names) {
  $t = $allTasks[$name.ToLowerInvariant()]
  $action = if ($t -and $t.Actions) { $t.Actions[0] } else { $null }
  $target = if ($action) { $action.Execute } else { '' }
  $targetExists = if ($target -and (Test-Path -LiteralPath $target -ErrorAction SilentlyContinue)) { $true } else { $false }

  $backupFile = Join-Path $BackupDir "$name.xml"
  $hash = ''
  if (Test-Path -LiteralPath $backupFile) {
    $hash = (Get-FileHash -LiteralPath $backupFile -Algorithm SHA256).Hash
  } else { $missingBackup.Add($name) }

  if (-not $t) { $missingTask.Add($name) }

  $tasks.Add([pscustomobject]@{
    name           = $name
    path           = if ($t) { $t.TaskPath } else { '' }
    state          = if ($t) { "$($t.State)" } else { 'ABSENT' }
    principal      = if ($t) { $t.Principal.UserId } else { '' }
    logonType      = if ($t) { "$($t.Principal.LogonType)" } else { '' }
    actionExecute  = $target
    actionArgs     = if ($action) { $action.Arguments } else { '' }
    targetExists   = $targetExists
    xmlBackup      = "$name.xml"
    xmlBackupSha256 = $hash
    running        = if ($t -and $t.State -eq 'Running') { $true } else { $false }
  })
}

$manifest = [ordered]@{
  schemaVersion  = 1
  issue          = 'pc-setup#528'
  generatedUtc   = (Get-Date).ToUniversalTime().ToString('o')
  host           = $env:COMPUTERNAME
  taskCount      = $tasks.Count
  tasks          = $tasks.ToArray()
  warnings       = @{
    missingBackup = @($missingBackup)
    absentTasks   = @($missingTask)
  }
  exclusions     = @(
    'vendor-thirdparty (70): Adobe/NVIDIA/Vivaldi/Zoom/QuickShare/SoftLanding/PowerToys',
    'gha-runner (3): GHActionsRunner-* — already session-0 S4U, certified-exec',
    'win-sshd-retired (3): Herdr* — separate #527 removal after soak',
    'IdoBata-* — reclassified agent-user-automation, NOT in delete set',
    'res-collect / SecurityPathGuard — containment-disabled bucket, separate disposition'
  )
  restoreProcedure = @(
    'per task: schtasks /create /tn "<name>" /xml "<BackupDir>\<name>.xml"',
    're-verify state/principal against this manifest row after restore',
    'pre-delete: re-export live XML and diff against xmlBackupSha256; abort on mismatch'
  )
  credentialHandling = @(
    'task XML contains no secrets; action args may reference secret file PATHS',
    'referenced secrets (agent.key etc.) are machine-local, never exported here or to Git',
    'restoring a task restores references only — secrets must already exist on the machine'
  )
}

$manifest | ConvertTo-Json -Depth 6 | Set-Content $OutFile -Encoding utf8
Write-Host "manifest: $OutFile"
Write-Host "tasks=$($tasks.Count) missingBackup=$($missingBackup.Count) absent=$($missingTask.Count)"
if ($missingBackup.Count -gt 0) { Write-Warning "missing backups: $($missingBackup -join ', ')" }
if ($missingTask.Count -gt 0) { Write-Warning "tasks absent on live system: $($missingTask -join ', ')" }
