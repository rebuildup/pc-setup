# Scheduled-task reclamation plan (pc-setup#528)

Inventory: `tasks-inventory.csv` — all 350 non-`\Microsoft\`
scheduled tasks on host `UUU` as of 2026-12-13 (name, path, state,
principal, logon type, last/next run, last result). Export is read-only;
no task was modified to produce it.

Classification is by task-name pattern plus the routes.md R11 audit.
Owner confirmation is required before ANY deletion — this document is
the review surface, not authorization.

## Buckets and proposed disposition

| Bucket | Count | Examples | Proposed disposition |
|---|---|---|---|
| stale-agent-leftover | 265 | `tmp-*`, `ty-*`, `pv-*`, `fbprobe`, `TaskTest*`, `cpui*`, `HT3*`, `typlus*`, `FBVerify*`, `Diag*`/`DiagSpawn*`, `hox*`, `IdoBata-*`, `a8n*`, `Hermes*`, `FBInteractiveRun` | **delete candidates** — one-shot agent debug leftovers, almost all with empty NextRun. Two exceptions with future triggers need owner confirm: `IdoBata-HealthCheck` (2026-12-13 20:30), `IdoBata-U3-Backup` (2026-12-14 04:30) |
| vendor-thirdparty | 70 | Adobe, NVIDIA, Vivaldi, Zoom, Quick Share, SoftLanding/ActionCenter, PowerToys | **keep** — vendor-managed, out of scope |
| gha-runner | 3 | `GHActionsRunner-{Core,Desktop,Root}` | **keep pending #526 migration decision** — active runners (R10, mitigated/non-compliant); migration to session-0 substrate is a separate change |
| win-sshd-retired | 3 | `HerdrSshListener`, `HerdrServer`, `HerdrConsoleJanitor` | **delete after #527 soak** — already Disabled; payload files remain inert under `~/.ssh/win-sshd/` and `~/.local/bin/`. NOTE: `HerdrConsoleJanitor` currently has a RUNNING instance (powershell pid + `SshConsoleJanitor.exe`, session 1) — disable prevents retrigger but the live processes keep post-hoc hiding consoles; they are part of the retired route and should be stopped at removal time |
| containment-disabled | 2 | `res-collect`, `SecurityPathGuard-Every5Min` | **owner confirm** — disabled during emergency containment; `res-collect` was PT4M recurring. Restore only via certified route or explicit owner decision |
| wsl-keepalive | 3 | `WSL * KeepAlive`, `WSL-Ubuntu-Autostart` | **keep** — user WSL infra |
| agent-launcher | 1 | `AE-Launch-Devin` | **keep pending #525** — agent frontend launcher; revisit with frontend separation |
| active-agent-unmanaged | 1 | `cua-driver-serve` | **owner confirm** — R9, hidden-console mechanism unverified |
| other-active? | 1 | `OpenClaw Gateway` | **owner confirm** — unidentified |
| pc-setup-managed | 1 | `pc-setup-converge` | **keep** — repository-managed converge task |

## Restore plan (required before any deletion)

For every task selected for deletion, run once per task and commit or
archive the output outside the repo (it may contain machine-local paths;
do not commit secrets):

```powershell
Export-ScheduledTask -TaskName '<name>' -TaskPath '<path>' |
  Out-File "task-backup/<name>.xml" -Encoding utf8
```

Restoration: `Register-ScheduledTask -TaskName <name> -Xml (Get-Content
<file> -Raw)`. Disabled-state tasks should be exported BEFORE removal so
the disabled configuration (not just the definition) is preserved —
`Export-ScheduledTask` captures the definition; record `State` from the
inventory CSV alongside it.

## Guard against recurrence (#529)

Deletion alone does not prevent new agent-created tasks. The admission
control for new task creation is the #529 guard scope; until it lands,
this bucket list is the detection baseline — any NEW non-`\Microsoft\`
task not matching a keep-bucket is suspect by default.
