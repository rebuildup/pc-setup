# Windows managed execution route ledger (rebuildup/pc-setup#520)

Purpose: enumerate every route by which managed (agent/harness/automation)
work reaches Windows process creation on the interactive desktop, record the
console/window behavior of each, and track certification state. Unknown or
unobservable routes are NOT treated as safe.

Evidence snapshot: 2026-12-13, host `UUU` (Windows 11), collected read-only
(process inventory, scheduled tasks, services, listeners, window enum,
passive WinEvent capture). Interactive user session = session 1, window
station `WinSta0`, desktop `Default`. Session 0 = services.

## Certification states

- `certified`: structurally cannot create a visible window / take foreground
  on the user desktop (boundary proven, not just observed).
- `mitigated`: windows are suppressed after creation (post-hoc hide, flag
  tricks). A transient show/activation may still occur -> NOT compliant with
  the #520 contract.
- `unmanaged-observed`: route exists and was observed; interference status
  unverified or known-bad.
- `interactive-user`: the human's own terminal use; preserved, out of scope
  for suppression but must not be broken.
- `unknown`: not yet enumerated or not observable.

## Ledger

| # | Route (entrypoint -> spawn chain) | Session / winsta / desktop | Console / PTY | Creation API & flags | I/O | Interference status | Certification |
|---|----------------------------------|----------------------------|---------------|----------------------|-----|--------------------|---------------|
| R1 | Remote SSH exec: devices -> tailnet `sshd` :22222 (user session) -> `cmd /c HerdrBridgeWrapper.exe` -> `AllocConsole()`+`ShowWindow(SW_HIDE)` -> `CreateProcessW(SSH_ORIGINAL_COMMAND)` — **listener offline since 2026-12-13 emergency containment; remote clients migrated to R12 (:22)** | session 1 / WinSta0 / Default | new console per session (AllocConsole), hidden post-hoc | sshd `CreateProcessAsUserW` (no flags); wrapper `AllocConsole` + child `CreateProcessW` flags=0 | pipes via STARTF_USESTDHANDLES | **Observed interfering**: WinEvent log shows `ConsoleWindowClass` create -> foreground -> show(vis=1) within ~40 ms, repeating ~every 10 s while a remote client is connected. The same console allocations are also delegated to **Windows Terminal** (see R15), producing `CASCADIA_HOSTING_WINDOW_CLASS` windows titled `cmd.exe`/`powershell` that take foreground and close when the short-lived command exits. Janitor hides only `ConsoleWindowClass` and only post-hoc | **retired-pending-removal** — port closed, tasks disabled, payload inert; module removal tracked under #527 |
| R2 | Same sshd :22222, interactive/pty session requests — offline with R1 | session 1 / WinSta0 / Default | sshd pty path (`MakeNewConsole`) + wrapper AllocConsole | same as R1 | ConPTY/console | same flash mechanism; pty semantics under forced command need dedicated verification | retired-pending-removal (#527) |
| R3 | `HerdrConsoleJanitor` scheduled task -> `console-janitor.ps1` -> `SshConsoleJanitor.exe` | session 1 / WinSta0 / Default | own hidden console | Task Scheduler -> powershell.exe (console app, window shown then self-hidden by script) | none | detector/mitigator itself briefly shows a console at task start (covered by its own sweep + SYSTEM-ancestor rule) | mitigated |
| R4 | `HerdrSshListener` scheduled task -> `start-sshd.ps1` -> `sshd.exe -D` (user session, :22222) — task Disabled, payload script renamed `.disabled-520` | session 1 / WinSta0 / Default | script self-hides console in first ~ms; sshd inherits it | Task Scheduler -> powershell.exe | log file | brief console flash at (re)start only; steady-state windowless | retired-pending-removal (#527) |
| R5 | `HerdrServer` scheduled task -> `ensure-server.ps1` -> WMI `Win32_Process.Create` DETACHED_PROCESS -> `herdr.exe server` -> ConPTY panes (`OpenConsole --headless`) + `powershell -NoExit` panes | session 1 / WinSta0 / Default (observed) | headless ConPTY; pane shells inherit pseudo-console | WMI Win32_Process.Create (provider host context) | ConPTY | panes are `PseudoConsoleWindow`/invisible; no desktop window observed | needs certification (desktop inheritance of WMI-spawned tree unverified) |
| R6 | herdr `remote-api-bridge` / `remote-client-bridge` processes (children of herdr server / shim launches) | session 1 | inherit parent context | herdr internal spawn | pipes | no window observed; spawn flags inside herdr binary not audited | unknown |
| R7 | Devin CLI agent sessions: `devin.exe --resume/*` and `devin.exe acp` (launched from WindowsTerminal tabs or herdr panes) -> `cmd.exe /e:ON /v:OFF /d /c devin.cmd` / `bash.exe -c` / tool-call children | session 1 | inherit launcher console (WT ConPTY or herdr ConPTY — both invisible) | harness-internal `CreateProcess` (flags not audited) | pipes | no rogue window observed while parents hold consoles; **if any devin/harness root runs console-less, every console-subsystem child allocates a visible console on WinSta0** | unknown — harness spawn audit pending (dotfiles#357) |
| R8 | Codex CLI: `codex.exe` sessions + `codex-windows-sandbox-service.exe` | service session 0 for sandbox svc; session 1 for CLI | unknown | unknown | unknown | sandbox service is session 0 (safe); CLI spawn path not audited | unknown |
| R9 | `cua-driver-serve` scheduled task -> powershell `Start-Process cua-driver.exe serve` | session 1 | cua-driver holds a `ConsoleWindowClass` window, currently vis=0 | Task Scheduler -> powershell -> Start-Process | socket | console exists but hidden; mechanism keeping it hidden unverified. **Purpose confirmed 2026-12-13**: CUA computer-use UI automation driver (live pid in session 1) — inherently needs the interactive desktop → exception candidate requiring #263-style explicit approval contract or retirement | unmanaged-observed — exception candidate |
| R10 | GitHub Actions self-hosted runners: `GHActionsRunner-{Core,Desktop,Root}` tasks (S4U, RunLevel=HighestAvailable) -> `powershell -WindowStyle Hidden -File start-runner.ps1` -> `Runner.Listener`/`Runner.Worker` -> job steps | **session 0** — verified 2026-12-13: `Runner.Listener.exe` `SessionId=0` live, task `LogonType=S4U` | consoles land in session-0 winsta | Task Scheduler (S4U) -> powershell.exe | logs | **non-interfering by construction** — corrected 2026-12-13 from earlier session-1/-WindowStyle-Hidden classification; `.credentials` is plaintext OAuth (no DPAPI dependency). Residual: elevated token interim caveat (same as R12) until execution-identity provisioning | certified-exec — admitted-conditional |
| R11 | Agent-created leftover scheduled tasks: classification 2026-12-13 (`r11-tasks.csv`, 117 candidates matching cpui/HT3/typlus/FBVerify/Diag/hox/IdoBata/a8n/Hermes patterns). All run as `basic` / Interactive logon. Only 2 have future triggers (`IdoBata-HealthCheck`, `IdoBata-U3-Backup`); the rest are one-shot diagnostics (NextRun empty, LastRun 2026-10/12) — stale agent debug leftovers that allocate a fresh console window per run | session 1, Interactive logon `basic` | each run allocates a fresh console window | Task Scheduler -> console exe directly | varies | every trigger/run flashes a console window on the desktop (post-hoc hidden by janitor when ancestor chain hits SYSTEM svchost) | unmanaged-observed — non-compliant; cleanup = owner-approved reclamation (no bulk delete); new-task creation needs admission control. Related active agent task outside the 117: `res-collect` (PT4M, wscript `run-hidden.vbs`, basic/Interactive) — its cmd.exe children produce the recurring ~4 min `ConsoleWindowClass` win_create(vis=0) events; post-hoc hidden, still unmanaged |
| R12 | Session-0 OpenSSH service `sshd.exe` :22 -> session commands. **Deployed 2026-12-13**: Infisical `/devices` `DEVICE_WINDOWS` migrated port 22222->22 + hostKey to the :22 ed25519 key; `devices sync` regenerated `devices.conf`/`devices_known_hosts` on Mac and Windows; herdr saved machine re-registered (`11936f8c…`, `herdr machine status` = reachable). Remote exec verified end-to-end (`whoami`=uuu\basic, `herdr 0.9.5` resolves, cmd.exe shell). **Verified 2026-12-13** via `id_ed25519_devices` key (user `basic`, **elevated admin token** — corrected 2026-12-13): child `SessionId=0`, `USERPROFILE`/`APPDATA` complete, `gh auth status` OK, `git ls-remote`+https egress OK, mise/bun/node/infisical/ssh resolvable, **DPAPI `Unprotect`/`Protect` round-trip succeeded**, and a 12 s console-subsystem `powershell` run produced **zero** window events on the interactive desktop (WinWatch). Config: stock `C:\ProgramData\ssh\sshd_config`, Automatic start | session 0 / `Service-0x0-*` winsta / non-interactive | consoles land in session-0 winsta | service -> sshd -> CreateProcessAsUser (user token) | pipes / PTY | invisible by construction — **empirically confirmed**; live remote path since 2026-12-13. Full probe suite 2026-12-13: session-id/interactive/main-window/new-console-child/gui-exe/indirect-chain/unknown-exe/wsl + cred-gh/git/mise/bun/infisical/ssh/dpapi all OK, zero console window events. **PTY (`ssh -tt`) verified 2026-12-13**: earlier FAIL was a test artifact — stdin `/dev/null` EOF closes the channel before pty output flushes. With stdin held open, `echo`/`hostname`/`ver` return correctly over ConPTY, and `CreatePseudoConsole` succeeds inside session 0 (ConPtyTest.exe). Interactive TUI attach remains #525 scope | certified for exec incl. PTY (session-0 sshd :22) |
| R13 | WSL: `wslservice.exe`, `wsl.exe`, `wslhost.exe`, `wslrelay.exe`, `vmmemWSL` | mixed: service session 0; `wsl.exe` invocations from session-1 parents | `wsl.exe` is console-subsystem; inherits or allocates console | parent-dependent | pipes | session-0 parts safe; a console-less session-1 parent running `wsl.exe` would flash | unknown |
| R14 | `unicd` (UniClipboard), `cua-driver`, misc user agents holding hidden consoles | session 1 | own consoles, currently hidden | user/agent launch | — | windows exist vis=0; keeping them hidden depends on their own logic | unmanaged-observed |
| R15 | **Default-terminal delegation**: `HKCU\Console\%%Startup` has `DelegationConsole={2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69}` (Windows Terminal console host) and `DelegationTerminal={E12CFF52-A866-4C77-9A90-F570A7AA2C6B}` (WindowsTerminal.exe) — the user default terminal IS Windows Terminal. Every console allocation reaching the interactive window station can materialize as a full `CASCADIA_HOSTING_WINDOW_CLASS` window (titles observed: `Windows Terminal`, `c:\windows\system32\cmd.exe`), which the `ConsoleWindowClass`-only janitor does not cover. WinEvent capture 2026-12-12T15:08–15:20Z shows these windows created→foreground→shown in lockstep with R1 SSH exec sessions (~10 s cadence) and closed (vis=0) when the hosted command exits | session 1 / WinSta0 / Default | console allocation delegated to WT | OS console delegation (csrss/OpenConsole activation) | terminal | **identified as the visible-window amplifier for R1/R2 and any other console-allocating route**; changing the user default terminal is a user-preference decision, not an agent-side fix | unmanaged-observed — non-compliant; boundary must confine allocations regardless of host |
| R16 | dotfiles harness/launcher paths (dotfiles#357 audit, 2026-12-13): `script/agent.ts` + `script/agent/*.ts` (`exec.ts` runInherited → `Bun.spawn` inherit stdio; `with-secrets.ps1` via `pwsh/powershell -NoProfile -File`; `delivery.ts`/`herdr.ts`/`machines.ts`/`devices.ts`/`placement.ts`/`res.ts`/`guard-sync.ts`/`ocr-key.ts` → `Bun.spawn`/`spawnSync` of gh/git/herdr/etc, pipe or inherit stdio). `agent.ps1` → `bun agent.ts`; `agent shortcuts create` emits `.cmd` entry points | session 1 (when run locally) / remote via R1 | **every spawn site inherits the parent's console/ConPTY state; none sets creation flags or allocates consoles itself** — interference is determined entirely by whether the `agent.ts` root holds a console/pseudoconsole at launch | Bun.spawn / powershell -File | inherit or pipe | audit complete for `script/`: no per-site flag exists to fix; the only structural lever is running the `agent.ts` root inside the session-0 execution body (ADR-0037 §1–2). `ocr-key.ts:81` passes `windowsHide: true` (unverified whether Bun honors it — flag as suspect, not relied upon) | unmanaged-observed — pending session-0 attach migration (dotfiles#357); not a per-site fix target |
| R17 | User's own interactive terminals: WindowsTerminal tabs, herdr panes viewed by user, manual powershell | session 1 | interactive | user input | — | preserved by contract | interactive-user |

## Structural observations

1. **Post-hoc hiding is the current ceiling.** R1–R4, R10, R11 all rely on
   create-then-hide. WinEvent evidence shows the window reaches
   `EVENT_SYSTEM_FOREGROUND` and `vis=1` before suppression. This cannot
   satisfy the #520 contract ("一瞬の表示/activationも失敗").
2. **The interference primitive is console allocation on WinSta0.** Any
   console-subsystem process started on the interactive window station
   without an inherited/hidden console gets a `ConsoleWindowClass` window.
   Process-hierarchy fixes (flags, wrappers, profiles, PATH shims) cannot
   cover unknown executables, indirect spawns, or descendants that call
   `AllocConsole`/`CREATE_NEW_CONSOLE` themselves.
3. **Candidate OS-side boundaries** (comparison in ADR-0037):
   - Session 0 execution body via session-0 sshd (:22) — **adopted**
     (verified 2026-12-13: user token, DPAPI, PTY, zero desktop events);
   - S4U scheduled task / service for non-SSH routes — provisioning-time
     admin registration, per-route credential evaluation (S4U cannot
     reach DPAPI);
   - session-1 ConPTY hosting — **not a certification boundary**
     (explicit AllocConsole/CREATE_NEW_CONSOLE/console-less indirect
     spawn escapes remain; per design review);
   - dedicated hidden desktop on WinSta0 — **rejected by fixture**:
     console allocations on the hidden desktop are still materialized
     by default-terminal delegation as Windows Terminal windows on
     `WinSta0\Default` (see "Fixture results" below);
   - custom window station — rejected: `CreateWindowStationW` from a
     user process fails err=5; service context only;
   - per-route spawn flags + expanded janitor (rejected as sole mechanism).
4. **Escape routes that must be governed regardless of boundary:**
   processes that explicitly target `WinSta0\Default` or another desktop,
   Task Scheduler interactive tasks, secondary logon (`runas`,
   `CreateProcessAsUser` with explicit desktop), WMI `Win32_Process.Create`,
   `explorer.exe`/`start`/shell execute, and any new scheduled task created
   by agent-managed code. These need admission control (managed-route
   registry + guard), not just documentation.
5. **WinWatch detector** (`platforms/windows-11/execution/winwatch/`) records
   window create/show and foreground events with owning PID/process — the
   event-based evidence channel required by #520. It observes only; it never
   hides or activates windows.

## Prior art found on the host (2026-12-13)

- `C:\Users\rebui\.local\bin\HiddenDesktopLauncher.exe` (+ source
  `~/.ssh/win-sshd/HiddenDesktopLauncher.cs`, 2026-11-24): implements
  `CreateDesktopW("HerdrHidden")` on WinSta0 and `CreateProcessW` with
  `lpDesktop="WinSta0\\HerdrHidden"` + `DETACHED_PROCESS`. Not
  referenced by any scheduled task or repo payload; prototype status.
  **Rejected as a boundary by the Fixture520 results**: even if the
  spawned tree stays on the hidden desktop, default-terminal delegation
  still renders its console allocations as Windows Terminal windows on
  `WinSta0\Default`. Desktop inheritance alone is necessary but not
  sufficient.
- `C:\Users\rebui\.local\bin\run-hidden.ps1`: shared runner using
  `CreateNoWindow=$true` for scheduled-task payloads (partial mitigation,
  already in use by `FBVerify*`, `typlus-*`, `IdoBata-*` tasks).
- `~/.ssh/win-sshd/` contains `ShellWrapper.cs`, `HerdrBridgeWrapperDbg.*`,
  `dbg*.ps1` — evidence of prior ad-hoc debugging of this same problem.
- `~/.ssh/win-sshd/env.txt` contains plaintext secrets (API keys, tokens).
  Pre-existing hygiene issue outside #520 scope; tracked as a separate
  security remediation (values are never printed; no unilateral
  destruction/revocation — owner decision required).

## Fixture results (2026-12-13, isolated — interference violation recorded)

All fixtures ran on a private desktop `WinSta0\Fixture520` created by
`FixtureLauncher.exe` (`.tmp-520` scratch, not repo payload):

- `CreateDesktopW` + `CreateProcess(lpDesktop="WinSta0\\Fixture520")`
  of console-subsystem `powershell.exe fixture-child2.ps1` succeeded;
  child ran to completion (exit 0) and wrote proof output. Console-less
  spawning on a non-default desktop works.
- **Interference violation (recorded, per design review)**: the child's
  console allocation was delegated to Windows Terminal — WinEvent
  recorded `CASCADIA_HOSTING_WINDOW_CLASS` create →
  `EVENT_SYSTEM_FOREGROUND` → `vis=1` show ~120 ms after
  `CreateProcess`, and hide/close synchronized with child exit
  (~13 s later). The delegation host window landed on
  `WinSta0\Default` and took foreground **while the user was active**.
  This run itself violated the non-interference constraint; it is
  evidence, not a safe probe. No further desktop-crossing fixtures
  will be run on the live desktop; unverifiable items are NOT_RUN.
- `CreateWindowStationW("FixtureWS520")` from the user session failed
  err=5 (access denied) — custom window stations are not available to
  session-1 managed code.
- Unelevated `Register-ScheduledTask`/`schtasks /np` (S4U) registration
  for the current user was denied / prompted for password. S4U tasks
  must be registered by an elevated provisioning step.

## Session-0 verification (2026-12-13, via existing sshd :22 — no new privileges)

Read-only/exec checks inside session-0 sshd sessions (user `basic`,
key `id_ed25519_devices`), all non-interfering by session boundary:

- `SessionId=0`; `USERPROFILE=C:\Users\rebui`, `APPDATA` populated;
  `COMPUTERNAME=UUU`.
- `gh auth status`: logged in as `rebuildup`, token from
  `%APPDATA%\GitHub CLI\hosts.yml`.
- `git ls-remote https://github.com/rebuildup/pc-setup.git` OK;
  `credential.helper=manager` configured (GCM/DPAPI path exists but
  public repos need no credential).
- `mise`, `bun`, `node`, `infisical`, `git`, `ssh` all resolve on PATH.
- **DPAPI**: blob `ProtectedData.Protect(..., CurrentUser)` created in
  session 1 was `Unprotect`ed successfully inside session 0 — the
  sshd-created user token reaches the user's DPAPI master key
  (unlike S4U logon).
- **PTY**: `ssh -tt` ConPTY allocation succeeded (terminal negotiation
  sequences observed, clean close).
- **Containment**: `powershell -NoProfile -Command "Start-Sleep 12"`
  executed in session 0; WinWatch recorded **zero** window create/show/
  foreground events on the interactive desktop during the run.
- **Counter-example probes** (2026-12-13T15:57Z, `s0-tests.ps1`):
  - process already had a session-0 console (`AllocConsole`=False,
    `GetConsoleWindow` nonzero — console lives in `Service-0x0-*`
    winsta, invisible to session 1);
  - `Start-Process cmd.exe /c ping` spawned child pid 16400 — stayed
    in session 0;
  - `wsl.exe -e echo` returned `WSL-OK` — WSL interop works from
    session 0 without reaching session 1;
  - WinWatch recorded **zero** events attributable to the test window
    (15:57:45–15:57:56Z). (Unrelated periodic `conhost`/`cmd.exe`
    win_create events at ~4 min cadence — 15:50:01, 15:58:01, 16:02:01,
    16:06:01Z — are a separate recurring session-1 route, vis=0 only,
    tracked under R10/R11-class routes.)

## Session-0 escape analysis (boundary completeness)

What keeps execution inside session 0, and what could delegate it out:

- **Contained by OS session isolation**: all descendant
  `CreateProcess`/console allocation/`AllocConsole`/`CREATE_NEW_CONSOLE`
  stay in session 0 (`Service-0x0-*` winsta). Non-admin user token
  cannot call WTS APIs or create processes in session 1
  (`CreateProcessAsUser` into another session requires
  SeTcbPrivilege/admin). Verified: zero desktop events.
- **Residual escapes requiring governance (not API-preventable)**:
  - Registering an *interactive* scheduled task from session-0 code
    (task runs in the user's session 1 at next trigger).
  - `runas` / secondary logon variants that produce an interactive
    session-1 process (mostly require credentials/admin).
  - ShellExecute/COM delegation to session-1 `explorer.exe` or other
    interactive processes (typically fails or is blocked from session
    0, but not guaranteed for all COM activations).
  - WMI `Win32_Process.Create` from session 0 stays in session 0
    (provider host is session 0) — contained; WMI with explicit
    interactive desktop requires admin.
  - WSL interop (`wsl.exe`/`wslhost.exe`) launched from session 0:
    session-0 parts stay contained; verify no path launches into
    session 1 (wslservice is session 0).
- **Governance**: these escapes are governed by admission control +
  guard (ADR-0037 §5), not by process flags. WinWatch provides
  post-hoc detection evidence only.

## Open items

- ~~Identify R15 spawner~~ -> identified: Windows Terminal default-terminal
  delegation (registry evidence above).
- ~~Hidden-desktop fixture~~ -> rejected (delegation escapes desktop);
  run recorded as an interference violation.
- ~~Session-0 sshd viability~~ -> verified 2026-12-13 (user token,
  credentials incl. DPAPI, PTY, zero desktop events). Formal
  certification checklist remains (ADR-0037 open item 1).
- ~~Audit dotfiles spawn flags (dotfiles#357)~~ -> done for `script/`:
  all spawn sites inherit parent console state; no per-site fix exists.
  Remaining: harness-internal shell tools / hooks / plugins / SDK
  child spawns inside devin/codex/opencode binaries (outside dotfiles
  source) — covered by execution-body session isolation, not per-site.
- Session-0 escape governance: admission registry + guard for
  session-1 delegation APIs (scheduled task / WMI / ShellExecute /
  COM / runas / WTS) — implementation Issue TBD.
- S4U vs sshd-session-0 vs service credential comparison per route
  (S4U needs admin registration; DPAPI unreachable under S4U).
- :22222 -> :22 migration design (compat, Herdr server bridge, auth,
  rollback) — owner approval required before any switch.
- R11 leftover task reclamation/migration (owner classification
  approval; active tasks needing owner decision: `IdoBata-HealthCheck`,
  `IdoBata-U3-Backup`, `res-collect`).
- Decide certification policy for routes that legitimately need an
  interactive console (GUI automation stays under the #263 contract).
