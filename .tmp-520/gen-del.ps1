Import-Csv 'C:\Users\rebui\src\pc-setup\.tmp-520\task-verify.csv' | ForEach-Object {
  'schtasks /delete /tn "' + $_.Name + '" /f'
} | Set-Content 'C:\Users\rebui\src\pc-setup\.tmp-520\delete-commands.txt' -Encoding ascii
