#!/usr/bin/env bash
# skill-graph-candidate.sh — install a RELEASE CANDIDATE for adoption
# testing, without publishing anything and without touching the managed
# lock.
#
# The managed mise entry resolves the published release. A candidate that
# is not published yet (rebuildup/skill-graph#600) still has to be
# testable on the real machines, so this installs the candidate's own
# release artifact — the tarball the freeze produced — under a
# machine-local directory.
#
# The artifact is NOT claimed to be published: it is a local copy of a
# verified build, and the path it lands in is separate from the managed
# install, so `mise` keeps resolving the published release. The candidate
# is an explicit, verified test path, never a silent override of the
# managed lock.
#
# Verification is against the FREEZE MANIFEST — the approval record the
# freeze produced — not against a digest the caller supplies:
#
#   * the manifest must name the artifact for this target, and the file
#     on disk must carry the digest it records;
#   * the extracted binary must be executable and must report the
#     expected version;
#   * the install is staged and moved into place, so a failure leaves the
#     previously installed candidate untouched;
#   * a repeat run is idempotent: it compares the INSTALLED BINARY's
#     digest with the staged one, not the archive's.
#
# Usage:
#   skill-graph-candidate.sh --manifest <freeze-manifest.json> \
#                            --artifact <tarball> \
#                            --target <triple> \
#                            --version <X.Y.Z>
#
# Prints the installed binary's path on stdout, so a caller can point
# SKILL_GRAPH_BIN at it.
set -euo pipefail

manifest=""
artifact=""
target=""
version=""
root="${XDG_STATE_HOME:-$HOME/.local/state}/pc-setup/skill-graph-candidate"

die() {
  printf 'skill-graph-candidate: %s\n' "$*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --manifest) manifest="${2:?--manifest needs a path}"; shift 2 ;;
    --artifact) artifact="${2:?--artifact needs a path}"; shift 2 ;;
    --target) target="${2:?--target needs a triple}"; shift 2 ;;
    --version) version="${2:?--version needs a value}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ -n "$manifest" ] || die "--manifest is required"
[ -n "$artifact" ] || die "--artifact is required"
[ -n "$target" ] || die "--target is required"
[ -n "$version" ] || die "--version is required"
[ -f "$manifest" ] || die "the freeze manifest is not there: $manifest"
[ -f "$artifact" ] || die "the candidate artifact is not there: $artifact"

case "$version" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) die "the version must look like X.Y.Z: $version" ;;
esac
case "$target" in
  *[!a-zA-Z0-9._-]*) die "the target must be a plain triple: $target" ;;
esac

# The manifest is the approval record: the artifact's name and its digest
# are read from it, and the file on disk must carry that digest.
meta="$(python3 - "$manifest" "$target" <<'PY'
import json, sys

manifest, target = sys.argv[1], sys.argv[2]
data = json.load(open(manifest, encoding="utf-8"))
for name, meta in (data.get("artifacts") or {}).items():
    if meta.get("channel") == "release" and meta.get("target") == target:
        print(name, meta.get("sha256", ""))
        break
else:
    sys.exit(1)
PY
)" || die "the manifest names no release artifact for $target"
name="${meta%% *}"
digest="${meta##* }"

want="$(basename -- "$artifact")"
[ "$want" = "$name" ] || die "the artifact is $want, but the manifest names $name"

got="$(sha256sum -- "$artifact" | awk '{print $1}')"
[ "$got" = "$digest" ] || die "the artifact digest does not match the manifest: $got != $digest"

dest="$root/$version"
binary="$dest/skill-graph"
work="$(mktemp -d "${TMPDIR:-/tmp}/sg-candidate.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT

mkdir -p "$work/stage"
tar -xzf "$artifact" -C "$work/stage"
staged="$work/stage/skill-graph"
[ -f "$staged" ] || die "the artifact does not contain a skill-graph binary"
chmod +x "$staged"
staged_digest="$(sha256sum -- "$staged" | awk '{print $1}')"

# Idempotence is the INSTALLED BINARY's identity, not the archive's: the
# two are different byte subjects, so comparing them would re-extract
# every time.
if [ -x "$binary" ]; then
  installed="$(sha256sum -- "$binary" | awk '{print $1}')"
  if [ "$installed" = "$staged_digest" ]; then
    printf '%s\n' "$binary"
    exit 0
  fi
fi

reported="$("$staged" --version 2>/dev/null || true)"
case "$reported" in
  *"$version"*) ;;
  *) die "the artifact's binary reports '$reported', not $version" ;;
esac

# Stage, then move into place: a failure before the move leaves the
# previously installed candidate untouched.
mkdir -p "$dest"
mv -- "$staged" "$binary"
printf 'installed the candidate %s (%s, %s)\n' "$version" "$binary" "$staged_digest" >&2
printf '%s\n' "$binary"
