@{
    # Unattended runtime recovery contract for network / Tailscale / SSH / herdr
    # (ADR-0036). Secret-free desired state: thresholds, stages and limits only.
    # Per-device overrides belong in a machine-local copy passed via
    # watchdog.ps1 -ConfigPath; this file is the canonical baseline.

    Watchdog = @{
        # Scheduled-task cadence. The task is oneshot per tick, so resident
        # load between ticks is zero by construction.
        IntervalSeconds = 300

        Memory = @{
            # Available physical memory (MiB) below which remediation is
            # deferred and only detection runs. lab-win (<8 GiB) normally
            # idles around 600-700 MiB available, so 768 would defer
            # remediation permanently; 512 still blocks action in the true
            # exhaustion band while letting recovery run under normal load
            # (ADR-0035 device-windows headroom is the review baseline).
            DeferRemediationBelowMB = 512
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
        # A Running service with a dead listener is a wedge: restarting it
        # drops live sessions, so auto-restart stays opt-in per device.
        RestartOnWedge = $false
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
