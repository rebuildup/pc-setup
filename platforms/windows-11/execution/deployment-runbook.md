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

## 2. Arm the exec route (#529 / dotfiles#357)

```powershell
.\provisioning\arm-session0.ps1 `
  -IdentityKeyPrivate ~\.ssh\id_agent_exec `
  -IdentityKeyPublic  ~\.ssh\id_agent_exec.pub `
  -DotfilesRoot C:\Users\rebui\src\dotfiles
# optional: -SecretsEnvFile <file-with-INFISICAL_TOKEN> after step 4
```

- Writes `armed.json` + dedicated `ssh_config` (`agent-exec` alias:
  User svc-agent, dedicated key, pinned known_hosts, StrictHostKeyChecking)
  + staged `bun.exe` under `C:\ProgramData\pc-setup\exec-identity\`.
- Grants svc-agent RX on the dotfiles repo; copies optional
  `secrets.env` with svc-agent-only ACL.
- Does NOT touch the management `device-windows` alias or user ssh
  config — human shell and management route preserved.
- `-Disarm` removes `armed.json` (launcher returns to legacy local
  behavior; fail-closed direction is toward NOT relocating).

## 3. Certify the boundary (#524/#529)

```powershell
.\certify-session0.ps1 -User svc-agent -BoundaryIdentity svc-agent `
  -SshKey ~\.ssh\id_agent_exec
# BOUNDARY exit code 2 = not certified; 0 = certified.
# verdict JSON: %LOCALAPPDATA%\pc-setup\winwatch\certify-verdict-*.json
```

- SID-strict identity check, elevation probe required, boundary
  negative tests (T1–T6; T3/WTS/COM/IPC are NOT_RUN without an isolated
  fixture — resolve before claiming full BOUNDARY), WinWatch coverage
  of the whole window with heartbeat-gap check.
- Only after BOUNDARY PASSED: dotfiles launcher relocates automatically
  (armed.json is the only gate — no env flag).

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
| arm | `provisioning\arm-session0.ps1 -Disarm` |
| identity | `provisioning\provision-identity.ps1 -Rollback` (state-file scoped) |
| res-collect | `Disable-ScheduledTask res-collect-s0`; legacy stays Disabled — re-enable manually only after re-certification |
| task deletes | `schtasks /create /xml` per manifest row |
