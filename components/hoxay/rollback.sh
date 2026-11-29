#!/usr/bin/env bash
# Roll back the stable hoxay app to the previously selected release.
# Flips the pointers AND re-stages the previous .app into ~/Applications,
# so the next launch (Finder/Spotlight/Dock/open -a) runs the old build.
#
# A pre-rename release stages `herdr-t3.app` next to the current
# `hoxay.app`; both stay on disk and only the rolled-back one stays
# registered with Launch Services.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=components/hoxay/common.sh
. "$HERE/common.sh"

migrate_legacy_state_dir
STATE_DIR="$(state_dir)"
APPS_DIR="$(apps_dir)"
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

dst="$APPS_DIR/$(basename "$built")"
if [[ -e "$dst" ]]; then
  existing_id="$(bundle_id_of "$dst")"
  [[ "$existing_id" == "$BUNDLE_ID" ]] || die "refusing to overwrite unrelated app at $dst"
fi
quit_running_apps

# Stage beside the destination and swap only after the copy verifies, so a
# failed ditto never leaves ~/Applications without the app.
stage_app "$built" "$dst"
register_active_app "$dst"

commit="$(git -C "$STATE_DIR/releases/$prev" rev-parse HEAD)"
printf '%s\n' "$prev" > "$CURRENT_FILE"
printf '%s\n' "$dst" > "$APP_FILE"
printf '%s\n%s\n' "$prev" "$commit" > "$INSTALLED_FILE"
log "rolled back to $prev ($commit) -> $dst; relaunch the app to apply"
