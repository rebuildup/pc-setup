# Infisical Machine Identity for session-0 execution (pc-setup#526)

Status: **specification prepared; creation requires owner approval**
(Infisical project admin on `secrets.rebuildup.dev`). No secret values
appear in this document, in Git, or in any report.

## Problem

`infisical run` under the session-0 sshd fails:

```
failed to retrieve value from system keyring (logon session does not exist)
```

Interactive user login stores the Infisical session token in the
Windows credential manager (DPAPI master key), which requires an
interactive logon session. Session-0 sshd logons have no such session,
so the keyring backend is unreachable. This blocks `DOTFILES_AGENT_SESSION0`
relocation and any credentialed route under the execution identity.

## Required Machine Identity (least privilege)

| Property | Value |
|---|---|
| Name | `svc-agent-exec` |
| Auth method | Universal Auth (clientId + clientSecret) |
| Project | dotfiles project `d4c2fc09-a923-4a38-9cf4-b51769aadb76` only |
| Environment | `dev` (canonical per dotfiles AGENTS.md) |
| Secret paths | read on `/` (17 harness/provider keys: DEEPSEEK/DEVIN_PAT/GEMINI/GROQ/KILO/LOGFARE/MIMO/MINIMAX×2/MISTRAL/MODELSCOPE/OPENCLAW_GATEWAY/OPENCODE/OPENROUTER/REQUESTY/SENSENOVA/SILICONFLOW — required by `with-secrets` root injection) and `/hoody` (HOODY_CLI_TOKEN etc. for the hoody route). **`/devices` excluded**: DEVICE_* tokens are management-plane secrets not needed by agent exec — deny explicitly if the permission model allows, otherwise flag cascade to owner before granting |
| Token TTL | shortest supported access-token TTL |
| Identities explicitly excluded | management/admin Infisical identities; `basic` user session credentials |

## Injection route (implemented in dotfiles agent-remote.ts)

```
secrets.env (svc-agent-only ACL, staged by arm-session0.ps1 -SecretsEnvFile):
  INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=<id>
  INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=<secret>
  INFISICAL_SITE_URL=https://secrets.rebuildup.dev
```

agent-remote.ts loads the file into process.env, then exchanges the
Universal Auth pair for a short-lived `INFISICAL_TOKEN` via
`POST /api/v1/auth/universal-auth/login` — in-process only, never
written to disk, never logged. `infisical run --projectId … --env dev`
then works without any keyring/logon session.

- clientId/clientSecret are the bootstrap secret; they live only in
  `C:\ProgramData\pc-setup\exec-identity\secrets.env` (svc-agent +
  SYSTEM + Administrators ACL), not in the repo or shared profiles.
- The access token is per-process and expires on its own; rotation =
  re-run arm-session0.ps1 -SecretsEnvFile with new values.

## Implementation status

- dotfiles `script/agent-remote.ts`: `ensureInfisicalToken()` exchanges
  provisioned Universal Auth credentials for a process-scoped
  `INFISICAL_TOKEN` (implemented, pc-setup#520 / dotfiles#357).
- This file is the pc-setup-side record of the required scope so the
  owner can create the MI in one step. Creation itself requires
  Infisical project admin — see approval unit C in the deployment
  report.

## Verification after creation

1. As `svc-agent` over session-0 sshd: `infisical run -- printenv` shows
   expected vars, no keyring error.
2. `certify-session0.ps1 -User svc-agent -BoundaryIdentity svc-agent`
   `cred-infisical` probe must emit OK under the new identity.
3. Confirm the MI cannot read environments/paths outside the grant
   (negative check: `infisical secrets --env prod` must fail).
