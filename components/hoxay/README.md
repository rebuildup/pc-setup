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
| install | `install.sh [ref]` | `install.ps1 [-Ref <ref>]` |
| update | `update.sh [ref]` | `update.ps1 [-Ref <ref>]` |
| launch | `launch.sh` | `launch.ps1` |
| verify | `verify.sh [--live]` | `verify.ps1 [-Live]` |
| rollback | `rollback.sh` | `rollback.ps1` |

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

`verify --live` additionally checks that the app process is running, the
herdr endpoint is reachable (macOS: `~/.config/herdr/herdr.sock`; Windows:
the named-pipe endpoint `\\.\pipe\<herdr.sock path>`), and — on macOS —
that the app's own `bridge-status.json` reports a fresh successful herdr
snapshot.

## Integration notes

- Requires `git`, `mise` (hoxay pins bun+node via `mise.toml`), `bun`,
  `curl` (POSIX) / `Invoke-RestMethod` (Windows).
- Windows herdr connectivity goes through the named-pipe endpoint; the app
  handles that transparently once herdr-t3#6 lands — until then
  `verify.ps1 -Live` on Windows may report `herdr.reachable=false`.
- Environment overrides: `HOXAY_STATE_DIR` and `HOXAY_APPS_DIR`. The
  pre-rename `HERDR_T3_STATE_DIR` / `HERDR_T3_APPS_DIR` still work as
  fallbacks.
