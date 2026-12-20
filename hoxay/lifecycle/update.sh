#!/usr/bin/env bash
# Update the stable hoxay install — staged, then user-applied
# (rebuildup/hoxay#1606).
#
# The user's everyday app must stay independent of development and
# automation: a new release is built and staged quietly in the background,
# and the running app is only quit, replaced and relaunched when the user
# explicitly chooses "update & restart".
#
#   update.sh [ref] [--flavor ...]   stage: resolve the ref (default: newest
#                                  v* tag), build it into its own release
#                                  dir via install.sh --stage-only, and
#                                  record it as pending. Never quits the
#                                  running app, never touches the apps
#                                  dir or the current/previous pointers.
#   update.sh --apply [ref]         apply: perform the pending staged
#                                  update — quit the running app, stage
#                                  the new .app into the apps dir, flip
#                                  current/previous (rollback stays
#                                  available via rollback.sh) and relaunch
#                                  the app if it was running. `--apply`
#                                  IS the explicit user consent; passing a
#                                  ref stages that ref first.
#
# Direct install.sh / rollback.sh runs that would disturb a running app
# require --allow-restart (or HOXAY_ALLOW_RESTART=1) instead.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=hoxay/state.sh
. "$HERE/../state.sh"

migrate_legacy_state_dir
STATE_DIR="$(state_dir)"
APPS_DIR="$(apps_dir)"
CURRENT_FILE="$STATE_DIR/current"
APP_FILE="$STATE_DIR/current_app"
INSTALLED_FILE="$STATE_DIR/installed"
PENDING_FILE="$STATE_DIR/pending"

apply=0
forward_args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) apply=1; shift ;;
    *) forward_args+=("$1"); shift ;;
  esac
done

if [[ "$apply" == "1" ]]; then
  # An explicit ref re-stages first so `--apply vX.Y.Z` is a one-shot
  # "update & restart to this release".
  if [[ ${#forward_args[@]} -gt 0 ]]; then
    "$HERE/install.sh" --stage-only "${forward_args[@]}"
  fi
  [[ -f "$PENDING_FILE" ]] || die "no staged update; run 'update.sh [ref]' first"

  pending_name="" pending_commit="" pending_flavor=""
  while IFS='=' read -r key value; do
    case "$key" in
      name) pending_name="$value" ;;
      commit) pending_commit="$value" ;;
      flavor) pending_flavor="$value" ;;
    esac
  done < "$PENDING_FILE"
  [[ -n "$pending_name" && -n "$pending_flavor" ]] \
    || die "pending marker is malformed: $PENDING_FILE"
  pending_commit="${pending_commit:-unknown}"

  release_dir="$STATE_DIR/releases/$pending_name"
  [[ -d "$release_dir" ]] || die "pending release dir missing: $release_dir"

  # Remember whether the user had the app open: --apply restarts it only
  # in that case ("update & restart", never a surprise launch).
  was_running=0
  [[ -n "$(running_managed_apps)" ]] && was_running=1

  # --apply is the explicit consent to quit and replace the running app.
  activate_hoxay_release "$pending_name" "$release_dir" "$pending_flavor" "$pending_commit"

  if [[ "$was_running" == "1" ]]; then
    # HOXAY_EXPECT_RESTART tells launch.sh to verify a new process actually
    # started: `open` can activate a stale instance that survived quit,
    # leaving the user silently on the old version (rebuildup/pc-setup#570).
    HOXAY_EXPECT_RESTART=1 "$HERE/../runtime/launch.sh" \
      || log "WARN: relaunch failed; start hoxay manually"
  fi
  rollback_hint="$HERE/rollback.sh"
  [[ "$was_running" == "1" ]] && rollback_hint="$rollback_hint --allow-restart"
  log "applied $pending_name; roll back with: $rollback_hint"
  exit 0
fi

# Stage only: build the target release and record it pending. The running
# app, the apps dir and the current/previous pointers are untouched, so
# this is safe to run while hoxay is in use — and safe for agents and dev
# scripts to run without any special consent.
"$HERE/install.sh" --stage-only "${forward_args[@]}"
[[ -f "$PENDING_FILE" ]] || die "stage finished but no pending marker at $PENDING_FILE"

staged_name="$(sed -n 's/^name=//p' "$PENDING_FILE" | head -1)"
log "staged ${staged_name:-update} — hoxay was not touched"
log "when you are ready: $HERE/update.sh --apply"
