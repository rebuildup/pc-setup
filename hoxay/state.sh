#!/usr/bin/env bash
# Shared helpers for the hoxay stable component (macOS).
#
# Sourced by install.sh / update.sh / verify.sh / launch.sh / rollback.sh.
# The component manages exactly one product at a time; the managed artifact
# keeps the name the build produced (hoxay.app for v0.8.0 and later,
# herdr-t3.app for v0.7.0 and earlier), so a pre-rename and a post-rename
# build can be re-staged into ~/Applications while the `current_app`
# pointer selects the active one. Exactly one managed bundle may stay
# reachable through Launch Services / Spotlight — the staged app; every
# other managed bundle is archived or unregistered (rebuildup/pc-setup#479).

# Upgrade identity. The bundle id is not the product name: it stays with the
# value the herdr-t3 era used so existing installs upgrade in place
# (hoxay ADR-0038, rebuildup/hoxay docs/adr/ADR-0038.md). The CPUI backend
# ships the same product under a distinct internal bundle id (hoxay#1007);
# both ids name the one managed hoxay product — the product name stays
# hoxay and the user never launches a separate hoxay-cpui app
# (rebuildup/hoxay#1117 product-name decision, rebuildup/pc-setup#394).
BUNDLE_ID="com.github.rebuildup.herdr-t3"
CPUI_BUNDLE_ID="com.github.rebuildup.herdr-t3.cpui"

bundle_id_for_flavor() { # $1 = flavor
  if [[ "$1" == "cpui" ]]; then
    printf '%s' "$CPUI_BUNDLE_ID"
  else
    printf '%s' "$BUNDLE_ID"
  fi
}

is_managed_bundle_id() { # $1 = bundle id
  [[ "$1" == "$BUNDLE_ID" || "$1" == "$CPUI_BUNDLE_ID" ]]
}

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

log() { printf '[hoxay] %s\n' "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# --- Toolchain self-resolution (rebuildup/pc-setup#565) -----------------
#
# Lifecycle scripts also run from non-interactive contexts — the CPUI
# app's in-app "Prepare update" button, launchd, ssh — whose PATH
# carries none of the user's shell setup: no `mise` binary and no
# `~/.local/share/mise/shims`, so `bun`/`cargo`/`zig` inside a fresh
# release checkout cannot resolve. The checkout's own mise.toml is
# additionally *untrusted* on first sight, which makes `mise install`
# and `mise env` refuse it outright.
#
# `mise_bin` locates the binary without a login shell;
# `hoxay_mise_toolchain` trusts the checkout and exports its tool
# environment (`mise env`) into the calling shell. Machines without
# mise keep the inherited PATH and the previous behavior.

# Print the mise binary path; fails when mise is not installed.
mise_bin() {
  if command -v mise >/dev/null 2>&1; then
    command -v mise
    return 0
  fi
  local candidate
  for candidate in \
    "$HOME/.local/bin/mise" \
    "/opt/homebrew/bin/mise" \
    "/usr/local/bin/mise"; do
    if [[ -x "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# Trust $1's mise config and export the tool environment `mise env`
# resolves for it (tool bin dirs on PATH, CARGO_HOME/RUSTUP_* etc.).
# $2 may carry an already-resolved mise path; empty re-resolves.
# No-op when mise is absent. Callers run this inside the build
# subshell after `cd`-ing into the checkout.
hoxay_mise_toolchain() { # $1 = checkout dir, $2 = mise binary (optional)
  local dir="$1" mise="${2:-}"
  if [[ -z "$mise" ]]; then
    mise="$(mise_bin)" || return 0
  fi
  "$mise" trust "$dir" >/dev/null 2>&1 || log "warn: mise trust failed for $dir"
  eval "$("$mise" env -s bash 2>/dev/null)" || log "warn: failed to apply mise env for $dir"
}

# Directory holding this component (hoxay/), for runtime helpers invoked
# from shared functions below.
HOXAY_COMPONENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The managed state dir was renamed together with the product (pc-setup
# ADR-0030). An explicit override always wins; the legacy variable stays
# readable so an existing machine keeps working without editing its shell.
state_dir() {
  if [[ -n "${HOXAY_STATE_DIR:-}" ]]; then
    printf '%s' "$HOXAY_STATE_DIR"
  else
    printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/hoxay"
  fi
}

legacy_state_dir() {
  printf '%s' "${HERDR_T3_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/herdr-t3}"
}

apps_dir() {
  if [[ -n "${HOXAY_APPS_DIR:-}" ]]; then
    printf '%s' "$HOXAY_APPS_DIR"
  elif [[ -n "${HERDR_T3_APPS_DIR:-}" ]]; then
    printf '%s' "$HERDR_T3_APPS_DIR"
  else
    printf '%s' "$HOME/Applications"
  fi
}

# Isolated managed install: an explicit state/apps-dir override means this
# install is not the user's canonical managed app — verification fixtures
# and agent-driven tests point the lifecycle at scratch dirs. Lifecycle
# runs must then leave global state alone: no Launch Services reconcile
# across every managed bundle record (it would unregister the user's real
# app), no plugin-fleet converge (plugin state is shared per herdr
# installation and `--all` also reaches remote machines), no bundle-id
# quit (a same-id user app would match), and relaunch must carry the
# isolation env or the new process escapes onto the default state dir and
# the user's herdr session (rebuildup/hoxay#1617, rebuildup/pc-setup#568).
isolated_install() {
  [[ -n "${HOXAY_STATE_DIR:-}" || -n "${HOXAY_APPS_DIR:-}" || -n "${HERDR_T3_APPS_DIR:-}" ]]
}

# One-time rename of the managed state dir. The release clones and the
# current/previous pointers move with it, so rolling back to a pre-rename
# release still works without a rebuild.
migrate_legacy_state_dir() {
  if [[ -n "${HOXAY_STATE_DIR:-}" ]]; then
    return 0
  fi
  local legacy current
  legacy="$(legacy_state_dir)"
  current="$(state_dir)"
  if [[ "$legacy" == "$current" ]]; then
    return 0
  fi
  if [[ -e "$current" ]]; then
    return 0
  fi
  if [[ ! -e "$legacy" ]]; then
    return 0
  fi
  mv "$legacy" "$current" || die "cannot move legacy state dir $legacy -> $current"
  # `current_app` holds an absolute path into the moved directory — rewrite
  # it, or the pointer keeps addressing the old location.
  local app_file="$current/current_app"
  if [[ -f "$app_file" ]]; then
    local app
    app="$(cat "$app_file")"
    if [[ "$app" == "$legacy"* ]]; then
      printf '%s\n' "$current${app#"$legacy"}" > "$app_file"
    fi
  fi
  log "state dir renamed: $legacy -> $current"
}

# PlistBuddy lives at a fixed macOS path; tests on non-macOS hosts inject a
# stub through PLISTBUDDY.
plistbuddy() {
  "${PLISTBUDDY:-/usr/libexec/PlistBuddy}" "$@"
}

# Print the CFBundleIdentifier of an app bundle (empty when unreadable).
bundle_id_of() { # $1 = .app path
  local out
  if out="$(plistbuddy -c "Print CFBundleIdentifier" "$1/Contents/Info.plist" 2>/dev/null)"; then
    printf '%s\n' "$out"
  fi
}

# Print the CFBundleExecutable of an app bundle (empty when unreadable).
bundle_executable_of() { # $1 = .app path
  local out
  if out="$(plistbuddy -c "Print CFBundleExecutable" "$1/Contents/Info.plist" 2>/dev/null)"; then
    printf '%s\n' "$out"
  fi
}

# Print the path of the app's executable inside the bundle (empty when the
# bundle carries no readable executable declaration).
app_executable_path() { # $1 = .app path
  local exe
  exe="$(bundle_executable_of "$1")"
  if [[ -z "$exe" ]]; then
    return 0
  fi
  printf '%s/Contents/MacOS/%s' "$1" "$exe"
}

# Product flavor: `electron` (default, web fallback), `native` (the GPUI
# shell bundled by hoxay's scripts/build-native.ts) or `cpui` (the CPUI
# backend, hoxay#1007 — staged as the same hoxay.app product,
# hoxay#1117). The flavor is recorded
# in $STATE_DIR/flavor at install time so update/verify follow the installed
# backend instead of silently switching. Every flavor stages the same
# hoxay.app product — they are backends of one app identity, not separate
# products.
current_flavor() { # $1 = state dir
  local f="$1/flavor"
  if [[ -f "$f" ]]; then
    cat "$f"
  else
    printf 'electron'
  fi
}

# Print the built app of a release checkout (empty when the release has no
# build output). electron-builder writes `release/<platform>/<product>.app`;
# the native bundles land in `native-dist/hoxay.app` (GPUI) and
# `native-dist/hoxay-cpui.app` (CPUI backend, hoxay#1007). hoxay#1145 /
# pc-setup#493 renamed the output roots to `release.noindex` /
# `native-dist.noindex` so the Spotlight index never lists build
# artifacts; both spellings are accepted so checkouts on either side of
# that change still resolve. An optional flavor argument restricts the
# lookup so a checkout carrying both outputs cannot pick the wrong
# artifact. The lookup is deterministic: a checkout can hold electron,
# GPUI and CPUI outputs at once, and `find|head -1` would resolve them
# in readdir order (rebuildup/pc-setup#394, hoxay#1085).
electron_app_of() { # $1 = release checkout dir
  local app arch_dir="" outdir
  case "$(uname -m)" in
    arm64) arch_dir="mac-arm64" ;;
    x86_64) arch_dir="mac" ;;
  esac
  for outdir in "$1/release.noindex" "$1/release"; do
    # electron-builder can leave both mac/ and mac-arm64/ outputs; prefer
    # the directory matching this machine's arch, then a stable sorted
    # order.
    if [[ -n "$arch_dir" && -d "$outdir/$arch_dir" ]]; then
      for app in "$outdir/$arch_dir"/*.app; do
        if [[ -d "$app" ]]; then
          printf '%s' "$app"
          return 0
        fi
      done
    fi
    app="$(find "$outdir" -maxdepth 2 -name '*.app' -type d 2>/dev/null | sort | head -1)"
    if [[ -n "$app" ]]; then
      printf '%s' "$app"
      return 0
    fi
  done
}

built_app_of() { # $1 = release checkout dir, $2 = flavor (optional)
  local app="" distdir
  case "${2:-}" in
    electron)
      app="$(electron_app_of "$1")" ;;
    native|cpui)
      for distdir in "$1/native-dist.noindex" "$1/native-dist"; do
        if [[ "${2:-}" == "cpui" ]]; then
          app="$distdir/hoxay-cpui.app"
        else
          app="$distdir/hoxay.app"
        fi
        [[ -d "$app" ]] && break
        app=""
      done ;;
    *)
      app="$(electron_app_of "$1")"
      if [[ -z "$app" ]]; then
        for distdir in "$1/native-dist.noindex" "$1/native-dist"; do
          app="$distdir/hoxay.app"
          [[ -d "$app" ]] && break
          app=""
        done
      fi ;;
  esac
  printf '%s' "$app"
}

# Print every app in the apps dir that carries a managed bundle id —
# either backend's staged hoxay.app is the same product.
apps_with_bundle_id() { # $1 = apps dir
  local app id
  for app in "$1"/*.app; do
    if [[ ! -d "$app" ]]; then
      continue
    fi
    id="$(bundle_id_of "$app")"
    if is_managed_bundle_id "$id"; then
      printf '%s\n' "$app"
    fi
  done
}

# True when both arguments name the same bundle path. Launch Services
# records carry real paths, so a symlinked apps dir still compares equal.
same_app_path() { # $1 = path a, $2 = path b
  [[ "$1" == "$2" ]] && return 0
  if [[ -d "$1" && -d "$2" ]]; then
    [[ "$(cd "$1" && pwd -P)" == "$(cd "$2" && pwd -P)" ]]
  else
    return 1
  fi
}

# Print "path<TAB>bundle-id" for every Launch Services record carrying a
# managed bundle id. The record survives its file: stale registrations
# for deleted worktrees and /tmp verification dirs are listed too, which
# is exactly what the single-candidate contract has to clean up
# (rebuildup/pc-setup#479). Empty output when lsregister is unavailable.
lsregister_managed_apps() {
  [[ -x "$LSREGISTER" ]] || return 0
  "$LSREGISTER" -dump 2>/dev/null | awk '
    /^identifier:/ { id=$0; sub(/^identifier:[ \t]+/, "", id); sub(/ \(0x[0-9a-f]+\)$/, "", id); next }
    /^path:/        { p=$0;  sub(/^path:[ \t]+/, "", p);  sub(/ \(0x[0-9a-f]+\)$/, "", p); next }
    /^-{5,}[ \t]*$/ {
      if (p != "" && id ~ /^com\.github\.rebuildup\.herdr-t3(\.cpui)?$/) print p "\t" id
      p=""; id=""
    }
    END { if (p != "" && id ~ /^com\.github\.rebuildup\.herdr-t3(\.cpui)?$/) print p "\t" id }
  ' | sort -u
}

# Print every .app path the Spotlight index knows under a managed bundle
# id. Reads the index, so it lags registration and can be empty on hosts
# whose index is disabled (rebuildup/pc-setup#245) — callers must treat
# an empty result as UNVERIFIED, not as proof of uniqueness.
spotlight_managed_apps() {
  command -v mdfind >/dev/null 2>&1 || return 0
  {
    mdfind "kMDItemCFBundleIdentifier == '$BUNDLE_ID'" 2>/dev/null
    mdfind "kMDItemCFBundleIdentifier == '$CPUI_BUNDLE_ID'" 2>/dev/null
  } | sort -u
}

# True when an ancestor of $1 keeps it out of the Spotlight index, so the
# index must not list it. Walks to the filesystem root: build outputs can
# live anywhere (dev worktrees, /tmp, caches). `.metadata_never_index` is
# honored for older macOS; on current releases the index ignores that
# marker, so `*.noindex` directory suffixes and dot-directories are the
# reliable exclusions (rebuildup/pc-setup#479, #493; hoxay#1145).
spotlight_excluded() { # $1 = .app path
  local dir base
  dir="$(dirname "$1")"
  while :; do
    base="${dir##*/}"
    [[ -e "$dir/.metadata_never_index" ]] && return 0
    [[ "$base" == *.noindex || "$base" == .* && "$base" != "." && "$base" != ".." ]] && return 0
    [[ "$dir" == "/" ]] && break
    dir="$(dirname "$dir")"
  done
  return 1
}

# A .metadata_never_index marker at the state dir root excludes the
# whole managed subtree — release checkouts with their build outputs,
# logs and the apps archive — from the Spotlight index on macOS
# versions that still honor the marker (rebuildup/pc-setup#479). On
# current macOS the marker is ignored, so artifact containers that hold
# .app bundles use the *.noindex suffix instead (rebuildup/pc-setup#493).
# The apps dir itself must stay indexed: the staged canonical app is
# the one allowed launch candidate.
ensure_never_index() { # $1 = directory
  [[ -d "$1" ]] || return 0
  [[ -e "$1/.metadata_never_index" ]] || touch "$1/.metadata_never_index"
}

# Launch candidate contract (rebuildup/pc-setup#479): exactly one app
# carrying a managed bundle id stays reachable through Launch Services
# and the Spotlight index — the staged app passed as $1. Everything else
# is a build, rollback or test artifact and is moved out of discovery:
#   * non-canonical apps in the apps dir are archived under
#     $STATE_DIR/apps-archive.noindex (kept on disk for recovery;
#     rollback re-stages from the release checkout, never from the
#     archive). The .noindex suffix keeps the archive out of the
#     Spotlight index on current macOS, where the state dir's
#     .metadata_never_index marker is ignored (rebuildup/pc-setup#493),
#   * every other Launch Services record with a managed id is
#     unregistered — this covers stale records whose files are already
#     deleted (old worktrees, /tmp verification dirs) and in-checkout
#     build outputs that were launched directly.
# Re-registration cannot recur through this component: install, update
# and rollback only ever stage into the apps dir and only ever open the
# staged copy, and the artifact containers stay out of the Spotlight
# index.
register_active_app() { # $1 = active .app path
  local other archive legacy_archive dest n rec
  archive="$(state_dir)/apps-archive.noindex"
  legacy_archive="$(state_dir)/apps-archive"
  if [[ -d "$legacy_archive" ]]; then
    if [[ ! -e "$archive" ]]; then
      mv "$legacy_archive" "$archive" \
        || log "warn: could not rename legacy apps archive $legacy_archive"
    else
      local child
      for child in "$legacy_archive"/* "$legacy_archive"/.[!.]*; do
        [[ -e "$child" ]] || continue
        mv "$child" "$archive/" 2>/dev/null \
          || log "warn: could not merge legacy archive entry: $child"
      done
      rmdir "$legacy_archive" 2>/dev/null \
        || log "warn: could not remove legacy archive dir: $legacy_archive"
    fi
  fi

  for other in "$APPS_DIR"/*.app; do
    if [[ ! -d "$other" ]]; then
      continue
    fi
    if [[ "$other" == "$1" ]]; then
      continue
    fi
    if ! is_managed_bundle_id "$(bundle_id_of "$other")"; then
      continue
    fi
    if [[ -x "$LSREGISTER" ]]; then
      "$LSREGISTER" -u "$other" >/dev/null 2>&1 \
        || log "warn: lsregister unregister failed for $other"
    fi
    mkdir -p "$archive"
    dest="$archive/$(basename "$other")"
    n=2
    while [[ -e "$dest" ]]; do
      dest="$archive/$(basename "${other%.app}")-$n.app"
      n=$((n + 1))
    done
    if mv "$other" "$dest"; then
      log "archived non-canonical app: $other -> $dest"
    else
      log "warn: could not archive non-canonical app: $other"
    fi
  done

  # The Launch Services reconcile below is global: it scans every record
  # carrying a managed bundle id and unregisters all but the staged app.
  # On an isolated install that would strip the user's canonical app (and
  # every other managed record) out of Launch Services, so the reconcile
  # — including the `-f` re-register — only runs for the canonical
  # install. `open <path>` does not need the registration.
  if ! isolated_install; then
    while IFS=$'\t' read -r rec _; do
      [[ -n "$rec" ]] || continue
      same_app_path "$rec" "$1" && continue
      if [[ -x "$LSREGISTER" ]]; then
        "$LSREGISTER" -u "$rec" >/dev/null 2>&1 \
          || log "warn: lsregister unregister failed for $rec"
      fi
      log "unregistered non-canonical launch candidate: $rec"
    done < <(lsregister_managed_apps)

    if [[ -x "$LSREGISTER" ]]; then
      "$LSREGISTER" -f "$1" >/dev/null 2>&1 \
        || log "warn: lsregister register failed for $1"
    fi
  fi
}

# Quit a running app before its bundle is replaced. The app owns no herdr
# session, pane or agent: those keep running inside herdr.
quit_running_app() { # $1 = .app path
  local exe_path
  exe_path="$(app_executable_path "$1")"
  if [[ -z "$exe_path" ]]; then
    return 0
  fi
  # managed_exe_pids is the only pid set allowed here: it verifies exact
  # argv[0] identity before a pid can ever be signalled, and it includes
  # the ancestor instance pgrep cannot see
  # (rebuildup/pc-setup#570 audit). Its nonzero status means enumeration
  # itself failed — that is an error, never "not running"
  # (rebuildup/pc-setup#582 audit).
  local exe_pids
  exe_pids="$(managed_exe_pids "$exe_path")" \
    || die "cannot enumerate hoxay processes for $exe_path"
  if [[ -z "$exe_pids" ]]; then
    return 0
  fi
  log "quitting running $(basename "$1") before replacing it"
  # Graceful quit goes through Launch Services by bundle id — but only
  # for the canonical install. An isolated app shares its managed bundle
  # id with the user's real app, so a bundle-id tell could quit the wrong
  # process; the path-scoped signal below is the isolated mechanism.
  # Non-isolated runs target the app's own bundle id (the hardcoded
  # electron id never matched a cpui install, leaving every cpui update
  # to the SIGTERM fallback).
  if ! isolated_install; then
    local bid
    bid="$(bundle_id_of "$1")"
    if [[ -n "$bid" ]]; then
      if ! osascript -e "tell application id \"$bid\" to quit" >/dev/null 2>&1; then
        log "debug: graceful quit request failed for $bid; SIGTERM fallback follows"
      fi
    fi
  fi
  local _
  for _ in $(seq 1 25); do
    exe_pids="$(managed_exe_pids "$exe_path")" \
      || die "cannot enumerate hoxay processes for $exe_path"
    if [[ -z "$exe_pids" ]]; then
      return 0
    fi
    sleep 0.2
  done
  # Graceful quit failed; SIGTERM is safe for the same reason. Each pid
  # is re-verified against the exact executable identity immediately
  # before the signal — pgrep/pkill pattern matches alone are not proof
  # of ownership.
  local pid
  exe_pids="$(managed_exe_pids "$exe_path")" \
    || die "cannot enumerate hoxay processes for $exe_path"
  # shellcheck disable=SC2086 # pid list is intentionally word-split
  for pid in $exe_pids; do
    if pid_runs_exe "$pid" "$exe_path"; then
      kill "$pid" 2>/dev/null || log "warn: failed to signal hoxay pid $pid"
    fi
  done
  for _ in $(seq 1 25); do
    exe_pids="$(managed_exe_pids "$exe_path")" \
      || die "cannot enumerate hoxay processes for $exe_path"
    if [[ -z "$exe_pids" ]]; then
      return 0
    fi
    sleep 0.2
  done
  die "$(basename "$1") is still running; quit it and retry"
}

# Quit every installed app that carries the managed bundle id, so switching
# between a pre-rename and a post-rename build never leaves two instances
# of the same app running.
quit_running_apps() {
  local app
  while IFS= read -r app; do
    if [[ -n "$app" ]]; then
      quit_running_app "$app"
    fi
  done <<EOF
$(apps_with_bundle_id "$APPS_DIR")
EOF
}

# --- Staged, user-applied updates (rebuildup/hoxay#1606) ---------------
#
# The user's everyday install stays independent of development and
# automation: a lifecycle run may clone, build and stage a new release,
# but it may never quit, overwrite or relaunch the running app unless the
# user explicitly chose "update & restart". Consent arrives as `--apply`
# on update.sh (the staged-update verb) or `--allow-restart` /
# HOXAY_ALLOW_RESTART=1 on the direct install.sh/rollback.sh entry
# points. Agents and dev scripts must not pass either on the user's
# behalf.

restart_consent_granted() { # $1 = script-local allow_restart flag ("1"/"")
  [[ "$1" == "1" || "${HOXAY_ALLOW_RESTART:-}" == "1" ]]
}

# True when pid $1's argv[0] is exactly the executable path $2 (or that
# path plus arguments). `pgrep -f`/`pkill -f` treat the pattern as a
# regex over the whole argument list, so a process that merely mentions
# the exe path (an editor, a log tail, a shell quoting it) would match
# and could be signalled — ownership must be confirmed on the executable
# identity immediately before any signal is sent
# (rebuildup/pc-setup#570 audit).
pid_runs_exe() { # $1 = pid, $2 = executable path
  local cmdline
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  cmdline="$(ps -o command= -p "$1" 2>/dev/null | head -n1)"
  [[ -n "$cmdline" ]] || return 1
  [[ "$cmdline" == "$2" || "$cmdline" == "$2 "* ]]
}

# Print every pid actually executing the managed exe path $1 — pgrep
# candidates verified by exact argv[0] identity, plus the ancestor walk
# (pgrep cannot see ancestors). This is the only pid set lifecycle code
# may signal or count as "the app is running".
managed_exe_pids() { # $1 = executable path
  local pid anc pgrep_out pgrep_rc
  # Enumeration infrastructure failure is NOT "no processes": return
  # nonzero so callers fail closed instead of reading empty output as
  # not-running (rebuildup/pc-setup#582 audit). pgrep rc 1 means
  # legitimately no matches; rc > 1 is a real failure, as is a missing
  # pgrep/ps binary.
  if ! command -v pgrep >/dev/null 2>&1 || ! command -v ps >/dev/null 2>&1; then
    printf 'error: process enumeration tools (pgrep/ps) unavailable\n' >&2
    return 1
  fi
  if pgrep_out="$(pgrep -f "$1" 2>/dev/null)"; then
    pgrep_rc=0
  else
    pgrep_rc=$?
  fi
  if [[ "$pgrep_rc" -gt 1 ]]; then
    printf 'error: pgrep failed (rc=%s) enumerating %s\n' "$pgrep_rc" "$1" >&2
    return 1
  fi
  # shellcheck disable=SC2086 # pid list is intentionally word-split
  for pid in $pgrep_out; do
    if pid_runs_exe "$pid" "$1"; then
      printf '%s\n' "$pid"
    fi
  done
  # ancestor_pid_of_exe returns 1 both for "no ancestor" and for a
  # per-pid ps failure (the pid exited mid-walk) — both legitimately
  # mean "no verified ancestor", and tool availability was checked
  # above, so empty output here is not an infrastructure failure.
  anc="$(ancestor_pid_of_exe "$1")" || anc=""
  [[ -n "$anc" ]] && printf '%s\n' "$anc"
  return 0
}

# Print the pid of the nearest ancestor process whose command path
# equals $1, or nothing. `update.sh --apply` always runs as a descendant
# of the app it is asked to replace, and macOS pgrep/pkill cannot see
# the caller's own ancestor chain — so the running app is invisible to
# every pgrep-based probe and a GUI "Update & restart" would report
# success without ever quitting or relaunching it
# (rebuildup/pc-setup#570 audit). `ps` does see ancestors, so the parent
# chain is walked explicitly.
ancestor_pid_of_exe() { # $1 = executable path
  local pid="$PPID" ppid cmdline
  while [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 1 ]]; do
    # `command` carries argv[0] whole (`comm` truncates to ~16 chars);
    # match it as a prefix so appended arguments still compare equal.
    cmdline="$(ps -o command= -p "$pid" 2>/dev/null | head -n1)"
    if [[ "$cmdline" == "$1" || "$cmdline" == "$1 "* ]]; then
      printf '%s\n' "$pid"
      return 0
    fi
    ppid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')"
    [[ "$ppid" =~ ^[0-9]+$ && "$ppid" -gt 0 && "$ppid" != "$pid" ]] || break
    pid="$ppid"
  done
  return 1
}

# Print every managed app in the apps dir whose executable is currently
# running (one path per line). $APPS_DIR must be set by the caller, same
# contract as quit_running_apps.
running_managed_apps() {
  local app exe
  while IFS= read -r app; do
    [[ -n "$app" ]] || continue
    exe="$(app_executable_path "$app")"
    [[ -n "$exe" ]] || continue
    local exe_pids
    exe_pids="$(managed_exe_pids "$exe")" \
      || die "cannot enumerate hoxay processes for $exe"
    if [[ -n "$exe_pids" ]]; then
      printf '%s\n' "$app"
    fi
  done <<EOF
$(apps_with_bundle_id "$APPS_DIR")
EOF
}

# Print the commit the installed managed app reports (`<exe> --version`
# JSON `commit` field — the cpui binary does; other backends print
# nothing and the caller decides whether that is acceptable). Probing
# the exe path of the installed app ties the identity to the managed
# install, not to whatever binary happens to be on PATH
# (rebuildup/pc-setup#570 audit). $1 = state dir.
#
# Honest limit: `--version` is executed on the on-disk binary, so it is
# a launch-adapter substitute for the running process's own identity —
# it proves the installed artifact reports the expected commit while a
# verified-live pid exists on that exe path, not that a specific pid's
# in-memory build matches (rebuildup/pc-setup#570 re-audit). Prints
# nothing when no process is actually running the exe, so a dead
# relaunch cannot pass vacuously.
managed_running_commit() {
  local app exe out
  app="$(head -n1 "$1/current_app" 2>/dev/null)" || app=""
  [[ -n "$app" && -d "$app" ]] || return 0
  exe="$(app_executable_path "$app")"
  [[ -n "$exe" && -x "$exe" ]] || return 0
  local exe_pids
  exe_pids="$(managed_exe_pids "$exe")" || return 1
  [[ -n "$exe_pids" ]] || return 0
  out="$("$exe" --version 2>/dev/null | head -c 4096)" || out=""
  printf '%s' "$out" | sed -n 's/.*"commit"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1
}

# Die when a managed app is running and no restart consent was given.
# $1 = the caller's allow_restart flag.
require_restart_consent() { # $1 = allow_restart flag
  local running
  running="$(running_managed_apps)"
  [[ -n "$running" ]] || return 0
  restart_consent_granted "$1" && return 0
  printf '%s\n' "$running" >&2
  die "hoxay is running; refusing to quit or replace it without consent. Stage the update with 'update.sh' and apply it with 'update.sh --apply', or re-run with --allow-restart to consent explicitly."
}

# Activate an already-built release: quit the running managed app (the
# caller must have established restart consent first), stage the built
# .app into the apps dir, flip the current/previous pointers, prune stale
# releases and converge the pinned plugin set. Shared by install.sh and
# `update.sh --apply` so both take the exact same swap path. Uses the
# caller's STATE_DIR/APPS_DIR/CURRENT_FILE/APP_FILE/INSTALLED_FILE globals.
activate_hoxay_release() { # $1 = release name, $2 = release checkout, $3 = flavor, $4 = commit
  local name="$1" target="$2" flavor="$3" commit="$4"
  local built expected_bid dst prev_current plugin_set
  built="$(built_app_of "$target" "$flavor")"
  [[ -n "$built" ]] || die "no $flavor .app built under $target"
  expected_bid="$(bundle_id_for_flavor "$flavor")"
  [[ "$(bundle_id_of "$built")" == "$expected_bid" ]] \
    || die "built app has unexpected bundle id: $(bundle_id_of "$built")"

  dst="$APPS_DIR/$(staged_app_name "$built")"
  quit_running_apps
  # Fail closed before replacing anything: every managed exe path must be
  # confirmed stopped. quit_running_app already dies per-app, but a
  # process that re-spawned or was missed by the per-app pgrep must not
  # reach the swap — the relaunch would then activate the stale instance
  # and the user would silently stay on the old version
  # (rebuildup/pc-setup#570 audit).
  if [[ -n "$(running_managed_apps)" ]]; then
    die "a managed hoxay process is still running after quit; refusing to replace the install"
  fi
  stage_app "$built" "$dst"
  register_active_app "$dst"
  # The in-checkout build output is an artifact, never a launch candidate:
  # keep it unregistered even if a previous flow opened it directly.
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -u "$built" >/dev/null 2>&1 \
      || log "warn: lsregister unregister failed for $built"
  fi

  prev_current=""
  [[ -f "$CURRENT_FILE" ]] && prev_current="$(cat "$CURRENT_FILE")"
  # These writes run inside update.sh's failure-marker subshell where
  # `set -e` is suspended — every one is explicitly fail-closed so a
  # partial pointer write can never be reported as a successful apply
  # (rebuildup/pc-setup#570 re-audit).
  printf '%s\n' "$name" > "$CURRENT_FILE" \
    || die "failed to write $CURRENT_FILE"
  # shellcheck disable=SC2153 # APP_FILE/CURRENT_FILE/INSTALLED_FILE are caller-set globals
  printf '%s\n' "$dst" > "$APP_FILE" \
    || die "failed to write $APP_FILE"
  printf '%s\n%s\n' "$name" "$commit" > "$INSTALLED_FILE" \
    || die "failed to write $INSTALLED_FILE"
  printf '%s\n' "$flavor" > "$STATE_DIR/flavor" \
    || die "failed to write $STATE_DIR/flavor"
  # A direct install supersedes any staged update.
  rm -f "$STATE_DIR/pending" \
    || die "failed to clear $STATE_DIR/pending"
  log "installed $name ($commit, $flavor) -> $dst"

  # Record the superseded release for rollback and prune stale generations.
  # `previous` is written before pruning so the superseded release is never
  # deleted first (rebuildup/pc-setup#477).
  if [[ -n "$prev_current" && "$prev_current" != "$name" ]]; then
    printf '%s\n' "$prev_current" > "$STATE_DIR/previous" \
      || die "failed to write $STATE_DIR/previous"
  fi
  prune_hoxay_releases "$STATE_DIR"

  # Converge the pinned hoxay-plugins set on this host and every enabled
  # SSH machine in the local herdr registry (pc-setup#511). Plugin state
  # is per herdr installation, so this covers all sessions on each
  # target. Converge is best-effort: a plugin or remote failure must not
  # roll back a successful app install — rerun runtime/pluginSet.sh
  # --all (or --check) to inspect. An isolated install skips the converge
  # entirely: plugin state is shared with the user's herdr installation
  # and `--all` would reach every registered remote machine — neither is
  # the fixture's to mutate (rebuildup/pc-setup#568).
  plugin_set="$HOXAY_COMPONENT_DIR/runtime/pluginSet.sh"
  if isolated_install; then
    log "isolated install: skipping plugin converge"
  elif [[ -x "$plugin_set" ]]; then
    "$plugin_set" --all \
      || log "WARN: plugin converge incomplete — run hoxay/runtime/pluginSet.sh --all"
  else
    log "WARN: runtime/pluginSet.sh missing — plugins not converged"
  fi
}

# The name the built app is staged under in the apps dir. The CPUI build
# ships as hoxay-cpui.app (distinct build-staging name so backend outputs
# never collide, hoxay#1007), but the managed product is hoxay — it stages
# as hoxay.app like every other backend (hoxay#1117).
staged_app_name() { # $1 = built .app path
  if [[ "$(basename "$1")" == "hoxay-cpui.app" ]]; then
    printf 'hoxay.app'
  else
    basename "$1"
  fi
}

# Copy an app bundle into the apps dir. The copy lands beside the destination
# and is swapped in only after it verifies, so a failed ditto never leaves the
# apps dir without the app. A bundle carrying the CPUI backend's internal
# bundle id is first normalized to the product presentation — executable,
# bundle name and display name become hoxay — then ad-hoc re-signed; the
# .cpui bundle id itself is kept (hoxay#1117).
stage_app() { # $1 = source .app, $2 = destination .app
  local src="$1" dst="$2"
  if [[ ! -d "$src" ]]; then
    die "source app missing: $src"
  fi
  if [[ -e "$dst" ]]; then
    local existing_id
    existing_id="$(bundle_id_of "$dst")"
    if ! is_managed_bundle_id "$existing_id"; then
      die "refusing to overwrite unrelated app at $dst (bundle id: ${existing_id:-unknown})"
    fi
  fi
  local staging="$dst.staging-$$"
  rm -rf "$staging"
  if ! ditto "$src" "$staging"; then
    rm -rf "$staging"
    die "ditto failed staging $src"
  fi
  if [[ "$(bundle_id_of "$staging")" == "$CPUI_BUNDLE_ID" ]]; then
    mv "$staging/Contents/MacOS/hoxay-cpui" "$staging/Contents/MacOS/hoxay" \
      || { rm -rf "$staging"; die "failed to normalize cpui executable in $staging"; }
    /usr/libexec/PlistBuddy \
      -c "Set CFBundleExecutable hoxay" \
      -c "Set CFBundleName hoxay" \
      -c "Set CFBundleDisplayName hoxay" \
      "$staging/Contents/Info.plist" \
      || { rm -rf "$staging"; die "failed to update Info.plist in $staging"; }
    # Ad-hoc signature is mandatory on Apple Silicon: an unsigned arm64
    # bundle cannot launch, so a codesign failure must fail the stage —
    # never ship a "successful" install whose app cannot start
    # (rebuildup/pc-setup#582 audit).
    codesign --force --deep --sign - "$staging" >/dev/null 2>&1 \
      || { rm -rf "$staging"; die "ad-hoc codesign failed for $staging"; }
  fi
  if [[ ! -x "$(app_executable_path "$staging")" ]]; then
    rm -rf "$staging"
    die "staged app has no executable: $staging"
  fi
  # Swap via rename, never rm-then-move: the previous bundle is parked
  # beside the destination first and restored if the staged rename
  # fails, so a failed swap cannot leave the apps dir empty
  # (rebuildup/pc-setup#570 re-audit — these run with `set -e` suspended
  # inside update.sh's marker subshell, so every step is explicit).
  local backup=""
  if [[ -e "$dst" ]]; then
    backup="$dst.replaced-$$"
    rm -rf "$backup"
    mv "$dst" "$backup" \
      || { rm -rf "$staging"; die "cannot preserve existing app at $dst"; }
  fi
  if ! mv "$staging" "$dst"; then
    rm -rf "$staging"
    if [[ -n "$backup" && -d "$backup" ]]; then
      if mv "$backup" "$dst"; then
        die "failed to swap staged app into $dst; previous install restored"
      fi
      # Restore failed too: $backup is the only copy of the previous
      # install — keep it and report the manual recovery path instead of
      # claiming a restore that did not happen (rebuildup/pc-setup#581).
      die "failed to swap staged app into $dst and restoring the previous install also failed; previous bundle preserved at $backup — recover with: mv \"$backup\" \"$dst\""
    fi
    die "failed to swap staged app into $dst"
  fi
  [[ -z "$backup" ]] || rm -rf "$backup"
}

# Releases accumulate one directory per update (~1.5 GiB each) and rollback
# only ever needs `current` and `previous`, so drop everything else
# (rebuildup/pc-setup#353). Release dirs are reproducible build output,
# not user data. Call only after the previous pointer is recorded: the
# caller (install.sh, or update.sh after delegating) writes `previous`
# first so the superseded release is never pruned before it becomes the
# rollback target (rebuildup/pc-setup#477).
prune_hoxay_releases() { # $1 = state dir
  local state_dir_path="$1" current previous dir name
  current=""
  previous=""
  [[ -f "$state_dir_path/current" ]] && current="$(cat "$state_dir_path/current")"
  [[ -f "$state_dir_path/previous" ]] && previous="$(cat "$state_dir_path/previous")"
  for dir in "$state_dir_path"/releases/*/; do
    [[ -d "$dir" ]] || continue
    name="$(basename "$dir")"
    [[ "$name" == "$current" || "$name" == "$previous" ]] && continue
    # Prune is best-effort: the release switch already succeeded, so a
    # deletion failure warns and retries on the next update instead of
    # failing the completed update under `set -e` (rebuildup/pc-setup#358).
    rm -rf "$dir" || { log "warn: failed to prune stale release $name"; continue; }
    log "pruned stale release $name"
  done
}
