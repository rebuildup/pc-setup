#!/usr/bin/env bash
# Regression test for the worktree retirement phase of scripts/dev-hygiene.sh
# (pc-setup#414 / ADR-0034).
#
# A finished worktree is retired only when every gate holds. The test drives
# the gates with stubs for `gh` (open pull request or none) and `lsof` (a
# process holds the directory or none), and checks that a worktree with
# uncommitted work, with unpushed commits, with an ignored file that is not
# regenerable build output, with an open pull request, or with an open file
# handle is kept.
set -uo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
hygiene_script="$repo_root/scripts/dev-hygiene.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

tmp="$(mktemp -d)" || fail "mktemp failed"
trap 'rm -rf "$tmp"' EXIT

# Stubs. `gh` reports an open pull request in the "open" variant, `lsof`
# reports an open file handle in the "used" variant.
make_stubs() {
  local dir="$1"
  local gh_mode="$2"
  local lsof_mode="$3"
  mkdir -p "$dir"
  cat >"$dir/gh" <<SH
#!/usr/bin/env bash
if [ "\$1" = "pr" ] && [ "\$2" = "list" ]; then
  [ "$gh_mode" = open ] && printf '4242\n'
  exit 0
fi
exit 1
SH
  cat >"$dir/lsof" <<SH
#!/usr/bin/env bash
[ "$lsof_mode" = used ] && printf 'COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nbash 1 user 9r REG 1,1 1 1 /dev/null\n'
exit 0
SH
  chmod +x "$dir/gh" "$dir/lsof"
}

git_init() {
  local repo="$1"
  git -c init.defaultBranch=main init -q "$repo" || fail "git init failed for $repo"
  git -C "$repo" config user.email dev-hygiene-test@example.invalid
  git -C "$repo" config user.name "dev-hygiene test"
  git -C "$repo" remote add origin https://github.com/example/demo.git
  # Fixture commits are not project commits; keep an ambient global
  # core.hooksPath (e.g. the installed guard hook) from auditing them.
  git -C "$repo" config core.hooksPath "$repo/.no-hooks"
}

# Make a directory look untouched for longer than the retirement window.
age_dir() {
  find "$1" -exec touch -t 202001010000 {} + 2>/dev/null \
    || printf 'warn: could not backdate %s\n' "$1" >&2
}

# Create a repository with one linked worktree on branch "feature" whose commit
# reached refs/remotes/origin/feature. Prints the worktree path.
make_worktree() {
  local base="$1"
  local name="$2"
  local repo="$base/$name-repo"
  local wt="$base/$name-wt"
  git_init "$repo"
  printf 'source\n' >"$repo/main.txt"
  printf 'node_modules/\n*.local\n' >"$repo/.gitignore"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "initial" || fail "commit failed"
  git -C "$repo" worktree add -q "$wt" -b feature
  printf 'feature\n' >"$wt/feature.txt"
  git -C "$wt" add -A
  git -C "$wt" commit -q -m "feature" || fail "worktree commit failed"
  git -C "$repo" update-ref refs/remotes/origin/feature \
    "$(git -C "$wt" rev-parse HEAD)"
  age_dir "$wt"
  printf '%s\n' "$wt"
}

run_hygiene() {
  local stub_dir="$1"
  local root="$2"
  local retire="$3"
  PATH="$stub_dir:$PATH" \
    DEV_HYGIENE_ROOTS="$root" \
    DEV_HYGIENE_STALE_MIN=0 \
    DEV_HYGIENE_DIR_MIN=0 \
    DEV_HYGIENE_BUDGET_GIB=4096 \
    DEV_HYGIENE_MAX_SECONDS=120 \
    DEV_HYGIENE_WORKTREE_STALE_MIN=2880 \
    DEV_HYGIENE_RETIRE_WORKTREES="$retire" \
    bash "$hygiene_script"
}

stubs_none="$tmp/stubs-none"
stubs_open_pr="$tmp/stubs-open-pr"
stubs_used="$tmp/stubs-used"
make_stubs "$stubs_none" none none
make_stubs "$stubs_open_pr" open none
make_stubs "$stubs_used" none used

log_file="$tmp/hygiene.log"

# --- roots that must stay untouched ------------------------------------
mkdir -p "$tmp/work-openpr" "$tmp/work-used" "$tmp/work-disabled"

open_pr_wt="$(make_worktree "$tmp/work-openpr" openpr)"
used_wt="$(make_worktree "$tmp/work-used" used)"
disabled_wt="$(make_worktree "$tmp/work-disabled" disabled)"

run_hygiene "$stubs_open_pr" "$tmp/work-openpr" 1 >>"$log_file" 2>&1 ||
  fail "dev-hygiene.sh exited non-zero"
run_hygiene "$stubs_used" "$tmp/work-used" 1 >>"$log_file" 2>&1 ||
  fail "dev-hygiene.sh exited non-zero"
run_hygiene "$stubs_none" "$tmp/work-disabled" 0 >>"$log_file" 2>&1 ||
  fail "dev-hygiene.sh exited non-zero"

[ -d "$open_pr_wt" ] ||
  fail "dev-hygiene retired a worktree with an open pull request"
[ -d "$used_wt" ] ||
  fail "dev-hygiene retired a worktree a process still holds open"
[ -d "$disabled_wt" ] ||
  fail "dev-hygiene retired a worktree while retirement was disabled"

# --- roots where exactly one worktree may be retired ---------------------
mkdir -p "$tmp/work"
finished_wt="$(make_worktree "$tmp/work" finished)"
# An ignored build-output directory does not block the retirement.
mkdir -p "$finished_wt/node_modules/pkg"
printf 'installed\n' >"$finished_wt/node_modules/pkg/index.js"
age_dir "$finished_wt"

# An ignored file that is not regenerable build output keeps the worktree.
ignored_wt="$(make_worktree "$tmp/work" ignored)"
printf 'SECRET=1\n' >"$ignored_wt/.env.local"
age_dir "$ignored_wt"

# An ignored directory that is not regenerable output keeps the worktree too.
ignored_dir_wt="$(make_worktree "$tmp/work" ignoreddir)"
mkdir -p "$ignored_dir_wt/evidence"
printf 'run log\n' >"$ignored_dir_wt/evidence/run.log"
age_dir "$ignored_dir_wt"

# Uncommitted work keeps the worktree.
dirty_repo="$tmp/work/dirty-repo"
git_init "$dirty_repo"
printf 'source\n' >"$dirty_repo/main.txt"
printf '# fixture\n' >"$dirty_repo/.gitignore"
git -C "$dirty_repo" add -A
git -C "$dirty_repo" commit -q -m "initial" || fail "commit failed"
git -C "$dirty_repo" worktree add -q "$tmp/work/dirty-wt" -b feature
printf 'work in progress\n' >"$tmp/work/dirty-wt/feature.txt"
git -C "$dirty_repo" update-ref refs/remotes/origin/feature \
  "$(git -C "$tmp/work/dirty-wt" rev-parse HEAD)"
age_dir "$tmp/work/dirty-wt"

# Commits that exist only locally keep the worktree.
local_repo="$tmp/work/local-repo"
git_init "$local_repo"
printf 'source\n' >"$local_repo/main.txt"
printf '# fixture\n' >"$local_repo/.gitignore"
git -C "$local_repo" add -A
git -C "$local_repo" commit -q -m "initial" || fail "commit failed"
git -C "$local_repo" worktree add -q "$tmp/work/local-wt" -b feature
printf 'feature\n' >"$tmp/work/local-wt/feature.txt"
git -C "$tmp/work/local-wt" add -A
git -C "$tmp/work/local-wt" commit -q -m "feature" || fail "worktree commit failed"
age_dir "$tmp/work/local-wt"

run_hygiene "$stubs_none" "$tmp/work" 1 >>"$log_file" 2>&1 ||
  fail "dev-hygiene.sh exited non-zero"

# The finished worktree is retired.
[ -d "$finished_wt" ] &&
  fail "dev-hygiene did not retire the finished worktree"

# The branch and its commit stay reachable.
git -C "$tmp/work/finished-repo" rev-parse --verify feature >/dev/null 2>&1 ||
  fail "dev-hygiene removed the branch of the retired worktree"

# Every other worktree stays.
[ -d "$ignored_wt" ] ||
  fail "dev-hygiene retired a worktree with an ignored file that is not build output"
[ -d "$ignored_dir_wt" ] ||
  fail "dev-hygiene retired a worktree with an ignored directory that is not build output"
[ -d "$tmp/work/dirty-wt" ] ||
  fail "dev-hygiene retired a worktree with uncommitted work"
[ -d "$tmp/work/local-wt" ] ||
  fail "dev-hygiene retired a worktree whose commits are not on a remote branch"

grep -q "retired worktree" "$log_file" ||
  fail "dev-hygiene did not report the retired worktree"

printf 'ok: dev-hygiene retires finished worktrees and keeps every other one\n'
