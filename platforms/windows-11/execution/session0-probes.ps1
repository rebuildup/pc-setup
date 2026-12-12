# Session-0 counter-example probes for pc-setup#520 / ADR-0037.
# Runs INSIDE a session-0 sshd session; cannot reach the interactive
# desktop by construction. WinWatch on session 1 is the evidence channel.
# Do not add desktop-crossing probes here.
$ErrorActionPreference = 'Continue'
Write-Output ("SESSIONID=" + [Diagnostics.Process]::GetCurrentProcess().SessionId)
Add-Type -MemberDefinition '[DllImport("kernel32.dll")] public static extern bool AllocConsole(); [DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow();' -Name K32 -Namespace W520
Write-Output ("allocconsole=" + [W520.K32]::AllocConsole() + " hwnd=" + [W520.K32]::GetConsoleWindow())
Start-Sleep -Seconds 3
Write-Output '--- create-new-console via start'
$p = Start-Process -FilePath cmd.exe -ArgumentList '/c','ping -n 4 127.0.0.1 >nul' -PassThru
Write-Output ("spawned pid=" + $p.Id)
Start-Sleep -Seconds 6
Write-Output '--- wsl'
try { wsl.exe -e echo WSL-OK 2>&1 | Out-String | Write-Output } catch { Write-Output ("WSL-FAIL " + $_.Exception.Message) }
Write-Output 'S0-TESTS-DONE'
