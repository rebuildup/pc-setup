#!/usr/bin/env bash
# Behavioural check for scripts/checkout/syncDotfiles.sh, the POSIX
# counterpart of syncDotfiles.ps1 (whose contract test is
# testSyncDotfiles.ps1). Covers the convergence rules and the shared
# checkout update lock (<gitdir>/dotfiles-update.lock) that serializes
# the merge --ff-only section against dotfiles' snippet-sync manifest
# transactions (rebuildup/pc-setup#545, dotfiles#360).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
sync_script="$repo_root/scripts/checkout/syncDotfiles.sh"

root="$(mktemp -d "${TMPDIR:-/tmp}/pc-setup-sync-dotfiles.XXXXXX")"
trap 'rm -rf "$root"' EXIT
origin="$root/origin"
checkout="$root/dotfiles"
seed="$root/seed"

# Windows git.exe cannot resolve MSYS /tmp paths stored as remote URLs,
# so on Git Bash remotes go through file:// URLs built from cygpath
# output; on POSIX the plain paths already work.
if command -v cygpath >/dev/null 2>&1; then
  origin_url="file:///$(cygpath -m "$origin")"
  seed_path="$(cygpath -m "$seed")"
  origin_path="$(cygpath -m "$origin")"
  checkout_path="$(cygpath -m "$checkout")"
else
  origin_url="file://$origin"
  seed_path="$seed"
  origin_path="$origin"
  checkout_path="$checkout"
fi

fail() { printf 'not ok    %s\n' "$1" >&2; exit 1; }

# A repository that looks like the dotfiles checkout: the bootstrap entry
# point has to exist because the sync refuses a checkout without it.
mkdir -p "$seed/script"
printf '#!/bin/sh\nexit 0\n' >"$seed/script/bootstrap"
chmod +x "$seed/script/bootstrap"
# A second child keeps the fixture free of the repository's
# single-child-directory structure guard, which runs on every git commit.
printf '# fixture\n' >"$seed/script/README.md"
git -C "$seed" init -q -b main
git -C "$seed" config user.email 'ci@example.invalid'
git -C "$seed" config user.name 'CI'
git -C "$seed" add -A
git -C "$seed" commit -qm 'seed'
git clone -q --bare "$seed_path" "$origin_path"
git -C "$seed" remote add origin "$origin_url"

git clone -q --branch main --single-branch "$origin_url" "$checkout_path"

# A release branch the origin moves main past, so the ff-only has work.
git -C "$seed" checkout -qb 'release/res-integration'
printf 'release\n' >"$seed/release.txt"
git -C "$seed" add -A
git -C "$seed" -c user.email='ci@example.invalid' -c user.name='CI' commit -qm 'release'
git -C "$seed" checkout -q main
printf 'newer\n' >"$seed/newer.txt"
git -C "$seed" add -A
git -C "$seed" -c user.email='ci@example.invalid' -c user.name='CI' commit -qm 'newer'
git -C "$seed" push -q origin main

out="$(DOTFILES_DIR="$checkout" DOTFILES_REPO_URL="$origin_url" DOTFILES_REF=main bash "$sync_script" 2>&1)" \
  || fail "syncDotfiles.sh exited nonzero on a clean checkout: $out"
[[ "$(git -C "$checkout" rev-parse HEAD)" == "$(git -C "$checkout" rev-parse origin/main)" ]] \
  || fail 'the checkout was not fast-forwarded to origin/main'
printf 'ok      a clean checkout fast-forwards to origin/main\n'

# A checkout with local changes is refused and the change is preserved.
printf 'local\n' >"$checkout/local-change.txt"
if DOTFILES_DIR="$checkout" DOTFILES_REPO_URL="$origin_url" DOTFILES_REF=main bash "$sync_script" >/dev/null 2>&1; then
  fail 'a dirty checkout must not be updated automatically'
fi
[[ -f "$checkout/local-change.txt" ]] || fail 'the local change was discarded'
rm -f "$checkout/local-change.txt"
printf 'ok      a dirty checkout is refused and its changes are preserved\n'

# A path that is not a git checkout is never overwritten.
not_a_repo="$root/not-a-repo"
mkdir -p "$not_a_repo"
printf 'keep\n' >"$not_a_repo/keep.txt"
if DOTFILES_DIR="$not_a_repo" DOTFILES_REPO_URL="$origin_url" DOTFILES_REF=main bash "$sync_script" >/dev/null 2>&1; then
  fail 'a non-git path must be refused'
fi
[[ -f "$not_a_repo/keep.txt" ]] || fail 'the non-git path was overwritten'
printf 'ok      a non-git path is refused and left untouched\n'

# The shared checkout update lock: a live owner makes the sync wait, and
# once the owner is gone the sync proceeds. The holder only needs to keep
# the directory and its pid file alive — it does not touch the checkout.
lock_dir="$checkout/.git/dotfiles-update.lock"
mkdir -p "$lock_dir"
sleep 30 & holder=$!
printf '%s\n' "$holder" >"$lock_dir/pid"
DOTFILES_DIR="$checkout" DOTFILES_REPO_URL="$origin_url" DOTFILES_REF=main bash "$sync_script" >/dev/null 2>&1 &
sync_pid=$!
sleep 2
kill -0 "$sync_pid" 2>/dev/null || fail 'the sync finished without waiting for the live lock owner'
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
rm -rf "$lock_dir"
if ! wait "$sync_pid"; then
  fail 'the sync did not converge after the lock was released'
fi
[[ ! -e "$lock_dir" ]] || fail 'the checkout update lock was left behind'
printf 'ok      the checkout update lock serializes the merge section\n'

# A dead owner's lock is reclaimed instead of waited out.
mkdir -p "$lock_dir"
sleep 0.2 & dead=$!
wait "$dead" 2>/dev/null || true
printf '%s\n' "$dead" >"$lock_dir/pid"
start=$SECONDS
DOTFILES_DIR="$checkout" DOTFILES_REPO_URL="$origin_url" DOTFILES_REF=main bash "$sync_script" >/dev/null 2>&1 \
  || fail 'the sync failed to reclaim a stale checkout update lock'
(( SECONDS - start < 10 )) || fail 'the sync waited out a dead lock owner'
[[ ! -e "$lock_dir" ]] || fail 'the reclaimed lock was left behind'
printf 'ok      a dead lock owner is reclaimed without a stale wait\n'

printf 'ok      dotfiles sync rules verified\n'
