#!/usr/bin/env bash
# skill-graph-candidate.sh — provision a skill-graph RELEASE CANDIDATE for
# adoption testing on the real machines (rebuildup/pc-setup#445).
#
# The managed delivery path stays `github:rebuildup/skill-graph` in
# mise.global.toml + mise.global.lock: converge installs the adopted,
# published release through applyGlobalMise.sh and nothing here touches
# that lock. A candidate is different: it is the verified-but-unpublished
# artifact of a skill-graph artifact-verify freeze run, installed under a
# separate machine-local root so the managed install is never shadowed or
# modified:
#
#   ${XDG_STATE_HOME:-~/.local/state}/pc-setup/skill-graph-candidate/<version>/skill-graph
#
# dotfiles treats that root as the trial contract: the agent launcher
# prefers a candidate strictly newer than the managed install, and the
# skill-graph overlay refresh re-materializes hook registrations to the
# same resolution. This script is the provisioning side of that contract.
#
# Verification (rebuildup/skill-graph G-series): a candidate is only as
# trustworthy as the approval record it came from, so install binds the
# tarball to the freeze manifest produced by CI:
#
#   * the manifest must name a `release`-channel artifact for this host's
#     target triple, and the tarball on disk must carry that sha256;
#   * the extracted binary must run `--version` and report a semver;
#   * install is staged and moved into place atomically, so a failure
#     leaves the previous candidate untouched;
#   * the run-fetch path additionally verifies the downloaded manifest's
#     Sigstore provenance with `gh attestation verify` before any digest
#     is trusted.
#
# Lifecycle:
#   * at most one candidate exists at a time — installing a version
#     replaces any other candidate version (replaced, not accumulated);
#   * `reconcile` prunes a candidate that no longer exceeds the newest
#     managed install (stable caught up or moved ahead), which converge
#     runs after mise-apply so a candidate can never shadow a later
#     published update;
#   * `remove` returns the machine to the managed install only.
#
# Usage:
#   install --run <artifact-verify RUN_ID> [--version <X.Y.Z>]
#   install --manifest <freeze-manifest.json> --artifact <tarball> [--version <X.Y.Z>]
#   remove
#   reconcile
#   current
#   status
set -euo pipefail

repo="rebuildup/skill-graph"
root="${XDG_STATE_HOME:-$HOME/.local/state}/pc-setup/skill-graph-candidate"
mise_root="${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}/installs/github-rebuildup-skill-graph"

# Every temporary directory this script creates lives under one root removed
# by the EXIT trap, so die() paths cannot leak downloads or staging dirs.
# The same trap releases the candidate lock, but only when this process
# actually holds it — read-only subcommands must never remove a lock owned
# by a concurrent mutation.
tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/sg-candidate.XXXXXX")"
trap 'rm -rf -- "$tmp_root"; if [ "${candidate_lock_held:-0}" = 1 ]; then rm -rf -- "$candidate_lock_dir"; fi' EXIT

die() {
  printf 'skill-graph-candidate: %s\n' "$*" >&2
  exit 1
}

info() {
  printf 'skill-graph-candidate: %s\n' "$*" >&2
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" | awk '{print $1}'
  else
    shasum -a 256 -- "$1" | awk '{print $1}'
  fi
}

# host_target: the release triple this machine runs.
host_target() {
  case "$(uname -s)/$(uname -m)" in
    Linux/x86_64)   printf 'x86_64-unknown-linux-gnu\n' ;;
    Linux/aarch64|Linux/arm64) printf 'aarch64-unknown-linux-gnu\n' ;;
    Darwin/arm64|Darwin/aarch64) printf 'aarch64-apple-darwin\n' ;;
    Darwin/x86_64)  printf 'x86_64-apple-darwin\n' ;;
    *) die "unsupported host: $(uname -s)/$(uname -m)" ;;
  esac
}

# host_npm_target: the frozen-<npm_target> artifact name for this host.
host_npm_target() {
  case "$(uname -s)/$(uname -m)" in
    Linux/x86_64)   printf 'linux-x64\n' ;;
    Linux/aarch64|Linux/arm64) printf 'linux-arm64\n' ;;
    Darwin/arm64|Darwin/aarch64) printf 'darwin-arm64\n' ;;
    Darwin/x86_64)  printf 'darwin-x64\n' ;;
    *) die "unsupported host: $(uname -s)/$(uname -m)" ;;
  esac
}

# newest_installed_stable: highest real (non-alias) version dir under the
# managed mise install root whose binary is actually executable. An
# interrupted mise install can leave a version dir behind; counting it
# would let reconcile prune a working candidate in favor of a managed
# install that cannot run. Empty when nothing usable is installed.
newest_installed_stable() {
  [ -d "$mise_root" ] || return 0
  local d base
  for d in "$mise_root"/*/; do
    [ -d "$d" ] || continue
    [ -L "${d%/}" ] && continue
    [ -x "${d%/}/skill-graph" ] || continue
    base="$(basename -- "$d")"
    case "$base" in [0-9]*) printf '%s\n' "$base" ;; esac
  done | python3 -c '
import re, sys
def key(v):
    v = v.strip().split("+", 1)[0]
    core, dash, pre = v.partition("-")
    nums = [int(p) if p.isdigit() else 0 for p in re.split(r"[.-]", core)]
    while len(nums) < 3:
        nums.append(0)
    if not dash:
        pre_key = (1, ())
    else:
        pre_key = (0, tuple(
            (0, int(p)) if p.isdigit() else (1, p) for p in pre.split(".")
        ))
    return (nums, pre_key)
vs = [l.strip() for l in sys.stdin if l.strip()]
print(max(vs, key=key) if vs else "")
'
}

# candidate_versions: version dirs currently under the candidate root.
candidate_versions() {
  [ -d "$root" ] || return 0
  local d
  for d in "$root"/*/; do
    [ -d "$d" ] || continue
    basename -- "$d"
  done
}

# newest_candidate: highest version dir under the candidate root.
newest_candidate() {
  candidate_versions | python3 -c '
import re, sys
def key(v):
    v = v.strip().split("+", 1)[0]
    core, dash, pre = v.partition("-")
    nums = [int(p) if p.isdigit() else 0 for p in re.split(r"[.-]", core)]
    while len(nums) < 3:
        nums.append(0)
    if not dash:
        pre_key = (1, ())
    else:
        pre_key = (0, tuple(
            (0, int(p)) if p.isdigit() else (1, p) for p in pre.split(".")
        ))
    return (nums, pre_key)
vs = [l.strip() for l in sys.stdin if l.strip()]
print(max(vs, key=key) if vs else "")
'
}

# version_gt A B: is version A strictly newer than version B? SemVer
# precedence: a release outranks any of its prereleases, build metadata is
# ignored, and numeric prerelease identifiers outrank alphanumeric ones.
version_gt() {
  python3 - "$1" "$2" <<'PY'
import re, sys
def key(v):
    v = v.strip().split("+", 1)[0]
    core, dash, pre = v.partition("-")
    nums = [int(p) if p.isdigit() else 0 for p in re.split(r"[.-]", core)]
    while len(nums) < 3:
        nums.append(0)
    if not dash:
        pre_key = (1, ())
    else:
        pre_key = (0, tuple(
            (0, int(p)) if p.isdigit() else (1, p) for p in pre.split(".")
        ))
    return (nums, pre_key)
sys.exit(0 if key(sys.argv[1]) > key(sys.argv[2]) else 1)
PY
}

# candidate_lock: serialize candidate mutations. Converge's own lock does
# not cover direct invocations, and two installs racing their prune loops
# can delete each other's fresh candidate. The lock is a mkdir lock with a
# pid file; a lock whose owner is dead is broken by the next acquirer, and
# the EXIT trap releases it on every exit path including die().
candidate_lock_dir="$(dirname -- "$root")/.skill-graph-candidate.lock"
candidate_lock_held=0

acquire_candidate_lock() {
  mkdir -p -- "$(dirname -- "$candidate_lock_dir")"
  local tries=0 pid
  while ! mkdir -- "$candidate_lock_dir" 2>/dev/null; do
    pid="$(cat -- "$candidate_lock_dir/pid" 2>/dev/null)" || pid=""
    if [[ "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null; then
      rm -rf -- "$candidate_lock_dir"
      continue
    fi
    tries=$((tries + 1))
    [ "$tries" -ge 600 ] && die "timed out waiting for another skill-graph-candidate operation"
    sleep 0.1
  done
  printf '%s\n' "$$" >"$candidate_lock_dir/pid"
  candidate_lock_held=1
}

# prune_other_candidates <keep>: enforce the one-candidate contract after a
# successful publish, including the identical-binary early return.
prune_other_candidates() {
  local keep="$1" other
  for other in $(candidate_versions); do
    [ "$other" = "$keep" ] || rm -rf -- "${root:?}/$other"
  done
}

# manifest_entry <manifest> <target>: print "<filename> <sha256>" of the
# release-channel artifact for the target; exit 1 when absent.
manifest_entry() {
  python3 - "$1" "$2" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
for name, meta in (data.get("artifacts") or {}).items():
    if meta.get("channel") == "release" and meta.get("target") == sys.argv[2]:
        print(name, meta.get("sha256", ""))
        sys.exit(0)
sys.exit(1)
PY
}

# install_verified <manifest> <artifact> [expected-version]: the core
# verified install — every install path funnels here.
install_verified() {
  local manifest="$1" artifact="$2" expect="${3:-}"
  local target work staged staged_digest version dest

  target="$(host_target)"
  [ -f "$manifest" ] || die "freeze manifest not found: $manifest"
  [ -f "$artifact" ] || die "candidate artifact not found: $artifact"

  local meta name digest got
  meta="$(manifest_entry "$manifest" "$target")" \
    || die "the manifest names no release artifact for $target"
  name="${meta%% *}"
  digest="${meta##* }"

  [ "$(basename -- "$artifact")" = "$name" ] \
    || die "the artifact is $(basename -- "$artifact"), but the manifest names $name"
  got="$(sha256_file "$artifact")"
  [ "$got" = "$digest" ] \
    || die "the artifact digest does not match the manifest: $got != $digest"

  work="$tmp_root/work"
  mkdir -p "$work/stage"
  tar -xzf "$artifact" -C "$work/stage"
  staged="$work/stage/skill-graph"
  [ -f "$staged" ] || { rm -rf -- "$work"; die "the artifact does not contain a skill-graph binary"; }
  chmod +x "$staged"

  version="$("$staged" --version | awk '{print $NF}')" \
    || { rm -rf -- "$work"; die "the extracted binary does not run --version"; }
  case "$version" in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *) rm -rf -- "$work"; die "the binary reports no semver: $version" ;;
  esac
  if [ -n "$expect" ] && [ "$expect" != "$version" ]; then
    rm -rf -- "$work"
    die "the binary is $version, expected $expect"
  fi

  # A candidate must be strictly newer than the managed install, or it
  # would only shadow the supported path with older bytes.
  local stable
  stable="$(newest_installed_stable)"
  if [ -n "$stable" ] && ! version_gt "$version" "$stable"; then
    rm -rf -- "$work"
    die "candidate $version does not exceed the managed install $stable; install the release through mise instead"
  fi

  # Idempotence is the INSTALLED BINARY's identity, not the archive's.
  staged_digest="$(sha256_file "$staged")"
  dest="$root/$version"
  if [ -x "$dest/skill-graph" ] \
    && [ "$(sha256_file "$dest/skill-graph")" = "$staged_digest" ]; then
    rm -rf -- "$work"
    # A retry after an interrupted multi-version publish must still restore
    # the one-candidate contract.
    prune_other_candidates "$version"
    info "candidate $version already installed (identical binary)"
    printf '%s\n' "$dest/skill-graph"
    return 0
  fi

  # Publish: stage under the same filesystem as the destination, then swap.
  # A same-version reinstall replaces only the binary file, which is an
  # atomic rename — the previous candidate stays usable until the new bytes
  # land, so an interruption cannot leave the version dir absent. Other
  # version dirs are removed after success — one candidate replaces the
  # previous one rather than accumulating beside it.
  mkdir -p "$root"
  local tmp_dest
  tmp_dest="$(mktemp -d "$root/.stage.XXXXXX")"
  mv "$staged" "$tmp_dest/skill-graph"
  rm -rf -- "$work"
  if [ -d "$dest" ]; then
    mv "$tmp_dest/skill-graph" "$dest/skill-graph"
    rm -rf -- "$tmp_dest"
  else
    mv "$tmp_dest" "$dest"
  fi
  prune_other_candidates "$version"

  info "candidate $version installed at $dest/skill-graph (verified against the freeze manifest)"
  printf '%s\n' "$dest/skill-graph"
}

cmd_install() {
  local run="" manifest="" artifact="" version=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --run) run="${2:?--run needs an id}"; shift 2 ;;
      --manifest) manifest="${2:?--manifest needs a path}"; shift 2 ;;
      --artifact) artifact="${2:?--artifact needs a path}"; shift 2 ;;
      --version) version="${2:?--version needs a value}"; shift 2 ;;
      *) die "unknown argument: $1" ;;
    esac
  done

  if [ -n "$run" ]; then
    command -v gh >/dev/null 2>&1 || die "gh is required for --run"
    local dl="$tmp_root/download"
    mkdir -p "$dl/manifest" "$dl/frozen"
    gh run download "$run" -R "$repo" -n approved-manifest -D "$dl/manifest" >/dev/null \
      || die "approved-manifest not downloadable for run $run"
    gh run download "$run" -R "$repo" -n "frozen-$(host_npm_target)" -D "$dl/frozen" >/dev/null \
      || die "frozen-$(host_npm_target) not downloadable for run $run"
    manifest="$dl/manifest/freeze-manifest.json"
    artifact="$dl/frozen/skill-graph-$(host_target).tar.gz"
    # The manifest is the approval record; only trust its digests after
    # its own provenance is verified.
    if ! gh attestation verify "$manifest" -R "$repo" >/dev/null 2>&1; then
      die "the freeze manifest's attestation does not verify for run $run"
    fi
  else
    [ -n "$manifest" ] || die "--manifest or --run is required"
    [ -n "$artifact" ] || die "--artifact is required"
  fi

  acquire_candidate_lock
  install_verified "$manifest" "$artifact" "$version"
}

cmd_remove() {
  acquire_candidate_lock
  local v
  if [ ! -d "$root" ]; then
    info "no candidate installed"
    return 0
  fi
  for v in $(candidate_versions); do
    rm -rf -- "${root:?}/$v"
    info "removed candidate $v"
  done
  [[ ! -d "$root" ]] || rmdir -- "$root" 2>/dev/null \
    || printf 'warn: %s is not empty; left in place\n' "$root" >&2
}

# reconcile: keep the candidate honest against the managed install. The
# launcher only prefers a candidate strictly newer than stable, so a
# candidate that stable has caught up with (or passed) is dead weight —
# prune it rather than let it linger as a shadow.
cmd_reconcile() {
  acquire_candidate_lock
  local cand stable
  cand="$(newest_candidate)"
  if [ -z "$cand" ]; then
    info "no candidate installed; nothing to reconcile"
    return 0
  fi
  stable="$(newest_installed_stable)"
  if [ -n "$stable" ] && ! version_gt "$cand" "$stable"; then
    info "candidate $cand no longer exceeds managed install $stable; removing"
    rm -rf -- "${root:?}/$cand"
    [[ ! -d "$root" ]] || rmdir -- "$root" 2>/dev/null \
      || printf 'warn: %s is not empty; left in place\n' "$root" >&2
    return 0
  fi
  info "candidate $cand active (managed install: ${stable:-none})"
}

cmd_current() {
  local cand stable
  cand="$(newest_candidate)"
  [ -n "$cand" ] || return 0
  stable="$(newest_installed_stable)"
  if [ -n "$stable" ] && ! version_gt "$cand" "$stable"; then
    return 0
  fi
  [ -x "$root/$cand/skill-graph" ] && printf '%s\n' "$root/$cand/skill-graph"
}

cmd_status() {
  local cand stable
  stable="$(newest_installed_stable)"
  cand="$(newest_candidate)"
  printf 'managed install: %s\n' "${stable:-none}"
  printf 'candidate:       %s\n' "${cand:-none}"
  printf 'active binary:   %s\n' "$(cmd_current || printf '')"
}

cmd="${1:-}"
if [ $# -gt 0 ]; then shift; fi
case "$cmd" in
  install)   cmd_install "$@" ;;
  remove)    cmd_remove "$@" ;;
  reconcile) cmd_reconcile "$@" ;;
  current)   cmd_current "$@" ;;
  status)    cmd_status "$@" ;;
  ""|-h|--help) sed -n '2,60p' "$0" ;;
  *) die "unknown subcommand: $cmd" ;;
esac
