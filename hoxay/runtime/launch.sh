#!/usr/bin/env bash
# Launch the stable hoxay app (macOS).
#
# Idempotent: `open` activates the already-running app. The app is a normal
# macOS bundle in ~/Applications — Finder, Spotlight, `open -a hoxay`, the
# Dock and this script all reach the same installed copy. No bridge, port or
# browser is involved.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=hoxay/state.sh
. "$HERE/../state.sh"

migrate_legacy_state_dir
STATE_DIR="$(state_dir)"
APPS_DIR="$(apps_dir)"
CURRENT_FILE="$STATE_DIR/current"
APP_FILE="$STATE_DIR/current_app"

[[ -f "$CURRENT_FILE" ]] || die "no install found ($CURRENT_FILE missing); run install.sh first"
name="$(cat "$CURRENT_FILE")"
release="$STATE_DIR/releases/$name"

app=""
if [[ -f "$APP_FILE" ]]; then
  recorded="$(cat "$APP_FILE")"
  if [[ -d "$recorded" ]]; then
    app="$recorded"
  fi
fi
if [[ -z "$app" ]]; then
  # Fall back to the app this release staged.
  built="$(built_app_of "$release" "$(current_flavor "$STATE_DIR")")"
  if [[ -n "$built" ]]; then
    candidate="$APPS_DIR/$(staged_app_name "$built")"
    if [[ -d "$candidate" ]]; then
      app="$candidate"
    fi
  fi
fi
[[ -n "$app" ]] || die "installed app missing for $name; run install.sh"
[[ -x "$(app_executable_path "$app")" ]] || die "app executable missing: $app"

# `open` launches through LaunchServices, which does not inherit this
# shell's environment. Isolation overrides (HOXAY_STATE_DIR /
# HOXAY_APPS_DIR and the herdr session/config the install was activated
# under) must reach the new process explicitly, or a relaunch after
# `update.sh --apply` escapes the isolated install onto the default
# state dir and the user's herdr session (rebuildup/pc-setup#568).
open_env=()
for var in HOXAY_STATE_DIR HOXAY_APPS_DIR HERDR_T3_CONFIG_DIR HERDR_SOCKET; do
  if [[ -n "${!var:-}" ]]; then
    open_env+=(--env "$var=${!var}")
  fi
done

# update.sh --apply sets HOXAY_EXPECT_RESTART after quitting the previous
# instance. `open` on a still-running old process activates it instead of
# starting the staged bundle — silently leaving the user on the old version
# (observed during rebuildup/hoxay#1617 E2E). Verify a new pid appears; the
# pid-set difference cannot tell a stale instance apart from a fresh one by
# path alone, so this only warns and never kills.
verify_restart="${HOXAY_EXPECT_RESTART:-}"
exe_path=""
pre_pids=""
if [[ "$verify_restart" == "1" ]]; then
  exe_path="$(app_executable_path "$app")"
  pre_pids="$(pgrep -f "$exe_path" | tr '\n' ' ' || true)"
fi

open "${open_env[@]+"${open_env[@]}"}" "$app"

if [[ "$verify_restart" == "1" && -n "$exe_path" ]]; then
  new_pid=""
  for _ in $(seq 1 40); do
    for pid in $(pgrep -f "$exe_path" || true); do
      case " $pre_pids " in
        *" $pid "*) ;;
        *) new_pid="$pid"; break 2 ;;
      esac
    done
    sleep 0.25
  done
  if [[ -n "$new_pid" ]]; then
    log "launched $name ($app) pid $new_pid"
  else
    log "WARN: no new $name process appeared after open; a previous instance may still be running — the staged version may not have started"
  fi
else
  log "launched $name ($app)"
fi
