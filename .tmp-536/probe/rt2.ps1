$out = "C:\Users\rebui\Desktop\pc-setup-536\.tmp-536\probe"
$m = Get-ProcessMitigation -Id $PID
$s = $m | Out-String
if ($s -match '(?s)Redirection Trust:.*?Enforce\s*:\s*(\w+)') { $rt = $Matches[1] } else { $rt = 'none' }
$p = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
"wmiChildPID=$PID RT=$rt parent=$($p.ParentProcessId) parentName=$($p.ParentProcessId)" | Out-File -Encoding utf8 "$out\rt-wmi2.txt"
