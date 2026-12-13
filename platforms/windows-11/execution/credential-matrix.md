# Non-SSH route migration + credential comparison (pc-setup#526 / ADR-0037 §3)

Substrates compared per route:

- **sshd-session-0**: exec inside session-0 sshd (:22). Verified
  2026-12-13: user `basic` token, DPAPI CurrentUser round-trip,
  gh/git/mise/bun/infisical/ssh all reachable, PTY works. Token is
  elevated admin (interim; see guard.md).
- **S4U task**: session-0, user context, no stored password. Cannot
  reach DPAPI master key or saved network credentials (Microsoft
  documented limitation). Task registration requires admin.
- **service**: virtual account/SYSTEM cannot reach user profile
  secrets; user-context service requires stored password — rejected
  by ADR-0037 §3.

## Credential requirement matrix

| Credential | sshd-session-0 (basic) | S4U task | service (virtual/SYSTEM) |
|---|---|---|---|
| DPAPI CurrentUser blob | ✅ verified | ❌ no master key | ❌ |
| gh `hosts.yml` token | ✅ verified (`gh auth status`) | ⚠️ file readable but gh may need keyring — per-route test needed | ❌ no profile |
| git https credentials (GCM/manager) | ✅ `git ls-remote` verified | ⚠️ GCM uses DPAPI → likely ❌ | ❌ |
| mise/bun/node shims | ✅ PATH resolves | ✅ if machine PATH | ✅ |
| infisical CLI auth | ⚠️ binary resolves but `infisical run` FAILS: keyring backend needs an interactive logon session (`failed to retrieve value from system keyring ... logon session does not exist`, measured 2026-12-13 via relocated agent exec). Needs Machine Identity + `INFISICAL_TOKEN` (dotfiles#357) | ❌ same keyring limitation | ❌ |
| ssh private keys (`~/.ssh`) | ✅ readable | ✅ file ACLs (user profile readable by task running as user? S4U loads profile partially — verify) | ❌ |
| GHA runner `.credentials` | ✅ user profile path; file is plaintext OAuth JSON (verified 2026-12-13) | ✅ plaintext — no DPAPI dependency (verified) | ❌ |

## Route-by-route decision

| Route (registry id) | Current state | Credential needs | Migration target | Decision |
|---|---|---|---|---|
| R10 `GHActionsRunner-{Core,Desktop,Root}` | **already session-0**: S4U tasks (`LogonType=S4U`, `RunLevel=HighestAvailable`), `Runner.Listener.exe` verified `SessionId=0` live 2026-12-13 | runner `.credentials` is **plaintext OAuth JSON** (not DPAPI) — readable under S4U and session-0; repo secrets fetched at runtime by the runner | **already compliant** — no migration needed; certify + admit. Job steps inherit session 0 by OS session semantics | certify as session-0 S4U route; residual = elevated-token interim caveat (same as R12) until execution-identity provisioning |
| R9 `cua-driver-serve` | session-1 task, hidden console | unknown; likely needs interactive desktop for UI automation | **exception candidate** — if it drives GUI it inherently needs session 1; requires #263-style explicit approval contract, else retire | owner confirm required |
| R5 `HerdrServer` task / `ensure-server.ps1` | session-1 WMI spawn (detached) | none beyond user profile | herdr server → session-0 (see #525); panes then inherit session-0 boundary | migrate with #525 |
| `res-collect` (containment-disabled) | PT4M recurring, disabled — **purpose confirmed**: `res.exe collect` resource telemetry → `%LOCALAPPDATA%\res\resources.sqlite3` | user profile file write only; no DPAPI observed (res.exe = local telemetry) | **S4U task `\res-collect-s0`** — `provisioning/migrate-rescollect.ps1` ready (admin-gated, exports backup XML, `schtasks /np`, post-checks LastTaskResult + sqlite mtime) | migrate via script on approval |
| `SecurityPathGuard-Every5Min` | disabled — **payload missing** (`C:\Users\rebui\Security\start_watchdog.vbs` absent) | n/a | dead task → #528 delete | delete candidate |
| `OpenClaw Gateway` | logon-launched bun gateway :18789, session-1 hidden | user profile + bun global modules | session-0 migration candidate (#526); children inherit boundary | migrate pending design |
| `IdoBata-HealthCheck` / `IdoBata-U3-Backup` | daily Discord project healthcheck/backup, session-1 InteractiveToken, future triggers | git-bash scripts under `D:\1_projects\discord` | **keep** — active user automation; note console-flash exposure is bounded (daily) but unmanaged → candidate for session-0 wrap later | keep + monitor |
| `DiagSpawn*` leftovers | Ready, one-shot diagnostics | none | delete via #528 | delete candidate |
| R11 stale leftovers (~265) | mostly one-shot, no future triggers | none | delete via #528 (owner approval) | delete candidate |
| WSL keepalive tasks | session-1? (wslservice is session-0) | none | keep — user infra, not managed execution | keep |

## svc-agent staging measurements (2026-12-13, real provisioning)

svc-agent was provisioned for real (SID
`S-1-5-21-3608086955-217808620-105719149-1014`, profile
`C:\Users\svc-agent.UUU`, pubkey ssh → SessionId=0, Medium IL, deny
interactive/RDP rights verified via secedit). Measured credential and
tool state inside that session:

| Item | Result | Consequence |
|---|---|---|
| bun | ✅ works via `C:\ProgramData\pc-setup\exec-identity\bun.exe` (staged by arm-session0) | exec route runtime covered |
| git, ssh, whoami | ✅ resolve (machine PATH / System32) | baseline OK |
| gh, mise, infisical binaries | ❌ not in svc-agent PATH (per-user installs under `C:\Users\rebui`) | needs per-identity install or machine-wide channel before activation |
| gh auth, infisical auth | ❌ no credentials (fresh profile) | gh needs token provisioning; infisical needs Machine Identity + `INFISICAL_TOKEN` via `secrets.env` (blocked on MI creation) |
| DPAPI CurrentUser | ❌ `ProtectedData.Protect` → access denied over pubkey ssh logon | structural: network-logon session has no password-derived master-key access. **Do not rely on DPAPI for svc-agent** — use file-based or MI-injected secrets |
| WSL | ❌ no distro registered for svc-agent (per-user registration) | out of scope unless a route needs WSL; document as unsupported for the exec identity |
| dotfiles repo read | ✅ `C:\Users\rebui\src\dotfiles` files readable (dir listing denied, known paths OK) | remoteEntry reachable without copying the repo |

## Open items

- GCM/gh credential behavior under S4U is asserted from DPAPI
  dependency but not directly tested (S4U task registration needs
  admin) — mark per-route verification as pending.
- ~~Runner daemon persistence model in session-0~~ resolved 2026-12-13:
  runners already run as S4U tasks in session 0 (`Runner.Listener.exe`
  `SessionId=0`); no migration needed, only certification + admission.
- `cua-driver-serve` purpose confirmed (CUA computer-use UI automation) — admission only via a #263-style explicit approval contract; OpenClaw Gateway is currently dead (no listener/process) but not proven unneeded — owner confirm before any retirement.
- Infisical secrets injection into session-0 exec is blocked on the
  keyring/logon-session limitation; Machine Identity provisioning is the
  tracked fix (dotfiles#357).
- svc-agent toolchain parity is incomplete: gh/mise/infisical binaries
  and gh auth must be provisioned (per-identity install or machine-wide
  channel) before `-Activate`; WSL and DPAPI are documented unsupported
  for this identity.
