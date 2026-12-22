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
trap 'rm -rf "$root" || printf "warn: could not remove fixture dir %s\n" "$root" >&2' EXIT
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
# Fixture commits are not project commits; keep an ambient global
# core.hooksPath (e.g. the installed guard hook) from auditing them.
git -C "$seed" config core.hooksPath "$seed/.no-hooks"
git -C "$seed" add -A
git -C "$seed" commit -qm 'seed'
git clone -q --bare "$seed_path" "$origin_path"
git -C "$seed" remote add origin "$origin_url"

git clone -q --branch main --single-branch "$origin_url" "$checkout_path"
# Clones do not inherit the seed's repo-local config; isolate this
# fixture checkout from an ambient global core.hooksPath as well.
git -C "$checkout_path" config core.hooksPath "$checkout_path/.no-hooks"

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

# The shared checkout update lock (<gitdir>/dotfiles-update.lock) is a
# regular file carrying an OS advisory lock — flock(2), the same
# primitive dotfiles' snippet-sync holds. perl is the holder here for
# the same reason syncDotfiles.sh uses it: flock(1) is not guaranteed
# (macOS has none) while perl is base system.
lock_file="$checkout/.git/dotfiles-update.lock"
perl -MFcntl=:flock -e 'my ($f,$s)=@ARGV; open my $h,">>",$f or die; flock($h,LOCK_EX) or die; sleep $s' \
  "$lock_file" 30 &
holder=$!
sleep 1
DOTFILES_DIR="$checkout" DOTFILES_REPO_URL="$origin_url" DOTFILES_REF=main bash "$sync_script" >/dev/null 2>&1 &
sync_pid=$!
sleep 3
kill -0 "$sync_pid" 2>/dev/null || fail 'the sync finished without waiting for the live lock owner'
# Releasing the holder (kill is enough — the kernel drops the flock)
# lets the waiting sync converge.
kill "$holder" 2>/dev/null \
  || printf 'warn: could not kill lock holder %s\n' "$holder" >&2
# The holder was killed on purpose; wait must report SIGTERM (143) or a
# clean exit, and anything else is a real anomaly worth failing on.
wait "$holder" 2>/dev/null || [[ $? -eq 143 ]]
if ! wait "$sync_pid"; then
  fail 'the sync did not converge after the lock was released'
fi
[[ -f "$lock_file" ]] || fail 'the checkout update lock file was removed'
printf 'ok      the checkout update lock serializes the merge section\n'

# A holder KILLED while holding the lock releases it immediately — the
# kernel owns the lifetime, so there is no stale wait and no window for
# double ownership.
perl -MFcntl=:flock -e 'my ($f,$s)=@ARGV; open my $h,">>",$f or die; flock($h,LOCK_EX) or die; sleep $s' \
  "$lock_file" 30 &
holder=$!
sleep 1
kill "$holder" 2>/dev/null \
  || printf 'warn: could not kill lock holder %s\n' "$holder" >&2
# The holder was killed on purpose; wait must report SIGTERM (143) or a
# clean exit, and anything else is a real anomaly worth failing on.
wait "$holder" 2>/dev/null || [[ $? -eq 143 ]]
start=$SECONDS
DOTFILES_DIR="$checkout" DOTFILES_REPO_URL="$origin_url" DOTFILES_REF=main bash "$sync_script" >/dev/null 2>&1 \
  || fail 'the sync failed after the lock holder was killed'
(( SECONDS - start < 10 )) || fail 'the sync waited out a dead lock holder'
[[ -f "$lock_file" ]] || fail 'the lock file was removed'
printf 'ok      a killed lock holder releases the OS lock immediately\n'

# The lock must be held for the WHOLE merge section. A post-merge hook
# that drops a sentinel and sleeps keeps the merge in flight; a
# contender that tries while the sentinel window is open must be
# refused, and only succeed once the sync has finished. This is the
# regression guard for the exec-based helper dropping the flock when
# it re-executed the merge section (the kernel lock dies with the
# process image that took it).
printf 'newer-still\n' >"$seed/newer-still.txt"
git -C "$seed" add -A
git -C "$seed" -c user.email='ci@example.invalid' -c user.name='CI' commit -qm 'newer-still'
git -C "$seed" push -q origin main

sentinel="$root/merge-in-flight"
hooks_dir="$checkout/.git/hooks"
mkdir -p "$hooks_dir"
printf '#!/bin/sh\ntouch "%s"\nsleep 3\n' "$sentinel" >"$hooks_dir/post-merge"
chmod +x "$hooks_dir/post-merge"

# Point the sync's git at the fixture hooks dir so a machine-level
# core.hooksPath cannot bypass the sentinel hook.
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath \
GIT_CONFIG_VALUE_0="$hooks_dir" \
  DOTFILES_DIR="$checkout" DOTFILES_REPO_URL="$origin_url" DOTFILES_REF=main \
  bash "$sync_script" >/dev/null 2>&1 &
sync_pid=$!
for _ in $(seq 1 100); do
  [[ -f "$sentinel" ]] && break
  kill -0 "$sync_pid" 2>/dev/null || break
  sleep 0.1
done
[[ -f "$sentinel" ]] || { wait "$sync_pid" 2>/dev/null || printf 'note: abandoned sync pid %s wait status %s\n' "$sync_pid" "$?" >&2; fail 'the merge section never ran the post-merge hook'; }
if perl -MFcntl=:flock -e 'my ($f)=@ARGV; open my $h,">>",$f or die; exit(flock($h,LOCK_EX|LOCK_NB)?0:1)' \
  "$lock_file"; then
  fail 'a contender acquired the checkout lock while the merge section was still running'
fi
wait "$sync_pid" || fail 'the sync failed during the held-lock merge'
perl -MFcntl=:flock -e 'my ($f)=@ARGV; open my $h,">>",$f or die; exit(flock($h,LOCK_EX|LOCK_NB)?0:1)' \
  "$lock_file" || fail 'the checkout lock stayed held after the sync finished'
printf 'ok      the checkout lock is held for the whole merge section\n'

# Preflight runs BEFORE lock acquisition, so a tree that was clean at
# preflight can become dirty while the sync waits — e.g. a snippet edit
# completing mid-transaction. The merge section re-verifies cleanliness
# under the lock and must refuse, preserving the late change.
printf 'late\n' >"$seed/late.txt"
git -C "$seed" add -A
git -C "$seed" -c user.email='ci@example.invalid' -c user.name='CI' commit -qm 'late'
git -C "$seed" push -q origin main

perl -MFcntl=:flock -e 'my ($f,$s)=@ARGV; open my $h,">>",$f or die; flock($h,LOCK_EX) or die; sleep $s' \
  "$lock_file" 30 &
holder=$!
sleep 1
DOTFILES_DIR="$checkout" DOTFILES_REPO_URL="$origin_url" DOTFILES_REF=main bash "$sync_script" >/dev/null 2>&1 &
sync_pid=$!
sleep 2
printf 'appeared during the wait\n' >"$checkout/late-change.txt"
kill "$holder" 2>/dev/null \
  || printf 'warn: could not kill lock holder %s\n' "$holder" >&2
# The holder was killed on purpose; wait must report SIGTERM (143) or a
# clean exit, and anything else is a real anomaly worth failing on.
wait "$holder" 2>/dev/null || [[ $? -eq 143 ]]
if wait "$sync_pid"; then
  fail 'a checkout dirtied during the lock wait must be refused'
fi
[[ -f "$checkout/late-change.txt" ]] || fail 'the late local change was discarded'
[[ "$(git -C "$checkout" rev-parse HEAD)" != "$(git -C "$checkout" rev-parse origin/main)" ]] \
  || fail 'the refused sync still fast-forwarded the checkout'
rm -f "$checkout/late-change.txt"
printf 'ok      a checkout dirtied during the lock wait is refused, changes preserved\n'

printf 'ok      dotfiles sync rules verified\n'
