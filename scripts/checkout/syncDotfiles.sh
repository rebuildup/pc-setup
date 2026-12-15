#!/usr/bin/env bash
set -euo pipefail

repo_url="${DOTFILES_REPO_URL:-https://github.com/rebuildup/dotfiles.git}"
repo_ref="${DOTFILES_REF:-main}"
target_dir="${DOTFILES_DIR:-$HOME/.dotfiles}"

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
git_dir="$(git -C "$target_dir" rev-parse --path-format=absolute --git-dir 2>/dev/null || true)"
common_dir="$(git -C "$target_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
if [[ -z "$git_dir" || -z "$common_dir" ]]; then
  printf 'cannot determine git dirs for dotfiles checkout: %s\n' "$target_dir" >&2
  exit 1
fi
normalize_dir() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }
if [[ "$(normalize_dir "$git_dir")" != "$(normalize_dir "$common_dir")" ]]; then
  printf 'refusing to sync a linked git worktree as the deployment checkout: %s\n' "$target_dir" >&2
  exit 1
fi

current_origin="$(git -C "$target_dir" remote get-url origin 2>/dev/null || true)"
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
current_ref="$(git -C "$target_dir" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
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
# <gitdir>/dotfiles-update.lock serializes the checkout-MUTATING section
# against dotfiles' snippet-sync manifest transactions, which hold the
# same lock for their whole read->commit section. mkdir is the atomic
# primitive — macOS has no flock(1) — and the owner pid gives same-host
# liveness: a live owner's lock is waited on then refused, a dead
# owner's lock is reclaimed move-aside. This is a cooperative contract
# between the two regular writers; it does not block arbitrary
# non-cooperative writers (dotfiles detects those with a pre-commit
# consistency check instead).
checkout_lock_dir=""

checkout_lock_owner() {
  cat "$1/pid" 2>/dev/null || true
}

acquire_checkout_lock() {
  local gitdir="$1" owner aside
  local deadline=$((SECONDS + 15))
  checkout_lock_dir="$gitdir/dotfiles-update.lock"
  while :; do
    if mkdir "$checkout_lock_dir" 2>/dev/null; then
      printf '%s\n' "$$" >"$checkout_lock_dir/pid"
      return 0
    fi
    owner="$(checkout_lock_owner "$checkout_lock_dir")"
    if [[ -z "$owner" ]]; then
      # The holder may have created the directory and not yet written
      # its pid.
      sleep 1
      owner="$(checkout_lock_owner "$checkout_lock_dir")"
    fi
    # exec keeps the pid, so a re-executed copy finds its own lock.
    if [[ -n "$owner" && "$owner" == "$$" ]]; then
      return 0
    fi
    if [[ -n "$owner" ]] && kill -0 "$owner" 2>/dev/null; then
      if (( SECONDS >= deadline )); then
        printf 'dotfiles checkout update in progress; lock held by pid %s (%s)\n' "$owner" "$checkout_lock_dir" >&2
        return 1
      fi
      sleep 1
      continue
    fi
    # Stale or ownerless: move aside, then remove — but only when the
    # directory holds nothing but the contract's pid file; foreign
    # content is preserved in place.
    aside="$checkout_lock_dir.stale.$$.$RANDOM"
    if mv "$checkout_lock_dir" "$aside" 2>/dev/null; then
      if [[ -z "$(find "$aside" -mindepth 1 ! -name pid -print -quit 2>/dev/null)" ]]; then
        rm -rf "$aside"
      fi
      continue
    fi
    sleep 1
  done
}

release_checkout_lock() {
  if [[ -n "$checkout_lock_dir" && "$(checkout_lock_owner "$checkout_lock_dir")" == "$$" ]]; then
    local aside="$checkout_lock_dir.released.$$.$RANDOM"
    if mv "$checkout_lock_dir" "$aside" 2>/dev/null; then
      rm -rf "$aside"
    fi
  fi
  checkout_lock_dir=""
}

if ! acquire_checkout_lock "$git_dir"; then
  exit 1
fi
trap release_checkout_lock EXIT

# "Already up to date" is not convergence: a checkout ahead of (or diverged
# from) the published ref still satisfies merge --ff-only while carrying
# commits the distribution source does not have. Converge only succeeds
# when HEAD is the published commit or a strict ancestor of it — an ahead
# or diverged checkout is refused unchanged (rebuildup/pc-setup#537).
ahead="$(git -C "$target_dir" rev-list --count "origin/$repo_ref..HEAD")"
if [[ "$ahead" -gt 0 ]]; then
  printf 'dotfiles checkout is %s commit(s) ahead of origin/%s; refusing to treat an ahead or diverged checkout as converged: %s\n' \
    "$ahead" "$repo_ref" "$target_dir" >&2
  exit 1
fi

# With ahead == 0, HEAD is either the published commit or a strict ancestor,
# so only the fast-forward remains; there is no branch switch to race a
# concurrent checkout.
git -C "$target_dir" merge --ff-only "origin/$repo_ref"

if [[ ! -x "$target_dir/script/bootstrap" ]]; then
  printf 'dotfiles bootstrap is unavailable after sync: %s\n' "$target_dir/script/bootstrap" >&2
  exit 1
fi
