# hoxay stable component

Managed install of [rebuildup/hoxay](https://github.com/rebuildup/hoxay)
as a native Electron desktop app for macOS and Windows 11
(Issue #261, hoxay ADR-0038, pc-setup ADR-0030). The earlier browser/PWA
bridge design is superseded and must not be revived.

The product was renamed from herdr-t3 to hoxay. The upgrade identity does
not follow the product name: the macOS bundle id and the Windows install
identity stay `com.github.rebuildup.herdr-t3`, so an existing install
upgrades in place.

## Layout

```
$STATE_DIR/                      # ~/.local/share/hoxay or %LOCALAPPDATA%\hoxay
  releases/<ref>/                # one self-contained checkout+build per ref
  current                        # text file naming the selected release
  previous                       # release superseded by the last update
  pending                        # staged update awaiting `update --apply`
  current_app                    # path to the staged .app / built .exe
  installed                      # selected release name + commit
  logs/                          # build logs
```

The state dir was renamed together with the product. A legacy
`herdr-t3` state dir is moved into the new location once, so the release
clones and the `current`/`previous` pointers survive the rename and a
rollback to a pre-rename release still works without a rebuild.

Only `v*` tags or full commit SHAs are install targets; dev branches and
unreleased release candidates are never selected implicitly. Linux is out
of scope — the herdr TUI keeps its existing operation there.

## Commands

Commands run from the `hoxay/` directory; lifecycle scripts live under
`lifecycle/` and runtime helpers under `runtime/`.

| Action | macOS/POSIX | Windows 11 |
| --- | --- | --- |
| install | `lifecycle/install.sh [--flavor electron\|native\|cpui] [--stage-only] [--allow-restart] [ref]` | `lifecycle/install.ps1 [-Ref <ref>] [-Flavor electron\|native\|cpui] [-StageOnly] [-AllowRestart] [-NoBuild]` |
| update (stage) | `lifecycle/update.sh [ref]` | `lifecycle/update.ps1 [-Ref <ref>] [-Flavor <flavor>]` |
| update (apply) | `lifecycle/update.sh --apply [ref]` | `lifecycle/update.ps1 -Apply [-Ref <ref>]` |
| launch | `runtime/launch.sh` | `runtime/launch.ps1` |
| verify | `verify.sh [--live]` | `verify.ps1 [-Live]` |
| rollback | `lifecycle/rollback.sh [--allow-restart]` | `lifecycle/rollback.ps1` |
| plugins | `runtime/pluginSet.sh [--check]` | `runtime/pluginSet.ps1 [-Check]` |

macOS stages the built `.app` into `~/Applications` so it behaves like a
normal app (Finder, Spotlight, Launch Services, Dock). Windows keeps the
built `win-unpacked` (electron) or `native-dist.noindex` (native/cpui)
tree under the release dir and registers a Start Menu shortcut
(`%APPDATA%\Microsoft\Windows\Start Menu\Programs\hoxay.lnk`) that
tracks the selected executable.

### Single launch candidate (macOS, rebuildup/pc-setup#479)

The user launches exactly one hoxay. Launch Services and the Spotlight
index must therefore expose exactly one app carrying a managed bundle id
(`com.github.rebuildup.herdr-t3` or `…​.cpui`): the staged app in the
apps dir. Every other bundle with a managed id — release-checkout build
outputs, rollback generations, dev-worktree builds, stale registrations
for deleted paths — is an artifact, never a launch candidate:

- Build outputs never enter the Spotlight index at the source: hoxay
  writes electron-builder output to `release.noindex/` and native
  bundles to `native-dist.noindex/` (hoxay#1145; `.metadata_never_index`
  is ignored by current macOS, pc-setup#493). `$STATE_DIR` also carries
  a `.metadata_never_index` marker for older macOS, keeping release
  checkouts, logs and the apps archive out of the index there.
- `install`/`update`/`rollback` unregister every other Launch Services
  record with a managed id — including stale records whose files no
  longer exist — and keep the in-checkout build output unregistered.
- `lifecycle/sweep.sh`, run by converge on every tick, repeats the same
  Launch Services reconcile between lifecycle events. Launching a dev or
  verification build re-registers it in Launch Services; the hourly sweep
  unregisters it again while leaving the file itself untouched, so dev
  builds stay launchable by path but never stay launch candidates. The
  exposure window is bounded by the converge interval rather than the
  next install/update/rollback.
- A non-canonical managed app still sitting in the apps dir is moved to
  `$STATE_DIR/apps-archive.noindex/` (kept on disk; rollback re-stages from the
  release checkout, never from the archive) instead of staying next to
  the canonical app.
- Dev checkouts outside the managed state dir are not owned by this
  component; their build outputs rely on the same `*.noindex` output
  roots (tracked on the hoxay side). `verify` reports any that Launch
  Services or Spotlight still exposes.

`verify` enforces the contract: it fails when the state dir lacks the
exclusion marker, when a non-canonical managed app is still staged or
Launch Services-registered, or when the Spotlight index lists a
non-excluded non-canonical app. An empty or lagging Spotlight index is
reported as UNVERIFIED, never as PASS.

The staged artifact keeps the name the build produced: `hoxay.app` /
`hoxay.exe` for v0.8.0 and later, `herdr-t3.app` / `herdr-t3.exe` for
v0.7.0 and earlier. A pre-rename rollback stages `herdr-t3.app` as the
canonical app; the superseded `hoxay.app` is archived out of the apps
dir, so the apps dir never holds two launch candidates. The
Windows Start Menu
keeps a single `hoxay.lnk` entry whose target follows the selected
release; the pre-rename `herdr-t3.lnk` is removed as component-managed
state.

`launch` is idempotent: it activates the already-running app. Builds happen
at install/update time only — never at launch. A failed install or update
leaves `current` (and the installed app / shortcut) untouched; `rollback`
flips the pointer back to the previous release dir, which is kept on disk,
and re-stages it.

### Staged, user-applied updates (rebuildup/hoxay#1606)

The user's everyday `hoxay.app` stays independent of development and
automation: nothing may quit, overwrite or relaunch the running app
without the user's explicit "update & restart" choice.

- `update.sh [ref]` / `update.ps1 [-Ref]` is the **stage** step: it
  resolves the ref (default: newest stable `v*` tag), clones/builds it
  into its own `releases/<ref>/` dir via `install --stage-only`, verifies
  the artifact, and records `$STATE_DIR/pending` (`name`/`commit`/
  `flavor`). It never quits a running app, never stages into the apps
  dir, and never flips `current`/`previous` — safe to run while hoxay is
  in use, including from agents and dev scripts.
- `update.sh --apply` / `update.ps1 -Apply` is the **apply** step — the
  explicit user consent: it quits the running managed app, stages the
  pending build into the apps dir (macOS) / selects it (Windows), flips
  `current`/`previous` so `rollback` still restores the superseded
  release, converges plugins, and relaunches the app only if it was
  running. `--apply <ref>` / `-Apply -Ref <ref>` stages that ref first,
  making it a one-shot "update & restart to this release".
- Direct `install.sh`/`install.ps1`/`rollback.sh`/`rollback.ps1` runs
  that would disturb a running managed app refuse unless given
  `--allow-restart`/`-AllowRestart` (or `HOXAY_ALLOW_RESTART=1`) — that
  flag is the consent escape hatch and must never be passed on the user's
  behalf. `rollback.ps1` only flips pointers and never stops the app.
- herdr sessions, panes and agent state are untouched throughout: they
  live in herdr, not in the app process.

### Build flavor

`install` builds one of the backends below, recorded in
`$STATE_DIR/flavor`:

- `electron`: `desktop:pack` bundle — the web/terminal fallback path,
  and the default for legacy installs that predate flavor recording.
- `native` (default for fresh macOS installs, hoxay ADR-0040): `native:pack`
  bundle — the GPUI shell (`herdr-ui`) staged as `hoxay.app` by hoxay's
  `scripts/build/native.ts`. Requires the Rust toolchain the repo
  `mise.toml` pins (rebuildup/hoxay#734); ad-hoc signed, local
  distribution only. On Windows the GPUI leg is unverified
  (rebuildup/hoxay#744), so `native` is selectable but not a default.
- `cpui` (rebuildup/hoxay#1007, rebuildup/pc-setup#394): `native:pack
  -- --ui cpui` — the CPUI backend (`ui-cpui`). The build ships as
  `hoxay-cpui.app` / `hoxay-cpui-windows-x64` under the internal bundle id
  `com.github.rebuildup.herdr-t3.cpui` so backend outputs never collide;
  it is normalized to the product presentation — on macOS the staged app
  is `hoxay.app`, on Windows the executable is renamed to `hoxay.exe` —
  while the `.cpui` bundle id / `ui=cpui` VERSION.txt marker is kept
  internally (rebuildup/hoxay#1117 product-name decision: the user
  launches one `hoxay`, never a separate `hoxay-cpui` app).

Selection order: `--flavor`/`--native`/`--electron` flag (POSIX) or
`-Flavor`/`-Native`/`-Electron` (Windows), `HOXAY_FLAVOR` env, the
recorded flavor, then the fallback — `native` for a fresh macOS install,
`electron` for a legacy managed install that predates flavor recording
and for every Windows install without a recorded flavor (never silently
switch an existing install's backend; ADR-0040 §4 keeps Electron
canonical on Windows until the GPUI leg lands, hoxay#744). `update`
forwards its arguments to `install`, so it keeps whichever flavor is
recorded — passing a flavor flag to `update` switches backend
deliberately. Every flavor presents the same `hoxay` product; the CPUI
backend alone carries the internal `.cpui` identity, which the lifecycle
helpers treat as the same managed product. `verify` reports the recorded
flavor and checks the native bundles' `ui=` marker against it.

`verify --live` additionally checks that the app process is running, the
herdr endpoint is reachable (macOS: `~/.config/herdr/herdr.sock`; Windows:
the named-pipe endpoint `\\.\pipe\<herdr.sock path>`), and — on macOS —
that the app's own `bridge-status.json` reports a fresh successful herdr
snapshot.

## rebuildup/hoxay-plugins set (pc-setup#239)

`pluginSet.sh` / `pluginSet.ps1` install the fifteen plugins hoxay's
plugin boundary consumes, each through the official
`herdr plugin install rebuildup/hoxay-plugins/plugins/<name> --ref <sha>`
path at the full commit SHA pinned by hoxay's
`docs/migration/contracts/boundary/plugins.md` @ release-0-9-0:

| plugin | pinned commit | contract version |
| --- | --- | --- |
| `rebuildup.inbox` | `414e87dea9faa5c221fb27508e5828f086849836` | inbox v0.1.0 |
| `rebuildup.git` | `d0578307a856e53af210775f9cb95c9f593d6f87` | git-v1 @ 0.2.0 |
| `rebuildup.projects` | `2dcb2abfa57b0adcf5d1109f76087e19b3dfae07` | projects/v1 @ 0.3.0 |
| `rebuildup.checkpoints` | `ae4f214c523d05128354a8c4ba493b62cd8e843f` | checkpoints/v1 @ 0.4.0 |
| `rebuildup.automations` | `6c1cfa501323772e7c1c008c3dbcd7e364feb0b3` | automations/v1 @ 0.7.0 |
| `rebuildup.conversations` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | conversations/v1 @ 0.5.0 |
| `rebuildup.usage` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | usage/v1 @ 0.5.0 |
| `rebuildup.artifacts` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | artifacts/v1 @ 0.5.0 |
| `rebuildup.handoff` | `9427010ce823ffa57047945ba1f9f4205fe184f8` | handoff/v1 @ 9427010 |
| `rebuildup.textgen` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | textgen/v1 @ 0.5.0 |
| `rebuildup.controls` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | controls/v1 @ 0.5.0 |
| `rebuildup.secrets` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | secrets/v1 @ 0.5.0 |
| `rebuildup.machines` | `08f96a4d151f0edb72b61483376ff977177f92e8` | machines/v1 @ 0.1.0 |
| `rebuildup.sessions` | `9427010ce823ffa57047945ba1f9f4205fe184f8` | sessions v0.1.0 |
| `rebuildup.mcp` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | mcp/v1 @ 0.5.0 |

The script is idempotent: plugins already at the pinned commit are
skipped, and `--check` / `-Check` reports drift without installing.
Prerequisites are `herdr` (>= 0.9.0) and `bun` on PATH — plugin manifest
commands run `bun run`, so the runtime must resolve in the invoking
shell. On Windows, run it from an interactive shell: non-login ssh
sessions may not carry the user PATH (rebuildup/hoxay#339).

Plugin state lives under each herdr installation
(`~/.config/herdr/plugins`), shared by every session on that host, so
converging a machine covers all of its sessions. `pluginSet.sh`
defaults to the local host; `--all` additionally converges every
enabled SSH machine in `herdr machine list`, and `--machine <sel>`
targets one machine by id, label, or ssh target. Remote targets are
reached over non-interactive `ssh` (BatchMode, 10s connect bound) and
unreachable or prerequisite-missing machines are skipped with a
warning — `--check` reports them as drift. `install.sh`/`update.sh`
run `pluginSet.sh --all` after a successful install; plugin converge
failures never roll back the app install. Periodic convergence is owned
by the `hoxay-plugin-set` step of `scripts/converge.sh` (and the
local-only `pluginSet.ps1` step of `platforms/windows-11/converge.ps1`),
so machines converge even when the hoxay GUI is never updated; a host
without `herdr`/`bun` on PATH records an explicit skip.

## Integration notes

- Requires `git`, `mise` (hoxay pins bun+node via `mise.toml`), `bun`,
  `curl` (POSIX) / `Invoke-RestMethod` (Windows).
- Windows herdr connectivity goes through the named-pipe endpoint; the app
  resolves it itself, so `verify.ps1 -Live` probes the pipe directly.
- Environment overrides: `HOXAY_STATE_DIR` and `HOXAY_APPS_DIR`. The
  pre-rename `HERDR_T3_STATE_DIR` / `HERDR_T3_APPS_DIR` still work as
  fallbacks.
