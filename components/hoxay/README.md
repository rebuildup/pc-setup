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

| Action | macOS/POSIX | Windows 11 |
| --- | --- | --- |
| install | `install.sh [--flavor electron\|native] [ref]` | `install.ps1 [-Ref <ref>]` |
| update | `update.sh [ref]` | `update.ps1 [-Ref <ref>]` |
| launch | `launch.sh` | `launch.ps1` |
| verify | `verify.sh [--live]` | `verify.ps1 [-Live]` |
| rollback | `rollback.sh` | `rollback.ps1` |
| plugins | `plugin-set.sh [--check]` | `plugin-set.ps1 [-Check]` |

macOS stages the built `.app` into `~/Applications` so it behaves like a
normal app (Finder, Spotlight, Launch Services, Dock). Windows keeps the
built `win-unpacked` tree under the release dir and registers a Start Menu
shortcut (`%APPDATA%\Microsoft\Windows\Start Menu\Programs\hoxay.lnk`)
that tracks the selected executable.

The staged artifact keeps the name the build produced: `hoxay.app` /
`hoxay.exe` for v0.8.0 and later, `herdr-t3.app` / `herdr-t3.exe` for
v0.7.0 and earlier. Both may exist at the same time — on macOS the
pre-rename `.app` stays in `~/Applications` and only the selected one
stays registered with Launch Services, so `open -a` resolves to exactly
one app. `verify` reports the coexisting artifacts. The Windows Start Menu
keeps a single `hoxay.lnk` entry whose target follows the selected
release; the pre-rename `herdr-t3.lnk` is removed as component-managed
state.

`launch` is idempotent: it activates the already-running app. Builds happen
at install/update time only — never at launch. A failed install or update
leaves `current` (and the installed app / shortcut) untouched; `rollback`
flips the pointer back to the previous release dir, which is kept on disk,
and re-stages it.

### Build flavor (macOS)

`install.sh` builds one of two backends, recorded in `$STATE_DIR/flavor`:

- `electron`: `desktop:pack` bundle — the web/terminal fallback path,
  and the default for legacy installs that predate flavor recording.
- `native` (default for fresh installs, hoxay ADR-0040): `native:pack`
  bundle — the GPUI shell (`herdr-ui`) staged as `hoxay.app` by hoxay's
  `scripts/build-native.ts`. Requires the Rust toolchain the repo
  `mise.toml` pins (rebuildup/hoxay#734); ad-hoc signed, local
  distribution only.

Selection order: `--flavor`/`--native`/`--electron` flag, `HOXAY_FLAVOR`
env, the recorded flavor, then the fallback — `native` when no managed
install exists yet, `electron` when a `current` pointer predates flavor
recording (never silently switch an existing install's backend). `update.sh` forwards its
arguments to `install.sh`, so it keeps whichever flavor is recorded —
passing `--flavor`/`--native`/`--electron` to `update.sh` switches
backend deliberately. Both flavors produce the same bundle id
(`com.github.rebuildup.herdr-t3`), so a flavor switch upgrades the same
app identity in place; `verify` reports the recorded flavor and warns
when the release checkout only carries the other flavor's build output.
Windows stays Electron-only until GPUI packaging exists there.

`verify --live` additionally checks that the app process is running, the
herdr endpoint is reachable (macOS: `~/.config/herdr/herdr.sock`; Windows:
the named-pipe endpoint `\\.\pipe\<herdr.sock path>`), and — on macOS —
that the app's own `bridge-status.json` reports a fresh successful herdr
snapshot.

## rebuildup/hoxay-plugins set (pc-setup#239)

`plugin-set.sh` / `plugin-set.ps1` install the fifteen plugins hoxay's
plugin boundary consumes, each through the official
`herdr plugin install rebuildup/hoxay-plugins/plugins/<name> --ref <sha>`
path at the full commit SHA pinned by hoxay's
`docs/migration/contracts/plugins-boundary.md` @ release-0-6-0 —
plus `handoff` and `sessions` at the release-0-13-0 head pinned by
hoxay's `plugin-handoff.md` / `plugin-session.md` contracts:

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
| `rebuildup.handoff` | `9427010ce823ffa57047945ba1f9f4205fe184f8` | handoff/v1 @ 0.7.0 (release-0-13-0) |
| `rebuildup.textgen` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | textgen/v1 @ 0.5.0 |
| `rebuildup.controls` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | controls/v1 @ 0.5.0 |
| `rebuildup.secrets` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | secrets/v1 @ 0.5.0 |
| `rebuildup.machines` | `08f96a4d151f0edb72b61483376ff977177f92e8` | machines/v1 @ 0.1.0 |
| `rebuildup.mcp` | `d23205af0cd2ff7dba25f72e1f3b872762a108ee` | mcp/v1 @ 0.5.0 |
| `rebuildup.sessions` | `9427010ce823ffa57047945ba1f9f4205fe184f8` | session/v1 @ 0.1.0 (release-0-13-0) |

The script is idempotent: plugins already at the pinned commit are
skipped, and `--check` / `-Check` reports drift without installing.
Prerequisites are `herdr` (>= 0.9.0) and `bun` on PATH — plugin manifest
commands run `bun run`, so the runtime must resolve in the invoking
shell. On Windows, run it from an interactive shell: non-login ssh
sessions may not carry the user PATH (rebuildup/hoxay#339).

### Plugin lifecycle notes (pc-setup#239 / #367)

- **Update**: bump the SHA in `plugin-set.sh` / `plugin-set.ps1` and
  re-run. `herdr plugin install --ref` replaces the checkout at the same
  `plugin_root`; plugin config and state live under herdr's own plugin
  directories (`~/.config/herdr/plugins/…`, `%APPDATA%\herdr\plugins\…`)
  and are preserved across reinstalls.
- **Disable**: `herdr plugin disable <id>` keeps state; `herdr plugin
  uninstall <id>` removes the installation but leaves config/state
  directories behind — delete them manually only if the data itself
  should go.
- **Logical sessions** (`rebuildup.sessions`): session state is a
  single JSON store under the plugin state dir plus an unbounded
  `archive.d/` spill tier — reinstalling or updating the plugin never
  drops `ses_` ids (hoxay-plugins#503). The Agent Router resolves the
  CLI via `herdr plugin list --json` `plugin_root` automatically; no
  PATH entry or env var is needed (dotfiles#293).

## Integration notes

- Requires `git`, `mise` (hoxay pins bun+node via `mise.toml`), `bun`,
  `curl` (POSIX) / `Invoke-RestMethod` (Windows).
- Windows herdr connectivity goes through the named-pipe endpoint; the app
  resolves it itself, so `verify.ps1 -Live` probes the pipe directly.
- Environment overrides: `HOXAY_STATE_DIR` and `HOXAY_APPS_DIR`. The
  pre-rename `HERDR_T3_STATE_DIR` / `HERDR_T3_APPS_DIR` still work as
  fallbacks.
