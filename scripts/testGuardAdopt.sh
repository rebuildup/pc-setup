#!/usr/bin/env bash
# Contract test for the guard-adopt converge step (rebuildup/pc-setup#421).
#
# Runs the real scripts/converge.sh against fixture deploy/dotfiles checkouts
# with stubbed external commands. guard-sync.ts itself is represented by a
# stub `bun` that emits canned GUARD_SYNC_RESULT lines, so this test proves
# converge's step ordering, status mapping, and rerun behavior — not the
# dotfiles-side sync logic (covered by dotfiles#310 tests and guard#26).
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/guard-adopt-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

failures=0
note() { printf '%s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; failures=$((failures + 1)); }
good() { printf 'ok    %s\n' "$*"; }

# --- fixtures ---------------------------------------------------------------

deploy_dir="$tmp/deploy"
mkdir -p "$deploy_dir/scripts/toolchain" "$deploy_dir/scripts/checkout"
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
# No platforms/*/verify.sh and no scripts/dev-hygiene.sh: those steps record
# explicit skips, keeping the fixture deterministic on every host OS.

dotfiles_dir="$tmp/dotfiles"
mkdir -p "$dotfiles_dir/script"
cat >"$dotfiles_dir/script/guard-sync.ts" <<'EOF'
// fixture placeholder; the stub bun never reads it
EOF
cat >"$dotfiles_dir/script/link" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$dotfiles_dir/script/link"
git -C "$dotfiles_dir" init -q .
# Fixture commits are not project commits; keep an ambient global
# core.hooksPath (e.g. the installed guard hook) from auditing them.
git -C "$dotfiles_dir" config core.hooksPath "$dotfiles_dir/.no-hooks"
git -C "$dotfiles_dir" -c user.email=t@t -c user.name=t add -A
git -C "$dotfiles_dir" -c user.email=t@t -c user.name=t commit -qm init

# --- stubs ------------------------------------------------------------------

stub_bin="$tmp/bin"
mkdir -p "$stub_bin"
cat >"$stub_bin/bun" <<'EOF'
#!/usr/bin/env bash
# Dispatch on the script argument: devices sync converges, guard-sync emits
# the canned result selected by GUARD_SYNC_STUB_MODE.
for arg in "$@"; do
  case "$arg" in
    *devices.ts) exit 0 ;;
  esac
done
case " $* " in
  *guard-sync.ts*)
    mode="${GUARD_SYNC_STUB_MODE:-ok}"
    case "$mode" in
      ok)
        echo 'GUARD_SYNC_RESULT {"status":"ok","changed":true}'
        exit 0
        ;;
      pending)
        echo 'GUARD_SYNC_RESULT {"status":"pending","reason":"stub pending"}'
        exit 0
        ;;
      busy)
        echo 'GUARD_SYNC_RESULT {"status":"busy","reason":"stub busy"}'
        exit 0
        ;;
      unmanaged)
        echo 'GUARD_SYNC_RESULT {"status":"unmanaged","reason":"stub unmanaged"}'
        exit 0
        ;;
      error)     echo 'GUARD_SYNC_RESULT {"status":"error","reason":"stub failure"}'; exit 1 ;;
      noresult)
        echo 'guard-sync produced no structured result'
        exit 0
        ;;
      crash)     echo 'guard-sync crashed'; exit 3 ;;
      *)         echo "unknown GUARD_SYNC_STUB_MODE=$mode" >&2; exit 2 ;;
    esac
    ;;
esac
exit 0
EOF
cat >"$stub_bin/mise" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$stub_bin/bun" "$stub_bin/mise"

home_dir="$tmp/home"
mkdir -p "$home_dir"
state_dir="$tmp/state"

run_converge() {
  local mode="$1" path="$2"
  env -i \
    HOME="$home_dir" \
    PATH="$path" \
    PC_SETUP_DEPLOY_DIR="$deploy_dir" \
    PC_SETUP_STATE_DIR="$state_dir" \
    PC_SETUP_REPO_URL="https://example.invalid/pc-setup.git" \
    DOTFILES_DIR="$dotfiles_dir" \
    PC_SETUP_CONVERGE_REEXEC=1 \
    PC_SETUP_CONVERGE_DEPLOY_OK=1 \
    GUARD_SYNC_STUB_MODE="$mode" \
    bash "$repo_root/scripts/converge.sh" >/dev/null 2>&1 || converge_rc=$?
    # converge exits nonzero when any step records an error, and the
    # scenarios below intentionally produce error steps — steps.tsv, not
    # the process exit code, is this test's assertion surface.
    printf 'converge.sh exit=%s\n' "${converge_rc:-0}" >&2
    return 0
}

steps_file="$state_dir/converge/steps.tsv"
step_status() {
  awk -F'\t' -v s="$1" '$2 == s { st = $3 } END { print st }' "$steps_file" || printf ''
}
step_line() {
  grep -n "$1" "$steps_file" | head -n 1 | cut -d: -f1 || printf ''
}

# --- scenarios ---------------------------------------------------------------

expect_step() {
  local desc="$1" mode="$2" want="$3"
  rm -rf "$state_dir"
  run_converge "$mode" "$stub_bin:/usr/bin:/bin:/usr/sbin:/sbin"
  local got
  got="$(step_status guard-adopt)"
  if [[ "$got" == "$want" ]]; then
    good "$desc -> guard-adopt $got"
  else
    bad "$desc -> guard-adopt $got (want $want)"
  fi
}

expect_step "structured ok"            ok        ok
expect_step "structured pending"       pending   skipped
expect_step "lock busy"                busy      skipped
expect_step "unmanaged opt-out"        unmanaged skipped
expect_step "structured error"         error     error
expect_step "missing result line"      noresult  error
expect_step "nonzero exit no result"   crash     error

# bun absent from PATH: the adoption state cannot be evaluated, which is an
# error on a managed machine rather than a silent skip.
rm -rf "$state_dir"
run_converge ok "/usr/bin:/bin:/usr/sbin:/sbin"
if [[ "$(step_status guard-adopt)" == "error" ]]; then
  good "bun missing -> guard-adopt error"
else
  bad "bun missing -> guard-adopt $(step_status guard-adopt) (want error)"
fi

# dotfiles side not merged: no guard-sync.ts -> explicit skip.
rm -rf "$state_dir"
mv "$dotfiles_dir/script/guard-sync.ts" "$dotfiles_dir/script/guard-sync.ts.bak"
git -C "$dotfiles_dir" add -A >/dev/null 2>&1
git -C "$dotfiles_dir" -c user.email=t@t -c user.name=t commit -qm drop >/dev/null 2>&1
run_converge ok "$stub_bin:/usr/bin:/bin:/usr/sbin:/sbin"
if [[ "$(step_status guard-adopt)" == "skipped" ]]; then
  good "guard-sync.ts missing -> guard-adopt skipped"
else
  bad "guard-sync.ts missing -> guard-adopt $(step_status guard-adopt) (want skipped)"
fi
mv "$dotfiles_dir/script/guard-sync.ts.bak" "$dotfiles_dir/script/guard-sync.ts"
git -C "$dotfiles_dir" add -A >/dev/null 2>&1
git -C "$dotfiles_dir" -c user.email=t@t -c user.name=t commit -qm restore >/dev/null 2>&1

# Ordering: mise apply -> dotfiles sync/link -> guard adopt -> verify.
rm -rf "$state_dir"
run_converge ok "$stub_bin:/usr/bin:/bin:/usr/sbin:/sbin"
mise_line="$(step_line $'\tmise-apply\t')"
dotfiles_line="$(step_line $'\tdotfiles-sync\t')"
adopt_line="$(step_line $'\tguard-adopt\t')"
verify_line="$(step_line $'\tverify\t')"
if [[ -n "$mise_line" && -n "$dotfiles_line" && -n "$adopt_line" && -n "$verify_line" ]] \
  && (( mise_line < dotfiles_line && dotfiles_line < adopt_line && adopt_line < verify_line )); then
  good "step order mise-apply < dotfiles-sync < guard-adopt < verify"
else
  bad "step order broken (mise=$mise_line dotfiles=$dotfiles_line adopt=$adopt_line verify=$verify_line)"
fi

# Rerun: steps.tsv persists across runs, so a bare status read can return the
# previous run's row. Require the rerun to append a new guard-adopt line and
# check that new line's status.
adopt_lines_before="$(grep -c $'\tguard-adopt\t' "$steps_file" 2>/dev/null || printf '')"
run_converge ok "$stub_bin:/usr/bin:/bin:/usr/sbin:/sbin"
adopt_lines_after="$(grep -c $'\tguard-adopt\t' "$steps_file" 2>/dev/null || printf '')"
last_adopt_status="$(awk -F'\t' '$2 == "guard-adopt" { st = $3 } END { print st }' "$steps_file" || printf '')"
if [[ "$adopt_lines_after" -gt "${adopt_lines_before:-0}" && "$last_adopt_status" == "ok" ]]; then
  good "rerun -> guard-adopt ok"
else
  bad "rerun -> guard-adopt lines ${adopt_lines_before:-0} -> ${adopt_lines_after:-0}, last status ${last_adopt_status:-none} (want +1 ok)"
fi

if [[ "$failures" -gt 0 ]]; then
  note "$failures contract check(s) failed"
  exit 1
fi
note "all guard-adopt contract checks passed"
