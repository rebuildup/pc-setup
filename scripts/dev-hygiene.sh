#!/usr/bin/env bash
# Dev-checkout build-artifact hygiene (pc-setup#370, ADR-0034).
#
# ci-hygiene.sh covers self-hosted CI runner `_work` checkouts on WSL. This
# script covers everyday development checkouts: worktree fleets under roots
# such as ~/work, ~/src, ~/Desktop. It reclaims regenerable build output
# (target/, node_modules/, .next/, DerivedData/) from checkouts that have gone
# quiet, so parallel Rust worktrees cannot accumulate tens of GB of stale
# artifacts until the disk fills.
#
# Safety model (same standard as ci-hygiene.sh):
#   - only immediate children of each root that are git checkouts (.git present)
#     are considered; non-repository directories are never touched
#   - a checkout with any entry modified within STALE_MINUTES is "fresh": only
#     regenerable dirs with no writes within DIR_MINUTES are removed
#   - a checkout with no writes within STALE_MINUTES drops all regenerable dirs
#   - unverifiable scans (find errors) skip the target, never clean on doubt
#   - a build-output directory that holds git-tracked files is kept: the
#     repository owns that content, so it is not regenerable build output
#     (pc-setup#411). A repository that commits its own build output would
#     otherwise lose tracked files and diverge from its index.
#   - `git worktree prune` removes stale worktree metadata only; branches,
#     commits, and directories are untouched
#
# Nothing here deletes source, uncommitted changes, or user data: every removed
# path is a regenerable build-output directory inside a git checkout that holds
# no tracked file.
#
# Configuration (environment overrides; defaults per OS):
#   DEV_HYGIENE_ROOTS        space-separated checkout container roots
#   DEV_HYGIENE_BUDGET_GIB   total budget for remaining regenerable dirs
#   DEV_HYGIENE_STALE_MIN    checkout freshness window (default 1440 = 24h)
#   DEV_HYGIENE_DIR_MIN      per-dir freshness window (default 10080 = 7d)
#   DEV_HYGIENE_DRY_RUN      1 = report only, remove nothing
#   DEV_HYGIENE_MAX_SECONDS  wall-clock bound for the whole run (default 1800)
set -uo pipefail

log() { echo "[dev-hygiene $(date '+%Y-%m-%dT%H:%M:%S%z')] $*"; }

os="$(uname -s)"
case "$os" in
  Darwin|MINGW*|MSYS*|CYGWIN*)
    default_roots="$HOME/work $HOME/src $HOME/Desktop"
    default_budget=80
    ;;
  *)
    default_roots="$HOME/work $HOME/src"
    default_budget=60
    ;;
esac

# Windows checkouts concentrate on Desktop/system drives; the same roots apply.
case "$os" in
  MINGW*|MSYS*|CYGWIN*) default_budget=25 ;;
esac

roots="${DEV_HYGIENE_ROOTS:-$default_roots}"
budget_gib="${DEV_HYGIENE_BUDGET_GIB:-$default_budget}"
stale_min="${DEV_HYGIENE_STALE_MIN:-1440}"
dir_min="${DEV_HYGIENE_DIR_MIN:-10080}"
dry_run="${DEV_HYGIENE_DRY_RUN:-0}"
max_seconds="${DEV_HYGIENE_MAX_SECONDS:-1800}"
deadline=$((SECONDS + max_seconds))

# Regenerable build-output directory names, matched by basename.
dir_names=(target node_modules .next DerivedData)

name_expr=()
for n in "${dir_names[@]}"; do
  name_expr+=(-o -name "$n")
done
# drop the leading "-o"
unset 'name_expr[0]'

removed_kib=0
kept_kib=0

# Prints "fresh", "stale", or "unknown" for the freshness of $1 within $2
# minutes. "unknown" means the scan failed and the caller must not delete.
freshness() {
  local out rc
  out=$(find "$1" -xdev -mmin "-$2" -print -quit 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    echo unknown
  elif [ -n "$out" ]; then
    echo fresh
  else
    echo stale
  fi
}

dir_size_kib() {
  du -sk "$1" 2>/dev/null | awk '{print $1}'
}

# Decides whether the build-output directory $2 inside checkout $1 can be
# reclaimed. Only a directory that holds no git-tracked file is regenerable
# build output; anything the repository tracks belongs to the repository.
#
# Exit status:
#   0 = the checkout tracks files under the directory -> keep it
#   1 = nothing is tracked under the directory -> safe to remove
#   2 = the tracking state could not be verified -> keep it
tracked_files_in_dir() {
  local checkout="$1" dir="$2" rel out
  case "$dir" in
    "$checkout"/*) rel="${dir#"$checkout"/}" ;;
    *) return 2 ;;
  esac
  # --literal-pathspecs keeps a path with glob characters from matching more
  # than the directory that was selected.
  out=$(git -C "$checkout" --literal-pathspecs ls-files -- "$rel" 2>/dev/null) || return 2
  if [ -n "$out" ]; then
    return 0
  fi
  return 1
}

clean_checkout() {
  local checkout="$1" state d sz
  # Stale worktree metadata only; never touches branches or directories.
  if [ "$dry_run" != 1 ]; then
    git -C "$checkout" worktree prune >/dev/null 2>&1 || true
  fi

  state=$(freshness "$checkout" "$stale_min")
  if [ "$state" = unknown ]; then
    log "skip $checkout (freshness scan unverifiable)"
    return 0
  fi

  while IFS= read -r -d '' d; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "WARN: time budget ${max_seconds}s exhausted; deferred to next run"
      break
    fi
    local track_state
    tracked_files_in_dir "$checkout" "$d"
    track_state=$?
    if [ "$track_state" -ne 1 ]; then
      if [ "$track_state" -eq 0 ]; then
        log "checkout tracks files under build dir: keeping $d"
      else
        log "WARN: could not verify tracked files under $d; keeping it"
      fi
      sz=$(dir_size_kib "$d")
      kept_kib=$((kept_kib + ${sz:-0}))
      continue
    fi
    if [ "$state" = fresh ]; then
      local dstate
      dstate=$(freshness "$d" "$dir_min")
      if [ "$dstate" != stale ]; then
        # fresh dir, or unverifiable: keep it
        if [ "$dstate" = fresh ]; then
          sz=$(dir_size_kib "$d")
          kept_kib=$((kept_kib + ${sz:-0}))
        fi
        continue
      fi
      log "checkout fresh but build dir quiet ${dir_min}m: $d"
    else
      log "checkout quiet ${stale_min}m: removing build dir $d"
    fi
    sz=$(dir_size_kib "$d")
    if [ "$dry_run" = 1 ]; then
      removed_kib=$((removed_kib + ${sz:-0}))
      log "DRY-RUN would remove: $d"
    elif rm -rf "$d" 2>/dev/null; then
      removed_kib=$((removed_kib + ${sz:-0}))
    else
      log "WARN: failed to remove $d"
    fi
  done < <(find "$checkout" -xdev -type d \( "${name_expr[@]}" \) -prune -print0 2>/dev/null)
}

for root in $roots; do
  [ -d "$root" ] || continue
  # The root itself may be a checkout.
  if [ -e "$root/.git" ]; then
    clean_checkout "$root"
    continue
  fi
  for child in "$root"/*/; do
    [ -d "$child" ] || continue
    [ -e "$child/.git" ] || continue
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "WARN: time budget ${max_seconds}s exhausted; remaining checkouts deferred to next run"
      break 2
    fi
    clean_checkout "${child%/}"
  done
done

total_gib=$(awk -v k="$kept_kib" 'BEGIN { printf "%.1f", k/1048576 }')
removed_gib=$(awk -v k="$removed_kib" 'BEGIN { printf "%.1f", k/1048576 }')
if [ $((kept_kib / 1048576)) -gt "$budget_gib" ]; then
  log "WARN: remaining regenerable build dirs total ${total_gib}GiB exceeds budget ${budget_gib}GiB"
else
  log "ok: remaining ${total_gib}GiB within budget ${budget_gib}GiB; reclaimed ${removed_gib}GiB this run"
fi
