# Contract test for the unattended recovery watchdog (ADR-0036, Issue #385).
# Non-destructive: never stops services, never injects faults, never writes to
# the real state directory. Safe to run on CI (windows-latest) where the
# scheduled tasks and ProgramData deployment do not exist — live-state checks
# are skipped with a warning in that case.
#
#   testWatchdogContract.ps1 [-Quiet]
#
# Exit codes: 0 all contract checks passed, 1 contract violation, 2 internal error.
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param([switch]$Quiet)

$ErrorActionPreference = 'Continue'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$monitorDir = Join-Path (Split-Path -Parent $scriptDir) 'monitor'
$watchdog = Join-Path $monitorDir 'watchdog.ps1'
$config = Join-Path $monitorDir 'watchdog.psd1'
$installer = Join-Path $monitorDir 'installWatchdog.ps1'

$failures = New-Object System.Collections.ArrayList
$warnings = New-Object System.Collections.ArrayList
function Pass($msg) { if (-not $Quiet) { Write-Host "PASS  $msg" } }
function Warn($msg) { [void]$warnings.Add($msg); Write-Host "WARN  $msg" }
function Fail($msg) { [void]$failures.Add($msg); Write-Host "FAIL  $msg" }

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('watchdog-contract-' + $PID)
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null

try {
    # --- 1. Config schema -----------------------------------------------------
    if (-not (Test-Path -LiteralPath $config)) { Fail "config missing: $config" }
    else {
        try {
            $cfg = Import-PowerShellDataFile -LiteralPath $config -ErrorAction Stop
            Pass 'watchdog.psd1 imports'

            $interval = [int]$cfg.Watchdog.IntervalSeconds
            if ($interval -lt 60 -or $interval -gt 3600) { Fail "IntervalSeconds=$interval outside 60..3600" }
            elseif ($interval -gt 180) { Warn "IntervalSeconds=$interval exceeds the 180s baseline assumed by ADR-0036 recovery objectives" }
            else { Pass "IntervalSeconds=$interval within contract" }

            $retention = $cfg.Watchdog.LogRetentionDays
            if ($null -ne $retention -and [int]$retention -lt 0) { Fail "LogRetentionDays=$retention must be >= 0" }
            else { Pass "LogRetentionDays=$(if ($null -ne $retention) { $retention } else { 'default(30)' })" }

            $verifySec = $cfg.Watchdog.PostActionVerifySeconds
            if ($null -ne $verifySec -and ([int]$verifySec -lt 0 -or [int]$verifySec -gt 120)) { Fail "PostActionVerifySeconds=$verifySec outside 0..120" }
            else { Pass "PostActionVerifySeconds=$(if ($null -ne $verifySec) { $verifySec } else { 'default(0)' })" }

            $retryDelay = $cfg.Watchdog.RetryDelaySeconds
            if ($null -ne $retryDelay -and ([int]$retryDelay -lt 0 -or [int]$retryDelay -gt 120)) { Fail "RetryDelaySeconds=$retryDelay outside 0..120" }
            else { Pass "RetryDelaySeconds=$(if ($null -ne $retryDelay) { $retryDelay } else { 'default(20)' })" }

            # Memory.Relief: bounded RAM reclamation. When present the knobs
            # must stay inside safe ranges; the exclusion list must exist.
            $relief = $cfg.Watchdog.Memory.Relief
            if ($null -ne $relief) {
                if ($relief.ContainsKey('MaxTrimPerRun') -and [int]$relief['MaxTrimPerRun'] -gt 20) { Fail "Relief.MaxTrimPerRun=$($relief['MaxTrimPerRun']) too large" }
                if ($relief.ContainsKey('MinProcessMB') -and [int]$relief['MinProcessMB'] -lt 32) { Fail "Relief.MinProcessMB too small" }
                if (-not $relief.ContainsKey('ExcludeProcesses') -or @($relief['ExcludeProcesses']).Count -lt 5) { Fail 'Relief.ExcludeProcesses missing or too small' }
                # Trim targets are an explicit allowlist; it must exist, be
                # non-trivial, and never overlap the exclusion list.
                if (-not $relief.ContainsKey('AllowedProcesses') -or @($relief['AllowedProcesses']).Count -lt 3) {
                    Fail 'Relief.AllowedProcesses missing or too small'
                } else {
                    $exSet = @{}; foreach ($n in @($relief['ExcludeProcesses'])) { $exSet[[string]$n.ToLowerInvariant()] = $true }
                    $overlap = @(@($relief['AllowedProcesses']) | Where-Object { $exSet.ContainsKey([string]$_.ToLowerInvariant()) })
                    if ($overlap.Count -gt 0) { Fail "Relief allowlist overlaps exclusions: $($overlap -join ', ')" }
                    else { Pass "Relief.AllowedProcesses=$(@($relief['AllowedProcesses']).Count) entries, no exclusion overlap" }
                }
                Pass 'Memory.Relief bounded'
            }

            $deferMB = [int]$cfg.Watchdog.Memory.DeferRemediationBelowMB
            if ($deferMB -le 0) { Fail "DeferRemediationBelowMB=$deferMB must be positive" }
            else { Pass "DeferRemediationBelowMB=$deferMB" }

            # Optional tiered-guard keys (ADR-0036 §5). When present they must
            # be ordered: hard floor <= expensive floor, commit floor >= 0.
            $expMB = $cfg.Watchdog.Memory.DeferExpensiveActionBelowMB
            if ($null -ne $expMB) {
                if ([int]$expMB -lt $deferMB) { Fail "DeferExpensiveActionBelowMB=$expMB < DeferRemediationBelowMB=$deferMB" }
                else { Pass "DeferExpensiveActionBelowMB=$expMB" }
            }
            $commitMB = $cfg.Watchdog.Memory.DeferCommitFreeBelowMB
            if ($null -ne $commitMB) {
                if ([int]$commitMB -lt 0) { Fail "DeferCommitFreeBelowMB=$commitMB must be >= 0" }
                else { Pass "DeferCommitFreeBelowMB=$commitMB" }
            }

            $net = $cfg.Network
            if (-not $net.Enabled) { Fail 'Network.Enabled is false' }
            if (-not $net.Stages -or @($net.Stages).Count -eq 0) { Fail 'Network.Stages is empty' }
            else {
                $known = @('FlushDns', 'RenewDhcp', 'RestartAdapter')
                foreach ($s in @($net.Stages)) { if ($known -notcontains $s) { Fail "unknown network stage: $s" } }
                Pass ('Network.Stages=' + (@($net.Stages) -join '>'))
            }
            if ([int]$net.StageCooldownSeconds -le 0) { Fail 'StageCooldownSeconds must be positive' }
            if ([int]$net.RestartAdapterCooldownSeconds -lt [int]$net.StageCooldownSeconds) {
                Fail 'RestartAdapterCooldownSeconds must be >= StageCooldownSeconds (disruptive stage needs the longest quiet period)'
            }
            foreach ($k in @('ProbeHost', 'ProbeTcpAddress')) {
                if ([string]::IsNullOrWhiteSpace([string]$net.$k)) { Fail "Network.$k is empty" }
            }
            if ([int]$net.ProbeTcpPort -lt 1 -or [int]$net.ProbeTcpPort -gt 65535) { Fail 'ProbeTcpPort out of range' }
            if ([int]$net.MaxActionsPerDay -le 0) { Fail 'Network.MaxActionsPerDay must be positive' }

            $ts = $cfg.Tailscale
            if (-not $ts.Enabled) { Fail 'Tailscale.Enabled is false' }
            if ([string]::IsNullOrWhiteSpace([string]$ts.ServiceName)) { Fail 'Tailscale.ServiceName is empty' }
            if ([string]::IsNullOrWhiteSpace([string]$ts.CliPath)) { Fail 'Tailscale.CliPath is empty' }
            if ([int]$ts.UpTimeoutSeconds -le 0) { Fail 'UpTimeoutSeconds must be positive' }
            if ([int]$ts.MaxActionsPerDay -le 0) { Fail 'Tailscale.MaxActionsPerDay must be positive' }

            $ssh = $cfg.Sshd
            if (-not $ssh.Enabled) { Fail 'Sshd.Enabled is false' }
            if ([string]::IsNullOrWhiteSpace([string]$ssh.ServiceName)) { Fail 'Sshd.ServiceName is empty' }
            if ([int]$ssh.Port -lt 1 -or [int]$ssh.Port -gt 65535) { Fail 'Sshd.Port out of range' }
            $bannerMs = $ssh.BannerTimeoutMs
            if ($null -ne $bannerMs -and ([int]$bannerMs -lt 500 -or [int]$bannerMs -gt 30000)) { Fail "Sshd.BannerTimeoutMs=$bannerMs outside 500..30000" }
            if ([int]$ssh.MaxActionsPerDay -le 0) { Fail 'Sshd.MaxActionsPerDay must be positive' }

            $hd = $cfg.Herdr
            if (-not $hd.Enabled) { Fail 'Herdr.Enabled is false' }
            if ([int]$hd.StartTimeoutSeconds -le 0) { Fail 'StartTimeoutSeconds must be positive' }
            if ([int]$hd.MaxActionsPerDay -le 0) { Fail 'Herdr.MaxActionsPerDay must be positive' }

            if ($failures.Count -eq 0) { Pass 'watchdog.psd1 contract values' }
        } catch {
            Fail ('watchdog.psd1 import failed: ' + $_.Exception.Message)
        }
    }

    # --- 2. Script parse -------------------------------------------------------
    foreach ($pair in @(@('watchdog.ps1', $watchdog), @('installWatchdog.ps1', $installer))) {
        $name = $pair[0]; $path = $pair[1]
        if (-not (Test-Path -LiteralPath $path)) { Fail "$name missing: $path"; continue }
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errs)
        if ($errs.Count -gt 0) { Fail "$name parse errors: $($errs.Count)" }
        else { Pass "$name parses" }
    }

    # --- 2b. Deployment ACL contract (static) ----------------------------------
    # The SYSTEM lane executes the deployed script and LoadFrom's the cached
    # DLL, so the installer must enforce — not assume — that non-elevated
    # users cannot modify the deployment: owner pinning, reparse-point and
    # ancestor-chain verification, no reuse of untrusted artifacts, and
    # stale-DLL removal. Live ACL verification is part of on-site deployment.
    $instSrc = Get-Content -LiteralPath $installer -Raw
    $hardeningMarkers = @(
        'Assert-TrustedPathChain',   # ancestor chain: reparse/owner/DACL verified
        'Assert-TrustedDirectory',   # per-directory trust check
        'Test-IsReparsePoint',       # junction/symlink refusal
        'SetOwner',                  # owner pinned to SYSTEM (owner can rewrite DACL)
        'UntrustedWriteMask',        # destructive-rights DACL scan
        'WatchdogMemTrim.dll'        # stale cached DLL is deleted, never reused
    )
    $missing = @($hardeningMarkers | Where-Object { $instSrc -notmatch [regex]::Escape($_) })
    if ($missing.Count -gt 0) { Fail "installer missing deployment-hardening markers: $($missing -join ', ')" }
    else { Pass 'installer enforces owner/DACL/reparse/no-reuse deployment contract' }
    # Ordering: trust assertions and staging verification must precede the
    # rename switch so an untrusted tree or unverified artifacts never reach
    # the deployment name.
    $assertPos = $instSrc.IndexOf('Assert-TrustedPathChain -Path $deployDir')
    $sourcePos = $instSrc.IndexOf('Assert-SourceOutsideDeployment -DeployDir')
    $stagePos = $instSrc.IndexOf('Assert-StagedDeployment -StagingDir')
    $switchPos = $instSrc.IndexOf('Invoke-DeploySwitch -DeployDir')
    if ($assertPos -lt 0 -or $sourcePos -lt 0 -or $stagePos -lt 0 -or $switchPos -lt 0 -or
        -not ($assertPos -lt $switchPos -and $sourcePos -lt $switchPos -and $stagePos -lt $switchPos)) {
        Fail 'installer does not verify trust/source/staging before the deploy switch'
    } else { Pass 'trust, source, and staging checks precede deploy switch' }

    # --- 2c. Deployment switch contract: first install / redeploy / rollback --
    # Extract the real deploy functions from the installer and exercise them
    # against temp dirs. Stop-WithError exits the process, so it is overridden
    # to throw; Move-Item is overridden only to inject the switch failure.
    $instAst = [System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$null, [ref]$null)
    $wantedFns = @('Stop-WithError', 'Assert-SourceOutsideDeployment', 'Assert-StagedDeployment', 'Invoke-DeploySwitch')
    $fnAsts = $instAst.FindAll({
        param($a)
        $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and ($wantedFns -contains $a.Name)
    }, $true)
    if ($fnAsts.Count -ne $wantedFns.Count) {
        Fail "installer deploy functions missing: found $($fnAsts.Count)/$($wantedFns.Count)"
    } else {
        Invoke-Expression (($fnAsts | ForEach-Object { $_.Extent.Text }) -join "`n`n")
        function Stop-WithError { param([string]$Message) throw "Stop-WithError: $Message" }

        $depBase = Join-Path $tempRoot 'deploy-switch'
        $deployDir = Join-Path $depBase 'watchdog'
        $stagingDir = "$deployDir.staging"
        $backupDir = "$deployDir.rollback"
        function New-Staging {
            param([string]$Dir, [string]$Tag, [switch]$BadConfig, [switch]$BadScript)
            New-Item -ItemType Directory -Force -Path $Dir | Out-Null
            Set-Content -LiteralPath (Join-Path $Dir 'watchdog.ps1') -Value $(if ($BadScript) { 'function {' } else { "# $Tag" })
            Set-Content -LiteralPath (Join-Path $Dir 'watchdog.psd1') -Value $(if ($BadConfig) { 'this is not = valid }{' } else { "@{ Marker = '$Tag' }" })
        }
        function New-OldDeploy {
            param([string]$Dir, [string]$Tag)
            New-Item -ItemType Directory -Force -Path $Dir | Out-Null
            Set-Content -LiteralPath (Join-Path $Dir 'watchdog.ps1') -Value "# old-$Tag"
            Set-Content -LiteralPath (Join-Path $Dir 'watchdog.psd1') -Value "@{ Marker = 'old-$Tag' }"
            Set-Content -LiteralPath (Join-Path $Dir 'legacy.marker') -Value 'foreign file'
        }

        # 1. First install: no old deployment -> staging takes the name.
        if (Test-Path -LiteralPath $deployDir) { Remove-Item -LiteralPath $deployDir -Recurse -Force }
        New-Staging -Dir $stagingDir -Tag 'v1'
        Invoke-DeploySwitch -DeployDir $deployDir -StagingDir $stagingDir
        $ok = (Test-Path -LiteralPath (Join-Path $deployDir 'watchdog.ps1')) -and
              (-not (Test-Path -LiteralPath $stagingDir)) -and
              (-not (Test-Path -LiteralPath $backupDir))
        if ($ok) { Pass 'deploy switch: first install places verified staging' }
        else { Fail 'deploy switch: first install left unexpected state' }

        # 2. Redeploy: old deployment (with foreign file) is replaced wholesale.
        New-OldDeploy -Dir $deployDir -Tag 'v1'   # simulate pre-existing deploy
        New-Staging -Dir $stagingDir -Tag 'v2'
        Invoke-DeploySwitch -DeployDir $deployDir -StagingDir $stagingDir
        $script2 = Get-Content -LiteralPath (Join-Path $deployDir 'watchdog.ps1') -Raw
        $ok = ($script2 -match 'v2') -and
              (-not (Test-Path -LiteralPath (Join-Path $deployDir 'legacy.marker'))) -and
              (-not (Test-Path -LiteralPath $stagingDir)) -and
              (-not (Test-Path -LiteralPath $backupDir))
        if ($ok) { Pass 'deploy switch: redeploy replaces old deployment, no residue' }
        else { Fail 'deploy switch: redeploy left stale files or residue' }

        # 3. Rollback: injected switch failure must restore the old deployment.
        New-OldDeploy -Dir $deployDir -Tag 'v2'
        New-Staging -Dir $stagingDir -Tag 'v3'
        $script:failStagingMove = $true
        function Move-Item {
            param($LiteralPath, $Path, $Destination, [switch]$Recurse, [switch]$Force, $ErrorAction, $Confirm, $WhatIf)
            if ($script:failStagingMove -and "$LiteralPath" -like '*.staging') { throw 'injected staging move failure' }
            $fwd = @{}
            foreach ($k in 'LiteralPath','Path','Destination','Recurse','Force','ErrorAction','Confirm','WhatIf') {
                if ($PSBoundParameters.ContainsKey($k)) { $fwd[$k] = $PSBoundParameters[$k] }
            }
            Microsoft.PowerShell.Management\Move-Item @fwd
        }
        $threw = $false
        try { Invoke-DeploySwitch -DeployDir $deployDir -StagingDir $stagingDir } catch { $threw = $true }
        Remove-Item -LiteralPath "Function:\Move-Item" -Force -ErrorAction SilentlyContinue
        $script:failStagingMove = $false
        $oldScript = Get-Content -LiteralPath (Join-Path $deployDir 'watchdog.ps1') -Raw -ErrorAction SilentlyContinue
        $ok = $threw -and ($oldScript -match 'old-v2') -and
              (Test-Path -LiteralPath (Join-Path $deployDir 'legacy.marker')) -and
              (-not (Test-Path -LiteralPath $stagingDir)) -and
              (-not (Test-Path -LiteralPath $backupDir))
        if ($ok) { Pass 'deploy switch: failure rolls back to old deployment intact' }
        else { Fail 'deploy switch: rollback did not restore old deployment' }

        # 3b. First-install failure: no old deployment -> deploy dir stays absent.
        if (Test-Path -LiteralPath $deployDir) { Remove-Item -LiteralPath $deployDir -Recurse -Force }
        New-Staging -Dir $stagingDir -Tag 'v4'
        $script:failStagingMove = $true
        function Move-Item {
            param($LiteralPath, $Path, $Destination, [switch]$Recurse, [switch]$Force, $ErrorAction, $Confirm, $WhatIf)
            if ($script:failStagingMove -and "$LiteralPath" -like '*.staging') { throw 'injected staging move failure' }
            $fwd = @{}
            foreach ($k in 'LiteralPath','Path','Destination','Recurse','Force','ErrorAction','Confirm','WhatIf') {
                if ($PSBoundParameters.ContainsKey($k)) { $fwd[$k] = $PSBoundParameters[$k] }
            }
            Microsoft.PowerShell.Management\Move-Item @fwd
        }
        $threw = $false
        try { Invoke-DeploySwitch -DeployDir $deployDir -StagingDir $stagingDir } catch { $threw = $true }
        Remove-Item -LiteralPath "Function:\Move-Item" -Force -ErrorAction SilentlyContinue
        $script:failStagingMove = $false
        $ok = $threw -and (-not (Test-Path -LiteralPath $deployDir)) -and (-not (Test-Path -LiteralPath $stagingDir))
        if ($ok) { Pass 'deploy switch: first-install failure leaves no deployment' }
        else { Fail 'deploy switch: first-install failure left unexpected state' }

        # 4. Self-delete prohibition: source inside deploy dir is refused.
        $threw = $false
        try { Assert-SourceOutsideDeployment -DeployDir $deployDir -SourcePaths @((Join-Path $deployDir 'watchdog.ps1')) } catch { $threw = $true }
        $ok = $threw
        if (-not $ok) {
            try { Assert-SourceOutsideDeployment -DeployDir $deployDir -SourcePaths @((Join-Path $tempRoot 'outside.ps1')) } catch { $ok = $false }
        }
        if ($ok) { Pass 'deploy switch: copy source inside deploy dir refused' }
        else { Fail 'deploy switch: self-delete source not refused (or outside source wrongly refused)' }

        # 5. Staging verification: missing/broken artifacts are refused.
        $bad1 = Join-Path $tempRoot 'staging-missing'; New-Item -ItemType Directory -Force $bad1 | Out-Null
        Set-Content -LiteralPath (Join-Path $bad1 'watchdog.ps1') -Value '# only script'
        $threw = $false
        try { Assert-StagedDeployment -StagingDir $bad1 } catch { $threw = $true }
        New-Staging -Dir (Join-Path $tempRoot 'staging-badps1') -Tag 'x' -BadScript
        $threw2 = $false
        try { Assert-StagedDeployment -StagingDir (Join-Path $tempRoot 'staging-badps1') } catch { $threw2 = $true }
        New-Staging -Dir (Join-Path $tempRoot 'staging-badcfg') -Tag 'x' -BadConfig
        $threw3 = $false
        try { Assert-StagedDeployment -StagingDir (Join-Path $tempRoot 'staging-badcfg') } catch { $threw3 = $true }
        if ($threw -and $threw2 -and $threw3) { Pass 'deploy switch: unverified staging is refused' }
        else { Fail 'deploy switch: staging verification accepted invalid artifacts' }
    }

    # --- 3. -Check exit-code and status.json contract --------------------------
    $checkState = Join-Path $tempRoot 'state-check'
    $exit = 75
    for ($i = 0; $i -lt 3 -and $exit -eq 75; $i++) {
        if ($i -gt 0) { Start-Sleep -Seconds 5 }
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $watchdog -Scope All -Check -StateDir $checkState | Out-Null
        $exit = $LASTEXITCODE
    }
    if ($exit -eq 75) { Warn 'watchdog -Check could not acquire lane mutex (concurrent run); skipped' }
    elseif ($exit -eq 2) { Fail 'watchdog -Check exited 2 (internal error)' }
    elseif ($exit -notin @(0, 1, 3)) { Fail "watchdog -Check unexpected exit $exit" }
    else { Pass "watchdog -Check exit=$exit (contract: 0/1/3)" }

    $statusFile = Join-Path $checkState 'status.json'
    if (Test-Path -LiteralPath $statusFile) {
        try {
            $status = Get-Content -LiteralPath $statusFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($status.schema -ne 1) { Fail "status.json schema=$($status.schema), expected 1" }
            if (-not $status.subsystems -or @($status.subsystems).Count -eq 0) { Fail 'status.json has no subsystems' }
            if ($null -eq $status.generated_at) { Fail 'status.json missing generated_at' }
            else { [void][DateTime]::Parse($status.generated_at) }
            if ($null -eq $status.memory_deferred) { Fail 'status.json missing memory_deferred' }
            if ($null -eq $status.memory) { Fail 'status.json missing memory object (cause measurement)' }
            else {
                foreach ($k in @('available_mb', 'commit_free_mb', 'commit_limit_mb', 'top_processes')) {
                    if (-not ($status.memory.PSObject.Properties.Name -contains $k)) { Fail "status.json memory missing '$k'" }
                }
            }
            foreach ($s in @($status.subsystems)) {
                foreach ($k in @('name', 'status', 'detail')) {
                    if (-not ($s.PSObject.Properties.Name -contains $k)) { Fail "subsystem entry missing '$k'" }
                }
            }
            Pass 'status.json schema contract'
        } catch {
            Fail ('status.json invalid: ' + $_.Exception.Message)
        }
    } else {
        Fail "status.json not written: $statusFile"
    }

    # --- 4. Memory-guard contract (non-destructive) ------------------------------
    # A run under an impossible defer threshold must behave exactly like
    # -Check: detection only, exit 3, memory_deferred=true, and no persistent
    # recovery state. No fault is injected; remediation is impossible by
    # construction in this mode.
    $hotConfig = Join-Path $tempRoot 'watchdog-hot.psd1'
    (Get-Content -LiteralPath $config -Raw) -replace 'DeferRemediationBelowMB = \d+', 'DeferRemediationBelowMB = 999999' |
        Set-Content -LiteralPath $hotConfig -Encoding UTF8
    $guardState = Join-Path $tempRoot 'state-guard'
    $guardExit = 75
    for ($i = 0; $i -lt 3 -and $guardExit -eq 75; $i++) {
        if ($i -gt 0) { Start-Sleep -Seconds 5 }
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $watchdog -Scope System -ConfigPath $hotConfig -StateDir $guardState | Out-Null
        $guardExit = $LASTEXITCODE
    }
    if ($guardExit -eq 3) {
        $gStatus = Get-Content -LiteralPath (Join-Path $guardState 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($gStatus.memory_deferred -eq $true) {
            if (Test-Path -LiteralPath (Join-Path $guardState 'subsystems.json')) {
                Fail 'memory-deferred run wrote subsystems.json (detection must not persist recovery state)'
            } else {
                Pass 'memory guard defers remediation (exit 3, memory_deferred, no state writes)'
            }
        } else {
            Fail 'exit 3 but status.json memory_deferred is not true'
        }
    } elseif ($guardExit -eq 75) {
        Warn 'memory-guard check skipped: lane mutex busy'
    } else {
        Fail "memory-guard run exit=$guardExit, expected 3"
    }

    # --- 4b. Memory-relief state transitions ------------------------------------
    # Exercises the relief state machine under forced deferral. All runs are
    # detection-only for subsystems (deferred => effectiveCheck), so no
    # remediation can fire; the only mutation is the bounded, non-destructive
    # EmptyWorkingSet trim and its own bookkeeping file.
    function Invoke-GuardRun {
        param([string]$CfgPath, [string]$StatePath)
        $code = 75
        for ($i = 0; $i -lt 3 -and $code -eq 75; $i++) {
            if ($i -gt 0) { Start-Sleep -Seconds 5 }
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $watchdog -Scope System -ConfigPath $CfgPath -StateDir $StatePath | Out-Null
            $code = $LASTEXITCODE
        }
        return $code
    }

    $baseRaw = Get-Content -LiteralPath $config -Raw
    $hotRaw = $baseRaw -replace 'DeferRemediationBelowMB = \d+', 'DeferRemediationBelowMB = 999999'

    # Transition 1: relief disabled -> attempted=false, reason=disabled,
    # and no memory-relief.json is ever created.
    $offConfig = Join-Path $tempRoot 'watchdog-relief-off.psd1'
    ($hotRaw -replace '(?s)(Relief = @\{\s*Enabled = )\$true', '${1}$$false') |
        Set-Content -LiteralPath $offConfig -Encoding UTF8
    $offState = Join-Path $tempRoot 'state-relief-off'
    $offExit = Invoke-GuardRun -CfgPath $offConfig -StatePath $offState
    if ($offExit -eq 3) {
        $oStatus = Get-Content -LiteralPath (Join-Path $offState 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $oRelief = $oStatus.memory.relief
        if ($oRelief.attempted -eq $false -and $oRelief.reason -eq 'disabled' -and
            -not (Test-Path -LiteralPath (Join-Path $offState 'memory-relief.json'))) {
            Pass 'relief disabled: no attempt, no bookkeeping file'
        } else {
            Fail "relief disabled but status=$($oRelief | ConvertTo-Json -Compress)"
        }
    } elseif ($offExit -eq 75) { Warn 'relief-disabled transition skipped: lane mutex busy' }
    else { Fail "relief-disabled run exit=$offExit, expected 3" }

    # Transition 2+3: relief enabled -> one bounded trim writes
    # memory-relief.json (reliefs_today=1); an immediate second run hits the
    # cooldown and leaves the counter unchanged. The allowlist is widened to
    # processes guaranteed to exist (the test's own shell lineage) so the
    # transition is deterministic on CI; trims stay non-destructive.
    $onConfig = Join-Path $tempRoot 'watchdog-relief-on.psd1'
    ($hotRaw `
        -replace 'MinProcessMB = \d+', 'MinProcessMB = 1' `
        -replace 'MaxTrimPerRun = \d+', 'MaxTrimPerRun = 2' `
        -replace '(?s)(AllowedProcesses = @\()[^)]*\)', '${1}''powershell'', ''pwsh'', ''conhost'', ''cmd'')') |
        Set-Content -LiteralPath $onConfig -Encoding UTF8
    $onState = Join-Path $tempRoot 'state-relief-on'
    # Pre-warm the memtrim cache exactly as a healthy tick would: deferral
    # forbids compiling, so the enabled-transition run needs the DLL already
    # present. Compiling here in the test harness is equivalent — the contract
    # under test is "warm cache -> bounded trim", not "who compiled it".
    New-Item -ItemType Directory -Force -Path $onState | Out-Null
    # The warm compile MUST run under powershell.exe (Windows PowerShell
    # 5.1): the watchdog itself is powershell.exe, and an assembly compiled
    # by pwsh 7 targets .NET Core which net48 cannot LoadFrom. CI runs this
    # test under pwsh, so compiling in-process here would produce an
    # unloadable DLL.
    $warmPs1 = Join-Path $tempRoot 'warm-memtrim.ps1'
    $warmBody = @'
param([string]$Out)
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class WatchdogMemTrim {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(int dwDesiredAccess, bool bInheritHandle, int dwProcessId);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);
    [DllImport("psapi.dll", SetLastError = true)]
    public static extern bool EmptyWorkingSet(IntPtr hProcess);
}
"@ -OutputAssembly $Out -OutputType Library
'@
    Set-Content -LiteralPath $warmPs1 -Value $warmBody -Encoding UTF8
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $warmPs1 -Out (Join-Path $onState 'WatchdogMemTrim.dll') | Out-Null
    if (-not (Test-Path -LiteralPath (Join-Path $onState 'WatchdogMemTrim.dll'))) {
        Warn 'could not pre-warm WatchdogMemTrim.dll'
    }
    $onExit = Invoke-GuardRun -CfgPath $onConfig -StatePath $onState
    if ($onExit -eq 3) {
        $nStatus = Get-Content -LiteralPath (Join-Path $onState 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $nRelief = $nStatus.memory.relief
        $reliefFile = Join-Path $onState 'memory-relief.json'
        if ($nRelief.attempted -eq $true) {
            # Reclaimed-bytes unit regression guard: WorkingSet64 deltas are
            # bytes; reclaimed_mb_est must be MiB, i.e. <= sum of per-entry
            # MB deltas + rounding, never ~1024x larger.
            $perEntryMB = 0
            foreach ($t in @($nRelief.trimmed)) {
                if ($t.trimmed -and $t.ws_after_mb -ge 0) { $perEntryMB += ($t.ws_before_mb - $t.ws_after_mb) }
            }
            $unitOk = ($nRelief.reclaimed_mb_est -ge 0 -and $nRelief.reclaimed_mb_est -le ($perEntryMB + @($nRelief.trimmed).Count + 1))
            if (-not $unitOk) { Fail "reclaimed_mb_est=$($nRelief.reclaimed_mb_est) inconsistent with per-entry deltas (unit bug?)" }
            if (Test-Path -LiteralPath $reliefFile) {
                $rs1 = Get-Content -LiteralPath $reliefFile -Raw -Encoding UTF8 | ConvertFrom-Json
                if ([int]$rs1.reliefs_today -eq 1) {
                    # Immediate second run: cooldown must hold, counter stays 1.
                    $onExit2 = Invoke-GuardRun -CfgPath $onConfig -StatePath $onState
                    $rs2 = Get-Content -LiteralPath $reliefFile -Raw -Encoding UTF8 | ConvertFrom-Json
                    $s2 = Get-Content -LiteralPath (Join-Path $onState 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($onExit2 -eq 3 -and [int]$rs2.reliefs_today -eq 1 -and $s2.memory.relief.reason -eq 'cooldown') {
                        Pass 'relief enabled: trim + bookkeeping, then cooldown holds (reliefs_today=1)'
                    } else {
                        Fail "relief cooldown transition failed: exit2=$onExit2 today=$($rs2.reliefs_today) reason=$($s2.memory.relief.reason)"
                    }
                } else { Fail "memory-relief.json reliefs_today=$($rs1.reliefs_today), expected 1" }
            } else {
                # No eligible process on this host: attempted=true but no
                # candidates -> no state file. Acceptable; unit guard still ran.
                if ($nRelief.reason -eq 'no eligible process above threshold') {
                    Pass 'relief enabled: attempted, no eligible allowlisted process on this host (unit guard ok)'
                } else { Fail "relief enabled but no bookkeeping and reason='$($nRelief.reason)'" }
            }
        } else {
            Fail "relief enabled but attempted=$($nRelief.attempted) reason='$($nRelief.reason)'"
        }
    } elseif ($onExit -eq 75) { Warn 'relief-enabled transition skipped: lane mutex busy' }
    else { Fail "relief-enabled run exit=$onExit, expected 3" }

    # Transition 4: cold cache under deferral -> compile is forbidden, so no
    # WatchdogMemTrim.dll may be produced and relief reports cache-cold.
    $coldState = Join-Path $tempRoot 'state-relief-cold'
    $coldExit = Invoke-GuardRun -CfgPath $onConfig -StatePath $coldState
    if ($coldExit -eq 3) {
        $cStatus = Get-Content -LiteralPath (Join-Path $coldState 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $cRelief = $cStatus.memory.relief
        $dllPath = Join-Path $coldState 'WatchdogMemTrim.dll'
        if ($cRelief.attempted -eq $false -and [string]$cRelief.reason -match 'cache cold' -and
            -not (Test-Path -LiteralPath $dllPath)) {
            Pass 'deferral never compiles: cold cache -> relief unavailable, no DLL written'
        } else {
            Fail "cold-cache deferral wrong: attempted=$($cRelief.attempted) reason='$($cRelief.reason)' dll=$(Test-Path -LiteralPath $dllPath)"
        }
    } elseif ($coldExit -eq 75) { Warn 'cold-cache transition skipped: lane mutex busy' }
    else { Fail "cold-cache run exit=$coldExit, expected 3" }

    # Transition 5: empty allowlist -> fail closed, no reclamation at all.
    $emptyAllowConfig = Join-Path $tempRoot 'watchdog-relief-emptyallow.psd1'
    ($hotRaw -replace '(?s)(AllowedProcesses = @\()[^)]*\)', '${1})') |
        Set-Content -LiteralPath $emptyAllowConfig -Encoding UTF8
    $eaState = Join-Path $tempRoot 'state-relief-emptyallow'
    $eaExit = Invoke-GuardRun -CfgPath $emptyAllowConfig -StatePath $eaState
    if ($eaExit -eq 3) {
        $eStatus = Get-Content -LiteralPath (Join-Path $eaState 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $eRelief = $eStatus.memory.relief
        if ($eRelief.attempted -eq $false -and [string]$eRelief.reason -match 'allowlist' -and
            -not (Test-Path -LiteralPath (Join-Path $eaState 'memory-relief.json'))) {
            Pass 'empty allowlist fails closed: no trim, no bookkeeping'
        } else {
            Fail "empty-allowlist deferral wrong: attempted=$($eRelief.attempted) reason='$($eRelief.reason)'"
        }
    } elseif ($eaExit -eq 75) { Warn 'empty-allowlist transition skipped: lane mutex busy' }
    else { Fail "empty-allowlist run exit=$eaExit, expected 3" }

    # Retry ordering contract: the memory guard must be re-evaluated AFTER
    # the retry wait and BEFORE any retry probe fires. Source-order check —
    # a live retry needs a real failed action, which non-destructive tests
    # cannot produce.
    $wdSrc = Get-Content -LiteralPath $watchdog -Raw
    $retryBlock = ''
    $bStart = $wdSrc.IndexOf('if ($retryNames.Count -gt 0)')
    $bEnd = $wdSrc.IndexOf('# Memory relief:', $bStart)
    if ($bStart -ge 0 -and $bEnd -gt $bStart) { $retryBlock = $wdSrc.Substring($bStart, $bEnd - $bStart) }
    $sleepIdx = $retryBlock.IndexOf('Start-Sleep -Seconds $retryDelay')
    $measureIdx = $retryBlock.IndexOf('Get-AvailableMemoryMB')
    $fireIdx = $retryBlock.IndexOf('& $probeMap[$n] $false $retryExpensive')
    if ($sleepIdx -ge 0 -and $measureIdx -gt $sleepIdx -and $fireIdx -gt $measureIdx) {
        Pass 'retry re-measures memory after the wait and before firing'
    } else {
        Fail "retry ordering wrong: sleep=$sleepIdx measure=$measureIdx fire=$fireIdx"
    }

    # --- 5. Deployment contract (live state; skipped on CI) ---------------------
    $deployRoot = Join-Path $env:ProgramData 'pc-setup\watchdog'
    $deployScript = Join-Path $deployRoot 'watchdog.ps1'
    $deployConfig = Join-Path $deployRoot 'watchdog.psd1'
    $deployPresent = (Test-Path -LiteralPath $deployScript) -and (Test-Path -LiteralPath $deployConfig)

    $taskSystem = Get-ScheduledTask -TaskName 'pc-setup-watchdog' -ErrorAction SilentlyContinue
    $taskUser = Get-ScheduledTask -TaskName 'pc-setup-watchdog-user' -ErrorAction SilentlyContinue
    $anyTask = ($null -ne $taskSystem) -or ($null -ne $taskUser)

    if (-not $anyTask) {
        Warn 'watchdog scheduled tasks not installed on this host; deployment checks skipped'
    } else {
        if ($null -eq $taskSystem) { Fail 'pc-setup-watchdog task missing' }
        else {
            $before = $failures.Count
            $p = $taskSystem.Principal
            if ($p.RunLevel -ne 'Highest') { Fail "pc-setup-watchdog RunLevel=$($p.RunLevel), expected Highest" }
            if ($p.LogonType -ne 'ServiceAccount') { Fail "pc-setup-watchdog LogonType=$($p.LogonType), expected ServiceAccount (login-independent)" }
            $arg = [string]$taskSystem.Actions[0].Arguments
            if ($arg -notmatch 'watchdog\.ps1') { Fail 'pc-setup-watchdog action does not run watchdog.ps1' }
            if ($arg -notmatch [regex]::Escape($deployScript)) { Fail "pc-setup-watchdog does not point at ProgramData deployment ($deployScript)" }
            if ($arg -notmatch '-Scope\s+System') { Fail 'pc-setup-watchdog scope is not System' }
            $hasBoot = @($taskSystem.Triggers | Where-Object { $_.CimClass.CimClassName -match 'BootTrigger' }).Count -gt 0
            if (-not $hasBoot) { Fail 'pc-setup-watchdog lacks an AtStartup trigger (login-independent boot recovery)' }
            if ($failures.Count -eq $before) { Pass 'pc-setup-watchdog: SYSTEM/ServiceAccount/Highest, ProgramData script, System scope, AtStartup trigger' }
        }

        if ($null -eq $taskUser) { Fail 'pc-setup-watchdog-user task missing' }
        else {
            $before = $failures.Count
            $p = $taskUser.Principal
            if ($p.RunLevel -ne 'Limited') { Fail "pc-setup-watchdog-user RunLevel=$($p.RunLevel), expected Limited" }
            $arg = [string]$taskUser.Actions[0].Arguments
            if ($arg -notmatch '-Scope\s+Herdr') { Fail 'pc-setup-watchdog-user scope is not Herdr' }
            if ($failures.Count -eq $before) { Pass 'pc-setup-watchdog-user: Limited, Herdr scope' }
        }

        if (-not $deployPresent) {
            Fail "ProgramData deployment missing: $deployRoot"
        } else {
            $dErrs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($deployScript, [ref]$null, [ref]$dErrs)
            if ($dErrs.Count -gt 0) { Fail "deployed watchdog.ps1 has $($dErrs.Count) parse errors" }
            else { Pass 'ProgramData deployment present and parses' }
        }
    }
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host ("FAILED: {0} contract violation(s), {1} warning(s)" -f $failures.Count, $warnings.Count)
    exit 1
}
Write-Host ("OK: watchdog contract verified ({0} warning(s))" -f $warnings.Count)
exit 0
