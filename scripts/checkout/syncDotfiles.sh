#!/usr/bin/env bash
set -euo pipefail

repo_url="${DOTFILES_REPO_URL:-https://github.com/rebuildup/dotfiles.git}"
repo_ref="${DOTFILES_REF:-main}"
target_dir="${DOTFILES_DIR:-$HOME/.dotfiles}"
checkout_lock_wait_s=15

# The checkout-mutating section (ahead-check + merge --ff-only + bootstrap
# verification). Runs either in this process or in the re-executed copy
# that holds the checkout update lock — see below.
converge_merge_section() {
  # Re-verify inside the lock: the preflight checks above ran BEFORE
  # lock acquisition, and a cooperative writer (e.g. a snippet edit
  # that was mid-transaction while this sync waited) may have changed
  # the tree during the wait. The authoritative cleanliness check for
  # the merge is the one taken here, under the lock.
  if [[ -n "$(git -C "$target_dir" status --porcelain)" ]]; then
    printf 'existing dotfiles checkout has local changes; refusing automatic update: %s\n' "$target_dir" >&2
    git -C "$target_dir" status --short >&2
    return 1
  fi

  # "Already up to date" is not convergence: a checkout ahead of (or
  # diverged from) the published ref still satisfies merge --ff-only
  # while carrying commits the distribution source does not have.
  # Converge only succeeds when HEAD is the published commit or a strict
  # ancestor of it — an ahead or diverged checkout is refused unchanged
  # (rebuildup/pc-setup#537).
  local ahead
  ahead="$(git -C "$target_dir" rev-list --count "origin/$repo_ref..HEAD")"
  if [[ "$ahead" -gt 0 ]]; then
    printf 'dotfiles checkout is %s commit(s) ahead of origin/%s; refusing to treat an ahead or diverged checkout as converged: %s\n' \
      "$ahead" "$repo_ref" "$target_dir" >&2
    return 1
  fi

  # With ahead == 0, HEAD is either the published commit or a strict
  # ancestor, so only the fast-forward remains; there is no branch
  # switch to race a concurrent checkout.
  git -C "$target_dir" merge --ff-only "origin/$repo_ref"

  if [[ ! -x "$target_dir/script/bootstrap" ]]; then
    printf 'dotfiles bootstrap is unavailable after sync: %s\n' "$target_dir/script/bootstrap" >&2
    return 1
  fi
}

# Internal re-entry: the perl wrapper below already holds the checkout
# update lock and marked the environment. Without the marker this mode
# is refused so the locked section can never run unlocked.
if [[ "${1:-}" == "--checkout-merge" ]]; then
  if [[ "${DOTFILES_CHECKOUT_LOCK_HELD:-}" != "1" ]]; then
    printf 'internal error: --checkout-merge requires the checkout update lock\n' >&2
    exit 2
  fi
  converge_merge_section
  exit
fi

if [[ ! -e "$target_dir" ]]; then
  printf 'cloning dotfiles (%s) -> %s\n' "$repo_ref" "$target_dir"
  mkdir -p "$(dirname "$target_dir")"
  git clone --branch "$repo_ref" --single-branch "$repo_url" "$target_dir"
  exit 0
fi

if [[ ! -d "$target_dir/.git" ]]; then
  printf 'refusing to overwrite non-git dotfiles path: %s\n' "$target_dir" >&2
  exit 1
fi

# Preflight (rebuildup/dotfiles#375, rebuildup/pc-setup#537): ~/.dotfiles is
# the production deployment checkout. A linked git worktree belongs to
# ticket development and must never be synchronized as the deployment —
# the same git-dir vs git-common-dir test the dotfiles deployment entries
# use. Converge records the refusal and moves on; it never repairs it.
git_dir="$(git -C "$target_dir" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || git_dir=""
common_dir="$(git -C "$target_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common_dir=""
if [[ -z "$git_dir" || -z "$common_dir" ]]; then
  printf 'cannot determine git dirs for dotfiles checkout: %s\n' "$target_dir" >&2
  exit 1
fi
normalize_dir() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }
if [[ "$(normalize_dir "$git_dir")" != "$(normalize_dir "$common_dir")" ]]; then
  printf 'refusing to sync a linked git worktree as the deployment checkout: %s\n' "$target_dir" >&2
  exit 1
fi

current_origin="$(git -C "$target_dir" remote get-url origin 2>/dev/null)" || current_origin=""
if [[ "$current_origin" != "$repo_url" ]]; then
  printf 'existing dotfiles checkout has unexpected origin: %s\n' "$current_origin" >&2
  exit 1
fi

if [[ -n "$(git -C "$target_dir" status --porcelain)" ]]; then
  printf 'existing dotfiles checkout has local changes; refusing automatic update: %s\n' "$target_dir" >&2
  git -C "$target_dir" status --short >&2
  exit 1
fi

# The deployment checkout must already be on the contract ref. Converge
# verifies rather than switches: silently moving the checkout onto another
# branch is what let an hourly converge pull a release-candidate deployment
# back to main (rebuildup/dotfiles#375). A checkout on an unexpected ref is
# recorded as an error and left for a human/agent decision.
current_ref="$(git -C "$target_dir" symbolic-ref --quiet --short HEAD 2>/dev/null)" || current_ref=""
if [[ "$current_ref" != "$repo_ref" ]]; then
  printf 'existing dotfiles checkout is on %s, expected %s; refusing to switch branches automatically\n' \
    "${current_ref:-detached HEAD}" "$repo_ref" >&2
  exit 1
fi

printf 'updating existing dotfiles checkout to %s\n' "$repo_ref"

remote_tracking_ref="refs/remotes/origin/$repo_ref"
fetch_refspec="+refs/heads/$repo_ref:$remote_tracking_ref"

if ! grep -Fxq "$fetch_refspec" < <(git -C "$target_dir" config --get-all remote.origin.fetch); then
  git -C "$target_dir" config --add remote.origin.fetch "$fetch_refspec"
fi

git -C "$target_dir" fetch origin "$fetch_refspec"

# Checkout-scoped update lock (rebuildup/pc-setup#545, dotfiles#360):
# <gitdir>/dotfiles-update.lock is a regular FILE carrying an OS-level
# advisory lock — flock(2), the same primitive dotfiles' snippet-sync
# holds via fcntl.flock on POSIX and msvcrt.locking/LockFile on Windows.
# The kernel releases the lock when the holding process dies, so there
# is no pid file, no stale-reclaim protocol, and no window in which a
# second writer can believe it owns the lock — a crashed or killed
# holder can never produce double ownership. The file is created once
# and never deleted; a failed acquisition leaves it untouched.
#
# bash cannot hold flock(2) itself and macOS has no flock(1), so the
# merge section runs in a child process: perl (base system on Ubuntu
# and macOS) acquires the lock with a bounded wait, forks, and the
# PARENT stays alive holding the fd while the child runs
# `bash "$0" --checkout-merge`. The parent must NOT exec — perl marks
# its filehandles close-on-exec, so an exec'd image would silently drop
# the lock and run the merge section unprotected (verified: a contender
# acquires immediately while the "holder" merges). fork+waitpid keeps
# the open file description — and therefore the flock — alive for the
# whole merge. This is a cooperative contract between the two regular
# writers — it does not block arbitrary non-cooperative writers, which
# dotfiles detects with its pre-commit consistency check instead.
bash_exe="${BASH:-bash}"
perl -MFcntl=:flock -e '
  my ($file, $wait, $bash, $script) = @ARGV;
  open(my $fh, ">>", $file) or die "cannot open $file: $!\n";
  my $deadline = time() + $wait;
  until (flock($fh, LOCK_EX | LOCK_NB)) {
    die "checkout update lock not acquired within ${wait}s: $file\n" if time() >= $deadline;
    select undef, undef, undef, 0.1;
  }
  my $pid = fork();
  die "fork failed: $!\n" unless defined $pid;
  if ($pid == 0) {
    $ENV{DOTFILES_CHECKOUT_LOCK_HELD} = "1";
    exec $bash, $script, "--checkout-merge";
    die "exec failed: $!\n";
  }
  waitpid($pid, 0);
  my $status = $?;
  exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
' "$git_dir/dotfiles-update.lock" "$checkout_lock_wait_s" "$bash_exe" "$0"
