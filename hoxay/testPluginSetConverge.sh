#!/usr/bin/env bash
# Contract test for the hoxay-plugin-set converge step
# (rebuildup/pc-setup#511). Lives under hoxay/ because scripts/ is at its
# direct-file limit; it still exercises scripts/converge.sh end to end.
#
# Runs the real scripts/converge.sh against fixture deploy/dotfiles
# checkouts with stubbed herdr/bun/ssh, so this test proves converge's
# status mapping for the plugin converge step — ok on success, pending
# for unreachable/prerequisite-missing machines, error on real install
# failure, skipped when prerequisites or the script are absent. The pin
# table itself is covered by hoxay's plugins-boundary contract, not here.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/hoxay-plugin-set-test.XXXXXX")"
trap 'rm -rf "$tmp" || printf "warn: could not remove fixture dir %s\n" "$tmp" >&2' EXIT

failures=0
note() { printf '%s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; failures=$((failures + 1)); }
good() { printf 'ok    %s\n' "$*"; }

# --- fixtures ---------------------------------------------------------------

deploy_dir="$tmp/deploy"
mkdir -p "$deploy_dir/scripts/toolchain" "$deploy_dir/scripts/checkout" \
  "$deploy_dir/hoxay/runtime"
cat >"$deploy_dir/scripts/toolchain/applyGlobalMise.sh" <<'EOF'
#!/usr/bin/env bash
echo "apply-global-mise stub"
exit 0
EOF
cat >"$deploy_dir/scripts/checkout/syncDotfiles.sh" <<'EOF'
#!/usr/bin/env bash
echo "sync-dotfiles stub"
exit 0
EOF
chmod +x "$deploy_dir/scripts/toolchain/applyGlobalMise.sh" "$deploy_dir/scripts/checkout/syncDotfiles.sh"
# The real pluginSet.sh: the step must run the deployed copy, not a stub.
cp "$repo_root/hoxay/runtime/pluginSet.sh" "$deploy_dir/hoxay/runtime/pluginSet.sh"
chmod +x "$deploy_dir/hoxay/runtime/pluginSet.sh"
# No platforms/*/verify.sh, no guard-sync.ts, no devices.ts, no sweep.sh:
# those steps record explicit skips, keeping the fixture deterministic.

dotfiles_dir="$tmp/dotfiles"
mkdir -p "$dotfiles_dir/script"
cat >"$dotfiles_dir/script/link" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$dotfiles_dir/script/link"
# A second entry keeps script/ from tripping the single-child-directory
# guard rule on commit; it is never invoked by any converge step.
cat >"$dotfiles_dir/script/placeholder.ts" <<'EOF'
// fixture placeholder; no converge step reads it
EOF
git -C "$dotfiles_dir" init -q .
# Fixture commits are not project commits; keep an ambient global
# core.hooksPath (e.g. the installed guard hook) from auditing them.
git -C "$dotfiles_dir" config core.hooksPath "$dotfiles_dir/.no-hooks"
git -C "$dotfiles_dir" -c user.email=t@t -c user.name=t add -A
git -C "$dotfiles_dir" -c user.email=t@t -c user.name=t commit -qm init

# --- stubs ------------------------------------------------------------------
#
# herdr: `plugin list --json` and `machine list --json` answer canned JSON;
# `plugin install` exits HERDR_INSTALL_RC. bun: the two `bun -e` JSON
# filters are bypassed — the stub recognizes which query it is by the
# script text and emits the resolved commit (plugin_id query) or the
# registry TSV (machines query) from the environment.

stub_bin="$tmp/bin"
mkdir -p "$stub_bin"
cat >"$stub_bin/herdr" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" plugin install "*) exit "${HERDR_INSTALL_RC:-0}" ;;
  *" plugin list "*)
    echo '{"result":{"plugins":[]}}'
    exit 0
    ;;
  *" machine list "*)
    echo '{"result":{"machines":[]}}'
    exit 0
    ;;
esac
exit 0
EOF
cat >"$stub_bin/bun" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *plugin_id*) printf '%s' "${STUB_RESOLVED_COMMIT:-}" ;;
  *machines*)  printf '%s' "${STUB_REGISTRY:-}" ;;
esac
exit 0
EOF
cat >"$stub_bin/ssh" <<'EOF'
#!/usr/bin/env bash
# argv: -o BatchMode=yes -o ConnectTimeout=10 <target> 'bash -s'
target="${@: -2:1}"
case "$target" in
  *offline*)   echo "ssh: connect to host timed out"; exit 255 ;;
  *noprereq*)  echo "[hoxay plugins remote] SKIP: herdr not found on PATH"; exit 3 ;;
esac
echo "${STUB_SSH_OUT:-remote converge ok}"
exit "${SSH_RC:-0}"
EOF
cat >"$stub_bin/mise" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$stub_bin/herdr" "$stub_bin/bun" "$stub_bin/ssh" "$stub_bin/mise"

home_dir="$tmp/home"
mkdir -p "$home_dir"
state_dir="$tmp/state"
steps_file="$state_dir/converge/steps.tsv"

run_converge() {
  # Extra env assignments arrive as VAR=value arguments after the mode.
  local path="$1"; shift
  env -i \
    HOME="$home_dir" \
    PATH="$path" \
    PC_SETUP_DEPLOY_DIR="$deploy_dir" \
    PC_SETUP_STATE_DIR="$state_dir" \
    PC_SETUP_REPO_URL="https://example.invalid/pc-setup.git" \
    DOTFILES_DIR="$dotfiles_dir" \
    PC_SETUP_CONVERGE_REEXEC=1 \
    PC_SETUP_CONVERGE_DEPLOY_OK=1 \
    "$@" \
    bash "$repo_root/scripts/converge.sh" >/dev/null 2>&1 || converge_rc=$?
    # converge exits nonzero when a step records an error; scenarios below
    # intentionally produce error steps — steps.tsv is the assertion surface.
    printf 'converge.sh exit=%s\n' "${converge_rc:-0}" >&2
    return 0
}

step_status() {
  awk -F'\t' -v s="$1" '$2 == s { st = $3 } END { print st }' "$steps_file" || printf ''
}
step_line() {
  grep -n "$1" "$steps_file" | head -n 1 | cut -d: -f1 || printf ''
}

full_path="$stub_bin:/usr/bin:/bin:/usr/sbin:/sbin"
no_herdr_path="$tmp/bin-noherdr:/usr/bin:/bin:/usr/sbin:/sbin"
mkdir -p "$tmp/bin-noherdr"
for tool in bun ssh mise; do
  cp "$stub_bin/$tool" "$tmp/bin-noherdr/$tool"
done

expect_step() {
  local desc="$1" want="$2"; shift 2
  rm -rf "$state_dir"
  run_converge "$full_path" "$@"
  local got
  got="$(step_status hoxay-plugin-set)"
  if [[ "$got" == "$want" ]]; then
    good "$desc -> hoxay-plugin-set $got"
  else
    bad "$desc -> hoxay-plugin-set $got (want $want)"
  fi
}

# Every plugin reports MISSING (empty resolved commit) and install succeeds;
# one reachable registry machine converges cleanly.
expect_step "all plugins install, machine reachable" ok \
  STUB_REGISTRY=$'dev1\tdev1-host\tdefault\tdev1\n' \
  HERDR_INSTALL_RC=0 SSH_RC=0

# An unreachable registry machine warns inside pluginSet.sh; converge maps
# warning-only output to pending so the next tick retries it.
expect_step "registry machine unreachable (ssh 255)" pending \
  STUB_REGISTRY=$'dev1\tdev1-host\tdefault\tdev1\noffline\toffline-host\tdefault\tlab-win\n' \
  HERDR_INSTALL_RC=0 SSH_RC=0

# A reachable machine missing herdr/bun prerequisites exits 3 remotely;
# that is the same warning class, still pending.
expect_step "registry machine missing prerequisites" pending \
  STUB_REGISTRY=$'dev1\tnoprereq-host\tdefault\tdev1\n' \
  HERDR_INSTALL_RC=0 SSH_RC=0

# A real install failure surfaces ERROR lines and must not be downgraded
# to pending.
expect_step "local plugin install fails" error \
  STUB_REGISTRY='' \
  HERDR_INSTALL_RC=1 SSH_RC=0

# A remote target exiting with an unknown status is a real failure even
# though its output carries no ERROR or WARN text: pluginSet.sh exits 1
# and converge must record error, never pending. (Regression: the
# previous ERROR-string classification reported this as pending.)
expect_step "remote exits unknown status 42" error \
  STUB_REGISTRY=$'dev1\tdev1-host\tdefault\tdev1\n' \
  HERDR_INSTALL_RC=0 SSH_RC=42

# pluginSet.sh exit-code contract, asserted directly so the converge
# mapping never depends on output strings:
#   0 all targets converged, 1 real failure / --check drift,
#   4 apply mode finished with warnings only.
pluginset_rc() {
  # Prints pluginSet.sh's exit status; `|| s=$?` keeps set -e from
  # aborting the test on the expected non-zero exits.
  local s=0
  env -i \
    HOME="$home_dir" \
    PATH="$full_path" \
    "$@" \
    bash "$deploy_dir/hoxay/runtime/pluginSet.sh" --all >/dev/null 2>&1 || s=$?
  printf '%s' "$s"
}

pluginset_check_rc() {
  local s=0
  env -i \
    HOME="$home_dir" \
    PATH="$full_path" \
    "$@" \
    bash "$deploy_dir/hoxay/runtime/pluginSet.sh" --check --all >/dev/null 2>&1 || s=$?
  printf '%s' "$s"
}

expect_pluginset_rc() {
  local desc="$1" want="$2"; shift 2
  local got
  got="$(pluginset_rc "$@")"
  if [[ "$got" == "$want" ]]; then
    good "$desc -> exit $got"
  else
    bad "$desc -> exit $got (want $want)"
  fi
}

expect_pluginset_rc "all-converged"        0 \
  STUB_REGISTRY=$'dev1\tdev1-host\tdefault\tdev1\n' HERDR_INSTALL_RC=0 SSH_RC=0
expect_pluginset_rc "warnings-only"        4 \
  STUB_REGISTRY=$'dev1\toffline-host\tdefault\tlab-win\n' HERDR_INSTALL_RC=0 SSH_RC=0
expect_pluginset_rc "install failure"      1 \
  STUB_REGISTRY='' HERDR_INSTALL_RC=1 SSH_RC=0
expect_pluginset_rc "unknown remote status" 1 \
  STUB_REGISTRY=$'dev1\tdev1-host\tdefault\tdev1\n' HERDR_INSTALL_RC=0 SSH_RC=42

# --check keeps exit 1 for unreachable machines: they are drift there.
expect_pluginset_check_rc() {
  local desc="$1" want="$2"; shift 2
  local got s=0
  env -i HOME="$home_dir" PATH="$full_path" "$@" \
    bash "$deploy_dir/hoxay/runtime/pluginSet.sh" --check --all >/dev/null 2>&1 || s=$?
  got="$s"
  if [[ "$got" == "$want" ]]; then
    good "$desc -> exit $got"
  else
    bad "$desc -> exit $got (want $want)"
  fi
}
expect_pluginset_check_rc "--check unreachable is drift" 1 \
  STUB_REGISTRY=$'dev1\toffline-host\tdefault\tlab-win\n' HERDR_INSTALL_RC=0 SSH_RC=0

# pluginSet.sh absent from the deploy checkout: explicit skip.
rm -rf "$state_dir"
mv "$deploy_dir/hoxay/runtime/pluginSet.sh" "$deploy_dir/hoxay/runtime/pluginSet.sh.bak"
run_converge "$full_path" STUB_REGISTRY=''
if [[ "$(step_status hoxay-plugin-set)" == "skipped" ]]; then
  good "pluginSet.sh missing -> hoxay-plugin-set skipped"
else
  bad "pluginSet.sh missing -> hoxay-plugin-set $(step_status hoxay-plugin-set) (want skipped)"
fi
mv "$deploy_dir/hoxay/runtime/pluginSet.sh.bak" "$deploy_dir/hoxay/runtime/pluginSet.sh"

# No herdr on PATH: this host manages no herdr plugins, explicit skip.
rm -rf "$state_dir"
run_converge "$no_herdr_path" STUB_REGISTRY=''
if [[ "$(step_status hoxay-plugin-set)" == "skipped" ]]; then
  good "herdr missing -> hoxay-plugin-set skipped"
else
  bad "herdr missing -> hoxay-plugin-set $(step_status hoxay-plugin-set) (want skipped)"
fi

# Ordering: the step runs after devices sync and before verify.
rm -rf "$state_dir"
run_converge "$full_path" STUB_REGISTRY='' HERDR_INSTALL_RC=0 SSH_RC=0
devices_line="$(step_line $'\tdevices-sync\t')"
plugin_line="$(step_line $'\thoxay-plugin-set\t')"
verify_line="$(step_line $'\tverify\t')"
if [[ -n "$devices_line" && -n "$plugin_line" && -n "$verify_line" ]] \
  && (( devices_line < plugin_line && plugin_line < verify_line )); then
  good "step order devices-sync < hoxay-plugin-set < verify"
else
  bad "step order broken (devices=$devices_line plugin=$plugin_line verify=$verify_line)"
fi

if [[ "$failures" -gt 0 ]]; then
  note "$failures contract check(s) failed"
  exit 1
fi
note "all hoxay-plugin-set contract checks passed"
