#requires -Version 5.1
<#
.SYNOPSIS
  Open an interactive session-0 shell from a session-1 frontend terminal.

.DESCRIPTION
  ADR-0037 §2 / pc-setup#525: the human-facing terminal stays in session 1
  (Windows Terminal tab, herdr pane view, etc.) while the execution body —
  shell, agent/harness, and all descendants — runs inside the session-0
  OpenSSH service (sshd :22). ConPTY is allocated by sshd inside session 0;
  it is a transport mechanism, not the isolation boundary (session
  isolation is).

  Run this from any session-1 terminal. Inside the session-0 shell, start
  agents normally (devin, herdr client attach, mise/bun tooling). Their
  entire process tree stays in session 0 and cannot create windows on the
  interactive desktop.

.EXAMPLE
  pwsh platforms/windows-11/execution/attach-session0.ps1
#>
[CmdletBinding()]
param(
  # SSH destination. Defaults to the canonical device-windows entry from
  # the dotfiles devices.conf (tailnet IP, port 22, dedicated key).
  [string]$Destination = 'device-windows',
  [string]$SshConfig = "$env:USERPROFILE\.ssh\config",
  [string]$ExtraArgs = ''
)

$ssh = Get-Command ssh.exe -ErrorAction Stop
$argList = @('-tt')
if ($ExtraArgs) { $argList += $ExtraArgs.Split(' ', [StringSplitOptions]::RemoveEmptyEntries) }
$argList += $Destination

& $ssh.Source @argList
exit $LASTEXITCODE
