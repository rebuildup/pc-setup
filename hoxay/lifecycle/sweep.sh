#!/usr/bin/env bash
# Re-assert the single launch-candidate contract (rebuildup/pc-setup#479)
# between lifecycle runs. install/update/rollback already reconcile, but a
# dev or verification launch re-registers build outputs in Launch Services
# until the next lifecycle event — possibly weeks. converge runs this hourly
# so the window stays bounded while dev builds keep their files and stay
# launchable by path.
#
# Exit codes: 0 swept, 10 skipped (hoxay not installed / unresolvable),
# 1 error. Exactly one summary line goes to stdout for the converge record.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=hoxay/state.sh
. "$HERE/../state.sh"

log() { printf '%s\n' "$*"; }

migrate_legacy_state_dir
STATE_DIR="$(state_dir)"
APPS_DIR="$(apps_dir)"
CURRENT_FILE="$STATE_DIR/current"
APP_FILE="$STATE_DIR/current_app"

if [[ ! -f "$CURRENT_FILE" ]]; then
  log "sweep: skipped (hoxay not installed)"
  exit 10
fi

# Resolve the canonical app the same way verify.sh does: the current_app
# pointer first, then the built output inside the active release checkout.
app=""
if [[ -f "$APP_FILE" ]]; then
  recorded="$(cat "$APP_FILE")"
  if [[ -d "$recorded" ]]; then
    app="$recorded"
  fi
fi
if [[ -z "$app" ]]; then
  name="$(cat "$CURRENT_FILE")"
  release="$STATE_DIR/releases/$name"
  flavor="$(current_flavor "$STATE_DIR")"
  built="$(built_app_of "$release" "$flavor" 2>/dev/null)" || built=""
  if [[ -n "$built" ]]; then
    candidate="$APPS_DIR/$(staged_app_name "$built")"
    if [[ -d "$candidate" ]]; then
      app="$candidate"
    fi
  fi
fi

if [[ -z "$app" || ! -d "$app" ]]; then
  log "sweep: skipped (no staged canonical app resolvable)"
  exit 10
fi

if ! is_managed_bundle_id "$(bundle_id_of "$app")"; then
  log "sweep: error (canonical app carries a non-managed bundle id: $app)"
  exit 1
fi

# register_active_app is the full reconcile: archive non-canonical managed
# apps still staged in the apps dir, unregister every other Launch Services
# record with a managed id (including stale records for removed paths), and
# re-assert the canonical registration. Dev build outputs keep their files —
# only their launch-candidate status is removed.
before="$(lsregister_managed_apps | wc -l | tr -d ' ')"
register_active_app "$app" >/dev/null
after="$(lsregister_managed_apps | wc -l | tr -d ' ')"
log "sweep: ok (managed LS records $before -> $after; canonical: $app)"
