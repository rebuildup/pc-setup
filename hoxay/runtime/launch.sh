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
# (observed during rebuildup/hoxay#1617 E2E). Under EXPECT_RESTART a missing
# new pid is a hard failure, not a warning: the caller must not report the
# update as applied. A stale managed process that survived quit is
# SIGTERMed (it is the same managed exe path we were asked to replace) and
# `open` retried once; PIDs outside the managed exe path are never touched
# (rebuildup/pc-setup#570 audit).
verify_restart="${HOXAY_EXPECT_RESTART:-}"
exe_path=""
pre_pids=""
if [[ "$verify_restart" == "1" ]]; then
  exe_path="$(app_executable_path "$app")"
  # pipefail propagates managed_exe_pids' enumeration-failure status —
  # empty output here would silently disable restart verification
  # (rebuildup/pc-setup#582 audit).
  pre_pids="$(managed_exe_pids "$exe_path" | tr '\n' ' ')" \
    || die "cannot enumerate hoxay processes for $exe_path"
fi

open "${open_env[@]+"${open_env[@]}"}" "$app"

if [[ "$verify_restart" == "1" && -n "$exe_path" ]]; then
  find_new_pid() { # $1 = space-separated pre-existing pids
    # rc 0 = new pid printed on stdout; rc 1 = no new pid yet;
    # rc 2 = process enumeration failed (never "no new pid")
    local pid exe_pids
    exe_pids="$(managed_exe_pids "$exe_path")" || return 2
    # shellcheck disable=SC2086 # pid list is intentionally word-split
    for pid in $exe_pids; do
      case " $1 " in
        *" $pid "*) ;;
        *) printf '%s' "$pid"; return 0 ;;
      esac
    done
    return 1
  }
  new_pid="" find_rc=0
  for _ in $(seq 1 40); do
    find_rc=0
    new_pid="$(find_new_pid "$pre_pids")" || find_rc=$?
    if [[ "$find_rc" -eq 0 ]]; then
      break
    fi
    if [[ "$find_rc" -eq 2 ]]; then
      die "cannot enumerate hoxay processes for $exe_path"
    fi
    sleep 0.25
  done
  if [[ -z "$new_pid" ]]; then
    # Stale-instance recovery: every pid still on the managed exe path is
    # the old instance `update.sh --apply` already consented to replace.
    # Terminate only those, then retry `open` once.
    stale=""
    stale_pids="$(managed_exe_pids "$exe_path")" \
      || die "cannot enumerate hoxay processes for $exe_path"
    # shellcheck disable=SC2086 # pid list is intentionally word-split
    for pid in $stale_pids; do
      case " $pre_pids " in
        *" $pid "*) stale="$stale $pid" ;;
      esac
    done
    if [[ -n "$stale" ]]; then
      log "WARN: stale $name process(es)${stale} survived quit; terminating before retry"
      # Each pid is re-verified against the exact executable identity
      # immediately before the signal — a pgrep pattern match alone is
      # not proof of ownership (rebuildup/pc-setup#570 re-audit).
      # shellcheck disable=SC2086 # pid list is intentionally word-split
      for pid in $stale; do
        if pid_runs_exe "$pid" "$exe_path"; then
          kill "$pid" 2>/dev/null || log "warn: failed to signal hoxay pid $pid"
        fi
      done
      stale_dead=1
      for _ in $(seq 1 20); do
        alive=0
        # shellcheck disable=SC2086
        for pid in $stale; do
          kill -0 "$pid" 2>/dev/null && alive=1
        done
        if [[ "$alive" == "0" ]]; then
          stale_dead=1
          break
        fi
        stale_dead=0
        sleep 0.25
      done
      # Only retry when every stale pid is confirmed gone — otherwise the
      # survivor would be misreported as the new instance.
      if [[ "$stale_dead" == "1" ]]; then
        open "${open_env[@]+"${open_env[@]}"}" "$app"
        pre_pids=""
        for _ in $(seq 1 40); do
          find_rc=0
          new_pid="$(find_new_pid "$pre_pids")" || find_rc=$?
          if [[ "$find_rc" -eq 0 ]]; then
            break
          fi
          if [[ "$find_rc" -eq 2 ]]; then
            die "cannot enumerate hoxay processes for $exe_path"
          fi
          sleep 0.25
        done
      fi
    fi
  fi
  if [[ -n "$new_pid" ]]; then
    log "launched $name ($app) pid $new_pid"
  else
    die "relaunch verification failed: no new $name process appeared after open; the staged version did not start — roll back with: $HERE/../lifecycle/rollback.sh --allow-restart"
  fi
else
  log "launched $name ($app)"
fi
