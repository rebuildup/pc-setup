# Session-1 delegation guard — design (pc-setup#529 / ADR-0037 §5)

Scope decision (2026-12-13, PR #521 review): a session-1 launch-time
preflight script is an **entry check only**. It is not the enforcement
boundary — arbitrary exe, absolute paths, descendants, COM/WMI,
scheduled tasks, and cross-session delegation do not all pass through
it. Post-hoc detectors and kill-switches are evidence channels, not
prevention. This document fixes what actually enforces — and what it
does NOT yet prove.

## Threat model

Managed code executing inside the certified session-0 substrate must
not be able to create visible windows / take foreground on
`WinSta0\Default`. Residual escapes from session 0:

- `WTS*` APIs / `CreateProcessAsUser` into session 1 (needs
  admin/SYSTEM privilege)
- Registering an interactive-logon scheduled task that fires in a
  session-1 desktop
- `runas`, ShellExecute/COM delegation to Explorer or running
  session-1 processes
- WMI `Win32_Process.Create` — creates in the *caller's* session
  (session 0), safe by itself

## Effective-privilege analysis (corrected per review)

"Non-admin" alone does NOT deny every session-1 primitive. The
enforcement claim must be argued per-API, not by attribute:

| Primitive | Elevated admin token (interim `basic`) | Dedicated non-admin identity, NO interactive logon |
|---|---|---|
| `WTSConnectState`/`WTS*` session APIs, `CreateProcessAsUser` into session 1 | **possible** (admin/SYSTEM required — token HAS it) | **denied by OS** — these require SeTcbPrivilege/admin; a standard user token cannot impersonate into another session |
| Scheduled task with `InteractiveToken` principal | can register tasks that fire in session 1 for the interactive user | task CAN be registered, but `InteractiveToken` requires the task's user to have an **interactive logon session**. If the execution identity NEVER logs on interactively (ssh network logon only), the task cannot fire — dead escape |
| Scheduled task `S4U`/`Password`/`ServiceAccount` principal | possible | registering for OTHER users/principals needs admin → denied; own-account S4U task runs session-0 → contained |
| `runas` / `CreateProcessWithLogonW` into session 1 | needs target creds | needs target creds — denied without them |
| ShellExecute/COM activate into session-1 processes of OTHER users | possible with admin | denied — cannot open/activate another user's desktop processes without privilege |
| `WTSEnumerateSessions`+remote spawn via secondary logon service | possible | `seclogon` requires credentials → denied |
| Direct window creation on `WinSta0\Default` | impossible from session 0 winsta regardless of privilege | same — **session isolation is the primary boundary and holds for ANY token** |

**Conclusion**: the boundary is the *combination* —
(a) session isolation (structural, privilege-independent),
(b) dedicated non-admin identity **that never holds an interactive
logon**, which closes the remaining privilege-reachable primitives
(WTS/CreateProcessAsUser need admin; InteractiveToken tasks need an
interactive session that will not exist; runas/secondary-logon need
credentials the identity does not have).

This is stronger than "non-admin attribute" but it is still an
*argument*, not a completed proof: each primitive above needs a
negative test executed FROM the provisioned identity (see checklist).
Until then BOUNDARY stays NOT CERTIFIED.

## Mechanism comparison (updated)

| Mechanism | Prevents session-1 spawn? | Credential/PTY compat | Admin needed | Verdict |
|---|---|---|---|---|
| Dedicated non-admin identity + no interactive logon | Strong candidate — see table; needs negative-test proof | DPAPI per-user (new profile — secrets must be re-provisioned or shared read-only); gh/git/mise/bun/infisical resolvable per-machine or replicated profile; PTY unaffected | Yes — create user, authorize DEDICATED key (never reuse `id_ed25519_devices` or management creds) | **ADOPTED as target boundary** |
| AppContainer / lowbox | Partial | Breaks filesystem/DPAPI/network expectations | Provisioning | Rejected — compat cost |
| Restricted/filtered token via launcher | Only where launcher controls spawn; cannot retrofit sshd token | DPAPI caveats | No | Defense-in-depth only, not boundary |
| SRP/WDAC/AppLocker | Blocks binaries, not session targeting | n/a | Yes | Wrong layer |
| Process monitor + kill | No — post-hoc | n/a | No | Detection/audit only (WinWatch) |
| Session-1 preflight script | No — bypassable | n/a | No | Entry UX only |

## Decision

1. **Target enforcement = dedicated non-admin execution identity with
   no interactive logon**, separate from the management identity
   (`basic`). Management credentials, the devices registry identity,
   and `id_ed25519_devices` are NOT reused for execution.
2. **Registry (`registry.json`) = admission declaration** bound to the
   execution identity; invalidated on route/identity change.
3. **WinWatch = evidence channel** with heartbeat-based continuity
   (certify-session0.ps1 BOUNDARY verdict requires it).
4. **Interim state**: R12/R6 `admitted-conditional` under elevated
   `basic` token — guard declared but NOT enforced. Recorded as open
   finding; #520 cannot close until BOUNDARY cert passes.

## Identity migration checklist (single admin-gated provisioning)

All steps in ONE reviewable, idempotent, rollback-able script —
`provisioning/provision-identity.ps1` (interactive/RDP logon denied at
OS level via LSA rights; state-file-scoped rollback), followed by
`provisioning/arm-session0.ps1` for the trusted-admission route.
Nothing here runs without explicit approval.

- [ ] create `svc-agent` local user: NOT in Administrators, NO
      interactive logon rights exercised (ssh network logon only),
      random/managed password never stored or needed (pubkey only)
- [ ] generate a DEDICATED ssh keypair for the agent identity
      (do NOT copy `id_ed25519_devices`); authorize pubkey in
      `C:\Users\svc-agent\.ssh\authorized_keys`
- [ ] ensure sshd accepts the new user (non-admin users use
      `~/.ssh/authorized_keys`, not `administrators_authorized_keys`)
- [ ] profile seeding decision: DPAPI is per-user — secrets under
      `basic`'s profile are NOT reachable. Either (a) re-provision
      credentials under svc-agent (gh auth login, git credential
      manager, infisical login — interactive, owner-assisted) or
      (b) document which routes genuinely need DPAPI and keep them on
      the management identity pending a broker design. **Do not copy
      DPAPI blobs or credential stores between users.**
- [ ] verify from svc-agent session-0 ssh: `whoami /groups` shows
      Medium IL, no Administrators, no interactive session exists
      (`query session` shows only console session for basic)
- [ ] negative tests FROM svc-agent via `probes/boundary-tests.ps1`
      (T1 identity/session, T2 winsta isolation, T3 InteractiveToken
      task dead-end, T4 runas, T5 cross-user OpenProcess denial, T6
      GUI-subsystem session containment — all must PASS). WTSConnect-
      Session is deliberately not probed: a successful call could rewire
      the user's console session; OpenProcess denial is the safe
      equivalent. **Interim evidence 2026-12-13**: the same suite run
      under elevated `basic` FAILS T1/T3/T5 — T5 opened 9/9 session-1
      processes and T3's InteractiveToken task fired — directly
      demonstrating why the elevated interim token cannot satisfy
      BOUNDARY.
- [ ] update Infisical `/devices` ONLY if the ssh user changes —
      do NOT bulk-replace the management identity entry; add a
      separate device/route entry for the execution identity
- [ ] re-run `certify-session0.ps1 -User svc-agent
      -BoundaryIdentity svc-agent` → BOUNDARY verdict
- [ ] rollback: delete svc-agent user + authorized_keys; management
      route (`basic`) remains untouched throughout

## What this does NOT claim

- The session-1 preflight/admission script is not a boundary.
- Registry.json is a declaration store; it does not prevent execution.
- "Non-admin" alone is not claimed sufficient — the no-interactive-
  logon property and the per-primitive negative tests are required
  parts of the proof.
- Until identity migration + negative tests + BOUNDARY cert complete,
  zero observed interference is mitigation evidence only.
