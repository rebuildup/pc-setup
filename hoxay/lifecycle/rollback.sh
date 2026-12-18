#!/usr/bin/env bash
# Roll back the stable hoxay app to the previously selected release.
# Flips the pointers AND re-stages the previous .app into ~/Applications,
# so the next launch (Finder/Spotlight/Dock/open -a) runs the old build.
#
# Quitting a running app is the user's explicit choice only
# (rebuildup/hoxay#1606): while a managed app is running this script
# refuses unless --allow-restart (or HOXAY_ALLOW_RESTART=1) consents.
#
# A pre-rename release stages `herdr-t3.app`; the superseded app is
# archived out of the apps dir, so only the rolled-back one stays
# reachable through Launch Services / Spotlight (rebuildup/pc-setup#479).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=hoxay/state.sh
. "$HERE/../state.sh"

allow_restart=0
for arg in "$@"; do
  case "$arg" in
    --allow-restart) allow_restart=1 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

migrate_legacy_state_dir
STATE_DIR="$(state_dir)"
APPS_DIR="$(apps_dir)"
# Installs predating the #479 contract may lack the Spotlight exclusion
# marker; restore it before re-staging.
ensure_never_index "$STATE_DIR"
CURRENT_FILE="$STATE_DIR/current"
PREV_FILE="$STATE_DIR/previous"
APP_FILE="$STATE_DIR/current_app"
INSTALLED_FILE="$STATE_DIR/installed"

[[ -f "$PREV_FILE" ]] || die "no previous release recorded"
prev="$(cat "$PREV_FILE")"
# The superseded release may predate a flavor switch; prefer the recorded
# flavor but fall back to whichever artifact the checkout actually has.
built="$(built_app_of "$STATE_DIR/releases/$prev" "$(current_flavor "$STATE_DIR")")"
if [[ -z "$built" ]]; then
  built="$(built_app_of "$STATE_DIR/releases/$prev")"
fi
[[ -n "$built" ]] || die "previous release $prev has no built .app"

dst="$APPS_DIR/$(staged_app_name "$built")"
if [[ -e "$dst" ]]; then
  existing_id="$(bundle_id_of "$dst")"
  is_managed_bundle_id "$existing_id" || die "refusing to overwrite unrelated app at $dst"
fi
require_restart_consent "$allow_restart"
quit_running_apps

# Stage beside the destination and swap only after the copy verifies, so a
# failed ditto never leaves ~/Applications without the app.
stage_app "$built" "$dst"
register_active_app "$dst"

commit="$(git -C "$STATE_DIR/releases/$prev" rev-parse HEAD)"
# The release we are leaving becomes the new rollback target, so a second
# rollback returns to it instead of re-staging the same release.
if [[ -f "$CURRENT_FILE" ]]; then
  printf '%s\n' "$(cat "$CURRENT_FILE")" > "$PREV_FILE"
fi
printf '%s\n' "$prev" > "$CURRENT_FILE"
printf '%s\n' "$dst" > "$APP_FILE"
printf '%s\n%s\n' "$prev" "$commit" > "$INSTALLED_FILE"
log "rolled back to $prev ($commit) -> $dst; relaunch the app to apply"
