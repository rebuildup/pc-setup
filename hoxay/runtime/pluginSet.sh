#!/usr/bin/env bash
# Install the pinned rebuildup/hoxay-plugins set used by hoxay
# (pc-setup#239, rebuildup/hoxay#358, pc-setup#511).
#
# The fifteen plugins and their full commit SHAs mirror the contract pins in
# rebuildup/hoxay `docs/migration/contracts/boundary/plugins.md`
# @ release-0-9-0 (inbox v0.1.0, git v0.2.0, projects v0.3.0,
# checkpoints v0.4.0, automations v0.7.0, conversations/usage/artifacts/
# textgen/controls/secrets/mcp v0.5.0 @ d23205af = tag v0.9.0,
# handoff/session(v1) @ 9427010, sessions v0.1.0 @ 9427010,
# machines v0.1.0 @ 08f96a4 — the RC pin-backport carrying the
# --socket/--session fix, hoxay-plugins#264). Each plugin installs
# independently through the official `herdr plugin install --ref <sha>`
# path; state lives under herdr's own plugin directories, so
# reinstalling never loses organize state.
#
# Targets (pc-setup#511): the local herdr plus every enabled SSH machine
# in `herdr machine list` — plugin state is per herdr installation
# (~/.config/herdr/plugins), shared by all sessions on that host, so a
# remote converge covers every session the machine serves. Selection:
#   (default)        local host only
#   --all            local + all enabled machines in the registry
#   --machine <sel>  local + one registry machine (id, label or target;
#                    repeatable)
#   --local          explicit local-only (same as default)
# Unreachable or prerequisite-missing machines are skipped with a
# warning; `--check` reports them as drift (exit 1) like any other
# mismatch. Machines outside the enabled registry are never touched.
#
# Exit codes: 0 every target converged (or at pin under --check),
# 1 a real failure — or, under --check, any drift including unreachable
# machines, 2 usage error, 4 apply mode completed with only
# unreachable/prerequisite-missing machines (warnings only; the next
# run retries them). Callers must key on the exit code, never on
# output strings: 4 is the only non-fatal nonzero.
#
# Idempotent: a plugin already installed at the pinned commit is skipped;
# a different commit is re-installed at the pin. `--check` only reports.
#
# Prerequisites per target: `herdr` (>= 0.9.0), `git` and `bun` on PATH —
# plugin manifest commands run `bun run`; the machines plugin ships a
# prebuilt native binary and needs neither. Non-login ssh sessions may
# not carry the user PATH (mise shims); remote probes try the login
# shell first and fall back to a PATH that includes the common mise
# shim dirs.
#
# Usage: pluginSet.sh [--check] [--local|--all|--machine <sel>]...
set -euo pipefail

CHECK_ONLY=0
TARGET_MODE="local"
MACHINE_SELS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --local) TARGET_MODE="local"; shift ;;
    --all) TARGET_MODE="all"; shift ;;
    --machine) [[ $# -ge 2 ]] || { echo "pluginSet: --machine needs a selector" >&2; exit 2; }; TARGET_MODE="machines"; MACHINE_SELS+=("$2"); shift 2 ;;
    *) echo "pluginSet: unknown argument: $1" >&2; exit 2 ;;
  esac
done

log() { printf '[hoxay plugins] %s\n' "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# name|full commit SHA — keep in sync with plugins-boundary.md
# (docs/migration/contracts/boundary/plugins.md @ release-0-9-0).
PLUGINS=(
  "inbox|414e87dea9faa5c221fb27508e5828f086849836"
  "git|d0578307a856e53af210775f9cb95c9f593d6f87"
  "projects|2dcb2abfa57b0adcf5d1109f76087e19b3dfae07"
  "checkpoints|ae4f214c523d05128354a8c4ba493b62cd8e843f"
  "automations|6c1cfa501323772e7c1c008c3dbcd7e364feb0b3"
  "conversations|d23205af0cd2ff7dba25f72e1f3b872762a108ee"
  "usage|d23205af0cd2ff7dba25f72e1f3b872762a108ee"
  "artifacts|d23205af0cd2ff7dba25f72e1f3b872762a108ee"
  "handoff|9427010ce823ffa57047945ba1f9f4205fe184f8"
  "textgen|d23205af0cd2ff7dba25f72e1f3b872762a108ee"
  "controls|d23205af0cd2ff7dba25f72e1f3b872762a108ee"
  "secrets|d23205af0cd2ff7dba25f72e1f3b872762a108ee"
  "machines|08f96a4d151f0edb72b61483376ff977177f92e8"
  "sessions|9427010ce823ffa57047945ba1f9f4205fe184f8"
  "mcp|d23205af0cd2ff7dba25f72e1f3b872762a108ee"
)

# ---------------------------------------------------------------- local --

command -v herdr >/dev/null 2>&1 || die "herdr not found on PATH"
command -v bun >/dev/null 2>&1 || die "bun not found on PATH (plugin commands run 'bun run')"

# resolved_commit of one installed plugin (empty when absent/malformed).
installed_commit() {
  herdr plugin list --json | bun -e '
    const d = JSON.parse(await new Response(Bun.stdin.stream()).text());
    const plugins = d?.result?.plugins ?? [];
    const p = plugins.find((x) => x && x.plugin_id === process.argv[1]);
    process.stdout.write(p?.source?.resolved_commit ?? "");
  ' "$1"
}

converge_local() {
  local rc=0 entry name rest sha plugin_id have
  for entry in "${PLUGINS[@]}"; do
    name="${entry%%|*}"
    rest="${entry#*|}"
    sha="${rest##*|}"
    plugin_id="rebuildup.$name"
    have="$(installed_commit "$plugin_id")"
    if [[ "$have" == "$sha" ]]; then
      log "local: $plugin_id already at pin ${sha:0:12}"
      continue
    fi
    if [[ "$CHECK_ONLY" == "1" ]]; then
      if [[ -z "$have" ]]; then
        log "local: $plugin_id MISSING (pin ${sha:0:12})"
      else
        log "local: $plugin_id at ${have:0:12}, pin is ${sha:0:12}"
      fi
      rc=1
      continue
    fi
    log "local: installing $plugin_id @ ${sha:0:12}"
    herdr plugin install "rebuildup/hoxay-plugins/plugins/$name" --ref "$sha" -y \
      || { log "ERROR: local install failed for $plugin_id" >&2; rc=1; }
  done
  return "$rc"
}

# --------------------------------------------------------------- remote --

# Enabled SSH machines from the local herdr registry — one JSON dump,
# parsed once into id<TAB>target<TAB>session<TAB>label rows. Read-only.
registry_machines() {
  herdr machine list --json | bun -e '
    const d = JSON.parse(await new Response(Bun.stdin.stream()).text());
    const list = Array.isArray(d) ? d : (d?.result?.machines ?? d?.machines ?? []);
    for (const m of list) {
      if (!m || m.enabled !== true) continue;
      const target = m.target ?? m.ssh_target ?? "";
      if (!target) continue;
      process.stdout.write([m.id ?? "", target, m.session ?? "default", m.label ?? ""].join("\t") + "\n");
    }
  '
}

# Resolve --machine selectors (id, label or ssh target) against the
# registry; unknown selectors are an error, never a guess.
select_machines() {
  local sel id target session label
  while IFS=$'\t' read -r id target session label; do
    [[ -n "$target" ]] || continue
    for sel in "${MACHINE_SELS[@]}"; do
      if [[ "$sel" == "$id" || "$sel" == "$target" || "$sel" == "$label" ]]; then
        printf '%s\t%s\t%s\n' "$id" "$target" "$session"
      fi
    done
  done < <(registry_machines)
}

# Remote converge script — the same pin loop, executed on the target
# host over ssh. Emitted once; plugin pins are inlined so remote and
# local can never drift apart within a run.
remote_script() {
  cat <<'REMOTE_EOF'
set -u
export PATH="$HOME/.local/share/mise/shims:$HOME/.local/bin:/usr/local/bin:$PATH"
LOG_PREFIX="[hoxay plugins remote]"
log() { printf '%s %s\n' "$LOG_PREFIX" "$*"; }
command -v herdr >/dev/null 2>&1 || { log "SKIP: herdr not found on PATH"; exit 3; }
command -v git >/dev/null 2>&1 || { log "SKIP: git not found on PATH"; exit 3; }
command -v bun >/dev/null 2>&1 || { log "SKIP: bun not found on PATH"; exit 3; }

installed_commit() {
  herdr plugin list --json | bun -e '
    const d = JSON.parse(await new Response(Bun.stdin.stream()).text());
    const plugins = d?.result?.plugins ?? [];
    const p = plugins.find((x) => x && x.plugin_id === process.argv[1]);
    process.stdout.write(p?.source?.resolved_commit ?? "");
  ' "$1" 2>/dev/null
}

rc=0
REMOTE_EOF
  local entry name rest sha
  for entry in "${PLUGINS[@]}"; do
    name="${entry%%|*}"; rest="${entry#*|}"; sha="${rest##*|}"
    cat <<EOF
have="\$(installed_commit "rebuildup.$name")"
if [[ "\$have" == "$sha" ]]; then
  log "rebuildup.$name already at pin ${sha:0:12}"
elif [ "$CHECK_ONLY" = "1" ]; then
  if [[ -z "\$have" ]]; then log "rebuildup.$name MISSING (pin ${sha:0:12})"; else log "rebuildup.$name at \${have:0:12}, pin is ${sha:0:12}"; fi
  rc=1
else
  log "installing rebuildup.$name @ ${sha:0:12}"
  herdr plugin install "rebuildup/hoxay-plugins/plugins/$name" --ref "$sha" -y || { log "ERROR: install failed for rebuildup.$name"; rc=1; }
fi
EOF
  done
  cat <<'REMOTE_EOF'
exit "$rc"
REMOTE_EOF
}

# plugin_warned: set when a target failed only because it is unreachable
# or lacks prerequisites. It is tracked separately from rc so apply mode
# can exit 4 (warnings only) while real failures still exit 1 — callers
# never have to grep output strings to tell the two apart.
plugin_warned=0

converge_remote() { # $1 = label, $2 = ssh target
  local label="$1" target="$2" script out src
  script="$(remote_script)"
  # Non-interactive ssh: BatchMode (never prompt), bounded connect. The
  # remote script exports the mise-shim PATH itself, so a plain
  # non-login `bash -s` resolves herdr/bun on WSL-style remotes.
  out="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" 'bash -s' <<<"$script" 2>&1)" && src=0 || src=$?
  if [[ "$src" -eq 255 || "$src" -eq 3 ]]; then
    log "WARN: $label ($target) unreachable or missing prerequisites (exit $src) — plugins not converged"
    printf '%s\n' "$out" | sed 's/^/    /' >&2
    plugin_warned=1
    # --check counts unreachable machines as drift (exit 1); apply mode
    # reports them through the warnings-only exit at the end.
    [[ "$CHECK_ONLY" == "1" ]] && return 1
    return 0
  fi
  printf '%s\n' "$out" | sed "s/^/[$label] /"
  return "$src"
}

# ----------------------------------------------------------------- main --

rc=0
converge_local || rc=1

case "$TARGET_MODE" in
  local) ;;
  all)
    while IFS=$'\t' read -r id target session label; do
      [[ -n "$target" ]] || continue
      converge_remote "${label:-${id:-$target}}" "$target" || rc=1
    done < <(registry_machines)
    ;;
  machines)
    matched=0
    while IFS=$'\t' read -r id target session; do
      [[ -n "$target" ]] || continue
      matched=1
      converge_remote "${id:-$target}" "$target" || rc=1
    done < <(select_machines)
    [[ "$matched" == "1" ]] || die "no registry machine matched: ${MACHINE_SELS[*]}"
    ;;
esac

# Apply mode distinguishes "the run completed and the only failures were
# unreachable/prerequisite-missing machines" (exit 4) from real failures
# (exit 1). --check keeps exit 1 for any drift, unreachable machines
# included, per the contract above.
if [[ "$rc" -eq 0 && "$plugin_warned" == "1" && "$CHECK_ONLY" == "0" ]]; then
  exit 4
fi
exit "$rc"
