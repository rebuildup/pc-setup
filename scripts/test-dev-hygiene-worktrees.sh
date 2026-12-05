#!/usr/bin/env bash
# Regression test for the worktree retirement phase of scripts/dev-hygiene.sh
# (pc-setup#414 / ADR-0034).
#
# A finished worktree is retired only when every gate holds. The test drives
# the gates with a stub `gh` (no open pull request) and a stub `lsof` (no
# process holds the directory), and checks that a worktree with uncommitted
# work or with unpushed commits is kept.
set -uo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
hygiene_script="$repo_root/scripts/dev-hygiene.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

tmp="$(mktemp -d)" || fail "mktemp failed"
trap 'rm -rf "$tmp"' EXIT

stub_bin="$tmp/bin"
mkdir -p "$stub_bin"
cat >"$stub_bin/gh" <<'SH'
#!/usr/bin/env bash
# Stub for the GitHub CLI: the test repositories have no open pull request.
if [ "$1" = "pr" ] && [ "$2" = "list" ]; then
  exit 0
fi
exit 1
SH
cat >"$stub_bin/lsof" <<'SH'
#!/usr/bin/env bash
# Stub for lsof: no process holds any directory open.
exit 0
SH
chmod +x "$stub_bin/gh" "$stub_bin/lsof"

git_init() {
  local repo="$1"
  git -c init.defaultBranch=main init -q "$repo" || fail "git init failed for $repo"
  git -C "$repo" config user.email dev-hygiene-test@example.invalid
  git -C "$repo" config user.name "dev-hygiene test"
  git -C "$repo" remote add origin https://github.com/example/demo.git
}

# Make a directory look untouched for longer than the retirement window.
age_dir() {
  find "$1" -exec touch -t 202001010000 {} + 2>/dev/null || true
}

run_hygiene() {
  PATH="$stub_bin:$PATH" \
    DEV_HYGIENE_ROOTS="$tmp/work" \
    DEV_HYGIENE_STALE_MIN=0 \
    DEV_HYGIENE_DIR_MIN=0 \
    DEV_HYGIENE_BUDGET_GIB=4096 \
    DEV_HYGIENE_MAX_SECONDS=120 \
    DEV_HYGIENE_WORKTREE_STALE_MIN=2880 \
    bash "$hygiene_script"
}

mkdir -p "$tmp/work"

# Case 1: a finished worktree whose commits reached a remote branch.
finished_repo="$tmp/work/finished"
git_init "$finished_repo"
printf 'source\n' >"$finished_repo/main.txt"
git -C "$finished_repo" add -A
git -C "$finished_repo" commit -q -m "initial" || fail "commit failed"
git -C "$finished_repo" worktree add -q "$tmp/work/finished-wt" -b feature
printf 'feature\n' >"$tmp/work/finished-wt/feature.txt"
git -C "$tmp/work/finished-wt" add -A
git -C "$tmp/work/finished-wt" commit -q -m "feature" || fail "worktree commit failed"
git -C "$finished_repo" update-ref refs/remotes/origin/feature \
  "$(git -C "$tmp/work/finished-wt" rev-parse HEAD)"
age_dir "$tmp/work/finished-wt"

# Case 2: a worktree with uncommitted work must be kept.
dirty_repo="$tmp/work/dirty"
git_init "$dirty_repo"
printf 'source\n' >"$dirty_repo/main.txt"
git -C "$dirty_repo" add -A
git -C "$dirty_repo" commit -q -m "initial" || fail "commit failed"
git -C "$dirty_repo" worktree add -q "$tmp/work/dirty-wt" -b feature
printf 'work in progress\n' >"$tmp/work/dirty-wt/feature.txt"
git -C "$dirty_repo" update-ref refs/remotes/origin/feature \
  "$(git -C "$tmp/work/dirty-wt" rev-parse HEAD)"
age_dir "$tmp/work/dirty-wt"

# Case 3: a worktree whose commits are only local must be kept.
local_repo="$tmp/work/local"
git_init "$local_repo"
printf 'source\n' >"$local_repo/main.txt"
git -C "$local_repo" add -A
git -C "$local_repo" commit -q -m "initial" || fail "commit failed"
git -C "$local_repo" worktree add -q "$tmp/work/local-wt" -b feature
printf 'feature\n' >"$tmp/work/local-wt/feature.txt"
git -C "$tmp/work/local-wt" add -A
git -C "$tmp/work/local-wt" commit -q -m "feature" || fail "worktree commit failed"
age_dir "$tmp/work/local-wt"

run_hygiene >"$tmp/hygiene.log" 2>&1 || fail "dev-hygiene.sh exited non-zero"

# The finished worktree is retired.
[ -d "$tmp/work/finished-wt" ] &&
  fail "dev-hygiene did not retire the finished worktree"

# The branch and its commit stay reachable.
git -C "$finished_repo" rev-parse --verify feature >/dev/null 2>&1 ||
  fail "dev-hygiene removed the branch of the retired worktree"

# A worktree with uncommitted work stays.
[ -d "$tmp/work/dirty-wt" ] ||
  fail "dev-hygiene retired a worktree with uncommitted work"

# A worktree with local-only commits stays.
[ -d "$tmp/work/local-wt" ] ||
  fail "dev-hygiene retired a worktree whose commits are not on a remote branch"

# The retirement can be turned off.
mkdir -p "$tmp/work2"
git_init "$tmp/work2/repo"
printf 'source\n' >"$tmp/work2/repo/main.txt"
git -C "$tmp/work2/repo" add -A
git -C "$tmp/work2/repo" commit -q -m "initial" || fail "commit failed"
git -C "$tmp/work2/repo" worktree add -q "$tmp/work2/wt" -b feature
printf 'feature\n' >"$tmp/work2/wt/feature.txt"
git -C "$tmp/work2/wt" add -A
git -C "$tmp/work2/wt" commit -q -m "feature" || fail "worktree commit failed"
git -C "$tmp/work2/repo" update-ref refs/remotes/origin/feature \
  "$(git -C "$tmp/work2/wt" rev-parse HEAD)"
age_dir "$tmp/work2/wt"
PATH="$stub_bin:$PATH" \
  DEV_HYGIENE_ROOTS="$tmp/work2" \
  DEV_HYGIENE_STALE_MIN=0 \
  DEV_HYGIENE_DIR_MIN=0 \
  DEV_HYGIENE_BUDGET_GIB=4096 \
  DEV_HYGIENE_MAX_SECONDS=120 \
  DEV_HYGIENE_RETIRE_WORKTREES=0 \
  bash "$hygiene_script" >>"$tmp/hygiene.log" 2>&1 || fail "dev-hygiene.sh exited non-zero"
[ -d "$tmp/work2/wt" ] ||
  fail "dev-hygiene retired a worktree while retirement was disabled"

grep -q "retired worktree" "$tmp/hygiene.log" ||
  fail "dev-hygiene did not report the retired worktree"

printf 'ok: dev-hygiene retires finished worktrees and keeps every other one\n'
