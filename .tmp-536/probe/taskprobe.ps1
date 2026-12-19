$out = "C:\Users\rebui\Desktop\pc-setup-536\.tmp-536\probe"
$m = Get-ProcessMitigation -Id $PID
$s = $m | Out-String
if ($s -match '(?s)Redirection Trust:.*?Enforce\s*:\s*(\w+)') { $rt = $Matches[1] } else { $rt = 'none' }
"taskPID=$PID RT=$rt parent=$((Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId)" | Out-File -Encoding utf8 "$out\rt-task.txt"
$r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine="powershell -NoProfile -ExecutionPolicy Bypass -File $out\rt2.ps1"}
"wmi-create ret=$($r.ReturnValue) pid=$($r.ProcessId)" | Out-File -Append -Encoding utf8 "$out\rt-task.txt"
Start-Sleep -Seconds 4
