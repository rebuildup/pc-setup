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
| stale-agent-leftover | 263 | `tmp-*`, `ty-*`, `pv-*`, `fbprobe`, `TaskTest*`, `cpui*`, `HT3*`, `typlus*`, `FBVerify*`, `Diag*`/`DiagSpawn*`, `hox*`, `a8n*`, `Hermes*`, `FBInteractiveRun` | **delete candidates** — one-shot agent debug leftovers, almost all with empty NextRun. Name-pattern classification only; per-task action/trigger/principal cross-check required before deletion (see "個体別確認" below). `IdoBata-*` was reclassified out — see agent-user-automation row |
| vendor-thirdparty | 70 | Adobe, NVIDIA, Vivaldi, Zoom, Quick Share, SoftLanding/ActionCenter, PowerToys | **keep** — vendor-managed, out of scope |
| gha-runner | 3 | `GHActionsRunner-{Core,Desktop,Root}` | **keep pending #526 migration decision** — active runners (R10, mitigated/non-compliant); migration to session-0 substrate is a separate change |
| win-sshd-retired | 3 | `HerdrSshListener`, `HerdrServer`, `HerdrConsoleJanitor` | **delete after #527 soak** — already Disabled; payload files remain inert under `~/.ssh/win-sshd/` and `~/.local/bin/`. NOTE: `HerdrConsoleJanitor` currently has a RUNNING instance (powershell pid + `SshConsoleJanitor.exe`, session 1) — disable prevents retrigger but the live processes keep post-hoc hiding consoles; they are part of the retired route and should be stopped at removal time |
| containment-disabled | 2 | `res-collect`, `SecurityPathGuard-Every5Min` | investigated 2026-12-13: `res-collect` = `wscript run-hidden.vbs` → `res.exe collect` every 4 min (rebuildup/res resource telemetry, writes `%LOCALAPPDATA%\res\resources.sqlite3`) — **migrate to session-0 exec** (non-interactive, same-user profile reachable). `SecurityPathGuard` payload `C:\Users\rebui\Security\start_watchdog.vbs` **does not exist** → dead task, delete candidate |
| wsl-keepalive | 3 | `WSL * KeepAlive`, `WSL-Ubuntu-Autostart` | **keep** — user WSL infra |
| agent-launcher | 1 | `AE-Launch-Devin` | **keep** — launches After Effects (user app), not managed execution |
| active-agent-unmanaged | 1 | `cua-driver-serve` | **session-1 exception candidate** — self-described "auto-start at interactive logon, RunLevel=Highest for UWP/AppContainer support"; UI automation inherently needs the interactive desktop → requires #263-style explicit approval contract or retirement |
| agent-gateway | 1 | `OpenClaw Gateway` | **investigated**: `gateway.vbs`→`gateway.cmd`→`bun openclaw gateway --port 18789`, LogonTrigger + InteractiveToken daemon. **Currently dead**: no listener on :18789 and no bun/openclaw process as of 2026-12-13 (last run 2026-12-12 17:56, result 0). Long-running agent gateway whose children would inherit session-1 console state → **#526 migration candidate** (session-0 or certified boundary) if still needed; not a delete candidate while owner confirms use |
| agent-user-automation | 2 | `IdoBata-HealthCheck`, `IdoBata-U3-Backup` | **keep** — daily Discord project healthcheck (`run-ido-healthcheck.sh`) and backup (`run-ido-backup.cmd` via run-hidden.ps1) under `D:\1_projects\discord`; active user automation with future triggers, misclassified by name pattern |
| pc-setup-managed | 1 | `pc-setup-converge` | **keep** — repository-managed converge task |

## Per-task verification before deletion (required)

Name pattern + empty NextRun is NOT proof of deadness (IdoBata was
misclassified). For each delete candidate, before approval request:

1. `Export-ScheduledTask` → record action executable/arguments,
   trigger, principal, logon type (CSV has principal/logon/last/next
   but not action — action lives in the XML).
2. Check the action target still exists on disk.
3. Check for running instances (`Get-ScheduledTask` State=Running) and
   on-demand usage (task history / LastTaskResult).
4. Record decision per task: keep / migrate / disable / delete.

Only tasks surviving all four checks go into the deletion approval
request; the rest get individual dispositions.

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
