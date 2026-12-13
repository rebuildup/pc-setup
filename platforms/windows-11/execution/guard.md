# Session-1 delegation guard — design (pc-setup#529 / ADR-0037 §5)

Scope decision (2026-12-13, PR #521 review): a session-1 launch-time
preflight script is an **entry check only**. It is not the enforcement
boundary — arbitrary exe, absolute paths, descendants, COM/WMI,
scheduled tasks, and cross-session delegation do not all pass through
it. Post-hoc detectors and kill-switches are evidence channels, not
prevention. This document fixes what actually enforces.

## Threat model

Managed code executing inside the certified session-0 substrate must
not be able to create visible windows / take foreground on
`WinSta0\Default`. Residual escapes from session 0:

- `WTS*` APIs / `CreateProcessAsUser` into session 1 (needs
  admin/SYSTEM privilege)
- Registering an interactive-logon scheduled task that runs in
  session 1 (needs appropriate privilege; interactive tasks run as the
  registering user only with stored creds or the interactive token —
  from session 0 an elevated token CAN register tasks that fire in
  session 1 for the interactive user)
- `runas`, ShellExecute/COM delegation to Explorer or running
  session-1 processes
- WMI `Win32_Process.Create` — creates in the *caller's* session
  (session 0), safe; but `Win32_ProcessStartup` cannot target session 1
  without additional privilege

## Mechanism comparison

| Mechanism | Prevents session-1 spawn? | Credential/PTY compat | Admin needed | Verdict |
|---|---|---|---|---|
| Dedicated non-admin execution identity (ssh key bound to non-admin local user; sshd logon yields filtered/non-elevated token) | **Yes — OS-enforced**: non-admin token cannot call WTS APIs, cannot register interactive tasks for other sessions, cannot `CreateProcessAsUser` into session 1 | DPAPI: per-user master key still reachable IF the identity owns the profile secrets; gh/git/mise/bun/infisical resolve if installed per-machine or profile replicated — needs per-route verification (#526). PTY unaffected (ConPTY is session-local) | Yes — create user, authorize key, verify | **ADOPTED as the enforcement boundary** |
| AppContainer / lowbox | Partial (blocks some interop, not all spawn paths) | Breaks named pipes/filesystem/DPAPI expectations; network capabilities needed | Capability SIDs need provisioning | Rejected — compat cost too high for the guarantee gained |
| Restricted/filtered token via `CreateRestrictedToken` in a launcher | Only if launcher controls every spawn — it does not (children inherit but can regain via admin APIs only if token has admin; a filtered token stripping Administrators+SeDebug etc. DOES block WTS/task-registration) | Same DPAPI caveat as above; token filtering must be carefully enumerated | No (user-mode) — but requires every entry path to launch through the filter; cannot retrofit sshd's token | Rejected as sole mechanism — useful as defense-in-depth inside the identity, not a boundary |
| Software Restriction Policies / WDAC / AppLocker | Blocks binaries, not session targeting | n/a | Yes | Rejected — wrong layer |
| Process monitor + kill (WinWatch escalation) | No — post-hoc | n/a | No | Rejected as prevention; retained as detection/audit |
| Session-1 preflight script | No — bypassable by definition | n/a | No | Entry UX only; explicitly NOT the boundary |

## Decision

1. **Enforcement boundary = non-admin execution identity.** Managed
   execution runs as a dedicated local user that is NOT in
   Administrators and holds no SeDebug/SeImpersonate-into-session-1
   capability. Windows itself then denies every session-1 delegation
   primitive — this is the only mechanism in the comparison that is
   structural rather than advisory.
2. **Registry (`registry.json`) = admission declaration.** New
   harness/plugin/SDK/scheduled-task/update paths are uncertified
   until registered; registry entries bind to the execution identity
   and are invalidated on route/identity change (the `updated` field
   plus per-route `execution_identity`/`admission_conditions` make
   staleness detectable — a registry whose identity no longer matches
   the live token fails certification).
3. **WinWatch = evidence channel.** Zero-event observation during
   certification runs and continuous passive monitoring; any
   `WinSta0\Default` console/WT event attributable to managed code is
   an escape finding, not a pass.
4. **Interim state.** Until the non-admin identity is provisioned
   (admin approval pending), R12/R6 run as `admitted-conditional`:
   the elevated token CAN reach session-1 delegation APIs, so the
   guard is currently *declared-but-not-enforced*. This is recorded
   as an open finding, not hidden. The live route is kept because
   observed interference remains zero; the condition is that guard
   enforcement (identity migration) lands before #520 closes.

## Identity migration checklist (admin-gated, pending approval)

- [ ] create `svc-agent` (or chosen name) local user, NOT in
      Administrators, password never stored (ssh pubkey only)
- [ ] authorize `id_ed25519_devices` (or a dedicated agent key) in
      `C:\Users\<svc>\.ssh\authorized_keys`
- [ ] verify session-0 sshd login yields non-elevated token:
      `whoami /groups` shows no High IL / no Administrators
- [ ] verify credential reachability per route (#526): DPAPI is
      per-user — secrets must exist under the new identity or be
      re-provisioned; gh hosts.yml, git credentials, mise shims are
      per-user and will NOT carry over automatically — this is the
      main compat risk and must be tested before cutover
- [ ] update Infisical `/devices` if the ssh user changes
      (port/hostKey unchanged)
- [ ] re-run `certify-session0.ps1` probe suite under the new identity
- [ ] negative test: from the new identity, attempt a session-1
      delegation primitive (e.g., register interactive task /
      WTS connect) and confirm OS denial

## What this does NOT claim

- The session-1 preflight/admission script is not implemented as a
  boundary and is not claimed to be one.
- Registry.json is a declaration store; it does not itself prevent
  execution.
- Until the identity migration completes, "zero observed interference"
  is mitigation evidence, not certification of the privilege boundary.
