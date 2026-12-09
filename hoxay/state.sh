#!/usr/bin/env bash
# Shared helpers for the hoxay stable component (macOS).
#
# Sourced by install.sh / update.sh / verify.sh / launch.sh / rollback.sh.
# The component manages exactly one product at a time; the managed artifact
# keeps the name the build produced (hoxay.app for v0.8.0 and later,
# herdr-t3.app for v0.7.0 and earlier), so a pre-rename and a post-rename
# build can coexist in ~/Applications while the `current_app` pointer selects
# the active one.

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

# Print the CFBundleIdentifier of an app bundle (empty when unreadable).
bundle_id_of() { # $1 = .app path
  /usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$1/Contents/Info.plist" 2>/dev/null || true
}

# Print the CFBundleExecutable of an app bundle (empty when unreadable).
bundle_executable_of() { # $1 = .app path
  /usr/libexec/PlistBuddy -c "Print CFBundleExecutable" "$1/Contents/Info.plist" 2>/dev/null || true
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
# `native-dist/hoxay-cpui.app` (CPUI backend, hoxay#1007). An optional
# flavor argument restricts the lookup so a checkout carrying both outputs
# cannot pick the wrong artifact. The lookup is deterministic: a checkout
# can hold electron, GPUI and CPUI outputs at once, and `find|head -1`
# would resolve them in readdir order (rebuildup/pc-setup#394, hoxay#1085).
electron_app_of() { # $1 = release checkout dir
  local app arch_dir=""
  case "$(uname -m)" in
    arm64) arch_dir="mac-arm64" ;;
    x86_64) arch_dir="mac" ;;
  esac
  # electron-builder can leave both mac/ and mac-arm64/ outputs; prefer the
  # directory matching this machine's arch, then a stable sorted order.
  if [[ -n "$arch_dir" && -d "$1/release/$arch_dir" ]]; then
    for app in "$1/release/$arch_dir"/*.app; do
      if [[ -d "$app" ]]; then
        printf '%s' "$app"
        return 0
      fi
    done
  fi
  find "$1/release" -maxdepth 2 -name '*.app' -type d 2>/dev/null | sort | head -1
}

built_app_of() { # $1 = release checkout dir, $2 = flavor (optional)
  local app=""
  case "${2:-}" in
    electron)
      app="$(electron_app_of "$1")" ;;
    native)
      app="$1/native-dist/hoxay.app"
      [[ -d "$app" ]] || app="" ;;
    cpui)
      app="$1/native-dist/hoxay-cpui.app"
      [[ -d "$app" ]] || app="" ;;
    *)
      app="$(electron_app_of "$1")"
      if [[ -z "$app" ]]; then
        app="$1/native-dist/hoxay.app"
        [[ -d "$app" ]] || app=""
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

# Register the active app with Launch Services and unregister every other
# app that carries the same bundle id, so the bundle resolves to exactly one
# app: the managed one. The unregistered app stays on disk as the rollback
# artifact.
register_active_app() { # $1 = active .app path
  local other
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
      "$LSREGISTER" -u "$other" >/dev/null 2>&1 || true
    fi
    log "legacy app kept on disk but unregistered: $other"
  done
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$1" >/dev/null 2>&1 || true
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
  if ! pgrep -f "$exe_path" >/dev/null 2>&1; then
    return 0
  fi
  log "quitting running $(basename "$1") before replacing it"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  local _
  for _ in $(seq 1 25); do
    if ! pgrep -f "$exe_path" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.2
  done
  # Graceful quit failed; SIGTERM is safe for the same reason.
  pkill -f "$exe_path" || true
  for _ in $(seq 1 25); do
    if ! pgrep -f "$exe_path" >/dev/null 2>&1; then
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
    mv "$staging/Contents/MacOS/hoxay-cpui" "$staging/Contents/MacOS/hoxay"
    /usr/libexec/PlistBuddy \
      -c "Set CFBundleExecutable hoxay" \
      -c "Set CFBundleName hoxay" \
      -c "Set CFBundleDisplayName hoxay" \
      "$staging/Contents/Info.plist"
    codesign --force --deep --sign - "$staging" >/dev/null 2>&1 || true
  fi
  if [[ ! -x "$(app_executable_path "$staging")" ]]; then
    rm -rf "$staging"
    die "staged app has no executable: $staging"
  fi
  rm -rf "$dst"
  mv "$staging" "$dst"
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
