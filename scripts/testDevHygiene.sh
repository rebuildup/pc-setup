#!/usr/bin/env bash
# Regression test for scripts/dev-hygiene.sh (pc-setup#411 / ADR-0034).
#
# The contract under test: dev-hygiene reclaims regenerable build output only.
# A build-output directory that the checkout tracks is repository content, not
# regenerable output, so it must survive and leave the worktree clean.
set -uo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
hygiene_script="$repo_root/scripts/dev-hygiene.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

if [ ! -f "$hygiene_script" ]; then
  fail "dev-hygiene.sh not found at $hygiene_script"
fi

tmp="$(mktemp -d)" || fail "mktemp failed"
trap 'rm -rf "$tmp"' EXIT

git_init() {
  local repo="$1"
  git -c init.defaultBranch=main init -q "$repo" || fail "git init failed for $repo"
  git -C "$repo" config user.email dev-hygiene-test@example.invalid
  git -C "$repo" config user.name "dev-hygiene test"
  # Fixture commits are not project commits; keep an ambient global
  # core.hooksPath (e.g. the installed guard hook) from auditing them.
  git -C "$repo" config core.hooksPath "$repo/.no-hooks"
}

run_hygiene() {
  DEV_HYGIENE_ROOTS="$tmp" \
    DEV_HYGIENE_STALE_MIN=0 \
    DEV_HYGIENE_DIR_MIN=0 \
    DEV_HYGIENE_BUDGET_GIB=4096 \
    DEV_HYGIENE_MAX_SECONDS=120 \
    bash "$hygiene_script"
}

# Case 1: the checkout commits its own build output.
tracked_repo="$tmp/tracked-checkout"
mkdir -p "$tracked_repo/target/debug" "$tracked_repo/node_modules/pkg" "$tracked_repo/src"
git_init "$tracked_repo"
printf 'node_modules/\n' >"$tracked_repo/.gitignore"
printf 'source\n' >"$tracked_repo/src/main.txt"
printf 'source\n' >"$tracked_repo/src/extra.txt"
printf 'committed build output\n' >"$tracked_repo/target/debug/tracked.txt"
printf 'committed build output\n' >"$tracked_repo/target/debug/extra.txt"
printf 'committed build output\n' >"$tracked_repo/target/release.txt"
printf 'installed package\n' >"$tracked_repo/node_modules/pkg/index.js"
git -C "$tracked_repo" add .gitignore src/main.txt src/extra.txt target/debug/tracked.txt target/debug/extra.txt target/release.txt
git -C "$tracked_repo" commit -q -m "initial" || fail "commit failed"

# Case 2: an ordinary checkout whose build output is untracked.
plain_repo="$tmp/plain-checkout"
mkdir -p "$plain_repo/target/debug" "$plain_repo/node_modules/pkg" "$plain_repo/src"
git_init "$plain_repo"
printf 'node_modules/\n' >"$plain_repo/.gitignore"
printf 'source\n' >"$plain_repo/src/main.txt"
printf 'source\n' >"$plain_repo/src/extra.txt"
printf 'build output\n' >"$plain_repo/target/debug/build.txt"
printf 'installed package\n' >"$plain_repo/node_modules/pkg/index.js"
git -C "$plain_repo" add .gitignore src/main.txt src/extra.txt
git -C "$plain_repo" commit -q -m "initial" || fail "commit failed"

run_hygiene >"$tmp/hygiene.log" 2>&1 || fail "dev-hygiene.sh exited non-zero"

# The tracked build output must survive.
[ -f "$tracked_repo/target/debug/tracked.txt" ] ||
  fail "dev-hygiene deleted tracked build output in $tracked_repo"

# The tracked checkout must stay clean: no phantom deletions.
tracked_status="$(git -C "$tracked_repo" status --porcelain)"
[ -z "$tracked_status" ] ||
  fail "dev-hygiene left the tracked checkout dirty: $tracked_status"

# Untracked build output is still reclaimed.
[ -d "$tracked_repo/node_modules" ] &&
  fail "dev-hygiene kept untracked node_modules in $tracked_repo"
[ -d "$plain_repo/target" ] &&
  fail "dev-hygiene kept untracked target in $plain_repo"
[ -d "$plain_repo/node_modules" ] &&
  fail "dev-hygiene kept untracked node_modules in $plain_repo"

# The untracked checkout stays clean as well.
plain_status="$(git -C "$plain_repo" status --porcelain)"
[ -z "$plain_status" ] ||
  fail "dev-hygiene left the plain checkout dirty: $plain_status"

# The decision has to be visible in the log.
grep -q "checkout tracks files under build dir" "$tmp/hygiene.log" ||
  fail "dev-hygiene did not report the tracked build dir it kept"

# Case 3: the per-device retention window (pc-setup#423). A checkout that is
# still fresh, with build output that has been quiet for about 30 hours, is
# reclaimed only where the window is 24h (macOS); elsewhere the 7-day window
# keeps it.
window_repo="$tmp/window"
mkdir -p "$window_repo"
git_init "$window_repo"
printf 'source
' >"$window_repo/src.txt"
printf '# fixture
' >"$window_repo/.gitignore"
git -C "$window_repo" add -A
git -C "$window_repo" commit -q -m "initial" || fail "commit failed"
mkdir -p "$window_repo/target/debug"
printf 'build output
' >"$window_repo/target/debug/build.txt"
# The checkout itself stays fresh, the build directory does not.
stamp="$(date -v-30H '+%Y%m%d%H%M' 2>/dev/null || date -d '30 hours ago' '+%Y%m%d%H%M')"
find "$window_repo/target" -exec touch -t "$stamp" {} + 2>/dev/null \
  || printf 'warn: could not backdate %s\n' "$window_repo/target" >&2
touch "$window_repo/src.txt"

# The retention window is the per-device default here, so the override must
# not be set.
env -u DEV_HYGIENE_DIR_MIN   DEV_HYGIENE_ROOTS="$tmp"   DEV_HYGIENE_STALE_MIN=1440   DEV_HYGIENE_BUDGET_GIB=4096   DEV_HYGIENE_MAX_SECONDS=120   bash "$repo_root/scripts/dev-hygiene.sh" >"$tmp/window.log" 2>&1 ||
  fail "dev-hygiene.sh exited non-zero"
case "$(uname -s)" in
  Darwin)
    [ -d "$window_repo/target" ] &&
      fail "dev-hygiene kept build output that is older than the macOS retention window"
    ;;
  *)
    [ -d "$window_repo/target" ] ||
      fail "dev-hygiene reclaimed build output inside the 7-day retention window"
    ;;
esac

# Case 4: superseded build script output directories are retired and the live
# one is kept (pc-setup#427).
sweep_root="$tmp/sweep-root"
sweep_repo="$sweep_root/repo"
mkdir -p "$sweep_repo"
git_init "$sweep_repo"
printf 'source\n' >"$sweep_repo/src.txt"
printf '# fixture\n' >"$sweep_repo/.gitignore"
git -C "$sweep_repo" add -A
git -C "$sweep_repo" commit -q -m "initial" || fail "commit failed"
old_variant="$sweep_repo/target/debug/build/demo/0011223344556677"
new_variant="$sweep_repo/target/debug/build/demo/8899aabbccddeeff"
mkdir -p "$old_variant" "$new_variant"
printf 'old\n' >"$old_variant/output"
printf 'new\n' >"$new_variant/output"
printf 'fingerprint\n' >"$old_variant/fingerprint"
printf 'fingerprint\n' >"$new_variant/fingerprint"
touch -t 202001010000 "$old_variant/output" "$old_variant" "$old_variant/fingerprint"
touch "$new_variant/output" "$new_variant" "$new_variant/fingerprint"
touch "$sweep_repo/target" "$sweep_repo/target/debug" "$sweep_repo/target/debug/build"

# The default windows, so that the live variant stays fresh and the superseded
# one is quiet.
DEV_HYGIENE_ROOTS="$sweep_root" \
  DEV_HYGIENE_STALE_MIN=1440 \
  DEV_HYGIENE_DIR_MIN=1440 \
  DEV_HYGIENE_BUDGET_GIB=4096 \
  DEV_HYGIENE_MAX_SECONDS=120 \
  bash "$repo_root/scripts/dev-hygiene.sh" >"$tmp/sweep.log" 2>&1 ||
  fail "dev-hygiene.sh exited non-zero"
[ -d "$new_variant" ] ||
  fail "dev-hygiene removed the live build output directory"
[ -d "$old_variant" ] &&
  fail "dev-hygiene kept a superseded build output directory"

printf 'ok: dev-hygiene keeps tracked build output and reclaims untracked output\n'
