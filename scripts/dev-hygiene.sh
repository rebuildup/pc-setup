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
#   DEV_HYGIENE_WORKTREE_STALE_MIN  quiet window for retiring a worktree
#                                   (default 2880 = 48h)
#   DEV_HYGIENE_RETIRE_WORKTREES   1 = retire finished worktrees (default 1)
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

# Per-directory freshness window. macOS carries the checkout fleet and the
# parallel Rust builds on one 460 GB disk, and the fleet generates about
# 30 GiB of build output per day against a 30 GiB operating margin
# (ADR-0035). A 7-day window keeps the device below that margin, and a
# 48-hour window still does: the retained footprint reaches 60-74 GiB and
# the free space fell to 25.7 GiB. A 24-hour window (the same window the
# quiet-checkout rule uses) reclaims 25.4 GiB and keeps the free space at
# 38 GiB. Only checkouts that were not built for a day are affected, and
# those need a rebuild anyway when work resumes (pc-setup#417, #423).
default_dir_min=10080
case "$os" in
  Darwin) default_dir_min=1440 ;;
esac

roots="${DEV_HYGIENE_ROOTS:-$default_roots}"
budget_gib="${DEV_HYGIENE_BUDGET_GIB:-$default_budget}"
stale_min="${DEV_HYGIENE_STALE_MIN:-1440}"
dir_min="${DEV_HYGIENE_DIR_MIN:-$default_dir_min}"
dry_run="${DEV_HYGIENE_DRY_RUN:-0}"
max_seconds="${DEV_HYGIENE_MAX_SECONDS:-1800}"
worktree_stale_min="${DEV_HYGIENE_WORKTREE_STALE_MIN:-2880}"
retire_worktrees="${DEV_HYGIENE_RETIRE_WORKTREES:-1}"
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
  # A non-positive window can never be satisfied: `find -mmin -0` still
  # matches future-dated files, which made freshly written checkouts
  # flake between fresh and stale (pc-setup#490).
  if [ "$2" -le 0 ] 2>/dev/null; then
    echo stale
    return
  fi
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

# Freshness of a worktree based on its files. The artifact phase removes
# build-output directories from the same checkout, which updates the
# directory timestamps, so only files count when a worktree is judged quiet.
worktree_freshness() {
  local out rc
  if [ "$2" -le 0 ] 2>/dev/null; then
    echo stale
    return
  fi
  out=$(find "$1" -xdev -type f -mmin "-$2" -print -quit 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    echo unknown
  elif [ -n "$out" ]; then
    echo fresh
  else
    echo stale
  fi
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

# Remote slug (owner/repo) for a GitHub remote URL, used to ask GitHub whether
# a branch still has an open pull request.
remote_slug() {
  local url="${1%.git}"
  case "$url" in
    *github.com[:/]*) printf '%s\n' "${url##*github.com[:/]}" ;;
    *) return 1 ;;
  esac
}

# Prints the main clone of the repository a checkout belongs to.
repo_root_of() {
  local gitdir
  gitdir=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  case "$gitdir" in
    */.git/worktrees/*) dirname "$(dirname "$(dirname "$gitdir")")" ;;
    */.git) dirname "$gitdir" ;;
    *) return 1 ;;
  esac
}

under_roots() {
  local path="$1" physical known
  physical=$(physical_path "$path") || return 1
  while IFS= read -r known; do
    [ -n "$known" ] || continue
    case "$physical" in
      "$known"/*) return 0 ;;
    esac
  done <<EOF
$roots_physical
EOF
  return 1
}

# Canonical form of a directory. Git reports worktree paths in its own style
# ("C:/Users/..." on Windows, the physical path behind /Users on macOS), so
# comparing them with the shell paths needs one common form.
physical_path() {
  (cd -- "$1" 2>/dev/null && pwd -P) || return 1
}

# Retire one finished linked worktree (pc-setup#414).
#
# A worktree is finished only when every one of these holds:
#   - it is a linked worktree, not a clone
#   - `git status` is empty: no uncommitted change and no untracked file
#   - its HEAD commit is contained in a remote-tracking branch, so nothing is
#     only local
#   - its branch has no open pull request (without GitHub access the candidate
#     is kept)
#   - no process holds the directory open or works in it
#   - nothing in it changed within DEV_HYGIENE_WORKTREE_STALE_MIN
#
# Anything that cannot be verified is kept. The branch stays as well: the
# commits live on the remote and dropping the local branch is a separate
# decision.
retire_worktree() {
  local path="$1" gitdir branch sha repo_root slug prs state size remote
  local ignored entry base lsof_out
  gitdir=$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null) || return 0
  case "$gitdir" in
    */worktrees/*) ;;
    *) return 0 ;;
  esac
  branch=$(git -C "$path" symbolic-ref --short HEAD 2>/dev/null) || return 0
  [ -n "$branch" ] || return 0
  repo_root=$(repo_root_of "$path") || return 0

  if [ -n "$(git -C "$path" status --porcelain 2>/dev/null)" ]; then
    log "keep $path (uncommitted or untracked content)"
    return 0
  fi
  # `git worktree remove` also deletes files that git ignores, and ignored
  # files are not recoverable from the branch. Only regenerable build output
  # may be dropped unnoticed; anything else keeps the worktree.
  ignored=$(git -C "$path" status --porcelain --ignored=matching 2>/dev/null |
    awk '$1 == "!!" { print $2 }')
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    base="${entry%/}"
    base="${base##*/}"
    if [ -d "$path/$entry" ]; then
      # Only the directories that the artifact phase already removes qualify.
      # A name-based allowlist cannot tell whether an ignored directory holds
      # regenerable output or investigation material.
      case " ${dir_names[*]} " in
        *" $base "*) ;;
        *)
          log "keep $path (ignored directory that is not regenerable build output: $entry)"
          return 0
          ;;
      esac
    else
      log "keep $path (ignored file: $entry)"
      return 0
    fi
  done <<EOF
$ignored
EOF
  sha=$(git -C "$path" rev-parse HEAD 2>/dev/null) || return 0
  if [ -z "$(git -C "$path" branch -r --contains "$sha" 2>/dev/null | head -n 1)" ]; then
    log "keep $path (commits are on no remote branch)"
    return 0
  fi
  # A pull request of a fork branch lives in the upstream repository, so both
  # remotes are consulted. When one of them cannot be checked, the candidate
  # is kept.
  for remote in origin upstream; do
    url=$(git -C "$repo_root" remote get-url "$remote" 2>/dev/null) || continue
    slug=$(remote_slug "$url") || {
      log "keep $path (cannot tell which repository $remote points at)"
      return 0
    }
    prs=$(gh pr list --repo "$slug" --state open --head "$branch" --json number --jq '.[].number' 2>/dev/null) || {
      log "keep $path (pull request state unverifiable in $slug)"
      return 0
    }
    if [ -n "$prs" ]; then
      log "keep $path (open pull request $prs in $slug)"
      return 0
    fi
  done
  if ! command -v lsof >/dev/null 2>&1; then
    log "keep $path (cannot verify that no process uses it)"
    return 0
  fi
  # lsof exits with 1 both when it finds nothing and when it fails, so the
  # output decides. The output is read without a pipe: `lsof | grep -q`
  # reports the exit status of lsof under pipefail and would hide an open
  # file behind a failure. The error output is merged in, so a failed scan
  # keeps the worktree instead of reading as "no process holds it".
  lsof_out=$(lsof +D "$path" 2>&1)
  if [ -n "$lsof_out" ]; then
    log "keep $path (a process holds it open, or the check reported an error)"
    return 0
  fi
  state=$(worktree_freshness "$path" "$worktree_stale_min")
  if [ "$state" != stale ]; then
    log "keep $path (changed within ${worktree_stale_min}m or unverifiable)"
    return 0
  fi
  size=$(dir_size_kib "$path")
  if [ "$dry_run" = 1 ]; then
    log "DRY-RUN would retire worktree $path (branch $branch)"
    retired_kib=$((retired_kib + ${size:-0}))
    return 0
  fi
  if git -C "$repo_root" worktree remove "$path" >/dev/null 2>&1; then
    retired=$((retired + 1))
    retired_kib=$((retired_kib + ${size:-0}))
    log "retired worktree $path (branch $branch, $(( ${size:-0} / 1024 ))MiB)"
  else
    log "keep $path (git worktree remove refused)"
  fi
}

# Retire the finished worktrees of one repository.
retire_repo_worktrees() {
  local repo_root="$1" path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    under_roots "$path" || continue
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "WARN: time budget ${max_seconds}s exhausted; remaining worktrees deferred to next run"
      return 0
    fi
    retire_worktree "$path"
  done <<EOF
$(git -C "$repo_root" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print substr($0,10)}')
EOF
}

# Retire superseded build-script output directories.
#
# Cargo keeps the build script output of every fingerprint it has seen, as
# `target/<profile>/build/<pkg>-<hash>/` or `target/<profile>/build/<pkg>/<hash>/`.
# When the fingerprint changes, the previous directory is orphaned: cargo never
# reads it again, but it still holds the incremental objects of that build
# (1.8 GiB for a single hoxay crate on device-mac). The newest variant per
# package is the live one.
#
# Only variants that are quiet for the same window as the rest of the artifact
# reclamation are removed, so a build that is running now keeps its output.
# The removal is precise: a directory cargo could still use is kept.
mtime_of() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

# When did cargo last work on this build output directory? The directory
# timestamp only changes when entries are added, while the fingerprint file
# inside it is rewritten on every build, so the fingerprint is the accurate
# signal for which generation is the live one.
activity_of() {
  local dir="$1" dir_mtime fingerprint_mtime
  dir_mtime="$(mtime_of "$dir")"
  if [ -f "$dir/fingerprint" ]; then
    fingerprint_mtime="$(mtime_of "$dir/fingerprint")"
    if [ "$fingerprint_mtime" -gt "$dir_mtime" ] 2>/dev/null; then
      printf '%s\n' "$fingerprint_mtime"
      return 0
    fi
  fi
  printf '%s\n' "$dir_mtime"
}

is_build_hash() {
  [[ "$1" =~ ^[0-9a-f]{16}$ ]]
}

retire_superseded_build_outputs() {
  local checkout="$1" base entry name hash pkg list sorted kept state removed
  removed=0
  for base in "$checkout"/target/*/build; do
    [ -d "$base" ] || continue
    list="$(mktemp)"
    # flat variants: <pkg>-<hash>/
    for entry in "$base"/*/; do
      [ -d "$entry" ] || continue
      name="${entry%/}"
      name="${name##*/}"
      hash="${name##*-}"
      is_build_hash "$hash" || continue
      pkg="${name%-*}"
      printf '%s	%s	%s
' "$pkg" "$(activity_of "$entry")" "$entry" >>"$list"
    done
    # nested variants: <pkg>/<hash>/
    for entry in "$base"/*/*/; do
      [ -d "$entry" ] || continue
      dir="${entry%/}"
      hash="${dir##*/}"
      is_build_hash "$hash" || continue
      pkg="${dir%/*}"
      pkg="${pkg##*/}"
      printf '%s	%s	%s
' "$pkg" "$(activity_of "$entry")" "$entry" >>"$list"
    done
    [ -s "$list" ] || { rm -f "$list"; continue; }
    sorted="$(sort -t"$(printf '	')" -k1,1 -k2,2nr "$list")"
    kept=""
    while IFS="$(printf '	')" read -r pkg _mtime path; do
      [ -n "$pkg" ] || continue
      case " $kept " in
        *" $pkg "*)
          state=$(freshness "$path" "$stale_min")
          [ "$state" = stale ] || continue
          rm -rf "$path" 2>/dev/null && removed=$((removed + 1))
          ;;
        *)
          kept="$kept $pkg"
          ;;
      esac
    done <<EOF
$sorted
EOF
    rm -f "$list"
  done
  if [ "$removed" -gt 0 ]; then
    log "retired $removed superseded build output directories under $checkout"
  fi
}

clean_checkout() {
  local checkout="$1" state d sz
  # Stale worktree metadata only; never touches branches or directories.
  if [ "$dry_run" != 1 ]; then
    git -C "$checkout" worktree prune >/dev/null 2>&1 \
      || printf 'warn: worktree prune failed for %s\n' "$checkout" >&2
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

  # Build outputs of a checkout that stays in place: drop the build script
  # directories cargo has already superseded.
  retire_superseded_build_outputs "$checkout"
}

retired=0
retired_kib=0
repo_roots=""

# Physical form of the configured roots, for comparing git-reported worktree
# paths with them.
roots_physical=""
for root in $roots; do
  physical=$(physical_path "$root") || continue
  roots_physical="$roots_physical$physical
"
done

# Remember the main clone of each repository under the roots, so the retirement
# phase visits every repository once instead of once per worktree.
collect_repo_root() {
  local checkout="$1" root known
  root=$(repo_root_of "$checkout") || return 0
  while IFS= read -r known; do
    [ "$known" = "$root" ] && return 0
  done <<EOF
$repo_roots
EOF
  repo_roots="$repo_roots$root
"
}

for root in $roots; do
  [ -d "$root" ] || continue
  # The root itself may be a checkout.
  if [ -e "$root/.git" ]; then
    clean_checkout "$root"
    collect_repo_root "$root"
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
    collect_repo_root "${child%/}"
  done
done

# Retire worktrees whose work is finished (pc-setup#414). Runs after the
# artifact phase so a checkout that still holds build output is not retired in
# the same run.
if [ "$retire_worktrees" = 1 ]; then
  while IFS= read -r repo_root; do
    [ -n "$repo_root" ] || continue
    retire_repo_worktrees "$repo_root"
  done <<EOF
$repo_roots
EOF
fi

total_gib=$(awk -v k="$kept_kib" 'BEGIN { printf "%.1f", k/1048576 }')
removed_gib=$(awk -v k="$removed_kib" 'BEGIN { printf "%.1f", k/1048576 }')
retired_gib=$(awk -v k="$retired_kib" 'BEGIN { printf "%.1f", k/1048576 }')
if [ $((kept_kib / 1048576)) -gt "$budget_gib" ]; then
  log "WARN: remaining regenerable build dirs total ${total_gib}GiB exceeds budget ${budget_gib}GiB"
else
  log "ok: remaining ${total_gib}GiB within budget ${budget_gib}GiB; reclaimed ${removed_gib}GiB this run"
fi
log "ok: retired ${retired} finished worktrees (${retired_gib}GiB); branches were kept"
