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
  # running_managed_apps runs in a command-substitution subshell: its
  # die would only exit the subshell and leave empty output, which must
  # never read as "not running" — capture and propagate the status
  # (rebuildup/pc-setup#582 audit).
  running_apps="$(running_managed_apps)" \
    || die "cannot enumerate managed apps"
  [[ -n "$running_apps" ]] && was_running=1

  apply_result="$STATE_DIR/apply-result"
  write_apply_result() { # $1 = ok|failed, $2 = detail
    {
      printf 'status=%s\n' "$1"
      printf 'name=%s\n' "$pending_name"
      printf 'commit=%s\n' "$pending_commit"
      printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      printf 'detail=%s\n' "$2"
    } > "$apply_result"
  }

  # Capture the pre-apply pid set on the managed exe path so the
  # post-relaunch check can prove a NEW process appeared — not merely
  # that some process reports the expected commit
  # (rebuildup/pc-setup#570 re-audit).
  pre_apply_exe="" pre_apply_pids=""
  if [[ "$was_running" == "1" ]]; then
    pre_apply_app="$(head -n1 "$APP_FILE" 2>/dev/null)" || pre_apply_app=""
    if [[ -n "$pre_apply_app" && -d "$pre_apply_app" ]]; then
      pre_apply_exe="$(app_executable_path "$pre_apply_app")"
      if [[ -n "$pre_apply_exe" ]]; then
        pre_apply_pids="$(managed_exe_pids "$pre_apply_exe")" \
          || die "cannot enumerate hoxay processes for $pre_apply_exe"
      fi
    fi
  fi

  # --apply is the explicit consent to quit and replace the running app.
  # activate_hoxay_release fails closed before replacing anything when a
  # managed process cannot be confirmed stopped (rebuildup/pc-setup#570).
  # The subshell keeps its `die` from bypassing the failure marker below;
  # all state changes it makes are file side effects and survive. Note
  # the subshell also disables `set -e` inside activate, so every
  # critical write there carries an explicit `|| die`
  # (rebuildup/pc-setup#570 re-audit).
  if ! ( activate_hoxay_release "$pending_name" "$release_dir" "$pending_flavor" "$pending_commit" ); then
    write_apply_result failed "activate failed before relaunch" \
      || log "WARN: could not write apply-result marker"
    die "apply failed; the previous install was left untouched — see log above"
  fi

  if [[ "$was_running" == "1" ]]; then
    # HOXAY_EXPECT_RESTART makes launch.sh verify a NEW process on the
    # managed exe path actually started (with one stale-instance retry);
    # it exits non-zero when the staged version cannot be confirmed
    # running. Apply is only a success when that verification passes —
    # a warning is not a successful update (rebuildup/pc-setup#570 audit).
    if ! HOXAY_EXPECT_RESTART=1 "$HERE/../runtime/launch.sh"; then
      write_apply_result failed "relaunch verification failed; staged version did not start" \
        || log "WARN: could not write apply-result marker"
      die "apply failed: the new version is installed but did not start — roll back with: $HERE/rollback.sh --allow-restart"
    fi
    # PID correlation: a pid on the managed exe path that was not running
    # before the apply must exist — the old instance's pid alone cannot
    # satisfy this (rebuildup/pc-setup#570 re-audit).
    if [[ -n "$pre_apply_exe" ]]; then
      post_apply_pids="$(managed_exe_pids "$pre_apply_exe")" \
        || die "cannot enumerate hoxay processes for $pre_apply_exe"
      new_pid_seen=0 post_pid=""
      for post_pid in $post_apply_pids; do
        case " $pre_apply_pids " in
          *" $post_pid "*) ;;
          *) new_pid_seen=1; break ;;
        esac
      done
      if [[ "$new_pid_seen" != "1" ]]; then
        write_apply_result failed "no new managed pid after relaunch" \
          || log "WARN: could not write apply-result marker"
        die "apply failed: relaunch produced no new process on the managed exe path — roll back with: $HERE/rollback.sh --allow-restart"
      fi
    fi
    # Running-identity check: the new process must be the expected
    # commit, not merely any new pid on the managed exe path. The Rust
    # backends (native/cpui) report their commit via `<exe> --version`;
    # the electron bundle has no such probe, so the check applies only
    # where an identity can actually be verified. This probes the
    # on-disk binary — a launch-adapter substitute for the running
    # process's own build identity — and only counts while a verified
    # pid is live on that exe (rebuildup/pc-setup#570 re-audit).
    expected_commit="$pending_commit"
    if [[ "$expected_commit" != "unknown" && "$pending_flavor" != "electron" ]]; then
      running_commit="$(managed_running_commit "$STATE_DIR")" || running_commit=""
      if [[ "$running_commit" != "$expected_commit" ]]; then
        write_apply_result failed "running identity '${running_commit:-unreported}' != expected $expected_commit" \
          || log "WARN: could not write apply-result marker"
        die "apply failed: running app reports commit '${running_commit:-unreported}', expected $expected_commit — roll back with: $HERE/rollback.sh --allow-restart"
      fi
    fi
  fi
  write_apply_result ok "applied and verified" \
    || die "apply completed but the result marker could not be written: $apply_result"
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
