Start-Sleep -Seconds 10
"done $(Get-Date -Format o) pid=$PID" | Out-File -Encoding utf8 "C:\Users\rebui\src\pc-setup\.tmp-520\fixture-proof.txt"
