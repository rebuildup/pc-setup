#!/usr/bin/env bash
# Contract test for isolated managed installs (rebuildup/pc-setup#568,
# rebuildup/hoxay#1617): an explicit HOXAY_STATE_DIR / HOXAY_APPS_DIR
# override marks the install as isolated, and the lifecycle must then
# leave global state alone — no Launch Services reconcile across every
# managed bundle record — while relaunch still carries the isolation env
# through `open`.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/hoxay-isolated-test.XXXXXX")"
trap 'rm -rf "$tmp" || printf "warn: could not remove fixture dir %s\n" "$tmp" >&2' EXIT

failures=0
note() { printf '%s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; failures=$((failures + 1)); }
good() { printf 'ok    %s\n' "$*"; }

# --- isolated_install predicate --------------------------------------------

cat >"$tmp/predicate.sh" <<'EOF'
# shellcheck source=/dev/null
. "$REPO_ROOT/hoxay/state.sh"
isolated_install
EOF
predicate() { # runs isolated_install in a clean env
  env -i HOME="$HOME" PATH="$PATH" REPO_ROOT="$repo_root" "$@" bash "$tmp/predicate.sh"
}

expect_isolated() { # $1 = want-isolated (yes/no), rest = env assignments
  local want="$1"; shift
  local rc=0
  predicate "$@" || rc=$?
  # isolated_install returns 0 when isolated, 1 when not.
  if [[ "$want" == yes && $rc -eq 0 ]] || [[ "$want" == no && $rc -ne 0 ]]; then
    good "isolated_install [$*]"
  else
    bad "isolated_install [$*] rc=$rc want=$want"
  fi
}

expect_isolated no
expect_isolated yes HOXAY_STATE_DIR="$tmp/state-a"
expect_isolated yes HOXAY_APPS_DIR="$tmp/apps-a"
expect_isolated yes HERDR_T3_APPS_DIR="$tmp/apps-b"
expect_isolated no HOXAY_FLAVOR=cpui
expect_isolated no HERDR_T3_STATE_DIR="$tmp/legacy-state"

# --- register_active_app Launch Services gating -----------------------------

# A minimal .app bundle: Info.plist with the managed cpui bundle id and an
# executable declaration, plus the executable file itself.
make_app() { # $1 = destination .app path, $2 = bundle id
  mkdir -p "$1/Contents/MacOS"
  printf '#!/bin/sh\nexit 0\n' >"$1/Contents/MacOS/hoxay"
  chmod +x "$1/Contents/MacOS/hoxay"
  cat >"$1/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$2</string>
<key>CFBundleExecutable</key><string>hoxay</string>
</dict></plist>
EOF
}

ls_calls="$tmp/lsregister.calls"
LSREGISTER_STUB="$tmp/lsregister"
cat >"$LSREGISTER_STUB" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$ls_calls"
exit 0
EOF
chmod +x "$LSREGISTER_STUB"

# register_active_app against fixture dirs whose overrides make the
# install isolated; lsregister_managed_apps reports one foreign managed
# record — exactly what the global reconcile would unregister on a
# canonical run. The stub records every lsregister invocation.
state_dir="$tmp/reg-state" apps_dir="$tmp/reg-apps"
mkdir -p "$state_dir" "$apps_dir"
make_app "$apps_dir/hoxay.app" "com.github.rebuildup.herdr-t3.cpui"
: >"$ls_calls"
cat >"$tmp/register-child.sh" <<'EOF'
# shellcheck source=/dev/null
. "$REPO_ROOT/hoxay/state.sh"
lsregister_managed_apps() { printf "%s\t%s\n" "/foreign/hoxay.app" "com.github.rebuildup.herdr-t3.cpui"; }
register_active_app "$HOXAY_APPS_DIR/hoxay.app"
EOF
env HOXAY_STATE_DIR="$state_dir" HOXAY_APPS_DIR="$apps_dir" \
  LSREGISTER="$LSREGISTER_STUB" REPO_ROOT="$repo_root" bash "$tmp/register-child.sh"
if [[ ! -s "$ls_calls" ]]; then
  good "isolated register_active_app issues no lsregister calls"
else
  bad "isolated register_active_app called lsregister: $(cat "$ls_calls")"
fi

# The gate is `isolated_install`; prove the same predicate is false with
# no overrides so the canonical path still reaches the reconcile.
if env -i HOME="$HOME" PATH="$PATH" REPO_ROOT="$repo_root" bash "$tmp/predicate.sh"; then
  bad "isolated_install true without overrides"
else
  good "isolated_install false without overrides"
fi

# --- launch.sh carries isolation env through `open` --------------------------

stub_bin="$tmp/bin"
mkdir -p "$stub_bin"
cat >"$stub_bin/open" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/open.calls"
exit 0
EOF
chmod +x "$stub_bin/open"

# pgrep/sleep stubs drive the HOXAY_EXPECT_RESTART verification in
# launch.sh deterministically: pgrep.scenario holds one answer per call
# (the last line repeats once exhausted), pgrep.n counts invocations.
cat >"$stub_bin/pgrep" <<EOF
#!/usr/bin/env bash
n_file="$tmp/pgrep.n"
n=0
[[ -f "\$n_file" ]] && n=\$(cat "\$n_file")
n=\$((n+1))
echo "\$n" >"\$n_file"
total=\$(wc -l <"$tmp/pgrep.scenario" | tr -d ' ')
if [[ "\$n" -le "\$total" ]]; then
  sed -n "\${n}p" "$tmp/pgrep.scenario"
else
  tail -n 1 "$tmp/pgrep.scenario"
fi
exit 0
EOF
cat >"$stub_bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$stub_bin/pgrep" "$stub_bin/sleep"

# PlistBuddy is a fixed macOS path; non-macOS CI injects this stand-in via
# PLISTBUDDY. It answers `-c "Print <key>" <plist>` for the flat plist
# make_app writes.
cat >"$tmp/plistbuddy" <<'EOF'
#!/usr/bin/env bash
key="" plist=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c) shift; key="${1#Print }" ;;
    *) plist="$1" ;;
  esac
  shift
done
sed -n "s:.*<key>$key</key><string>\([^<]*\)</string>.*:\1:p" "$plist" | head -1
EOF
chmod +x "$tmp/plistbuddy"

launch_state="$tmp/launch-state"
launch_apps="$tmp/launch-apps"
mkdir -p "$launch_state" "$launch_apps"
printf 'rel-1\n' >"$launch_state/current"
printf '%s\n' "$launch_apps/hoxay.app" >"$launch_state/current_app"
printf 'cpui\n' >"$launch_state/flavor"
make_app "$launch_apps/hoxay.app" "com.github.rebuildup.herdr-t3.cpui"
: >"$tmp/open.calls"

PATH="$stub_bin:$PATH" \
  PLISTBUDDY="$tmp/plistbuddy" \
  HOXAY_STATE_DIR="$launch_state" HOXAY_APPS_DIR="$launch_apps" \
  HERDR_T3_CONFIG_DIR="$tmp/hoxay-config" \
  HERDR_SOCKET="$tmp/herdr.sock" \
  bash "$repo_root/hoxay/runtime/launch.sh" >/dev/null

open_call="$(cat "$tmp/open.calls")"
for want in \
  "--env HOXAY_STATE_DIR=$launch_state" \
  "--env HOXAY_APPS_DIR=$launch_apps" \
  "--env HERDR_T3_CONFIG_DIR=$tmp/hoxay-config" \
  "--env HERDR_SOCKET=$tmp/herdr.sock" \
  "$launch_apps/hoxay.app"; do
  if [[ "$open_call" == *"$want"* ]]; then
    good "launch.sh open args contain: $want"
  else
    bad "launch.sh open args missing: $want (got: $open_call)"
  fi
done

# --- HOXAY_EXPECT_RESTART: launch.sh verifies a new process started ---------
# update.sh --apply sets this after quitting the old instance; `open` can
# activate a stale survivor instead. launch.sh diffs the exe-path pid set,
# SIGTERMs stale pids on the managed exe path, retries `open` once, and
# exits non-zero when no new process can be confirmed — a warning is not
# a successful update (rebuildup/pc-setup#570 audit).
#
# pgrep call order: 1 pre-scan, then up to 40 find_new_pid polls, 1 stale
# scan, then up to 40 retry polls. `kill`/`kill -0`/`ps` are real, so
# every pid a scenario names must be a fixture process this test spawned
# and owns — never a fixed foreign pid that a real signal could hit
# (rebuildup/pc-setup#570 re-audit). Fixtures are real sleepers whose
# argv[0] is the managed exe path, so `pid_runs_exe` verifies them
# exactly like a real app instance.

launch_exe="$launch_apps/hoxay.app/Contents/MacOS/hoxay"
fixture_pids=()
spawned_pid=""
spawn_exe_pid() { # $1 = exe path -> owned sleeper pid on that argv[0]
  # Runs in the current shell (never via $()) so fixture_pids records it.
  bash -c "exec -a '$1' /bin/sleep 300" &
  spawned_pid=$!
  fixture_pids+=("$spawned_pid")
}
cleanup_fixtures() {
  local p
  for p in ${fixture_pids[@]+"${fixture_pids[@]}"}; do
    kill "$p" 2>/dev/null \
      || printf 'warn: could not kill fixture pid %s\n' "$p" >&2
  done
  fixture_pids=()
}

launch_env=(
  env "PATH=$stub_bin:$PATH"
  "PLISTBUDDY=$tmp/plistbuddy"
  "HOXAY_STATE_DIR=$launch_state" "HOXAY_APPS_DIR=$launch_apps"
  "HERDR_T3_CONFIG_DIR=$tmp/hoxay-config" "HERDR_SOCKET=$tmp/herdr.sock"
)

# Case 1: a new pid appears after open -> clean launch logged.
spawn_exe_pid "$launch_exe"; pid_a=$spawned_pid
spawn_exe_pid "$launch_exe"; pid_b=$spawned_pid
printf '%s\n%s %s\n' "$pid_a" "$pid_a" "$pid_b" >"$tmp/pgrep.scenario"
: >"$tmp/pgrep.n"
"${launch_env[@]}" HOXAY_EXPECT_RESTART=1 \
  bash "$repo_root/hoxay/runtime/launch.sh" >"$tmp/launch-restart-ok.log" 2>&1
if grep -q "pid $pid_b" "$tmp/launch-restart-ok.log"; then
  good "HOXAY_EXPECT_RESTART logs the new pid"
else
  bad "HOXAY_EXPECT_RESTART did not log new pid (got: $(cat "$tmp/launch-restart-ok.log"))"
fi
cleanup_fixtures

# Case 2: stale pid survives, retry finds a new pid -> success after retry.
# pgrep answers: pre=A, polls=A (x40), stale-scan=A, retry polls=B. The
# stale fixture must actually be dead afterwards and the new one alive.
spawn_exe_pid "$launch_exe"; pid_a=$spawned_pid
spawn_exe_pid "$launch_exe"; pid_b=$spawned_pid
{ for _ in $(seq 1 42); do printf '%s\n' "$pid_a"; done; printf '%s\n' "$pid_b"; } \
  >"$tmp/pgrep.scenario"
: >"$tmp/pgrep.n"
: >"$tmp/open.calls"
"${launch_env[@]}" HOXAY_EXPECT_RESTART=1 \
  bash "$repo_root/hoxay/runtime/launch.sh" >"$tmp/launch-restart-retry.log" 2>&1
stale_dead=1; kill -0 "$pid_a" 2>/dev/null && stale_dead=0
new_alive=0; kill -0 "$pid_b" 2>/dev/null && new_alive=1
if grep -q "pid $pid_b" "$tmp/launch-restart-retry.log" \
  && grep -q 'WARN: stale' "$tmp/launch-restart-retry.log" \
  && [[ "$(wc -l <"$tmp/open.calls" | tr -d ' ')" -ge 2 ]] \
  && [[ "$stale_dead" == "1" && "$new_alive" == "1" ]]; then
  good "HOXAY_EXPECT_RESTART kills owned stale pid and retries open"
else
  bad "HOXAY_EXPECT_RESTART retry path failed (got: $(cat "$tmp/launch-restart-retry.log"), stale_dead=$stale_dead new_alive=$new_alive)"
fi
cleanup_fixtures

# Case 3: stale pid survives and no new pid ever appears -> hard failure.
spawn_exe_pid "$launch_exe"; pid_a=$spawned_pid
{ for _ in $(seq 1 42); do printf '%s\n' "$pid_a"; done; for _ in $(seq 1 40); do printf '\n'; done; } \
  >"$tmp/pgrep.scenario"
: >"$tmp/pgrep.n"
set +e
"${launch_env[@]}" HOXAY_EXPECT_RESTART=1 \
  bash "$repo_root/hoxay/runtime/launch.sh" >"$tmp/launch-restart-fail.log" 2>&1
rc=$?
set -e
stale_dead=1; kill -0 "$pid_a" 2>/dev/null && stale_dead=0
if [[ $rc -ne 0 ]] && grep -q 'relaunch verification failed' "$tmp/launch-restart-fail.log" \
  && [[ "$stale_dead" == "1" ]]; then
  good "HOXAY_EXPECT_RESTART exits non-zero when relaunch cannot be verified"
else
  bad "HOXAY_EXPECT_RESTART did not fail closed (rc=$rc, got: $(cat "$tmp/launch-restart-fail.log"), stale_dead=$stale_dead)"
fi
cleanup_fixtures

# --- stage_app swap failure: previous bundle must be preserved -------------
# activate_hoxay_release runs inside update.sh's marker subshell where
# `set -e` is suspended, so the swap must fail closed explicitly: a
# failed staged rename restores the parked previous bundle and dies
# non-zero instead of leaving the apps dir empty or advancing pointers
# (rebuildup/pc-setup#570 re-audit).

mvbin="$tmp/mvbin"
mkdir -p "$mvbin"
cat >"$mvbin/mv" <<EOF
#!/usr/bin/env bash
# Fail only the staging->dst rename; every other mv runs for real.
if [[ "\$1" =~ \.staging-[0-9]+$ ]]; then
  exit 1
fi
exec /bin/mv "\$@"
EOF
chmod +x "$mvbin/mv"
# ditto is macOS-only; non-macOS CI provides this stand-in that performs
# the same recursive bundle copy so stage_app's swap logic is exercised.
cat >"$mvbin/ditto" <<'EOF'
#!/usr/bin/env bash
exec /bin/cp -R "$1" "$2"
EOF
chmod +x "$mvbin/ditto"

stage_apps="$tmp/stage-apps" stage_src_app="$tmp/stage-src.app" stage_dst_app="$tmp/stage-dst.app"
mkdir -p "$stage_apps"
make_app "$stage_src_app" "com.github.rebuildup.herdr-t3"
make_app "$stage_dst_app" "com.github.rebuildup.herdr-t3"
printf 'previous-bundle\n' >"$stage_dst_app/Contents/MacOS/ORIGINAL"
cat >"$tmp/stage-child.sh" <<EOF
#!/usr/bin/env bash
. "$repo_root/hoxay/state.sh"
APPS_DIR="$stage_apps"
stage_app "$stage_src_app" "$stage_dst_app"
EOF
set +e
PATH="$mvbin:$PATH" PLISTBUDDY="$tmp/plistbuddy" \
  bash "$tmp/stage-child.sh" >"$tmp/stage-swap.log" 2>&1
stage_rc=$?
set -e
if [[ $stage_rc -ne 0 ]] \
  && [[ -f "$stage_dst_app/Contents/MacOS/ORIGINAL" ]] \
  && [[ -z "$(compgen -G "$stage_dst_app.staging-*")" ]] \
  && [[ -z "$(compgen -G "$stage_dst_app.replaced-*")" ]]; then
  good "stage_app swap failure preserves previous bundle and dies"
else
  bad "stage_app swap failure mishandled (rc=$stage_rc, dst ORIGINAL=$([[ -f $stage_dst_app/Contents/MacOS/ORIGINAL ]] && echo yes || echo no))"
fi

# Swap failure AND restore failure: the parked previous bundle is the
# only copy left — it must survive cleanup, dst must stay absent, and
# the error must name the recovery path (rebuildup/pc-setup#581).

mvbin2="$tmp/mvbin2"
mkdir -p "$mvbin2"
cat >"$mvbin2/mv" <<EOF
#!/usr/bin/env bash
# Fail the staging->dst rename AND the backup->dst restore; the
# dst->backup park and every other mv run for real.
if [[ "\$1" =~ \.staging-[0-9]+$ || "\$1" =~ \.replaced-[0-9]+$ ]]; then
  exit 1
fi
exec /bin/mv "\$@"
EOF
chmod +x "$mvbin2/mv"
cat >"$mvbin2/ditto" <<'EOF'
#!/usr/bin/env bash
exec /bin/cp -R "$1" "$2"
EOF
chmod +x "$mvbin2/ditto"

stage_apps2="$tmp/stage-apps2" stage_src_app2="$tmp/stage-src2.app" stage_dst_app2="$tmp/stage-dst2.app"
mkdir -p "$stage_apps2"
make_app "$stage_src_app2" "com.github.rebuildup.herdr-t3"
make_app "$stage_dst_app2" "com.github.rebuildup.herdr-t3"
printf 'previous-bundle\n' >"$stage_dst_app2/Contents/MacOS/ORIGINAL"
cat >"$tmp/stage-child2.sh" <<EOF
#!/usr/bin/env bash
. "$repo_root/hoxay/state.sh"
APPS_DIR="$stage_apps2"
stage_app "$stage_src_app2" "$stage_dst_app2"
EOF
set +e
PATH="$mvbin2:$PATH" PLISTBUDDY="$tmp/plistbuddy" \
  bash "$tmp/stage-child2.sh" >"$tmp/stage-swap2.log" 2>&1
stage_rc2=$?
set -e
# compgen exits 1 when no backup exists; that is a check outcome, not a
# script failure, so the empty result must not trip set -e/pipefail.
backup_left="$(compgen -G "$stage_dst_app2.replaced-*" | head -1)" || backup_left=""
if [[ $stage_rc2 -ne 0 ]] \
  && [[ ! -e "$stage_dst_app2" ]] \
  && [[ -n "$backup_left" && -f "$backup_left/Contents/MacOS/ORIGINAL" ]] \
  && [[ -z "$(compgen -G "$stage_dst_app2.staging-*")" ]] \
  && grep -q 'preserved at' "$tmp/stage-swap2.log" \
  && grep -q 'recover with: mv' "$tmp/stage-swap2.log"; then
  good "stage_app double swap failure preserves previous bundle with recovery path"
else
  bad "stage_app double failure mishandled (rc=$stage_rc2, dst exists=$([[ -e $stage_dst_app2 ]] && echo yes || echo no), backup=$backup_left, log: $(cat "$tmp/stage-swap2.log"))"
fi
rm -rf "$stage_apps2" "$stage_src_app2" "$stage_dst_app2" "$stage_dst_app2".replaced-* "$stage_dst_app2".staging-*

# --- ancestor-instance detection ---------------------------------------------
# `update.sh --apply` is always a descendant of the app it replaces, and
# macOS pgrep cannot see the caller's own ancestor chain — without the
# ps-based parent walk, was_running/quit would silently no-op on every
# GUI apply (rebuildup/pc-setup#570 audit). Simulate the app as an
# ancestor whose argv[0] is the managed exe path; real pgrep (no stub)
# must not be what detects it.

anc_apps="$tmp/anc-apps"
mkdir -p "$anc_apps"
make_app "$anc_apps/hoxay.app" "com.github.rebuildup.herdr-t3.cpui"
anc_exe="$anc_apps/hoxay.app/Contents/MacOS/hoxay"

cat >"$tmp/ancestor-child.sh" <<EOF
#!/usr/bin/env bash
. "$repo_root/hoxay/state.sh"
APPS_DIR="$anc_apps"
echo "APPS:[\$(running_managed_apps)]"
echo "PID:[\$(ancestor_pid_of_exe "$anc_exe")]"
EOF
chmod +x "$tmp/ancestor-child.sh"

anc_out="$tmp/ancestor.out"
# The fake app must be a real ancestor, not the script process itself:
# argv[0] is set on an intermediate bash that spawns the child script
# (`&& exit 0` keeps bash from tail-exec collapsing the chain).
PLISTBUDDY="$tmp/plistbuddy" \
  bash -c "exec -a '$anc_exe' bash -c 'bash \"$tmp/ancestor-child.sh\" && exit 0'" \
  >"$anc_out" 2>&1 &
anc_pid=$!
wait $anc_pid 2>/dev/null || printf 'note: ancestor fixture wait status %s\n' "$?" >&2
anc_apps_out="$(sed -n 's/^APPS:\[\(.*\)\]$/\1/p' "$anc_out")"
anc_pid_out="$(sed -n 's/^PID:\[\(.*\)\]$/\1/p' "$anc_out")"
if [[ "$anc_apps_out" == "$anc_apps/hoxay.app" && "$anc_pid_out" == "$anc_pid" ]]; then
  good "ancestor-managed app detected without pgrep visibility"
else
  bad "ancestor detection failed (apps='$anc_apps_out' pid='$anc_pid_out' want pid=$anc_pid)"
fi

# A non-matching ancestor must not be reported.
cat >"$tmp/ancestor-child-neg.sh" <<EOF
#!/usr/bin/env bash
. "$repo_root/hoxay/state.sh"
APPS_DIR="$anc_apps"
echo "APPS:[\$(running_managed_apps)]"
echo "PID:[\$(ancestor_pid_of_exe "$anc_exe")]"
EOF
PLISTBUDDY="$tmp/plistbuddy" \
  bash -c "exec -a /usr/bin/true bash -c 'bash \"$tmp/ancestor-child-neg.sh\" && exit 0'" \
  >"$tmp/ancestor-neg.out" 2>&1
if [[ "$(cat "$tmp/ancestor-neg.out")" == 'APPS:[]
PID:[]' ]]; then
  good "non-matching ancestor not reported"
else
  bad "non-matching ancestor reported: $(cat "$tmp/ancestor-neg.out")"
fi

# update.sh --apply must actually set the flag when it relaunches, and its
# failure must propagate: no warn-only success path may remain.
if grep -q 'HOXAY_EXPECT_RESTART=1' "$repo_root/hoxay/lifecycle/update.sh" \
  && ! grep -q 'WARN: relaunch failed' "$repo_root/hoxay/lifecycle/update.sh"; then
  good "update.sh --apply sets HOXAY_EXPECT_RESTART and propagates launch failure"
else
  bad "update.sh --apply lost the fail-closed relaunch contract"
fi

# The apply result marker and the running-identity check are part of the
# contract: success is only recorded after verification passes.
for want in 'apply-result' 'managed_running_commit' 'write_apply_result ok'; do
  if grep -q "$want" "$repo_root/hoxay/lifecycle/update.sh"; then
    good "update.sh --apply contains: $want"
  else
    bad "update.sh --apply missing: $want"
  fi
done

if [[ $failures -eq 0 ]]; then
  note "testIsolatedInstall: all checks passed"
else
  note "testIsolatedInstall: $failures check(s) failed"
  exit 1
fi
