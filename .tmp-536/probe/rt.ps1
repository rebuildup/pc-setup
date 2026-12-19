$m = Get-ProcessMitigation -Id $PID
$s = $m | Out-String
if ($s -match '(?s)Redirection Trust:.*?Enforce\s*:\s*(\w+)') { $rt = $Matches[1] } else { $rt = 'none' }
"PID=$PID RT=$rt" | Out-File -Encoding utf8 "C:\Users\rebui\Desktop\pc-setup-536\.tmp-536\probe\rt-wmi.txt"
