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
| R1 | Remote SSH exec: devices -> tailnet `sshd` :22222 (user session) -> `cmd /c HerdrBridgeWrapper.exe` -> `AllocConsole()`+`ShowWindow(SW_HIDE)` -> `CreateProcessW(SSH_ORIGINAL_COMMAND)` | session 1 / WinSta0 / Default | new console per session (AllocConsole), hidden post-hoc | sshd `CreateProcessAsUserW` (no flags); wrapper `AllocConsole` + child `CreateProcessW` flags=0 | pipes via STARTF_USESTDHANDLES | **Observed interfering**: WinEvent log shows `ConsoleWindowClass` create -> foreground -> show(vis=1) within ~40 ms, repeating ~every 10 s while a remote client is connected. The same console allocations are also delegated to **Windows Terminal** (see R15), producing `CASCADIA_HOSTING_WINDOW_CLASS` windows titled `cmd.exe`/`powershell` that take foreground and close when the short-lived command exits. Janitor hides only `ConsoleWindowClass` and only post-hoc | mitigated (post-hoc) — non-compliant |
| R2 | Same sshd :22222, interactive/pty session requests | session 1 / WinSta0 / Default | sshd pty path (`MakeNewConsole`) + wrapper AllocConsole | same as R1 | ConPTY/console | same flash mechanism; pty semantics under forced command need dedicated verification | mitigated — non-compliant |
| R3 | `HerdrConsoleJanitor` scheduled task -> `console-janitor.ps1` -> `SshConsoleJanitor.exe` | session 1 / WinSta0 / Default | own hidden console | Task Scheduler -> powershell.exe (console app, window shown then self-hidden by script) | none | detector/mitigator itself briefly shows a console at task start (covered by its own sweep + SYSTEM-ancestor rule) | mitigated |
| R4 | `HerdrSshListener` scheduled task -> `start-sshd.ps1` -> `sshd.exe -D` (user session, :22222) | session 1 / WinSta0 / Default | script self-hides console in first ~ms; sshd inherits it | Task Scheduler -> powershell.exe | log file | brief console flash at (re)start only; steady-state windowless | mitigated |
| R5 | `HerdrServer` scheduled task -> `ensure-server.ps1` -> WMI `Win32_Process.Create` DETACHED_PROCESS -> `herdr.exe server` -> ConPTY panes (`OpenConsole --headless`) + `powershell -NoExit` panes | session 1 / WinSta0 / Default (observed) | headless ConPTY; pane shells inherit pseudo-console | WMI Win32_Process.Create (provider host context) | ConPTY | panes are `PseudoConsoleWindow`/invisible; no desktop window observed | needs certification (desktop inheritance of WMI-spawned tree unverified) |
| R6 | herdr `remote-api-bridge` / `remote-client-bridge` processes (children of herdr server / shim launches) | session 1 | inherit parent context | herdr internal spawn | pipes | no window observed; spawn flags inside herdr binary not audited | unknown |
| R7 | Devin CLI agent sessions: `devin.exe --resume/*` and `devin.exe acp` (launched from WindowsTerminal tabs or herdr panes) -> `cmd.exe /e:ON /v:OFF /d /c devin.cmd` / `bash.exe -c` / tool-call children | session 1 | inherit launcher console (WT ConPTY or herdr ConPTY — both invisible) | harness-internal `CreateProcess` (flags not audited) | pipes | no rogue window observed while parents hold consoles; **if any devin/harness root runs console-less, every console-subsystem child allocates a visible console on WinSta0** | unknown — harness spawn audit pending (dotfiles#357) |
| R8 | Codex CLI: `codex.exe` sessions + `codex-windows-sandbox-service.exe` | service session 0 for sandbox svc; session 1 for CLI | unknown | unknown | unknown | sandbox service is session 0 (safe); CLI spawn path not audited | unknown |
| R9 | `cua-driver-serve` scheduled task -> powershell `Start-Process cua-driver.exe serve` | session 1 | cua-driver holds a `ConsoleWindowClass` window, currently vis=0 | Task Scheduler -> powershell -> Start-Process | socket | console exists but hidden; mechanism keeping it hidden unverified | unmanaged-observed |
| R10 | GitHub Actions self-hosted runners: `GHActionsRunner-{Core,Desktop,Root}` tasks -> `powershell -WindowStyle Hidden -File start-runner.ps1` -> `Runner.Worker` -> job steps | session 1 (Interactive tasks, Running now) | `-WindowStyle Hidden` does NOT hide console windows (measured, see start-sshd.ps1 comment); runner worker/jobs spawn shells | Task Scheduler -> powershell.exe | logs | relies on janitor SYSTEM-ancestor heuristic; any non-covered descendant console can flash | mitigated — non-compliant |
| R11 | Leftover diagnostic/verification scheduled tasks (~60): `cpui-*`, `HT3*`, `FBVerify*`, `hox*`, `Diag*`, `CPUI1047*`, `a8n-agent`, `Hermes_Gateway`, `cpui1047srv` etc. -> direct `powershell.exe`/`cmd.exe`/`.cmd`/`.exe` | session 1, Interactive logon `basic` | each run allocates a fresh console window | Task Scheduler -> console exe directly | varies | every trigger/on-demand run flashes a console window on the desktop (post-hoc hidden by janitor when ancestor chain hits SYSTEM svchost) | unmanaged-observed — non-compliant; also a hygiene issue (stale agent-created tasks are themselves an unmanaged execution route) |
| R12 | Session-0 OpenSSH service `sshd.exe` :22 (and any future service sshd) -> session commands | session 0 / Service-0x0-3e7$ / non-interactive | consoles land in session 0 | service -> sshd -> CreateProcessAsUser | pipes | invisible by construction | certified (session boundary) — but only for clients that can reach :22 and authenticate |
| R13 | WSL: `wslservice.exe`, `wsl.exe`, `wslhost.exe`, `wslrelay.exe`, `vmmemWSL` | mixed: service session 0; `wsl.exe` invocations from session-1 parents | `wsl.exe` is console-subsystem; inherits or allocates console | parent-dependent | pipes | session-0 parts safe; a console-less session-1 parent running `wsl.exe` would flash | unknown |
| R14 | `unicd` (UniClipboard), `cua-driver`, misc user agents holding hidden consoles | session 1 | own consoles, currently hidden | user/agent launch | — | windows exist vis=0; keeping them hidden depends on their own logic | unmanaged-observed |
| R15 | **Default-terminal delegation**: `HKCU\Console\%%Startup` has `DelegationConsole={2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69}` (Windows Terminal console host) and `DelegationTerminal={E12CFF52-A866-4C77-9A90-F570A7AA2C6B}` (WindowsTerminal.exe) — the user default terminal IS Windows Terminal. Every console allocation reaching the interactive window station can materialize as a full `CASCADIA_HOSTING_WINDOW_CLASS` window (titles observed: `Windows Terminal`, `c:\windows\system32\cmd.exe`), which the `ConsoleWindowClass`-only janitor does not cover. WinEvent capture 2026-12-12T15:08–15:20Z shows these windows created→foreground→shown in lockstep with R1 SSH exec sessions (~10 s cadence) and closed (vis=0) when the hosted command exits | session 1 / WinSta0 / Default | console allocation delegated to WT | OS console delegation (csrss/OpenConsole activation) | terminal | **identified as the visible-window amplifier for R1/R2 and any other console-allocating route**; changing the user default terminal is a user-preference decision, not an agent-side fix | unmanaged-observed — non-compliant; boundary must confine allocations regardless of host |
| R16 | dotfiles harness/launcher paths (dotfiles#357 audit, 2026-12-13): `script/agent.ts` + `script/agent/*.ts` (`exec.ts` runInherited → `Bun.spawn` inherit stdio; `with-secrets.ps1` via `pwsh/powershell -NoProfile -File`; `delivery.ts`/`herdr.ts`/`machines.ts`/`devices.ts`/`placement.ts`/`res.ts`/`guard-sync.ts`/`ocr-key.ts` → `Bun.spawn`/`spawnSync` of gh/git/herdr/etc, pipe or inherit stdio). `agent.ps1` → `bun agent.ts`; `agent shortcuts create` emits `.cmd` entry points | session 1 (when run locally) / remote via R1 | **every spawn site inherits the parent's console/ConPTY state; none sets creation flags or allocates consoles itself** — interference is determined entirely by whether the `agent.ts` root holds a console/pseudoconsole at launch | Bun.spawn / powershell -File | inherit or pipe | audit complete for `script/`: no per-site flag exists to fix; the only structural lever is the root's console state at entrypoint (certified launcher, ADR-0037 §2). `ocr-key.ts:81` passes `windowsHide: true` (unverified whether Bun honors it — flag as suspect, not relied upon) | unmanaged-observed — pending certified launcher; not a per-site fix target |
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
   - Session 0 substrate (service / S4U task) — adopted as primary;
   - session-1 ConPTY hosting for interactive agent sessions;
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
  Pre-existing hygiene issue outside #520 scope; flagged for owner.

## Fixture results (2026-12-13, isolated — no user-desktop probes)

All fixtures ran on a private desktop `WinSta0\Fixture520` created by
`FixtureLauncher.exe` (`.tmp-520` scratch, not repo payload):

- `CreateDesktopW` + `CreateProcess(lpDesktop="WinSta0\\Fixture520")`
  of console-subsystem `powershell.exe fixture-child2.ps1` succeeded;
  child ran to completion (exit 0) and wrote proof output. Console-less
  spawning on a non-default desktop works.
- **However**, the child's console allocation was delegated to Windows
  Terminal: WinEvent recorded `CASCADIA_HOSTING_WINDOW_CLASS`
  create → `EVENT_SYSTEM_FOREGROUND` → `vis=1` show ~120 ms after
  `CreateProcess`, and hide/close synchronized with child exit
  (~13 s later). The delegation host window lands on `WinSta0\Default`
  regardless of the allocating process's desktop. => hidden desktop
  alone cannot contain console allocations while WT is the user
  default terminal.
- `CreateWindowStationW("FixtureWS520")` from the user session failed
  err=5 (access denied) — custom window stations are not available to
  session-1 managed code.
- Unelevated `Register-ScheduledTask`/`schtasks /np` (S4U) registration
  for the current user was denied / prompted for password. S4U tasks
  must be registered by an elevated provisioning step; this is
  compatible with the repo's admin provisioning model but must be
  done at install time, not by agents at runtime.

## Open items

- ~~Identify R15 spawner~~ -> identified: Windows Terminal default-terminal
  delegation (registry evidence above).
- ~~Hidden-desktop fixture~~ -> rejected (delegation escapes desktop).
- ~~Audit dotfiles spawn flags (dotfiles#357)~~ -> done for `script/`:
  all spawn sites inherit parent console state; no per-site fix exists.
  Remaining: harness-internal shell tools / hooks / plugins / SDK
  child spawns inside devin/codex/opencode binaries (outside dotfiles
  source) — covered by the root-console-state invariant, not per-site.
- Verify ConPTY hosting coverage: which managed roots lack a console /
  pseudoconsole and would allocate a fresh console on spawn (the
  precondition for window creation under session-1 ConPTY hosting).
- Session 0 credential reachability per tool (gh/git/ssh/mise/Infisical)
  under S4U logon — requires elevated provisioning to test.
- Decide certification policy for routes that legitimately need an
  interactive console (GUI automation stays under the #263 contract).
- Hygiene: ~60 stale agent-created scheduled tasks are themselves an
  unmanaged execution route; needs an admission/cleanup decision.
