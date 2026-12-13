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
| Name | `svc-agent-exec` (suggested) |
| Auth method | Universal Auth (clientId + clientSecret) — platform-native/OIDC preferred if the self-hosted instance supports it |
| Project | dotfiles project `d4c2fc09-a923-4a38-9cf4-b51769aadb76` only |
| Environment | `dev` (canonical per dotfiles AGENTS.md) |
| Secret paths | read-only, scoped to the paths the agent actually needs — enumerate from `config/infisical.sh` usage; do NOT grant project-wide read |
| Token TTL | shortest supported (Universal Auth default access-token TTL; request explicit expiry ≤ 24h if configurable) |
| Identities explicitly excluded | management/admin Infisical identities; `basic` user session credentials |

## Injection route

```
INFISICAL_TOKEN=<short-lived access token>
infisical run --projectId d4c2fc09-... --env dev -- <command>
```

- Token is process-scoped: exported only inside the session-0 exec
  wrapper, never written to disk, never committed.
- Universal Auth `clientId`/`clientSecret` are the bootstrap secret;
  they must live in a location reachable ONLY by the execution
  identity (e.g. `C:\Users\svc-agent\.config\infisical\` with
  identity-only ACL), not in the repo or shared profile paths.
- `INFISICAL_TOKEN` must not be forwarded to child processes beyond
  the `infisical run` boundary more than necessary; document actual
  scoping in dotfiles wrapper.

## Implementation prep (no approval needed)

- dotfiles `script/agent/session0.ts`: when `DOTFILES_AGENT_SESSION0=1`,
  the remote command already runs inside session-0 sshd; the wrapper
  must source the MI token via the path above instead of relying on
  keyring. Implementation detail lives in dotfiles#357/#358.
- This file is the pc-setup-side record of the required scope so the
  owner can create the MI in one step.

## Verification after creation

1. As `svc-agent` over session-0 sshd: `infisical run -- printenv` shows
   expected vars, no keyring error.
2. `certify-session0.ps1 -User svc-agent -BoundaryIdentity svc-agent`
   `cred-infisical` probe must emit OK under the new identity.
3. Confirm the MI cannot read environments/paths outside the grant
   (negative check: `infisical secrets --env prod` must fail).
