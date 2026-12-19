#requires -Version 5.1
# Per-task verification for #528 reclamation (read-only + XML export).
# For each delete candidate: export definition XML (restore artifact),
# extract action target(s), check existence on disk, record state/triggers.
[CmdletBinding()]
param(
  [string]$Inventory = 'C:\Users\rebui\src\pc-setup-520\platforms\windows-11\execution\tasks-inventory.csv',
  [string]$BackupDir = 'C:\Users\rebui\src\pc-setup\.tmp-520\task-backups',
  [string]$OutCsv = 'C:\Users\rebui\src\pc-setup\.tmp-520\task-verify.csv'
)
$ErrorActionPreference = 'Continue'
New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null

$rows = Import-Csv $Inventory
$pattern = '^(tmp-|ty-|pv-|fbprobe|TaskTest|cpui|HT3|typlus|FBVerify|Diag|hox|a8n|Hermes|FBInteractiveRun)'
$candidates = @($rows | Where-Object {
  ($_.Name -match $pattern -or $_.Name -eq 'SecurityPathGuard-Every5Min') -and
  $_.Name -notmatch 'IdoBata'
})
Write-Host "candidates: $($candidates.Count)"

$results = foreach ($t in $candidates) {
  $name = $t.Name
  $xml = $null; $exportErr = ''
  try { $xml = Export-ScheduledTask -TaskName $name -ErrorAction Stop } catch { $exportErr = $_.Exception.Message }
  if ($xml) {
    $safe = ($name -replace '[^\w\-\.]', '_')
    $xml | Out-File (Join-Path $BackupDir "$safe.xml") -Encoding utf8
  }
  $cmd = ''; $args = ''
  if ($xml) {
    if ($xml -match '<Command>([^<]*)</Command>') { $cmd = $Matches[1] }
    if ($xml -match '<Arguments>([^<]*)</Arguments>') { $args = $Matches[1] }
  }
  # candidate absolute paths in Command + Arguments
  $paths = @()
  foreach ($m in [regex]::Matches("$cmd $args", '[A-Za-z]:\\[^"''<>|*?]+')) {
    $p = $m.Value.TrimEnd('\').Trim()
    if ($p.Length -gt 3) { $paths += $p }
  }
  $missing = @(); $existing = @()
  foreach ($p in ($paths | Select-Object -Unique)) {
    # strip surrounding quotes already handled by regex; check existence
    $pp = $p.Trim('"')
    if (Test-Path -LiteralPath $pp) { $existing += $pp } else { $missing += $pp }
  }
  $cmdExists = if ($cmd -match '^[A-Za-z]:\\') { Test-Path -LiteralPath ($cmd.Trim('"')) } else { $null }
  [pscustomobject]@{
    Name          = $name
    State         = $t.State
    LogonType     = $t.LogonType
    LastRun       = $t.LastRun
    NextRun       = $t.NextRun
    LastResult    = $t.LastResult
    Command       = $cmd
    Arguments     = ($args.Substring(0, [Math]::Min(200, $args.Length)))
    CmdExists     = $cmdExists
    PathsExisting = ($existing -join ';')
    PathsMissing  = ($missing -join ';')
    Exported      = [bool]$xml
    ExportError   = $exportErr
  }
}
$results | Export-Csv $OutCsv -NoTypeInformation -Encoding utf8
Write-Host "wrote $OutCsv ($($results.Count) rows)"
$results | Group-Object { if ($_.NextRun) {'has-nextrun'} elseif (-not $_.Exported) {'export-failed'} else {'no-nextrun'} } | Format-Table Name,Count -Auto
