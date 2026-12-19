#requires -Version 5.1
<#
.SYNOPSIS
  Provision the svc-agent execution identity's toolchain (pc-setup#529).

.DESCRIPTION
  ADMIN REQUIRED. Run ONCE (idempotent) AFTER provision-identity.ps1 and
  arm-session0.ps1 staging. Gives svc-agent the same machine-global
  toolchain the interactive user has, through the supported channel —
  mise — instead of copying binaries:

    1. installs mise into the svc-agent profile (official
       `irm https://mise.run/powershell | iex`, run AS svc-agent via
       session-0 ssh so files land under C:\Users\svc-agent.*)
    2. copies the interactive user's machine-global mise config.toml
       (no user paths inside — verified) into the svc-agent profile
    3. runs `mise install` as svc-agent (downloads toolchains; slow,
       resumable — mise skips already-installed tools)
    4. optionally seeds `gh auth` from a token (-GhToken or
       -ReuseInteractiveGhToken) — never logged, piped over ssh stdin
    5. installs a WSL distro for svc-agent (`wsl --install -d Ubuntu
       --no-launch`) so Linux-targeted exec keeps working; the
       interactive user's distros are untouched

  All remote steps run through the dedicated svc-agent key over
  127.0.0.1:22 — the same route the exec boundary uses. Nothing is
  written to the interactive user's PATH, profile, or credential
  stores.

  NOTE: harness provider credentials are NOT handled here — they are
  injected at launch by dotfiles agent.ts via Infisical (Machine
  Identity + INFISICAL_TOKEN through arm -SecretsEnvFile). This script
  only makes the binaries resolvable.

.EXAMPLE
  .\provision-toolchain.ps1 -IdentityKey C:\Users\rebui\.ssh\id_agent_exec `
      -ReuseInteractiveGhToken
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
  [string]$IdentityName = 'svc-agent',
  [string]$SshTarget = '127.0.0.1',
  [int]$Port = 22,
  [Parameter(Mandatory = $true)][string]$IdentityKey,
  [string]$KnownHostsFile = '',
  # Interactive user's mise config to mirror (machine-global tool set).
  [string]$SourceMiseConfig = "$env:USERPROFILE\.config\mise\config.toml",
  # WSL: `wsl --install -d` fails for svc-agent (0x800705b3 — the Store
  # distro catalog is not per-user installable unelevated). The supported
  # path is `wsl --import` of an official Ubuntu cloud-image rootfs,
  # which registers a per-user distro without touching the interactive
  # user's distros. '' = skip.
  [string]$WslDistro = 'Ubuntu',
  [string]$WslRootfsUrl = 'https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64-root.tar.xz',
  # gh auth seeding: explicit token, or reuse the interactive user's
  # `gh auth token` output (requires this script to run where gh is
  # authenticated — i.e., the interactive session, not session-0).
  [SecureString]$GhToken = $null,
  [switch]$ReuseInteractiveGhToken,
  # Extra paths the execution identity must read (e.g. the dotfiles
  # checkout that hosts agent-remote.ts). Granted RX recursively via
  # icacls — requires this script to run elevated. '' = none.
  [string[]]$GrantReadPaths = @(),
  # Paths the execution identity must modify (its working repositories).
  # Granted Modify recursively via icacls — requires elevation.
  [string[]]$GrantWritePaths = @(),
  # git safe.directory entries for the svc-agent global config so it can
  # operate on checkouts owned by the interactive user. Wildcards allowed.
  [string[]]$GitSafeDirectories = @('C:/Users/*/src/*'),
  # Persistent headless herdr server for svc-agent (review/task routes
  # default to the herdr executor). dotfiles herdr.ts auto-starts an
  # ephemeral server per session; this task keeps workspaces/panes alive
  # across execs and reboots. S4U logon = session 0, no password stored.
  # '' disables.
  [string]$HerdrServerTaskName = 'svc-agent-herdr'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Resolve-KnownHosts {
  if ($KnownHostsFile -and (Test-Path $KnownHostsFile)) { return $KnownHostsFile }
  foreach ($c in @(
      'C:\ProgramData\pc-setup\exec-identity\known_hosts',
      "$env:USERPROFILE\.ssh\pc520_known_hosts",
      "$env:USERPROFILE\.ssh\known_hosts")) {
    if (Test-Path $c) { return $c }
  }
  throw 'no usable known_hosts found (pass -KnownHostsFile)'
}

$kh = Resolve-KnownHosts
$sshBase = @('-o','BatchMode=yes','-o','ConnectTimeout=10',
             '-o','IdentitiesOnly=yes','-i',$IdentityKey,
             '-o',"UserKnownHostsFile=$kh",'-p',"$Port")

function Invoke-Svc([string]$powershellCommand, [int]$TimeoutSec = 0) {
  # Runs a PowerShell command inside the svc-agent session-0 ssh session.
  $bytes = [Text.Encoding]::Unicode.GetBytes($powershellCommand)
  $enc = [Convert]::ToBase64String($bytes)
  if ($TimeoutSec -gt 0) {
    $p = Start-Process -FilePath ssh -ArgumentList ($sshBase + @("${IdentityName}@${SshTarget}", "powershell -NoProfile -EncodedCommand $enc")) `
         -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\svc-out.txt" -RedirectStandardError "$env:TEMP\svc-err.txt"
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
      Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
      throw "svc-agent command timed out after ${TimeoutSec}s: $($powershellCommand.Substring(0,[Math]::Min(80,$powershellCommand.Length)))"
    }
    $out = Get-Content "$env:TEMP\svc-out.txt" -Raw -ErrorAction SilentlyContinue
    return @{ Out = $out; Exit = $p.ExitCode }
  }
  # ssh writes a post-quantum WARNING to stderr; under EAP=Stop PS5.1
  # surfaces native stderr as a terminating NativeCommandError, so the
  # preference is relaxed around the native call only.
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $out = & ssh @sshBase "${IdentityName}@${SshTarget}" "powershell -NoProfile -EncodedCommand $enc" 2>$null
  } finally { $ErrorActionPreference = $prevEap }
  return @{ Out = ($out -join "`n"); Exit = $LASTEXITCODE }
}

Write-Host "== svc-agent toolchain provisioning ($IdentityName@$SshTarget) ==" -ForegroundColor Cyan

# --- 1. mise installer (as svc-agent) -----------------------------------------
$mi = Invoke-Svc "if (Test-Path `"`$env:USERPROFILE\.local\bin\mise.exe`") { 'MISE_PRESENT' } else { irm https://mise.run/powershell | iex }" 900
if ($mi.Out -notmatch 'MISE_PRESENT|mise' -and $mi.Exit -ne 0) {
  throw "mise install failed (exit=$($mi.Exit)): $($mi.Out)"
}
$chk = Invoke-Svc "& `"`$env:USERPROFILE\.local\bin\mise.exe`" --version"
if ($chk.Out -notmatch '\d+\.\d+') { throw "mise not functional after install: $($chk.Out)" }
Write-Host "mise: $($chk.Out.Trim())"

# --- 2. mirror machine-global mise config --------------------------------------
if (-not (Test-Path $SourceMiseConfig)) { throw "source mise config not found: $SourceMiseConfig" }
$prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try {
  $r = Invoke-Svc "New-Item -ItemType Directory -Force `$env:USERPROFILE\.config\mise | Out-Null; 'dir-ok'"
  $tmp = Join-Path $env:TEMP 'svc-mise-config.toml'
  Copy-Item $SourceMiseConfig $tmp -Force
  # scp has no -p port flag (that's ssh-only; -p means preserve-times) —
  # pass the port through ssh_config syntax instead. Also pin the
  # Windows OpenSSH scp: bare `scp` may resolve to Git's POSIX build.
  $scpArgs = @($sshBase | Where-Object { $_ -ne '-p' -and $_ -ne "$Port" }) + @("-oPort=$Port")
  & "$env:WINDIR\System32\OpenSSH\scp.exe" -q @scpArgs $tmp "${IdentityName}@${SshTarget}:.config/mise/config.toml" 2>$null
  $scpExit = $LASTEXITCODE
} finally { $ErrorActionPreference = $prevEap }
if ($scpExit -ne 0) { throw "config copy via scp failed (exit=$scpExit): $($r.Out)" }
Write-Host 'mise config mirrored (machine-global tool set)'

# --- 3. mise install (as svc-agent; long — streams nothing, polls) -------------
Write-Host 'running mise install as svc-agent (downloads toolchains; may take a while)...' -ForegroundColor Yellow
$inst = Invoke-Svc "& `"`$env:USERPROFILE\.local\bin\mise.exe`" install 2>&1 | Select-Object -Last 15" 5400
Write-Host ($inst.Out -split "`n" | Select-Object -Last 8) -ForegroundColor DarkGray
# --- 3b. mise shims on the svc-agent user PATH ---------------------------------
# Non-interactive ssh sessions never run profile activation, so shim
# resolution needs the shims dir in the persisted User PATH.
$shimCmd = "`$shims = Join-Path `$env:LOCALAPPDATA 'mise\shims'; `$p = [Environment]::GetEnvironmentVariable('Path','User'); if(`$p -notlike `"*`$shims*`"){ [Environment]::SetEnvironmentVariable('Path', (`$p.TrimEnd(';') + ';' + `$shims), 'User'); 'path-added' } else { 'path-present' }"
$sp = Invoke-Svc $shimCmd
Write-Host "user PATH: $($sp.Out.Trim())"

# Exit code is unreliable through the ssh/pipeline layers; assert on the
# resulting tool resolution instead.
$probe = Invoke-Svc "foreach(`$c in 'claude','opencode','gh','infisical','node'){ if(-not (Get-Command `$c -ErrorAction SilentlyContinue)){ 'MISSING:' + `$c } }; 'probe-done'" 120
$missing = ($probe.Out -split "`n" | Where-Object { $_ -match 'MISSING:' })
if ($missing) { Write-Warning "tools unresolved after install: $($missing -join ', ') — rerun is idempotent" } else { Write-Host 'all harness tools resolve via mise shims' }

# --- 4. gh auth seeding ---------------------------------------------------------
$token = $null
if ($GhToken) { $token = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($GhToken)) }
elseif ($ReuseInteractiveGhToken) {
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $token = (& gh auth token 2>$null | Select-Object -First 1) } finally { $ErrorActionPreference = $prevEap }
  if (-not $token) { Write-Warning 'gh auth token unavailable — skipping gh auth seed' }
}
if ($token) {
  if ($PSCmdlet.ShouldProcess('svc-agent gh auth', 'seed token via gh auth login --with-token')) {
    $tokB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($token))
    $r = Invoke-Svc "`$t=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$tokB64')); `$t | & `"`$env:LOCALAPPDATA\mise\shims\gh.exe`" auth login --with-token 2>&1; 'gh-login-exit=' + `$LASTEXITCODE" 120
    Write-Host ($r.Out.Trim())
    $token = $null
  }
}

# --- 5. WSL distro for svc-agent -------------------------------------------------
if ($WslDistro) {
  if ($PSCmdlet.ShouldProcess("svc-agent WSL $WslDistro", 'wsl --import rootfs')) {
    $wslScript = @"
`$dir = Join-Path `$env:USERPROFILE 'wsl'
New-Item -ItemType Directory -Force `$dir | Out-Null
`$tar = Join-Path `$dir 'ubuntu-noble.rootfs.tar.xz'
if (-not (Test-Path `$tar) -or (Get-Item `$tar).Length -lt 200MB) {
  Invoke-WebRequest -Uri '$WslRootfsUrl' -OutFile `$tar -UseBasicParsing
}
' tar-size=' + [math]::Round((Get-Item `$tar).Length/1MB,1) + 'MB'
`$probe = (wsl.exe -d $WslDistro -e echo distro-ok 2>&1 | Out-String)
if (`$probe -notmatch 'distro-ok') {
  wsl.exe --import $WslDistro (Join-Path `$dir $WslDistro) `$tar 2>&1 | Select-Object -Last 5
  'import-exit=' + `$LASTEXITCODE
} else { 'distro-present' }
wsl.exe --set-default $WslDistro 2>&1 | Out-Null
wsl.exe -d $WslDistro -e bash -c 'echo WSL-OK' 2>&1
wsl.exe -e echo WSL-DEFAULT-OK 2>&1
"@
    $r = Invoke-Svc $wslScript 2400
    Write-Host ($r.Out.Trim())
  }
}

# --- 5b. repository read grants ---------------------------------------------------
# svc-agent cannot traverse into C:\Users\<interactive>\... profile trees
# for repository content (e.g. the dotfiles checkout that hosts
# agent-remote.ts). Grant RX explicitly; idempotent via icacls /grant.
foreach ($gp in $GrantReadPaths) {
  if (-not (Test-Path -LiteralPath $gp)) { Write-Warning "GrantReadPaths missing: $gp"; continue }
  Write-Host "granting $IdentityName RX on $gp ..."
  & icacls.exe $gp /grant "${IdentityName}:(OI)(CI)RX" /T /C /Q | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "icacls grant failed for $gp (exit=$LASTEXITCODE) — needs elevation" }
}
foreach ($gp in $GrantWritePaths) {
  if (-not (Test-Path -LiteralPath $gp)) { Write-Warning "GrantWritePaths missing: $gp"; continue }
  Write-Host "granting $IdentityName Modify on $gp ..."
  & icacls.exe $gp /grant "${IdentityName}:(OI)(CI)M" /T /C /Q | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "icacls grant failed for $gp (exit=$LASTEXITCODE) — needs elevation" }
}

# --- 5c. git safe.directory ------------------------------------------------------
# Repos under the interactive user's profile are owned by that user;
# without safe.directory every git command fails "dubious ownership".
if ($GitSafeDirectories.Count -gt 0) {
  $sdList = ($GitSafeDirectories | ForEach-Object { "'$_'" }) -join ','
  $sdCmd = "foreach(`$d in @($sdList)){ git config --global --add safe.directory `$d }; 'safe-dir-done'"
  $r = Invoke-Svc $sdCmd 60
  Write-Host "git safe.directory: $($r.Out.Trim())"
}

# --- 5d. persistent herdr server (optional) -------------------------------------
# Registers an AtStartup S4U task running `herdr server` as svc-agent so
# herdr workspaces/panes survive across session-0 execs and reboots.
# Requires elevation (registering a task for another principal).
if ($HerdrServerTaskName) {
  $hp = Invoke-Svc "(Get-Command herdr -ErrorAction SilentlyContinue).Source"
  $herdrExe = ($hp.Out -split "`n" | Where-Object { $_ -match '\.exe$' } | Select-Object -First 1).Trim()
  if (-not $herdrExe -or -not (Test-Path -LiteralPath $herdrExe)) {
    Write-Warning "herdr.exe not resolvable for $IdentityName — skipping herdr server task"
  } elseif ($PSCmdlet.ShouldProcess($HerdrServerTaskName, "register AtStartup S4U task -> $herdrExe server")) {
    $action = New-ScheduledTaskAction -Execute $herdrExe -Argument 'server'
    $principal = New-ScheduledTaskPrincipal -UserId $IdentityName -LogonType S4U -RunLevel Limited
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
      -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $HerdrServerTaskName -Action $action -Principal $principal `
      -Trigger $trigger -Settings $settings -Force | Out-Null
    Start-ScheduledTask -TaskName $HerdrServerTaskName -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    $st = Invoke-Svc "& '$herdrExe' status server" 30
    Write-Host "herdr server task: $($st.Out.Trim() -replace '\s+',' ')"
  }
}

# --- 6. verify -------------------------------------------------------------------
$verify = Invoke-Svc "foreach(`$c in 'mise','bun','gh','infisical','claude','opencode','codex','herdr','node'){ `$cmd = Get-Command `$c -ErrorAction SilentlyContinue; if(`$cmd){ `"`$c=`$(`$cmd.Source)`" } else { `"`$c=MISSING`" } }; try { `$w = (wsl.exe -e echo WSL-OK 2>&1 | Out-String).Trim(); if(`$w -match 'WSL-OK'){ 'wsl=OK' } else { 'wsl=FAIL' } } catch { 'wsl=FAIL' }" 120
Write-Host '--- svc-agent tool check ---'
Write-Host $verify.Out

Write-Host ''
Write-Host 'DONE. Remaining manual items:' -ForegroundColor Cyan
Write-Host '  - harness provider auth flows through Infisical MI (arm -SecretsEnvFile) — blocked on MI creation'
Write-Host '  - gh auth scope = reused interactive token; replace with a fine-grained PAT when convenient'
Write-Host '  - rerun certify-session0.ps1 -User svc-agent -BoundaryIdentity svc-agent for updated verdicts'
