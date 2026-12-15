# Session-0 execution boundary — deployment runbook (pc-setup#520/#524–#529)

Single checklist of every privileged operation needed to take the
non-interference boundary from "implemented + certified-exec" to
"armed + certified". Everything below requires an **elevated** shell
unless noted. Order matters: identity → arm → certify → cleanup.

Current state: non-interference is holding (WinWatch: zero console-class
desktop events since containment). Nothing here should be run while a
verification window is open; all steps are reversible except the task
deletions (XML restore artifacts exist).

## 1. Provision the execution identity (#529)

```powershell
# generate a DEDICATED keypair first (never reuse id_ed25519_devices):
ssh-keygen -t ed25519 -f ~\.ssh\id_agent_exec -N ''

.\provisioning\provision-identity.ps1 -AuthorizedKeyFile ~\.ssh\id_agent_exec.pub
```

- Creates `svc-agent` (non-admin, random never-stored password).
- OS-enforced: `SeDenyInteractiveLogonRight` +
  `SeDenyRemoteInteractiveLogonRight` via LSA — interactive/RDP logon
  fails at OS level; ssh network logon unaffected.
- Writes `authorized_keys` (identity+SYSTEM+Admins ACL only) under the
  REAL profile path (ProfileList registry, not assumed `C:\Users\...`).
- Records `C:\ProgramData\pc-setup\exec-identity\svc-agent.state.json`
  (SID, profile path, key hash). Refuses to touch a pre-existing
  same-name account; `-Rollback` only removes what the state file
  proves this script created.

Verify: `ssh -i ~\.ssh\id_agent_exec svc-agent@127.0.0.1 "whoami /groups"`
→ Medium IL, no Administrators; interactive logon denied.

## 2a. Stage the exec route (#529 / dotfiles#357) — does NOT enable production

```powershell
.\provisioning\arm-session0.ps1 `
  -IdentityKeyPrivate ~\.ssh\id_agent_exec `
  -IdentityKeyPublic  ~\.ssh\id_agent_exec.pub `
  -DotfilesRoot C:\Users\rebui\src\dotfiles
# optional: -SecretsEnvFile <file-with-INFISICAL_TOKEN> after step 4
```

- Writes `armed.json` + dedicated `ssh_config` (`agent-exec` alias) +
  staged `bun.exe` under `C:\ProgramData\pc-setup\exec-identity\`.
- ExecDir ACL: SYSTEM/Admins FullControl; svc-agent + interactive user
  **ReadAndExecute only** — admission/policy files cannot be rewritten
  by an unelevated session-1 process.
- **Does NOT write `boundary.json`** — with no policy file the launcher
  stays in legacy mode; staging changes no runtime behavior.

## 2b. Activate the production route — certification-gated

```powershell
# only after step 3 produced a BOUNDARY-passed verdict:
.\provisioning\arm-session0.ps1 -Activate -VerdictFile C:\Users\rebui\AppData\Local\pc-setup\winwatch\certify-verdict-<ts>.json
```

- Validates the verdict: `execCompat.passed` AND `boundary.passed`,
  `boundaryIdentity`/`user` = svc-agent, `host` = this machine.
- Only then writes `boundary.json {"state":"armed"}` — the single
  artifact that flips the dotfiles launcher to session-0 relocation.
- `-Disarm` = safe stop (`state=halted`, exec refuses exit 42, never
  legacy fallback). `-Retire` = the ONLY return to legacy (explicit
  admin decommission).

## 3. Certify the boundary (#524/#529)

```powershell
# 0. Stage the probe scripts where the execution identity can read them.
#    svc-agent has no access under C:\Users\rebui — ProgramData staging
#    is ACL'd RX for svc-agent. arm-session0.ps1 re-stages them
#    automatically on every run; re-copy manually only when certifying
#    without re-running arm:
Copy-Item .\probes\session0.ps1,.\probes\boundary-tests.ps1 `
  C:\ProgramData\pc-setup\exec-identity\probes\ -Force

# 1. Collect the LSA user-rights export once, elevated (single admin op):
#    run in an elevated shell or via the session-0 ssh route:
secedit /export /areas USER_RIGHTS /cfg $env:TEMP\ur-inf.inf /quiet

# 2. Full certification — can run unelevated (session-1) since ssh to
#    svc-agent works from any session:
.\certify-session0.ps1 -User svc-agent -BoundaryIdentity svc-agent `
  -SshKey ~\.ssh\id_agent_exec `
  -RemoteScript 'C:\ProgramData\pc-setup\exec-identity\probes\session0.ps1' `
  -BoundaryTestScript 'C:\ProgramData\pc-setup\exec-identity\probes\boundary-tests.ps1' `
  -UserRightsExport "$env:TEMP\ur-inf.inf" `
  -StructuralProbeExemptions cred-dpapi `
  -FixtureResultFile <eligible-path>\fixture-test-output.txt
# FixtureResultFile must live on eligible fixed storage (ADR-0039 /
# placement/guard.ps1); it is evidence bound into the verdict by SHA-256.
# BOUNDARY exit code 2 = not certified; 0 = certified.
# verdict JSON: %LOCALAPPDATA%\pc-setup\winwatch\certify-verdict-*.json
# production arm (step 2b) requires a verdict with boundary.passed=true.
```

- `-FixtureResultFile` binds the isolated-fixture `boundary-tests.ps1
  -FixtureMode` output (see `provisioning/fixture-build.md`) into the
  verdict: live NOT_RUN probes (T3 InteractiveToken, T8 session-1 escape
  set T8a–f) are satisfied only by fixture PASS coverage; any fixture
  FAIL or missing coverage keeps BOUNDARY uncertified. The file's
  SHA-256 and per-probe results are recorded under
  `boundary.fixtureEvidence` in the verdict JSON. Omit the parameter and
  the run behaves exactly as before (NOT_RUN = uncertified).

- `-StructuralProbeExemptions cred-dpapi`: DPAPI CurrentUser is
  structurally unavailable to pubkey-ssh logons (no logon password is
  ever delivered to the session, so the master key cannot be unwrapped).
  The exemption is printed and recorded verbatim in the verdict JSON —
  it does not hide the probe result. All provisioned credentials avoid
  DPAPI (gh hosts.yml, gh-as-git-credential-helper, mise env, Infisical
  Machine Identity token). Do NOT add other probes here without the same
  structural justification.
- Without `-UserRightsExport`, the LSA policy check runs live
  `secedit /export` and therefore requires an elevated shell.

- SID-strict identity check, elevation probe required, boundary
  negative tests (T1–T8; T3/WTSConnectSessionW/COM/named-pipe/ROT
  remain NOT_RUN on the live host — they are satisfied by fixture
  evidence via `-FixtureResultFile`, see above), admin-side LSA
  logon-rights + privileged-group policy assertions (requires an
  elevated shell), WinWatch coverage of the whole window with
  heartbeat-gap check.
- Only after BOUNDARY PASSED: dotfiles launcher relocates automatically
  (boundary.json state=armed is the gate — no env flag). If the policy
  file is later halted/corrupted, exec routes refuse; they never fall
  back to session-1.

### Remaining NOT_RUN probes — isolated fixture (exists)

T3 (InteractiveToken task firing), WTSConnectSessionW /
WTSQueryUserToken, COM ROT resolution, and user-owned named objects /
named pipes into session 1 cannot be exercised safely on the live
desktop. They run inside the QEMU fixture VM instead — see
`provisioning/fixture-build.md` for build/run/test and the
production-equivalence binding table. Fixture PASS output feeds
`certify-session0.ps1 -FixtureResultFile`; until that file shows full
coverage these stay NOT_RUN and BOUNDARY remains NOT CERTIFIED — by
design, NOT_RUN is never counted as PASS, and fixture FAIL is a
boundary failure.

The fixture is disposable (loopback ssh, throwaway credentials, no
production secrets) and committed under
`platforms/windows-11/execution/provisioning/fixture/` for regression
reuse.

Staging the identity (step 1), staging the route (step 2a), and
production arming (step 2b) are separate approvals; 2b cannot run
until step 3 certifies BOUNDARY.

## 4. Secrets for session-0 (dotfiles#357 / #526)

- Create Infisical Machine Identity `svc-agent-exec` per
  `infisical-machine-identity.md` (dotfiles project, env `dev`,
  read-only scoped paths, short TTL).
- Re-run step 2 with `-SecretsEnvFile` pointing at a file containing
  `INFISICAL_TOKEN=<token>`; agent-remote.ts loads it into process.env.

## 5. Task reclamation (#528)

```powershell
# regenerate the manifest immediately before deletion (hash-diff guard):
.\provisioning\task-manifest.ps1 -TaskListFile C:\Users\rebui\src\pc-setup\.tmp-520\delete-commands.txt `
                   -BackupDir  C:\Users\rebui\src\pc-setup\.tmp-520\task-backups `
                   -OutFile    C:\Users\rebui\src\pc-setup\.tmp-520\task-manifest.json
# then, per approval: schtasks /delete /tn "<name>" /f  for each of the 263
```

- Restore per task: `schtasks /create /tn "<name>" /xml "<backup>.xml"`.
- `res-collect`: `.\provisioning\migrate-rescollect.ps1` (S4U session-0, ownership
  check, completion wait, safe-stop on failure; never re-enables the
  legacy route).
- `win-sshd-retired` (Herdr* x3): physical payload removal after #527
  soak — includes stopping the live `HerdrConsoleJanitor` processes.

## 6. Remaining owner decisions

- `OpenClaw Gateway` (currently dead — confirm use before retirement).
- `cua-driver-serve` (CUA UI automation — #263-style approval contract
  or retirement).
- `IdoBata-*` tasks (agent-user-automation — keep/migrate decision).
- release→main merge for pc-setup PR #521 and dotfiles PR #358.

## Rollback summary

| Step | Rollback |
|---|---|
| arm | `provisioning\arm-session0.ps1 -Disarm` — safe stop: exec routes REFUSE (exit 42), never legacy fallback |
| retire to legacy | `provisioning\arm-session0.ps1 -Retire` — explicit admin decommission, removes boundary.json + armed.json |
| identity | `provisioning\provision-identity.ps1 -Rollback` (state-file scoped) |
| res-collect | `Disable-ScheduledTask res-collect-s0`; legacy stays Disabled — re-enable manually only after re-certification |
| task deletes | `schtasks /create /xml` per manifest row |
