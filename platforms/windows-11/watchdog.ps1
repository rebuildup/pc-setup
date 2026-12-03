# Unattended runtime recovery watchdog for network / Tailscale / SSH / herdr
# (ADR-0036). Runs oneshot from Scheduled Tasks installed by
# install-watchdog.ps1; there is no resident process between ticks.
#
# Contract highlights:
#   - detection always runs; remediation is staged (one action per subsystem
#     per tick), cooldown-bound, daily-capped, and deferred entirely while
#     available memory is below the configured floor;
#   - preservation: never re-register the Tailscale node, never touch ~/.ssh,
#     never restart a healthy service (live sessions survive), never install
#     or upgrade anything, never mutate git checkouts;
#   - fail closed: an unreadable Tailscale status is "unknown", not "down".
#
#   watchdog.ps1 [-Scope System|Herdr|All] [-Check] [-ConfigPath P] [-StateDir D]
#
# Exit codes: 0 all healthy, 1 a subsystem remains unhealthy, 3 remediation was
# deferred (memory pressure) or skipped, 75 another run holds the lock,
# 2 internal error.
#
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param(
    [ValidateSet('System', 'Herdr', 'All')]
    [string]$Scope = 'All',
    [switch]$Check,
    [string]$ConfigPath = '',
    [string]$StateDir = ''
)

$ErrorActionPreference = 'Continue'
Set-StrictMode -Version 2.0

# Windows PowerShell 5.1 does not populate $PSScriptRoot while the param block
# is evaluated (rebuildup/pc-setup#293); resolve script-relative defaults here.
if (-not $ConfigPath) {
    if ($env:PC_SETUP_WATCHDOG_CONFIG) { $ConfigPath = $env:PC_SETUP_WATCHDOG_CONFIG }
    else { $ConfigPath = Join-Path $PSScriptRoot 'watchdog.psd1' }
}
if (-not $StateDir) {
    if ($env:PC_SETUP_STATE_DIR) { $StateDir = $env:PC_SETUP_STATE_DIR }
    else { $StateDir = Join-Path (Join-Path $env:LOCALAPPDATA 'pc-setup') 'state\watchdog' }
}

$script:RunStarted = (Get-Date).ToUniversalTime()
$script:LogDir = $StateDir
$script:SubStateFile = Join-Path $StateDir 'subsystems.json'
$script:StatusFile = Join-Path $StateDir 'status.json'
$script:Actions = New-Object System.Collections.ArrayList

function Get-IsoNow {
    (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function Write-Log {
    param([string]$Message)
    $file = Join-Path $script:LogDir ('watchdog-' + (Get-Date).ToUniversalTime().ToString('yyyyMMdd') + '.log')
    Add-Content -LiteralPath $file -Value ((Get-IsoNow) + ' ' + $Message) -Encoding UTF8
}

function Add-Action {
    param([string]$Subsystem, [string]$Action, [string]$Result, [string]$Detail)
    $clean = ($Detail -replace "[`t`r`n]", ' ')
    if ($clean.Length -gt 300) { $clean = $clean.Substring(0, 300) }
    [void]$script:Actions.Add([pscustomobject]@{
        at = (Get-IsoNow); subsystem = $Subsystem; action = $Action
        result = $Result; detail = $clean
    })
    Write-Log ("{0} {1} {2} {3}" -f $Subsystem, $Action, $Result, $clean)
}

# Safe resource reclamation: bound the on-disk footprint of the state dir.
# Daily logs older than LogRetentionDays and stale atomic-write .tmp files
# are deleted at run start. status.json/subsystems.json are already bounded
# (overwritten atomically); nothing else accumulates. Days <= 0 disables.
function Invoke-StateRetention {
    param([int]$Days)
    if ($Days -le 0) { return }
    $cutoff = (Get-Date).AddDays(-$Days)
    Get-ChildItem -LiteralPath $script:LogDir -Filter 'watchdog-*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoff } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
    Get-ChildItem -LiteralPath $script:LogDir -Filter '*.tmp' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
}

# Available physical memory in MiB via the locale-independent perf class.
# Falls back to Win32_OperatingSystem.FreePhysicalMemory (a lower bound, so
# the guard stays conservative) when the counter is unavailable.
function Get-AvailableMemoryMB {
    try {
        $perf = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop
        if ($null -ne $perf -and $null -ne $perf.AvailableMBytes) {
            return [int]$perf.AvailableMBytes
        }
    } catch { }
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        return [int]($os.FreePhysicalMemory / 1024)
    } catch {
        return -1
    }
}

# Free commit charge in MiB (pagefile included) via Win32_OperatingSystem.
# FreeVirtualMemory is reported in KiB. Returns -1 when unavailable so callers
# can treat "unknown" as "do not defer" rather than fail closed on a missing
# counter — the available-memory guard still applies.
function Get-CommitFreeMB {
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($null -ne $os -and $null -ne $os.FreeVirtualMemory) {
            return [int]($os.FreeVirtualMemory / 1024)
        }
    } catch { }
    return -1
}

# Commit limit in MiB (RAM + pagefile). TotalVirtualMemorySize is KiB.
# Returns -1 when unavailable.
function Get-CommitLimitMB {
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($null -ne $os -and $null -ne $os.TotalVirtualMemorySize) {
            return [int]($os.TotalVirtualMemorySize / 1024)
        }
    } catch { }
    return -1
}

# Top resident processes by working set. This is the cause-measurement half of
# the memory guard: when remediation is deferred, the status report and the
# daily log name who is holding the memory instead of only reporting that
# memory is low.
function Get-TopMemoryProcesses {
    param([int]$Count = 5)
    try {
        return @(Get-Process -ErrorAction SilentlyContinue |
            Sort-Object WorkingSet64 -Descending |
            Select-Object -First $Count |
            ForEach-Object {
                [pscustomobject]@{
                    name = $_.ProcessName
                    pid = $_.Id
                    mb = [int]($_.WorkingSet64 / 1MB)
                }
            })
    } catch {
        return @()
    }
}

# First-line cause measurement for service-down failures: look back at recent
# Service Control Manager events and report the ones that mention this
# service. Runs only on the first failure of an incident (callers gate on
# consecutive_failures == 1) so the event-log query cost is paid once per
# outage, not every tick.
function Get-ServiceEventCause {
    param([string]$ServiceName)
    try {
        $displayName = ''
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($null -ne $svc) { $displayName = [string]$svc.DisplayName }
        $events = @(Get-WinEvent -FilterHashtable @{
            LogName = 'System'
            ProviderName = 'Service Control Manager'
            StartTime = (Get-Date).AddMinutes(-45)
        } -MaxEvents 300 -ErrorAction Stop |
            Where-Object {
                $m = [string]$_.Message
                ($ServiceName -and $m -match [regex]::Escape($ServiceName)) -or
                ($displayName -and $m -match [regex]::Escape($displayName))
            } |
            Select-Object -First 3)
        if ($events.Count -eq 0) { return '' }
        $parts = foreach ($e in $events) {
            $line = ([string]$e.Message -split "`r?`n")[0]
            if ($line.Length -gt 90) { $line = $line.Substring(0, 90) }
            ('{0}@{1} {2}' -f $e.Id, $e.TimeCreated.ToUniversalTime().ToString('HH:mm'), $line)
        }
        return ($parts -join ' | ')
    } catch {
        return ''
    }
}

# ---------------------------------------------------------------------------
# Persistent per-subsystem recovery state
# ---------------------------------------------------------------------------

function Read-SubState {
    if (-not (Test-Path -LiteralPath $script:SubStateFile)) { return @{} }
    try {
        $raw = Get-Content -LiteralPath $script:SubStateFile -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        $map = @{}
        foreach ($p in $parsed.PSObject.Properties) {
            # `extra` is always a hashtable in memory; ConvertFrom-Json turns
            # it into a PSCustomObject, so normalize it back on load.
            if ($null -ne $p.Value -and $null -ne $p.Value.extra -and $p.Value.extra -isnot [hashtable]) {
                $extraMap = @{}
                foreach ($ep in $p.Value.extra.PSObject.Properties) { $extraMap[$ep.Name] = $ep.Value }
                $p.Value.extra = $extraMap
            }
            $map[$p.Name] = $p.Value
        }
        return $map
    } catch {
        Write-Log ('subsystems.json unreadable; starting fresh: ' + $_.Exception.Message)
        return @{}
    }
}

function Write-SubState {
    param([hashtable]$State)
    $ordered = [ordered]@{}
    foreach ($k in ($State.Keys | Sort-Object)) { $ordered[$k] = $State[$k] }
    $tmp = $script:SubStateFile + '.tmp'
    [System.IO.File]::WriteAllText($tmp, ($ordered | ConvertTo-Json -Depth 6) + "`n", (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $script:SubStateFile -Force
}

function Get-SubRecord {
    param([hashtable]$State, [string]$Name)
    if (-not $State.ContainsKey($Name)) {
        $State[$Name] = [pscustomobject]@{
            status = 'unknown'; detail = ''
            stage = 0; consecutive_failures = 0
            last_action = ''; last_action_at = ''
            actions_date = ''; actions_today = 0
            extra = @{}
        }
    }
    return $State[$Name]
}

function Save-SubRecord {
    param([hashtable]$State, [string]$Name, $Record)
    $State[$Name] = $Record
}

# Remediation gate shared by every subsystem. Returns $true when an action may
# run this tick. Detection is never gated; only actions are.
function Test-ActionAllowed {
    param(
        [hashtable]$State,
        [string]$Name,
        [int]$CooldownSeconds,
        [int]$MaxActionsPerDay
    )
    $rec = Get-SubRecord -State $State -Name $Name
    $today = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    if ($rec.actions_date -ne $today) {
        $rec.actions_date = $today
        $rec.actions_today = 0
    }
    if ([int]$rec.actions_today -ge $MaxActionsPerDay) { return $false }
    if (-not [string]::IsNullOrEmpty($rec.last_action_at)) {
        $last = [DateTime]::Parse($rec.last_action_at).ToUniversalTime()
        if (((Get-Date).ToUniversalTime() - $last).TotalSeconds -lt $CooldownSeconds) {
            return $false
        }
    }
    return $true
}

function Register-Action {
    param([hashtable]$State, [string]$Name, [string]$Action)
    $rec = Get-SubRecord -State $State -Name $Name
    $today = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    if ($rec.actions_date -ne $today) {
        $rec.actions_date = $today
        $rec.actions_today = 0
    }
    $rec.actions_today = [int]$rec.actions_today + 1
    $rec.last_action = $Action
    $rec.last_action_at = (Get-IsoNow)
    Save-SubRecord -State $State -Name $Name -Record $rec
}

# ---------------------------------------------------------------------------
# Subsystem: network
# ---------------------------------------------------------------------------

function Test-TcpEndpoint {
    param([string]$Address, [int]$Port, [int]$TimeoutMs)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($Address, $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if (-not $ok) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

# Returns a health object: @{ ok; stage; detail }
# stage is the first failing layer: 'route' | 'tcp' | 'dns' | ''
function Get-NetworkHealth {
    param([hashtable]$NetCfg)
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -eq $route) {
        return @{ ok = $false; stage = 'route'; detail = 'no IPv4 default route'; route_alias = '' }
    }
    $tcpOk = Test-TcpEndpoint -Address $NetCfg.ProbeTcpAddress -Port $NetCfg.ProbeTcpPort -TimeoutMs $NetCfg.ProbeTimeoutMs
    if (-not $tcpOk) {
        return @{ ok = $false; stage = 'tcp'; detail = ("TCP {0}:{1} unreachable" -f $NetCfg.ProbeTcpAddress, $NetCfg.ProbeTcpPort); route_alias = [string]$route.InterfaceAlias }
    }
    $dnsOk = $false
    try {
        $addrs = [System.Net.Dns]::GetHostAddresses([string]$NetCfg.ProbeHost)
        $dnsOk = ($null -ne $addrs -and $addrs.Count -gt 0)
    } catch { $dnsOk = $false }
    if (-not $dnsOk) {
        return @{ ok = $false; stage = 'dns'; detail = ("DNS resolution failed for {0}" -f $NetCfg.ProbeHost); route_alias = [string]$route.InterfaceAlias }
    }
    return @{ ok = $true; stage = ''; detail = 'route+tcp+dns ok'; route_alias = [string]$route.InterfaceAlias }
}

function Invoke-NetworkStage {
    param([string]$Stage, [hashtable]$NetCfg, [hashtable]$State)
    switch ($Stage) {
        'FlushDns' {
            & ipconfig.exe /flushdns *>&1 | Out-Null
            return "ipconfig /flushdns exit=$LASTEXITCODE"
        }
        'RenewDhcp' {
            & ipconfig.exe /renew *>&1 | Out-Null
            return "ipconfig /renew exit=$LASTEXITCODE"
        }
        'RestartAdapter' {
            # Prefer the adapter that most recently held the default route;
            # fall back to the first physical adapter that is not virtual.
            $name = $null
            $rec = Get-SubRecord -State $State -Name 'network'
            if ($rec.extra -and $rec.extra['last_route_alias']) { $name = [string]$rec.extra['last_route_alias'] }
            if (-not $name) {
                $adapter = Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
                    Where-Object { $_.Status -ne 'Disabled' -and $_.InterfaceDescription -notmatch 'Tailscale|Bluetooth|Virtual|Hyper-V|WSL|Loopback' } |
                    Select-Object -First 1
                if ($adapter) { $name = $adapter.Name }
            }
            if (-not $name) { return 'no candidate adapter found' }
            Restart-NetAdapter -Name $name -Confirm:$false -ErrorAction Stop
            return "Restart-NetAdapter $name"
        }
        default { return "unknown stage $Stage" }
    }
}

# A disabled adapter produces route/TCP failures that no staged action can
# fix: Restart-NetAdapter refuses disabled adapters, so the stage list would
# exhaust itself while the link stays down. Detect the wedge directly and
# enable the adapter before falling through to the staged ladder.
# Returns the adapter name to enable, or $null when no disabled adapter is
# implicated.
function Get-DisabledRouteAdapter {
    param([hashtable]$State)
    $rec = Get-SubRecord -State $State -Name 'network'
    $alias = ''
    if ($rec.extra -and $rec.extra['last_route_alias']) { $alias = [string]$rec.extra['last_route_alias'] }
    if ($alias) {
        $adapter = Get-NetAdapter -Name $alias -ErrorAction SilentlyContinue
        if ($null -ne $adapter -and $adapter.Status -eq 'Disabled') { return $alias }
        # The remembered route owner is present and not disabled, or was
        # removed/renamed: the failure has another cause, use the stages.
        return $null
    }
    # No remembered route owner (e.g. first run after boot with the adapter
    # already disabled). Only act when every physical adapter is disabled, so
    # a single disabled secondary NIC never triggers a spurious enable.
    $physical = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceDescription -notmatch 'Tailscale|Bluetooth|Virtual|Hyper-V|WSL|Loopback' })
    $disabled = @($physical | Where-Object { $_.Status -eq 'Disabled' })
    $enabled = @($physical | Where-Object { $_.Status -ne 'Disabled' })
    if ($physical.Count -gt 0 -and $enabled.Count -eq 0 -and $disabled.Count -gt 0) {
        return [string]$disabled[0].Name
    }
    return $null
}

function Invoke-NetworkCheck {
    param([hashtable]$Cfg, [hashtable]$State, [bool]$IsCheck, [bool]$ExpensiveDeferred)
    $name = 'network'
    $netCfg = $Cfg.Network
    $health = Get-NetworkHealth -NetCfg $netCfg

    # Remember the route owner for the adapter-restart stage.
    $rec = Get-SubRecord -State $State -Name $name
    if (-not $rec.extra) { $rec.extra = @{} }
    if ($health.route_alias) {
        $rec.extra['last_route_alias'] = [string]$health.route_alias
        Save-SubRecord -State $State -Name $name -Record $rec
    }

    if ($health.ok) {
        if ($rec.status -ne 'healthy') {
            $rec.status = 'healthy'; $rec.detail = $health.detail
            $rec.stage = 0; $rec.consecutive_failures = 0
            Save-SubRecord -State $State -Name $name -Record $rec
        }
        return @{ status = 'healthy'; detail = $health.detail; acted = $false }
    }

    $rec.status = 'failed'
    $rec.detail = $health.detail
    $rec.consecutive_failures = [int]$rec.consecutive_failures + 1
    Save-SubRecord -State $State -Name $name -Record $rec

    if ($IsCheck) {
        return @{ status = 'failed'; detail = $health.detail; acted = $false }
    }

    $disabledAdapter = Get-DisabledRouteAdapter -State $State
    if ($disabledAdapter) {
        if (-not (Test-ActionAllowed -State $State -Name $name -CooldownSeconds ([int]$netCfg.StageCooldownSeconds) -MaxActionsPerDay ([int]$netCfg.MaxActionsPerDay))) {
            Save-SubRecord -State $State -Name $name -Record $rec
            return @{ status = 'failed'; detail = ("deferred: cooldown/cap; adapter {0} disabled" -f $disabledAdapter); acted = $false }
        }
        try {
            Enable-NetAdapter -Name $disabledAdapter -Confirm:$false -ErrorAction Stop
            Register-Action -State $State -Name $name -Action 'EnableAdapter' | Out-Null
            $rec = Get-SubRecord -State $State -Name $name
            $rec.stage = 0
            Save-SubRecord -State $State -Name $name -Record $rec
            Add-Action -Subsystem $name -Action 'EnableAdapter' -Result 'attempted' -Detail "enabled adapter $disabledAdapter"
            return @{ status = 'remediating'; detail = ("enabled disabled adapter {0} ({1})" -f $disabledAdapter, $health.detail); acted = $true }
        } catch {
            Register-Action -State $State -Name $name -Action 'EnableAdapter' | Out-Null
            Add-Action -Subsystem $name -Action 'EnableAdapter' -Result 'error' -Detail $_.Exception.Message
            return @{ status = 'failed'; detail = ('Enable-NetAdapter threw: ' + $_.Exception.Message); acted = $true }
        }
    }

    $stages = @($netCfg.Stages)
    if ([int]$rec.stage -ge $stages.Count) {
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'failed'; detail = ("all stages exhausted; last: " + $health.detail); acted = $false }
    }

    # Skip stages that cannot help the observed failure signature: no route or
    # no TCP means DNS work is pointless, so start at the DHCP stage.
    $effectiveStage = [int]$rec.stage
    if ($health.stage -eq 'route' -and $effectiveStage -lt 2) { $effectiveStage = 2 }
    if ($health.stage -eq 'tcp' -and $effectiveStage -lt 1) { $effectiveStage = 1 }
    if ($health.stage -eq 'dns' -and $effectiveStage -gt 0) { $effectiveStage = 0 }

    # Per-stage cooldown: cheap stages share StageCooldownSeconds; the
    # adapter restart uses its own longer window.
    $stageName = [string]$stages[$effectiveStage]
    $cooldown = [int]$netCfg.StageCooldownSeconds
    if ($stageName -eq 'RestartAdapter') { $cooldown = [int]$netCfg.RestartAdapterCooldownSeconds }

    # Restart-NetAdapter drops every connection on the host; under memory
    # pressure it is deferred like any other expensive action.
    if ($ExpensiveDeferred -and $stageName -eq 'RestartAdapter') {
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'failed'; detail = ("deferred: expensive action under memory pressure; " + $health.detail); acted = $false }
    }

    if (-not (Test-ActionAllowed -State $State -Name $name -CooldownSeconds $cooldown -MaxActionsPerDay ([int]$netCfg.MaxActionsPerDay))) {
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'failed'; detail = ("deferred: cooldown/cap; " + $health.detail); acted = $false }
    }

    try {
        $result = Invoke-NetworkStage -Stage $stageName -NetCfg $netCfg -State $State
        Register-Action -State $State -Name $name -Action $stageName | Out-Null
        $rec = Get-SubRecord -State $State -Name $name
        $rec.stage = $effectiveStage + 1
        Save-SubRecord -State $State -Name $name -Record $rec
        Add-Action -Subsystem $name -Action $stageName -Result 'attempted' -Detail $result
        return @{ status = 'remediating'; detail = ("stage {0}: {1} ({2})" -f $stageName, $result, $health.detail); acted = $true }
    } catch {
        Register-Action -State $State -Name $name -Action $stageName | Out-Null
        $rec = Get-SubRecord -State $State -Name $name
        $rec.stage = $effectiveStage + 1
        Save-SubRecord -State $State -Name $name -Record $rec
        Add-Action -Subsystem $name -Action $stageName -Result 'error' -Detail $_.Exception.Message
        return @{ status = 'failed'; detail = ("stage {0} threw: {1}" -f $stageName, $_.Exception.Message); acted = $true }
    }
}

# ---------------------------------------------------------------------------
# Subsystem: Tailscale
# ---------------------------------------------------------------------------

# Same UTF-8 decode contract as setup-tailscale.ps1: native output is decoded
# with the console code page by default, which mojibakes Health strings on
# non-UTF-8 consoles and breaks ConvertFrom-Json.
function Invoke-Utf8Native {
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][string[]]$Arguments)
    $previousEncoding = $null
    try {
        $previousEncoding = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    } catch { }
    try {
        $output = @(& $Command @Arguments 2>$null)
        $exitCode = $LASTEXITCODE
    } finally {
        if ($null -ne $previousEncoding) {
            try { [Console]::OutputEncoding = $previousEncoding } catch { }
        }
    }
    return [pscustomobject]@{ Output = $output; ExitCode = $exitCode }
}

function Get-TailscaleBackendState {
    param([string]$CliPath)
    $result = Invoke-Utf8Native -Command $CliPath -Arguments @('status', '--json')
    if ($result.ExitCode -ne 0 -or $result.Output.Count -eq 0) { return $null }
    try {
        $status = (($result.Output -join [Environment]::NewLine) | ConvertFrom-Json)
        if ($null -eq $status.BackendState) { return $null }
        return [string]$status.BackendState
    } catch {
        return $null
    }
}

function Invoke-TailscaleUp {
    param([string]$CliPath, [int]$TimeoutSeconds)
    # Call the CLI directly: `--timeout` makes tailscale up self-bound, and a
    # direct call passes '--timeout=60s' verbatim. Start-Process -ArgumentList
    # on Windows PowerShell 5.1 mangles it into an empty flag value.
    $prevEncoding = $null
    try {
        $prevEncoding = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    } catch { }
    try {
        $out = @(& $CliPath up "--timeout=${TimeoutSeconds}s" 2>&1)
        $exitCode = $LASTEXITCODE
    } finally {
        if ($null -ne $prevEncoding) {
            try { [Console]::OutputEncoding = $prevEncoding } catch { }
        }
    }
    if ($exitCode -eq 0) { return @{ ok = $true; detail = 'tailscale up exit=0' } }
    $err = ($out -join ' ').Trim()
    if ($err.Length -gt 200) { $err = $err.Substring(0, 200) }
    return @{ ok = $false; detail = ("tailscale up exit={0} {1}" -f $exitCode, $err) }
}

function Invoke-TailscaleCheck {
    param([hashtable]$Cfg, [hashtable]$State, [bool]$IsCheck, [bool]$ExpensiveDeferred, [bool]$LightProbe)
    $name = 'tailscale'
    $tsCfg = $Cfg.Tailscale
    $rec = Get-SubRecord -State $State -Name $name

    $cli = $null
    if (Test-Path -LiteralPath $tsCfg.CliPath) { $cli = $tsCfg.CliPath }
    if (-not $cli) {
        $cmd = Get-Command tailscale -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $cli = [string]$cmd.Source }
    }
    if (-not $cli) {
        $rec.status = 'absent'; $rec.detail = 'tailscale CLI not found'; $rec.stage = 0; $rec.consecutive_failures = 0
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'absent'; detail = 'tailscale CLI not found'; acted = $false }
    }

    $service = Get-Service -Name $tsCfg.ServiceName -ErrorAction SilentlyContinue
    if ($null -eq $service) {
        $rec.status = 'absent'; $rec.detail = ("service {0} not found" -f $tsCfg.ServiceName)
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'absent'; detail = $rec.detail; acted = $false }
    }

    if ($service.Status -ne 'Running') {
        $rec.status = 'failed'; $rec.detail = ("service {0} is {1}" -f $tsCfg.ServiceName, $service.Status)
        $rec.consecutive_failures = [int]$rec.consecutive_failures + 1
        if ([int]$rec.consecutive_failures -eq 1) {
            $cause = Get-ServiceEventCause -ServiceName $tsCfg.ServiceName
            if ($cause) { $rec.detail += ('; cause: ' + $cause) }
        }
        Save-SubRecord -State $State -Name $name -Record $rec
        if ($IsCheck) { return @{ status = 'failed'; detail = $rec.detail; acted = $false } }
        if (-not (Test-ActionAllowed -State $State -Name $name -CooldownSeconds 60 -MaxActionsPerDay ([int]$tsCfg.MaxActionsPerDay))) {
            return @{ status = 'failed'; detail = 'deferred: cooldown/cap'; acted = $false }
        }
        try {
            Start-Service -Name $tsCfg.ServiceName -ErrorAction Stop
            Register-Action -State $State -Name $name -Action 'StartService' | Out-Null
            $rec = Get-SubRecord -State $State -Name $name
            $rec.stage = 1
            Save-SubRecord -State $State -Name $name -Record $rec
            Add-Action -Subsystem $name -Action 'StartService' -Result 'attempted' -Detail "service was $($service.Status)"
            return @{ status = 'remediating'; detail = 'service start attempted'; acted = $true }
        } catch {
            Register-Action -State $State -Name $name -Action 'StartService' | Out-Null
            Add-Action -Subsystem $name -Action 'StartService' -Result 'error' -Detail $_.Exception.Message
            return @{ status = 'failed'; detail = ('Start-Service threw: ' + $_.Exception.Message); acted = $true }
        }
    }

    # Light probe (memory-deferred runs): `tailscale status --json` spawns a
    # child process, which is exactly the allocation the guard exists to
    # avoid. Service state is still checked above; BackendState is reported
    # as unknown rather than guessed. No action can run while deferred, so
    # the degraded detail costs nothing.
    if ($LightProbe) {
        $rec.status = 'unknown'; $rec.detail = 'BackendState probe skipped under memory pressure (light mode)'
        $rec.consecutive_failures = 0
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'unknown'; detail = $rec.detail; acted = $false }
    }

    $backend = Get-TailscaleBackendState -CliPath $cli
    if ($null -eq $backend) {
        # Fail closed: unknown state is not "down". Reporting only; no action.
        $rec.status = 'unknown'; $rec.detail = 'tailscale status --json unavailable or unparseable'
        $rec.consecutive_failures = 0
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'unknown'; detail = $rec.detail; acted = $false }
    }

    if ($backend -eq 'Running') {
        if ($rec.status -ne 'healthy') {
            $rec.status = 'healthy'; $rec.detail = 'BackendState=Running'; $rec.stage = 0; $rec.consecutive_failures = 0
            Save-SubRecord -State $State -Name $name -Record $rec
        }
        return @{ status = 'healthy'; detail = 'BackendState=Running'; acted = $false }
    }

    if ($backend -ne 'Stopped') {
        # NeedsLogin / NeedsMachineAuth / NoState etc. need human auth; the
        # watchdog must not re-register or force re-auth (node identity).
        $rec.status = 'auth-required'; $rec.detail = ("BackendState={0}; human auth required" -f $backend)
        $rec.consecutive_failures = 0
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'auth-required'; detail = $rec.detail; acted = $false }
    }

    # BackendState == Stopped: recoverable with existing node state.
    $rec.status = 'failed'; $rec.detail = 'BackendState=Stopped'
    $rec.consecutive_failures = [int]$rec.consecutive_failures + 1
    Save-SubRecord -State $State -Name $name -Record $rec
    if ($IsCheck) { return @{ status = 'failed'; detail = $rec.detail; acted = $false } }
    if ($ExpensiveDeferred) {
        return @{ status = 'failed'; detail = 'deferred: tailscale up is an expensive action under memory pressure'; acted = $false }
    }
    if (-not (Test-ActionAllowed -State $State -Name $name -CooldownSeconds 120 -MaxActionsPerDay ([int]$tsCfg.MaxActionsPerDay))) {
        return @{ status = 'failed'; detail = 'deferred: cooldown/cap'; acted = $false }
    }
    $up = Invoke-TailscaleUp -CliPath $cli -TimeoutSeconds ([int]$tsCfg.UpTimeoutSeconds)
    Register-Action -State $State -Name $name -Action 'TailscaleUp' | Out-Null
    $rec = Get-SubRecord -State $State -Name $name
    $rec.stage = 1
    Save-SubRecord -State $State -Name $name -Record $rec
    if ($up.ok) {
        Add-Action -Subsystem $name -Action 'TailscaleUp' -Result 'attempted' -Detail $up.detail
        return @{ status = 'remediating'; detail = $up.detail; acted = $true }
    }
    Add-Action -Subsystem $name -Action 'TailscaleUp' -Result 'error' -Detail $up.detail
    return @{ status = 'failed'; detail = $up.detail; acted = $true }
}

# ---------------------------------------------------------------------------
# Subsystem: sshd (OpenSSH server)
# ---------------------------------------------------------------------------

function Test-SshPort {
    param([int]$Port)
    $listeners = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    return ($null -ne $listeners -and @($listeners).Count -gt 0)
}

# A listening socket is not proof of health: sshd can accept TCP and never
# send its protocol banner (wedged worker, exhausted accept queue). The SSH
# server sends "SSH-..." immediately on connect, so a bare connect+read with
# no auth attempt distinguishes "listening but unresponsive" from healthy.
# This probe opens and closes one pre-auth TCP connection per tick; it never
# authenticates and never touches ~/.ssh.
function Test-SshBanner {
    param([int]$Port, [int]$TimeoutMs)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($iar)
        $stream = $client.GetStream()
        $stream.ReadTimeout = $TimeoutMs
        $buf = New-Object byte[] 255
        $n = $stream.Read($buf, 0, 255)
        if ($n -le 0) { return $false }
        $text = [System.Text.Encoding]::ASCII.GetString($buf, 0, $n)
        return $text.StartsWith('SSH-')
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Invoke-SshdCheck {
    param([hashtable]$Cfg, [hashtable]$State, [bool]$IsCheck)
    $name = 'sshd'
    $sshCfg = $Cfg.Sshd
    $rec = Get-SubRecord -State $State -Name $name

    $service = Get-Service -Name $sshCfg.ServiceName -ErrorAction SilentlyContinue
    if ($null -eq $service) {
        $rec.status = 'absent'; $rec.detail = ("service {0} not found" -f $sshCfg.ServiceName)
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'absent'; detail = $rec.detail; acted = $false }
    }

    if ($service.Status -ne 'Running') {
        $rec.status = 'failed'; $rec.detail = ("service {0} is {1}" -f $sshCfg.ServiceName, $service.Status)
        $rec.consecutive_failures = [int]$rec.consecutive_failures + 1
        if ([int]$rec.consecutive_failures -eq 1) {
            $cause = Get-ServiceEventCause -ServiceName $sshCfg.ServiceName
            if ($cause) { $rec.detail += ('; cause: ' + $cause) }
        }
        Save-SubRecord -State $State -Name $name -Record $rec
        if ($IsCheck) { return @{ status = 'failed'; detail = $rec.detail; acted = $false } }
        if (-not (Test-ActionAllowed -State $State -Name $name -CooldownSeconds 60 -MaxActionsPerDay ([int]$sshCfg.MaxActionsPerDay))) {
            return @{ status = 'failed'; detail = 'deferred: cooldown/cap'; acted = $false }
        }
        try {
            Start-Service -Name $sshCfg.ServiceName -ErrorAction Stop
            Register-Action -State $State -Name $name -Action 'StartService' | Out-Null
            $rec = Get-SubRecord -State $State -Name $name
            Save-SubRecord -State $State -Name $name -Record $rec
            Add-Action -Subsystem $name -Action 'StartService' -Result 'attempted' -Detail "service was $($service.Status)"
            return @{ status = 'remediating'; detail = 'service start attempted'; acted = $true }
        } catch {
            Register-Action -State $State -Name $name -Action 'StartService' | Out-Null
            Add-Action -Subsystem $name -Action 'StartService' -Result 'error' -Detail $_.Exception.Message
            return @{ status = 'failed'; detail = ('Start-Service threw: ' + $_.Exception.Message); acted = $true }
        }
    }

    $listening = Test-SshPort -Port ([int]$sshCfg.Port)
    $bannerTimeout = 3000
    if ($sshCfg.ContainsKey('BannerTimeoutMs')) { $bannerTimeout = [int]$sshCfg['BannerTimeoutMs'] }
    if ($bannerTimeout -le 0) { $bannerTimeout = 3000 }
    if ($listening -and (Test-SshBanner -Port ([int]$sshCfg.Port) -TimeoutMs $bannerTimeout)) {
        if ($rec.status -ne 'healthy') {
            $rec.status = 'healthy'; $rec.detail = ("service running, port {0} listening, banner ok" -f $sshCfg.Port)
            $rec.consecutive_failures = 0
            if (-not $rec.extra) { $rec.extra = @{} }
            $rec.extra['wedge_count'] = 0
            Save-SubRecord -State $State -Name $name -Record $rec
        }
        return @{ status = 'healthy'; detail = $rec.detail; acted = $false }
    }

    # Wedge, two signatures: nothing listens at all, or the port accepts TCP
    # but never returns the SSH banner. Restarting drops every live SSH
    # session, so it stays opt-in (Sshd.RestartOnWedge) and thresholded.
    if (-not $rec.extra) { $rec.extra = @{} }
    $wedgeCount = [int]$rec.extra['wedge_count'] + 1
    $rec.extra['wedge_count'] = $wedgeCount
    if ($listening) {
        $rec.status = 'wedge'
        $rec.detail = ("port {0} listening but SSH banner silent (wedge-unresponsive #{1})" -f $sshCfg.Port, $wedgeCount)
    } else {
        $rec.status = 'wedge'
        $rec.detail = ("service running but port {0} not listening (wedge #{1})" -f $sshCfg.Port, $wedgeCount)
    }
    Save-SubRecord -State $State -Name $name -Record $rec

    $canRestart = [bool]$sshCfg.RestartOnWedge -and $wedgeCount -ge [int]$sshCfg.WedgeThreshold
    if ($IsCheck -or -not $canRestart) {
        return @{ status = 'wedge'; detail = $rec.detail + $(if ($canRestart) { '' } else { '; restart disabled or below threshold' }); acted = $false }
    }
    if (-not (Test-ActionAllowed -State $State -Name $name -CooldownSeconds 300 -MaxActionsPerDay ([int]$sshCfg.MaxActionsPerDay))) {
        return @{ status = 'wedge'; detail = 'deferred: cooldown/cap'; acted = $false }
    }
    try {
        Restart-Service -Name $sshCfg.ServiceName -Force -ErrorAction Stop
        Register-Action -State $State -Name $name -Action 'RestartService' | Out-Null
        $rec = Get-SubRecord -State $State -Name $name
        if (-not $rec.extra) { $rec.extra = @{} }
        $rec.extra['wedge_count'] = 0
        Save-SubRecord -State $State -Name $name -Record $rec
        Add-Action -Subsystem $name -Action 'RestartService' -Result 'attempted' -Detail "wedge #$wedgeCount, port $($sshCfg.Port) silent"
        return @{ status = 'remediating'; detail = 'service restart attempted (wedge)'; acted = $true }
    } catch {
        Register-Action -State $State -Name $name -Action 'RestartService' | Out-Null
        Add-Action -Subsystem $name -Action 'RestartService' -Result 'error' -Detail $_.Exception.Message
        return @{ status = 'wedge'; detail = ('Restart-Service threw: ' + $_.Exception.Message); acted = $true }
    }
}

# ---------------------------------------------------------------------------
# Subsystem: herdr (user-level; owned by the Limited scheduled task)
# ---------------------------------------------------------------------------

function Resolve-HerdrExe {
    $cmd = Get-Command herdr -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return [string]$cmd.Source }
    $shim = Join-Path $env:LOCALAPPDATA 'mise\shims\herdr.exe'
    if (Test-Path -LiteralPath $shim) { return $shim }
    $root = Join-Path $env:LOCALAPPDATA 'mise\installs'
    if (Test-Path -LiteralPath $root) {
        $candidate = Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'github-herdrdev-herdr*' -or $_.Name -like 'aqua-*herdr*' } |
            Sort-Object Name -Descending | Select-Object -First 1
        if ($candidate) {
            $exe = Get-ChildItem -LiteralPath $candidate.FullName -Recurse -Filter 'herdr.exe' -ErrorAction SilentlyContinue |
                Sort-Object FullName -Descending | Select-Object -First 1
            if ($exe) { return $exe.FullName }
        }
    }
    return $null
}

function Get-HerdrServerRunning {
    param([string]$Exe)
    $out = & $Exe status 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $false }
    $text = ($out -join "`n")
    if ($text -match '(?ms)^server:\s*\r?\n(?:\s+.*\r?\n)*?\s+status:\s*(\S+)') {
        return ($Matches[1] -eq 'running')
    }
    return $false
}

function Invoke-HerdrCheck {
    param([hashtable]$Cfg, [hashtable]$State, [bool]$IsCheck, [bool]$ExpensiveDeferred, [bool]$LightProbe)
    $name = 'herdr'
    $hdCfg = $Cfg.Herdr
    $rec = Get-SubRecord -State $State -Name $name

    $exe = Resolve-HerdrExe
    if (-not $exe) {
        $rec.status = 'absent'; $rec.detail = 'herdr executable not found'; $rec.stage = 0; $rec.consecutive_failures = 0
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'absent'; detail = $rec.detail; acted = $false }
    }

    # Light probe (memory-deferred runs): `herdr status` spawns a child
    # process. Get-Process cannot distinguish the server from client
    # processes, so the honest answer under pressure is "unknown" — the
    # probe is deferred to the next non-deferred tick.
    if ($LightProbe) {
        $rec.status = 'unknown'; $rec.detail = 'server probe skipped under memory pressure (light mode)'
        $rec.consecutive_failures = 0
        Save-SubRecord -State $State -Name $name -Record $rec
        return @{ status = 'unknown'; detail = $rec.detail; acted = $false }
    }

    if (Get-HerdrServerRunning -Exe $exe) {
        if ($rec.status -ne 'healthy') {
            $rec.status = 'healthy'; $rec.detail = 'herdr server running'; $rec.stage = 0; $rec.consecutive_failures = 0
            Save-SubRecord -State $State -Name $name -Record $rec
        }
        return @{ status = 'healthy'; detail = 'herdr server running'; acted = $false }
    }

    $rec.status = 'failed'; $rec.detail = 'herdr server not running'
    $rec.consecutive_failures = [int]$rec.consecutive_failures + 1
    Save-SubRecord -State $State -Name $name -Record $rec
    if ($IsCheck) { return @{ status = 'failed'; detail = $rec.detail; acted = $false } }
    # Spawning the server allocates a new resident process; under memory
    # pressure this is the action most likely to cause exhaustion, so it
    # requires the expensive-action headroom.
    if ($ExpensiveDeferred) {
        return @{ status = 'failed'; detail = 'deferred: herdr spawn is an expensive action under memory pressure'; acted = $false }
    }
    if (-not (Test-ActionAllowed -State $State -Name $name -CooldownSeconds 120 -MaxActionsPerDay ([int]$hdCfg.MaxActionsPerDay))) {
        return @{ status = 'failed'; detail = 'deferred: cooldown/cap'; acted = $false }
    }

    try {
        # Spawn detached and hidden. The scheduled task is Limited, so the
        # server never inherits elevation and unelevated clients keep control.
        Start-Process -FilePath $exe -ArgumentList 'server' -WindowStyle Hidden | Out-Null
        Register-Action -State $State -Name $name -Action 'StartServer' | Out-Null
        $rec = Get-SubRecord -State $State -Name $name
        $rec.stage = 1
        Save-SubRecord -State $State -Name $name -Record $rec
        Add-Action -Subsystem $name -Action 'StartServer' -Result 'attempted' -Detail 'spawned herdr server (detached)'

        # Bounded in-run verification: poll until the server reports running.
        $deadline = (Get-Date).AddSeconds([int]$hdCfg.StartTimeoutSeconds)
        $up = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 1000
            if (Get-HerdrServerRunning -Exe $exe) { $up = $true; break }
        }
        if ($up) {
            $rec = Get-SubRecord -State $State -Name $name
            $rec.status = 'healthy'; $rec.detail = 'herdr server running (recovered this run)'
            $rec.stage = 0; $rec.consecutive_failures = 0
            Save-SubRecord -State $State -Name $name -Record $rec
            return @{ status = 'healthy'; detail = $rec.detail; acted = $true }
        }
        return @{ status = 'remediating'; detail = 'server spawn attempted; not yet confirmed'; acted = $true }
    } catch {
        Register-Action -State $State -Name $name -Action 'StartServer' | Out-Null
        Add-Action -Subsystem $name -Action 'StartServer' -Result 'error' -Detail $_.Exception.Message
        return @{ status = 'failed'; detail = ('Start-Process threw: ' + $_.Exception.Message); acted = $true }
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

function Invoke-Main {
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "watchdog config not found: $ConfigPath"
    }
    $cfg = Import-PowerShellDataFile -LiteralPath $ConfigPath
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

    # Safe resource reclamation: bound log/tmp growth before this run writes.
    # $cfg is a nested hashtable (Import-PowerShellDataFile); StrictMode makes
    # missing-key dot access throw, so optional keys are probed with
    # ContainsKey (same pattern as the Memory keys below).
    $retentionDays = 30
    if ($cfg.Watchdog.ContainsKey('LogRetentionDays')) { $retentionDays = [int]$cfg.Watchdog['LogRetentionDays'] }
    Invoke-StateRetention -Days $retentionDays

    Write-Log ("run start scope={0} check={1}" -f $Scope, [bool]$Check)

    $availableMB = Get-AvailableMemoryMB
    $commitMB = Get-CommitFreeMB
    $commitLimitMB = Get-CommitLimitMB
    $topProcs = @(Get-TopMemoryProcesses -Count 5)
    $deferBelow = [int]$cfg.Watchdog.Memory.DeferRemediationBelowMB
    # Optional keys: an older config without them keeps the previous
    # single-threshold, available-memory-only behavior. StrictMode makes
    # missing-key dot access throw, so probe with ContainsKey first.
    $memCfg = $cfg.Watchdog.Memory
    $expBelow = $deferBelow
    if ($memCfg.ContainsKey('DeferExpensiveActionBelowMB')) { $expBelow = [int]$memCfg['DeferExpensiveActionBelowMB'] }
    $commitBelow = 0
    if ($memCfg.ContainsKey('DeferCommitFreeBelowMB')) { $commitBelow = [int]$memCfg['DeferCommitFreeBelowMB'] }

    $availDeferred = ($availableMB -ge 0 -and $availableMB -lt $deferBelow)
    $commitDeferred = ($commitBelow -gt 0 -and $commitMB -ge 0 -and $commitMB -lt $commitBelow)
    $memoryDeferred = $availDeferred -or $commitDeferred
    if ($memoryDeferred) {
        $why = @()
        if ($availDeferred) { $why += ("available {0} MiB < {1} MiB" -f $availableMB, $deferBelow) }
        if ($commitDeferred) { $why += ("free commit {0} MiB < {1} MiB" -f $commitMB, $commitBelow) }
        $topDesc = (@($topProcs | Select-Object -First 3 | ForEach-Object { '{0}={1}MiB' -f $_.name, $_.mb }) -join ', ')
        Write-Log ("memory guard: " + ($why -join '; ') + "; detection only; top: " + $topDesc)
    }
    # Expensive actions need more headroom than cheap ones; they are deferred
    # independently so light recovery (service start, flushdns) still runs
    # while herdr spawn / tailscale up / adapter restart wait for headroom.
    $expensiveDeferred = (-not $memoryDeferred) -and ($availableMB -ge 0 -and $availableMB -lt $expBelow)
    if ($expensiveDeferred) {
        Write-Log ("memory guard: expensive actions deferred (available {0} MiB < {1} MiB)" -f $availableMB, $expBelow)
    }

    $state = Read-SubState
    $results = New-Object System.Collections.ArrayList
    $effectiveCheck = [bool]$Check -or $memoryDeferred
    # Under memory deferral the probes that spawn child processes are
    # downgraded to light mode (load suppression): detection continues via
    # in-process checks only and reports 'unknown' where a CLI probe would
    # be needed. No action can run while deferred anyway.
    $lightProbe = $memoryDeferred

    # Probe map: each entry re-runs one subsystem check. Used both for the
    # main pass and for post-action verification (always with -IsCheck so a
    # verify can never trigger a second action).
    $probeMap = @{
        network   = { param($ic, $ed, $lp) Invoke-NetworkCheck -Cfg $cfg -State $state -IsCheck $ic -ExpensiveDeferred $ed }
        tailscale = { param($ic, $ed, $lp) Invoke-TailscaleCheck -Cfg $cfg -State $state -IsCheck $ic -ExpensiveDeferred $ed -LightProbe $lp }
        sshd      = { param($ic, $ed, $lp) Invoke-SshdCheck -Cfg $cfg -State $state -IsCheck $ic }
        herdr     = { param($ic, $ed, $lp) Invoke-HerdrCheck -Cfg $cfg -State $state -IsCheck $ic -ExpensiveDeferred $ed -LightProbe $lp }
    }

    $runSubsystem = {
        param($name, $enabled)
        if (-not $enabled) { return }
        try {
            $r = & $probeMap[$name] $effectiveCheck $expensiveDeferred $lightProbe
            [void]$results.Add([pscustomobject]@{ name = $name; status = $r.status; detail = $r.detail; acted = $r.acted })
        } catch {
            [void]$results.Add([pscustomobject]@{ name = $name; status = 'error'; detail = $_.Exception.Message; acted = $false })
            Add-Action -Subsystem $name -Action 'check' -Result 'error' -Detail $_.Exception.Message
        }
    }

    $isSystem = ($Scope -eq 'System' -or $Scope -eq 'All')
    $isHerdr = ($Scope -eq 'Herdr' -or $Scope -eq 'All')

    if ($isSystem) {
        & $runSubsystem 'network' ([bool]$cfg.Network.Enabled)
        & $runSubsystem 'tailscale' ([bool]$cfg.Tailscale.Enabled)
        & $runSubsystem 'sshd' ([bool]$cfg.Sshd.Enabled)
    }
    if ($isHerdr) {
        & $runSubsystem 'herdr' ([bool]$cfg.Herdr.Enabled)
    }

    # Detection mutations (failure counters, wedge counts, stage hints) are
    # persisted only on real runs. -Check and memory-deferred runs evaluate
    # against live state but must not corrupt the recovery bookkeeping.
    if (-not $effectiveCheck) {
        Write-SubState -State $state
    }

    # Event-driven confirmation: instead of waiting a full interval to learn
    # whether an action worked, wait a bounded delay and re-probe each acted
    # subsystem once in -IsCheck mode (cannot act again). Runs after
    # Write-SubState so the verify's in-memory bookkeeping mutations are
    # never persisted. The delay is capped so a run stays far below the
    # task's ExecutionTimeLimit.
    $verifySeconds = 0
    if ($cfg.Watchdog.ContainsKey('PostActionVerifySeconds')) { $verifySeconds = [int]$cfg.Watchdog['PostActionVerifySeconds'] }
    if ($verifySeconds -lt 0) { $verifySeconds = 0 }
    if ($verifySeconds -gt 120) { $verifySeconds = 120 }
    $actedNames = @($results | Where-Object { $_.acted -eq $true } | ForEach-Object { $_.name })
    if (-not $effectiveCheck -and $verifySeconds -gt 0 -and $actedNames.Count -gt 0) {
        Start-Sleep -Seconds $verifySeconds
        foreach ($n in $actedNames) {
            if (-not $probeMap.Contains($n)) { continue }
            try {
                $vr = & $probeMap[$n] $true $expensiveDeferred $false
                $entry = @($results | Where-Object { $_.name -eq $n })[0]
                $entry | Add-Member -NotePropertyName verify -NotePropertyValue $vr.status -Force
                Write-Log ("verify {0}: {1} ({2})" -f $n, $vr.status, $vr.detail)
            } catch {
                Write-Log ("verify {0} threw: {1}" -f $n, $_.Exception.Message)
            }
        }
    }

    $unhealthy = @($results | Where-Object { $_.status -in @('failed', 'wedge', 'unknown', 'auth-required', 'error') })
    $deferred = @($results | Where-Object { $_.detail -match 'deferred' })

    $report = [pscustomobject]@{
        schema = 1
        platform = 'windows-11'
        scope = $Scope
        check_only = [bool]$Check
        memory_deferred = $memoryDeferred
        expensive_deferred = $expensiveDeferred
        available_memory_mb = $availableMB
        commit_free_mb = $commitMB
        generated_at = (Get-IsoNow)
        memory = [pscustomobject]@{
            available_mb = $availableMB
            commit_free_mb = $commitMB
            commit_limit_mb = $commitLimitMB
            deferred = $memoryDeferred
            expensive_deferred = $expensiveDeferred
            light_probe = $lightProbe
            top_processes = @($topProcs)
        }
        subsystems = @($results)
        actions = @($script:Actions)
    }
    $tmp = $script:StatusFile + '.tmp'
    [System.IO.File]::WriteAllText($tmp, ($report | ConvertTo-Json -Depth 6) + "`n", (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $script:StatusFile -Force

    if ($memoryDeferred) { return 3 }
    if ($unhealthy.Count -gt 0) { return 1 }
    if ($deferred.Count -gt 0) { return 3 }
    return 0
}

# One mutex per privilege lane: the elevated System task and the Limited
# Herdr task may run concurrently, but two runs of the same lane must not.
$lanes = @()
if ($Scope -eq 'System' -or $Scope -eq 'All') { $lanes += 'system' }
if ($Scope -eq 'Herdr' -or $Scope -eq 'All') { $lanes += 'herdr' }
$mutexes = @()
$ownedAll = $true
foreach ($lane in $lanes) {
    $m = New-Object System.Threading.Mutex($false, ('Local\pc-setup-watchdog-' + $lane))
    if ($m.WaitOne(0)) {
        $mutexes += $m
    } else {
        $ownedAll = $false
        $m.Dispose()
        break
    }
}
$exitCode = 0
try {
    if (-not $ownedAll) {
        Write-Host 'another watchdog run holds the lock'
        $exitCode = 75
    } else {
        try {
            $exitCode = Invoke-Main
        } catch {
            Write-Host ('watchdog failed: ' + $_.Exception.Message)
            $exitCode = 2
        }
    }
} finally {
    foreach ($m in $mutexes) {
        try { $m.ReleaseMutex() } catch { }
        $m.Dispose()
    }
}
exit $exitCode
