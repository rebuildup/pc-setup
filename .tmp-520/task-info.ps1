$ErrorActionPreference = 'Continue'
$names = @('cpui-dwchk','cpui-dwfull','cpui-dwfull2','cpui-dwshot','cpui-enum','cpui-enumimm','cpui-fg','cpui-findwin','cpui-ime','cpui-imeact','cpui-imecycle','cpui-imev','cpui-immassoc','cpui-launch938','cpui-notepad','cpui-nptest','cpui-pty1','cpui-pty2','cpui-pty3','cpui-si','cpui-tsf','cpui-wake','CPUI1047-Launch','CPUI1047-Run','cpui1047b','cpui1047i','cpui1047i2','cpui1047i3','cpui1047srv','DiagSpawn513','DiagSpawnProbe','DiagSpawnWmi','DiagSpawnWmi2','DiagSshdDirect','FBInteractiveRun','fbprobe','FBVerify0126','FBVerify0126fc1543fa','FBVerify026','FBVerify026b','hox744click','hox744launch','hox938srv','HOX990-Launch','hoxay-electron-cap','HT3I-Final','HT3I-Launch','HT3I-Perf','HT3I-Update','HT3I-Update2','HT3J-Debug','HT3J-Perf','HT3J-Update','HT3Z-Debug','HT3Z-Draft','HT3Z-HerdrZw','HT3Z-Launch','HT3Z-Update','HT3Z2-Debug','HT3Z2-Restart','HT3Z2-Restart2','HT3Z2-Restore','HT3Z2-Rollback','HT3Z2-Update')
$rows = foreach ($n in $names) {
  $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
  if ($t) {
    $i = $t | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
    $trig = ($t.Triggers | ForEach-Object { $_.CimClass.CimClassName -replace 'MSFT_Task','' -replace 'Trigger','' }) -join ','
    [pscustomobject]@{
      Task=$n; State=$t.State; LastRun=$i.LastRunTime; LastResult=$i.LastTaskResult
      NextRun=$i.NextRunTime; Triggers=$trig
      Principal=$t.Principal.LogonType; UserId=$t.Principal.UserId
      Hidden=$t.Settings.Hidden; DisallowStartIfOnBatteries=$t.Settings.DisallowStartIfOnBatteries
    }
  }
}
$rows | Sort-Object LastRun -Descending | Format-Table -AutoSize | Out-String -Width 250
$rows | Export-Csv -NoTypeInformation 'C:\Users\rebui\src\pc-setup\.tmp-520\task-info.csv'
"count=$($rows.Count)"
