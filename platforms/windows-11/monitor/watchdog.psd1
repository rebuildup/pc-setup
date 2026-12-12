@{
    # Unattended runtime recovery contract for network / Tailscale / SSH / herdr
    # (ADR-0036). Secret-free desired state: thresholds, stages and limits only.
    # Per-device overrides belong in a machine-local copy passed via
    # watchdog.ps1 -ConfigPath; this file is the canonical baseline.

    Watchdog = @{
        # Scheduled-task cadence. The task is oneshot per tick (~1.6s measured
        # for -Check), so resident load between ticks is zero by construction.
        # 180s keeps every single-fault recovery objective in ADR-0036 §8
        # meaningful; do not raise it without recomputing those objectives.
        IntervalSeconds = 180

        # Days to keep watchdog-*.log files and stale .tmp files in the state
        # dir. Safe resource reclamation: bounds the on-disk footprint. 0
        # disables the sweep.
        LogRetentionDays = 30

        # After a run that performed an action, wait this many seconds and
        # re-probe each acted subsystem once (check-only, cannot act again)
        # so recovery is confirmed in the same run instead of a full
        # interval later. Clamped to 0..120; 0 disables.
        PostActionVerifySeconds = 15

        # Bounded retry after a failed verify: one extra attempt per subsystem
        # per run, cooldown bypassed but daily cap and memory/expensive gates
        # intact. False disables.
        RetryFailedVerify = $true
        RetryDelaySeconds = 20

        Memory = @{
            # Hard floor (MiB available physical memory): below this NO
            # remediation action runs; detection only. lab-win (<8 GiB)
            # normally idles around 600-700 MiB available, so a higher floor
            # would defer remediation permanently (ADR-0035 baseline).
            DeferRemediationBelowMB = 512
            # Expensive-action floor (MiB): below this, only cheap actions
            # (service start, flushdns, dhcp renew, adapter enable) may run.
            # Expensive actions — herdr server spawn, Tailscale up,
            # Restart-NetAdapter — additionally require this headroom because
            # they allocate a new resident process or drop connectivity.
            # Kept just above the hard floor: lab-win normally idles at
            # 600-700 MiB available, so a higher floor would defer expensive
            # recovery permanently and the contract would never fire.
            DeferExpensiveActionBelowMB = 600
            # Free commit charge (MiB, pagefile included) below which ALL
            # remediation defers regardless of available pages. Commit
            # exhaustion is the actual OOM killer on Windows and available
            # memory alone cannot see it. 0 disables the guard.
            DeferCommitFreeBelowMB = 1024

            # RAM reclamation under hard-floor pressure: EmptyWorkingSet on
            # the largest eligible processes. Non-destructive (never kills),
            # rate-limited, and targets an explicit reviewed allowlist rather
            # than "everything not excluded" — trim candidates are user-level
            # apps measured on lab-win (Discord, msedgewebview2) plus shell
            # components that fault pages back in cheaply. An empty or absent
            # allowlist disables reclamation entirely (fail closed).
            # ExcludeProcesses still wins over the allowlist and covers every
            # process on the recovery path. The P/Invoke shim is cached as
            # WatchdogMemTrim.dll in the state dir; compile is forbidden while
            # the hard floor is tripped, so the cache is warmed by healthy
            # ticks only.
            Relief = @{
                Enabled = $true
                MinProcessMB = 150
                MaxTrimPerRun = 5
                CooldownSeconds = 1800
                MaxReliefsPerDay = 8
                AllowedProcesses = @(
                    'Discord', 'msedgewebview2',
                    'explorer', 'RuntimeBroker', 'SearchApp',
                    'StartMenuExperienceHost', 'TextInputHost',
                    'ShellExperienceHost', 'Widgets', 'WidgetService',
                    'PhoneExperienceHost', 'YourPhone', 'GameBar'
                )
                ExcludeProcesses = @(
                    'System', 'Idle', 'Registry', 'Secure System', 'Memory Compression',
                    'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass',
                    'lsaiso', 'svchost', 'dwm', 'fontdrvhost', 'WUDFHost',
                    'SearchIndexer', 'ssh', 'sshd', 'tailscaled', 'tailscale-ipn',
                    'herdr', 'vmmemWSL', 'vmmem'
                )
            }
        }
    }

    Network = @{
        Enabled = $true
        # Ordered remediation stages. Each tick advances at most one stage and
        # only after StageCooldownSeconds since the previous action, so a
        # single tick never performs flush+renew+adapter-restart at once.
        Stages = @('FlushDns', 'RenewDhcp', 'RestartAdapter')
        StageCooldownSeconds = 300
        # DNS name and TCP endpoint used for the reachability probe. The TCP
        # probe uses a fixed anycast address so it does not depend on DNS.
        ProbeHost = 'github.com'
        ProbeTcpAddress = '1.1.1.1'
        ProbeTcpPort = 443
        ProbeTimeoutMs = 3000
        # Restart-NetAdapter is the disruptive last stage; give it a longer
        # quiet period than the cheap stages.
        RestartAdapterCooldownSeconds = 900
        MaxActionsPerDay = 12
    }

    Tailscale = @{
        Enabled = $true
        ServiceName = 'Tailscale'
        CliPath = 'C:\Program Files\Tailscale\tailscale.exe'
        # `tailscale up` with no auth arguments reuses the enrolled node state.
        # It is only attempted when BackendState is Stopped; NeedsLogin /
        # NeedsMachineAuth / unknown states are reported, never retried,
        # because re-registration would destroy the existing node identity.
        UpTimeoutSeconds = 60
        MaxActionsPerDay = 6
    }

    Sshd = @{
        Enabled = $true
        ServiceName = 'sshd'
        Port = 22
        # Wedge auto-recovery (ADR-0036): restart fires only when the wedge
        # persists past WedgeThreshold AND zero established SSH sessions
        # exist, so live sessions are never dropped by the watchdog.
        RestartOnWedge = $true
        WedgeThreshold = 3
        # Banner probe timeout for the "listening but unresponsive" wedge
        # signature: sshd sends its "SSH-" banner immediately on connect.
        BannerTimeoutMs = 3000
        MaxActionsPerDay = 6
    }

    # User-level herdr SSH listener (win-sshd): the endpoint herdr saved
    # machines and remote attach actually use. It must own the tailnet IP's
    # listener port; tailscale serve squatting on the same port is a hard
    # conflict the watchdog reports but never auto-remediates (serve config
    # is an operator decision, rebuildup/pc-setup#514).
    SshListener = @{
        Enabled = $true
        Port = 22222
        TaskName = 'HerdrSshListener'
        ExpectedOwner = 'sshd.exe'
        ForbiddenOwners = @('tailscaled')
        BannerTimeoutMs = 3000
        WedgeThreshold = 3
        MaxActionsPerDay = 6
    }

    Herdr = @{
        Enabled = $true
        # herdr server is a user-level process; the dedicated Limited
        # scheduled task owns its recovery so the server never inherits
        # elevation (unelevated clients could not control it).
        StartTimeoutSeconds = 20
        MaxActionsPerDay = 6
    }
}
