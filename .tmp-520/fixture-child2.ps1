$base = 'C:\Users\rebui\src\pc-setup\.tmp-520'
"child-start $(Get-Date -Format o) pid=$PID console=$([System.Diagnostics.Process]::GetCurrentProcess().Id)" | Out-File "$base\child-proof.txt"
# grandchild that attaches to the inherited console
& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "'gc1' | Out-File '$base\gc1-proof.txt'"
# grandchild that explicitly creates a NEW console window (start without /b)
& "$env:SystemRoot\System32\cmd.exe" /c "start `"gc2`" /min cmd /c `"echo gc2 > `"$base\gc2-proof.txt`"`""
Start-Sleep -Seconds 12
"child-done $(Get-Date -Format o)" | Out-File -Append "$base\child-proof.txt"
