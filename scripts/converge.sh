#!/usr/bin/env bash
# Converge this machine to the adopted state committed on origin/main (ADR-0016).
#
# Adoption (choosing new upstream versions) belongs to the GitHub Actions update
# train (ADR-0010). This script only consumes committed adopted state:
#   - it never runs `mise upgrade` or `mise lock`, and never resolves `latest`;
#   - mise is only asked to install the committed lock (`--locked`) through
#     scripts/toolchain/applyGlobalMise.sh, which lives in the deployment checkout.
#
# Exit codes:
#   0   every step converged
#   1   a step failed (see the status report)
#   3   converged except for steps skipped or pending (dirty checkout, PR #154)
#   75  another run holds the lock
set -euo pipefail

script_path="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/$(basename -- "${BASH_SOURCE[0]}")"
script_dir="$(dirname -- "$script_path")"

deploy_dir="${PC_SETUP_DEPLOY_DIR:-$HOME/.local/share/pc-setup/deploy}"
deploy_repo_url="${PC_SETUP_REPO_URL:-https://github.com/rebuildup/pc-setup.git}"
dotfiles_dir="${DOTFILES_DIR:-$HOME/.dotfiles}"
# Contract ref the deployment checkout must already be on; syncDotfiles.sh
# refuses any other ref instead of switching branches (rebuildup/pc-setup#537).
dotfiles_ref="${DOTFILES_REF:-main}"
state_dir="${PC_SETUP_STATE_DIR:-$HOME/.local/state/pc-setup}"
converge_dir="$state_dir/converge"
lock_dir="$state_dir/converge.lock"
steps_file="$converge_dir/steps.tsv"
run_file="$converge_dir/run.env"
log_dir="$state_dir/logs"
mise_config_path="$HOME/.config/mise/config.toml"
# Optional machine-local Infisical Machine Identity credentials for unattended
# steps (devices sync). The file is never committed or logged; absent file means
# ambient auth (user session) is used instead (rebuildup/pc-setup#343).
secrets_env_file="${PC_SETUP_SECRETS_ENV_FILE:-$HOME/.config/infisical/machine-identity.env}"

log_file="${PC_SETUP_CONVERGE_LOG:-$log_dir/converge-$(date -u +%Y%m%dT%H%M%SZ)-$$.log}"
deploy_ok="${PC_SETUP_CONVERGE_DEPLOY_OK:-0}"
dotfiles_ready=0

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# redact_urls: drops userinfo from URLs (scheme://user:secret@host becomes
# scheme://***@host). Remote URLs can carry a token; ADR-0016 §5 keeps credentials
# out of the shareable status report, so every URL-bearing text passes through here.
redact_urls() {
  sed -E 's#([A-Za-z][A-Za-z0-9+.-]*://)[^/@[:space:]]+@#\1***@#g'
}

# record <step> <ok|skipped|error|fail|pending> <detail>
# Detail strings are authored here. Raw tool output stays in the log file.
record() {
  local step="$1" status="$2" detail="${3//$'\t'/ }"
  detail="${detail//$'\n'/ }"
  detail="$(printf '%s' "$detail" | redact_urls)"
  printf '%s\t%s\t%s\t%s\n' "$(now_iso)" "$step" "$status" "$detail" >>"$steps_file"
  printf '%-16s %-8s %s\n' "$step" "$status" "$detail"
}

lock_owner() {
  cat "$lock_dir/pid" 2>/dev/null || printf ''
}

# mkdir is atomic on every platform we run on, and macOS has no flock(1).
# A lock whose owner pid is gone is stale. It is moved aside before removal so a
# concurrent reclaimer cannot delete a lock that was just re-acquired.
acquire_lock() {
  mkdir -p "$state_dir"
  local attempt owner
  for attempt in 1 2 3; do
    if mkdir "$lock_dir" 2>/dev/null; then
      printf '%s\n' "$$" >"$lock_dir/pid"
      return 0
    fi
    owner="$(lock_owner)"
    if [[ -z "$owner" ]]; then
      # The holder may have created the directory and not yet written its pid.
      sleep 2
      owner="$(lock_owner)"
    fi
    # exec keeps the pid, so the re-executed deployed copy finds its own lock.
    if [[ -n "$owner" && "$owner" == "$$" ]]; then
      return 0
    fi
    if [[ -n "$owner" ]] && kill -0 "$owner" 2>/dev/null; then
      printf 'another converge run holds the lock (pid %s)\n' "$owner" >&2
      return 75
    fi
    mv "$lock_dir" "$lock_dir.stale.$$.$attempt" 2>/dev/null \
      || printf 'warn: could not move stale converge lock aside\n' >&2
    rm -rf "$lock_dir.stale.$$.$attempt"
  done
  printf 'could not acquire converge lock: %s\n' "$lock_dir" >&2
  return 75
}

release_lock() {
  if [[ "$(lock_owner)" == "$$" ]]; then
    rm -rf "$lock_dir"
  fi
}

# git echoes remote URLs into the log. Redact the log in place before the status
# report is written; the log itself stays local, but it must not hold a token.
redact_log() {
  [[ -f "$log_file" ]] || return 0
  python3 -I - "$log_file" <<'PY' || printf 'warn: converge log redaction failed\n' >&2
import os
import re
import sys
import tempfile

path = sys.argv[1]
with open(path, encoding="utf-8", errors="replace") as fh:
    text = fh.read()
clean = re.sub(r"([A-Za-z][A-Za-z0-9+.-]*://)[^/@\s]+@", r"\1***@", text)
if clean != text:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".redact.")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(clean)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
PY
}

# Runs on every exit, including failures, so the status report always reflects
# the last attempt. The exit code of the script is preserved.
finish_run() {
  local rc=$?
  trap - EXIT
  printf 'finished=%s\nexit=%s\n' "$(now_iso)" "$rc" >>"$run_file"
  redact_log
  "$script_dir/converge-status.sh" --write >>"$log_file" 2>&1 \
    || printf 'warn: converge status report write failed\n' >&2
  release_lock
  exit "$rc"
}

sync_deploy() {
  if [[ ! -e "$deploy_dir" ]]; then
    mkdir -p "$(dirname -- "$deploy_dir")"
    if git clone --quiet --branch main --single-branch "$deploy_repo_url" "$deploy_dir" >>"$log_file" 2>&1; then
      deploy_ok=1
      record deploy-sync ok "cloned main at $(git -C "$deploy_dir" rev-parse --short HEAD)"
    else
      record deploy-sync error "clone of $deploy_repo_url failed"
    fi
    return 0
  fi

  if [[ ! -d "$deploy_dir/.git" ]]; then
    record deploy-sync error "$deploy_dir exists and is not a git checkout"
    return 0
  fi

  local origin branch before after
  origin="$(git -C "$deploy_dir" remote get-url origin 2>/dev/null)" || origin=""
  if [[ "$origin" != "$deploy_repo_url" ]]; then
    record deploy-sync error "origin is '$origin', expected $deploy_repo_url"
    return 0
  fi

  branch="$(git -C "$deploy_dir" symbolic-ref --quiet --short HEAD 2>/dev/null)" || branch=""
  if [[ "$branch" != main ]]; then
    record deploy-sync error "deploy checkout is on '${branch:-detached HEAD}', expected main"
    return 0
  fi

  # Refuse rather than reset or stash: local edits in the deployment checkout
  # are someone's work, and converge must never discard them.
  if [[ -n "$(git -C "$deploy_dir" status --porcelain)" ]]; then
    record deploy-sync skipped "deploy checkout has local changes; not updated and dependent steps skipped"
    return 0
  fi

  if ! git -C "$deploy_dir" fetch --quiet origin main >>"$log_file" 2>&1; then
    record deploy-sync error "fetch of origin/main failed"
    return 0
  fi

  before="$(git -C "$deploy_dir" rev-parse HEAD)"
  if ! git -C "$deploy_dir" merge --quiet --ff-only origin/main >>"$log_file" 2>&1; then
    record deploy-sync error "main cannot fast-forward to origin/main"
    return 0
  fi
  after="$(git -C "$deploy_dir" rev-parse HEAD)"

  deploy_ok=1
  if [[ "$before" == "$after" ]]; then
    record deploy-sync ok "main at ${after:0:12}, no change"
  else
    record deploy-sync ok "main ${before:0:12} -> ${after:0:12}"
  fi
}

# Hand over to the deployed copy of this script after the sync, so a converge.sh
# that just arrived from origin/main is the one that runs the remaining steps.
# Bash reads a script incrementally; replacing the file under a running script is
# not safe. exec keeps the pid, so the lock held by this run stays valid.
reexec_deployed_copy() {
  local deployed="$deploy_dir/scripts/converge.sh"
  [[ "$deploy_ok" == 1 && -f "$deployed" ]] || return 0
  local deployed_real
  deployed_real="$(cd -- "$(dirname -- "$deployed")" && pwd -P)/converge.sh"
  if [[ "$deployed_real" == "$script_path" ]]; then
    return 0
  fi
  export PC_SETUP_CONVERGE_REEXEC=1
  export PC_SETUP_CONVERGE_DEPLOY_OK=1
  export PC_SETUP_CONVERGE_LOG="$log_file"
  exec bash "$deployed" "$@"
}

apply_mise() {
  if [[ "$deploy_ok" != 1 ]]; then
    record mise-apply skipped "deploy checkout not converged in this run"
    return 0
  fi

  local previous_config="" rc=0 lock_before="" lock_after=""
  # The machine-global config is a copy of the repository's config, so the
  # previous content has to be read before the apply replaces it. It is what
  # the dsh-declaration check below compares against the deployed config.
  if [[ -f "$mise_config_path" ]]; then
    previous_config="$(cat "$mise_config_path" 2>/dev/null)" || previous_config=""
  fi
  lock_before="$(git -C "$deploy_dir" hash-object .config/mise.global.lock 2>/dev/null)" || lock_before=""

  # apply-global-mise.sh runs one unlocked `mise install gh` before its auth check.
  # Without MISE_LOCKED=1, mise writes lock-time provenance into the machine's
  # lock (observed: ~650 added lines in the deployment checkout while the lock
  # was a symlink into it). The lock is a copy now, so that rewrite lands in the
  # copy; MISE_LOCKED=1 keeps it from happening at all. The lock hash is
  # compared afterwards as a safety net; the script reports a change and never
  # restores it.
  #
  # apply-global-mise.sh copies the config from the deployment checkout and then
  # runs `mise install --locked`. A failed install is not rolled back: mise
  # installs are additive, the previous versions stay on disk, and the status
  # report lists what is missing.
  if MISE_LOCKED=1 "$deploy_dir/scripts/toolchain/applyGlobalMise.sh" >>"$log_file" 2>&1; then
    if grep -Fq 'using committed mise global lock' "$log_file"; then
      record mise-apply ok "config applied from deploy checkout; locked install ok"
    else
      record mise-apply ok "config applied from deploy checkout; install ok without a committed lock"
    fi
  else
    rc=$?
    record mise-apply error "apply-global-mise.sh exited $rc; see $log_file"
  fi

  lock_after="$(git -C "$deploy_dir" hash-object .config/mise.global.lock 2>/dev/null)" || lock_after=""
  if [[ "$lock_before" != "$lock_after" ]]; then
    record adopted-lock error "apply changed the adopted mise.global.lock in the deploy checkout; not restored automatically, review with git -C $deploy_dir diff"
  fi

  # Known caveat (ADR-0016): npm:@deepseek-ai/dsh exists only in unmerged PR #154.
  if [[ -n "$previous_config" ]] \
    && grep -Fq 'deepseek-ai/dsh' <<<"$previous_config" \
    && ! grep -Fq 'deepseek-ai/dsh' "$deploy_dir/.config/mise.global.toml"; then
    record dsh-declaration pending "npm:@deepseek-ai/dsh is declared only in unmerged PR #154; dsh is no longer managed by main"
  fi
}

# A trial candidate (rebuildup/pc-setup#445) is only legitimate while it is
# strictly newer than the managed install. Reconciling right after the
# locked mise apply prunes any candidate the managed release has caught up
# with, so a stale candidate can never shadow a later published update.
reconcile_sg_candidate() {
  if [[ "$deploy_ok" != 1 ]]; then
    record sg-candidate skipped "deploy checkout not converged in this run"
    return 0
  fi
  local script="$deploy_dir/scripts/toolchain/skillGraphCandidate.sh"
  if [[ ! -x "$script" ]]; then
    record sg-candidate skipped "skillGraphCandidate.sh not in deploy checkout"
    return 0
  fi
  if "$script" reconcile >>"$log_file" 2>&1; then
    record sg-candidate ok "candidate reconciled against managed install"
  else
    record sg-candidate error "skillGraphCandidate.sh reconcile exited $?; see $log_file"
  fi
}

sync_dotfiles() {
  if [[ -d "$dotfiles_dir/.git" && -n "$(git -C "$dotfiles_dir" status --porcelain 2>/dev/null)" ]]; then
    record dotfiles-sync skipped "$dotfiles_dir has local changes; sync and link skipped"
    return 0
  fi

  if [[ "$deploy_ok" != 1 ]]; then
    record dotfiles-sync skipped "deploy checkout not converged in this run; sync and link skipped"
    return 0
  fi

  local rc=0
  if DOTFILES_DIR="$dotfiles_dir" DOTFILES_REF="$dotfiles_ref" \
     "$deploy_dir/scripts/checkout/syncDotfiles.sh" >>"$log_file" 2>&1; then
    record dotfiles-sync ok "synced $dotfiles_dir"
  else
    rc=$?
    record dotfiles-sync error "sync-dotfiles.sh exited $rc; see $log_file"
    return 0
  fi

  if [[ -x "$dotfiles_dir/script/link" ]]; then
    # Keep link's own output apart so the first conflict line can go into the step
    # detail (status.json readers see why without opening the log). The text is
    # copied to the log as before. Only the "conflict " prefix that script/link
    # writes is matched; nothing else is parsed.
    local link_out
    link_out="$(mktemp "${TMPDIR:-/tmp}/converge-link.XXXXXX")"
    if "$dotfiles_dir/script/link" >"$link_out" 2>&1; then
      cat "$link_out" >>"$log_file"
      rm -f "$link_out"
      record dotfiles-link ok "script/link is idempotent and reported success"
      dotfiles_ready=1
    else
      rc=$?
      cat "$link_out" >>"$log_file"
      local conflict=""
      conflict="$(grep -m1 '^conflict ' "$link_out" 2>/dev/null | cut -c1-200)" || conflict=""
      rm -f "$link_out"
      if [[ -n "$conflict" ]]; then
        record dotfiles-link error "script/link exited $rc; $conflict; see $log_file"
      else
        record dotfiles-link error "script/link exited $rc; see $log_file"
      fi
    fi
  else
    record dotfiles-link error "$dotfiles_dir/script/link is missing or not executable"
  fi
}

# guard adoption (rebuildup/pc-setup#421, rebuildup/dotfiles#310): after the
# dotfiles checkout and its links converge, the dotfiles-owned guard-sync.ts
# materializes the common rules generations, writes the effective guard
# config, and runs `guard setup`. The script emits a structured
# GUARD_SYNC_RESULT line; converge maps it without re-deriving state from
# PATH presence: ok -> ok, pending/busy/unmanaged -> skipped with reason,
# error or missing result -> error.
adopt_guard() {
  if [[ "$deploy_ok" != 1 ]]; then
    record guard-adopt skipped "deploy checkout not converged in this run"
    return 0
  fi
  # guard adoption runs against the synced dotfiles checkout, so it must wait
  # for dotfiles sync and link to converge in this run — a dirty checkout or
  # a failed link must not feed guard-sync.ts.
  if [[ "$dotfiles_ready" != 1 ]]; then
    record guard-adopt skipped "dotfiles sync/link did not converge in this run"
    return 0
  fi

  local guard_sync="$dotfiles_dir/script/guard-sync.ts"
  if [[ ! -f "$guard_sync" ]]; then
    record guard-adopt skipped "guard-sync.ts not in $dotfiles_dir (dotfiles#310 not merged)"
    return 0
  fi
  # The converge PATH does not include mise shims (LaunchAgent / systemd
  # service environments), so resolve bun through the managed shim dir —
  # the same PATH prefix sync_devices uses.
  if ! PATH="$HOME/.local/share/mise/shims:$PATH" command -v bun >/dev/null 2>&1; then
    record guard-adopt error "bun not on PATH; cannot evaluate guard adoption state"
    return 0
  fi

  local out status reason result_line sync_rc=0
  out="$(cd "$dotfiles_dir" && PATH="$HOME/.local/share/mise/shims:$PATH" bun "$guard_sync" sync 2>&1)" || sync_rc=$?
  printf '%s\n' "$out" >>"$log_file"
  result_line="$(printf '%s\n' "$out" | grep '^GUARD_SYNC_RESULT ' | tail -n 1)" || result_line=""
  status="$(printf '%s\n' "$result_line" | grep -oE '"status":"[^"]+"' | head -n 1 | cut -d'"' -f4)" || status=""
  reason="$(printf '%s\n' "$result_line" | grep -oE '"reason":"[^"]*"' | head -n 1 | cut -d'"' -f4)" || reason=""

  case "$status" in
    ok)
      record guard-adopt ok "guard rules synced and hook adopted"
      ;;
    pending|busy|unmanaged)
      record guard-adopt skipped "guard-sync ${status}${reason:+: $reason}"
      ;;
    *)
      record guard-adopt error "guard-sync.ts sync failed or returned no result (exit ${sync_rc:-0})${reason:+: $reason}; see $log_file"
      ;;
  esac
}

# WSL detection, the same test platforms/ubuntu-wsl/verify.sh uses. The guard is
# needed because that verify.sh does not refuse a non-WSL Linux host: it only
# warns and then runs its WSL checks. This converge target is WSL2 only, so any
# other Linux host is skipped instead of being verified against the wrong platform.
# devices sync publishes Infisical /devices into generated SSH definitions and
# Herdr machine registrations (dotfiles ADR-0013). It is a Bun script and also
# needs the Infisical CLI, so the mise shims directory is added to the minimal
# converge PATH. `mise exec` is deliberately not used here: it would resolve the
# whole tool graph on every tick, and apply_mise already installed the lock.
sync_devices() {
  if [[ "$deploy_ok" != 1 ]]; then
    record devices-sync skipped "deploy checkout not converged in this run; devices sync skipped"
    return 0
  fi

  local devices_script="$dotfiles_dir/script/devices.ts"
  if [[ ! -f "$devices_script" ]]; then
    record devices-sync skipped "$devices_script is missing"
    return 0
  fi

  local rc=0
  local devices_output=""
  # Machine Identity auth for unattended runs: export the client credentials
  # only for this step's environment. Values are never written to the log.
  if [[ -r "$secrets_env_file" ]]; then
    # shellcheck disable=SC1090
    source "$secrets_env_file"
    # The file uses plain KEY=value lines; sourced variables stay shell-local
    # unless exported, and bun only inherits the environment.
    export INFISICAL_UNIVERSAL_AUTH_CLIENT_ID INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET
  fi
  if devices_output="$(cd "$dotfiles_dir" && PATH="$HOME/.local/share/mise/shims:$PATH" bun "$devices_script" sync </dev/null 2>&1)"; then
    printf '%s\n' "$devices_output" >>"$log_file"
    record devices-sync ok "devices sync converged"
  else
    rc=$?
    printf '%s\n' "$devices_output" >>"$log_file"
    # The devices CLI separates the two cases: exit 75 means the other machine
    # is temporarily unreachable, exit 1 means the configuration itself is
    # wrong. A temporarily unreachable machine recovers on its own, and the next
    # tick of this converge retries it, so the run completes with a pending
    # step instead of a failure (rebuildup/dotfiles#263,
    # rebuildup/pc-setup#296). The 'unavailable or rejected' string match is a
    # transitional fallback for devices CLI builds that predate the exit-code
    # contract; it only ever reported the transient case. Restrict it to
    # rc == 1 so other permanent failures are not masked as pending.
    if [[ "$rc" == 75 ]] || { [[ "$rc" == 1 ]] && grep -Fq 'unavailable or rejected' <<<"$devices_output"; }; then
      record devices-sync pending "some devices are temporarily unreachable; the next converge run retries them; see $log_file"
    else
      record devices-sync error "devices sync exited $rc; see $log_file"
    fi
  fi
}

# hoxay-launch-sweep: re-assert the single launch-candidate contract between
# lifecycle runs (rebuildup/pc-setup#479). A dev or verification launch
# re-registers build outputs in Launch Services; the hourly sweep unregisters
# every non-canonical managed record again while keeping the files themselves,
# so dev builds stay launchable by path. Exit 10 from the script means hoxay
# is not installed on this machine and is recorded as a skip.
hoxay_launch_sweep() {
  if [[ "$(uname -s)" != "Darwin" ]]; then
    return 0
  fi
  local script="$deploy_dir/hoxay/lifecycle/sweep.sh"
  if [[ ! -f "$script" ]]; then
    record hoxay-ls-sweep skipped "sweep.sh not in deploy checkout"
    return 0
  fi

  local rc=0 out
  out="$(bash "$script" 2>&1)" || rc=$?
  case "$rc" in
    0) record hoxay-ls-sweep ok "$out" ;;
    10) record hoxay-ls-sweep skipped "$out" ;;
    *) record hoxay-ls-sweep error "sweep exited $rc; see $log_file" ;;
  esac
}

# hoxay-plugin-set: converge the pinned hoxay-plugins contract on this host
# and every enabled SSH machine in the local herdr registry
# (rebuildup/pc-setup#511). This is the periodic owner of plugin
# convergence: install.sh/update.sh still call pluginSet.sh --all
# best-effort, but a machine that never updates the hoxay GUI still
# converges on the regular tick. pluginSet.sh --all applies the pins;
# machines that are unreachable or miss prerequisites come back as
# warnings only, which pluginSet.sh reports as exit 4 — that maps to
# pending so the next run retries them, never a silent skip. Every other
# non-zero exit is a real failure and records error. Classification keys
# on the exit code only; output strings are never parsed.
converge_hoxay_plugins() {
  if [[ "$deploy_ok" != 1 ]]; then
    record hoxay-plugin-set skipped "deploy checkout not converged in this run"
    return 0
  fi
  local script="$deploy_dir/hoxay/runtime/pluginSet.sh"
  if [[ ! -f "$script" ]]; then
    record hoxay-plugin-set skipped "pluginSet.sh not in deploy checkout"
    return 0
  fi

  # pluginSet.sh needs herdr and bun on PATH; the converge PATH has no
  # mise shims (LaunchAgent / systemd service environments), so resolve
  # through the managed shim dir like the other Bun-dependent steps.
  local path="$HOME/.local/share/mise/shims:$PATH"
  if ! PATH="$path" command -v herdr >/dev/null 2>&1 \
    || ! PATH="$path" command -v bun >/dev/null 2>&1; then
    record hoxay-plugin-set skipped "herdr or bun not on PATH; no managed herdr plugins on this host"
    return 0
  fi

  local out rc=0
  out="$(PATH="$path" bash "$script" --all </dev/null 2>&1)" || rc=$?
  printf '%s\n' "$out" >>"$log_file"
  if [[ "$rc" -eq 0 ]]; then
    record hoxay-plugin-set ok "plugin set converged on local herdr and enabled machines"
  elif [[ "$rc" -eq 4 ]]; then
    record hoxay-plugin-set pending "some herdr machines unreachable or missing prerequisites; the next converge run retries them; see $log_file"
  else
    record hoxay-plugin-set error "plugin converge exited $rc; see $log_file"
  fi
}

is_wsl() {
  [[ -n "${WSL_DISTRO_NAME:-}" || -n "${WSL_INTEROP:-}" ]] \
    || grep -qiE '(microsoft|wsl)' /proc/sys/kernel/osrelease 2>/dev/null
}

run_verify() {
  if [[ "$deploy_ok" != 1 ]]; then
    record verify skipped "deploy checkout not converged in this run"
    return 0
  fi

  local verify_script=""
  case "$(uname -s)" in
    Darwin) verify_script="$deploy_dir/platforms/macos/verify.sh" ;;
    Linux)
      if is_wsl; then
        verify_script="$deploy_dir/platforms/ubuntu-wsl/verify.sh"
      else
        record verify skipped "Linux host is not WSL; no verify for this platform"
        return 0
      fi
      ;;
  esac

  if [[ -z "$verify_script" || ! -f "$verify_script" ]]; then
    record verify skipped "no verify script for $(uname -s) in the deploy checkout"
    return 0
  fi

  # verify checks tools by name (node, python, ...), which only resolve inside the
  # mise environment. A bare LaunchAgent has a fixed PATH without mise shims, so
  # verify runs under `mise exec`. Missing mise is a documented skip, not a failure.
  # MISE_EXEC_AUTO_INSTALL=0 keeps verify from installing anything: a missing tool
  # shows up as a verify failure instead of a silent install.
  if ! command -v mise >/dev/null 2>&1; then
    record verify skipped "mise not found on PATH; verify not run"
    return 0
  fi

  # stdin is closed so a sudo prompt fails instead of hanging a background run.
  local rc=0
  if MISE_EXEC_AUTO_INSTALL=0 mise -C "$HOME" exec -- bash "$verify_script" </dev/null >>"$log_file" 2>&1; then
    record verify ok "verify passed (inside mise exec)"
  else
    rc=$?
    record verify fail "verify exited $rc under mise exec; see $log_file"
  fi
}

# ci-hygiene: self-hosted runner fleet maintenance (docker prune, _work
# cleanup, journald vacuum). WSL-only; installs systemd USER units from the
# deploy checkout. Idempotent: units are rewritten every run and the timer is
# re-enabled only when it is not already active. Machines without
# actions-runner-* dirs or a reachable user manager record a skip.
install_ci_hygiene() {
  if [[ "$(uname -s)" != "Linux" ]] || ! is_wsl; then
    return 0
  fi
  if ! compgen -G "$HOME/actions-runner-*/_work" >/dev/null; then
    return 0
  fi
  if ! command -v systemctl >/dev/null 2>&1 \
    || ! systemctl --user show-environment >/dev/null 2>&1; then
    record ci-hygiene skipped "systemd user manager not reachable"
    return 0
  fi

  local unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  local deploy_platform="$deploy_dir/platforms/ubuntu-wsl"
  mkdir -p "$unit_dir"

  # Render the service unit: @DEPLOY_DIR@ points at this deployment checkout
  # so the timer always runs the converged copy of the script.
  sed "s|@DEPLOY_DIR@|$deploy_dir|g" \
    "$deploy_platform/ci-hygiene.service.in" >"$unit_dir/ci-hygiene.service"
  cp "$deploy_platform/ci-hygiene.timer.in" "$unit_dir/ci-hygiene.timer"
  chmod +x "$deploy_platform/ci-hygiene.sh"

  if systemctl --user daemon-reload >/dev/null 2>&1 \
    && systemctl --user enable --now ci-hygiene.timer >/dev/null 2>&1; then
    record ci-hygiene ok "user units installed; ci-hygiene.timer enabled"
  else
    record ci-hygiene error "could not enable ci-hygiene.timer; see $log_file"
  fi
}

# runner services: make sure the self-hosted runner fleet is supervised by
# systemd, so a runner that dies comes back on its own (pc-setup#244). The
# unit is installed by the runner's own installer with the custom template in
# the deploy checkout, which adds the restart policy the stock template lacks.
install_runner_services() {
  if [[ "$(uname -s)" != "Linux" ]] || ! is_wsl; then
    return 0
  fi
  if ! compgen -G "$HOME/actions-runner-*" >/dev/null; then
    return 0
  fi
  local script="$deploy_dir/platforms/ubuntu-wsl/selfhosted/ensureRunnerServices.sh"
  if [[ ! -f "$script" ]]; then
    record runner-services skipped "ensureRunnerServices.sh not in deploy checkout"
    return 0
  fi
  if bash "$script" >>"$log_file" 2>&1; then
    record runner-services ok "runner services supervised by systemd; detail in $log_file"
  else
    record runner-services error "runner service step failed; see $log_file"
  fi
}

# dev-hygiene: reclamation of stale regenerable build dirs in everyday
# dev checkouts (ADR-0034). converge runs hourly, so the step is gated with a
# stamp file; the script itself lives in the deploy checkout so every platform
# consumes the converged copy.
#
# macOS generates roughly 30 GiB of build output per day on a 460 GB volume
# with a 30 GiB operating margin, so its retention window is 24h and the
# reclaim has to run often enough for that window to mean something
# (pc-setup#423). Other platforms keep the 7-day window and the daily gate.
run_dev_hygiene() {
  local script="$deploy_dir/scripts/dev-hygiene.sh"
  local stamp="$state_dir/dev-hygiene.last"
  local gate_seconds=72000
  case "$(uname -s)" in
    Darwin) gate_seconds=21600 ;;
  esac
  if [[ ! -f "$script" ]]; then
    record dev-hygiene skipped "dev-hygiene.sh not in deploy checkout"
    return 0
  fi
  if [[ -f "$stamp" ]]; then
    local last now
    last="$(cat "$stamp" 2>/dev/null || echo 0)"
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    now="$(date +%s)"
    if (( now - last < gate_seconds )); then
      record dev-hygiene ok "gate: last run $(( (now - last) / 3600 ))h ago"
      return 0
    fi
  fi
  if bash "$script" >>"$log_file" 2>&1; then
    date +%s >"$stamp"
    record dev-hygiene ok "dev-hygiene ran; detail in $log_file"
  else
    record dev-hygiene error "dev-hygiene failed; see $log_file"
  fi
}

exit_code_from_steps() {
  if grep -Eq $'\t(error|fail)\t' "$steps_file"; then
    return 1
  fi
  if grep -Eq $'\t(skipped|pending)\t' "$steps_file"; then
    return 3
  fi
  return 0
}

main() {
  mkdir -p "$converge_dir" "$log_dir"
  chmod 700 "$state_dir" 2>/dev/null || printf 'warn: could not restrict %s permissions\n' "$state_dir" >&2

  acquire_lock
  trap finish_run EXIT

  if [[ "${PC_SETUP_CONVERGE_REEXEC:-0}" == 1 ]]; then
    # The parent run already synced and wrote its steps; continue the same run.
    printf 'continuing run in deployed copy of converge.sh\n'
  else
    : >"$steps_file"
    printf 'started=%s\nlog=%s\nscript=%s\n' "$(now_iso)" "$log_file" "$script_path" >"$run_file"
    sync_deploy
    reexec_deployed_copy "$@"
  fi

  apply_mise
  reconcile_sg_candidate
  sync_dotfiles
  adopt_guard
  sync_devices
  hoxay_launch_sweep
  converge_hoxay_plugins
  run_verify
  install_ci_hygiene
  install_runner_services
  run_dev_hygiene

  local rc=0
  exit_code_from_steps || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    printf 'converge finished: all steps ok\n'
  else
    printf 'converge finished with exit %s; see status report\n' "$rc"
    exit "$rc"
  fi
}

main "$@"
