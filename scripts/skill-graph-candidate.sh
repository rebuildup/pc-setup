#!/usr/bin/env bash
# skill-graph-candidate.sh — install a RELEASE CANDIDATE for adoption
# testing, without publishing anything and without touching the managed
# lock.
#
# The managed mise entry resolves the published release. A candidate that
# is not published yet (rebuildup/skill-graph#600) still has to be
# testable on the real machines, so this installs the candidate's own
# release artifact — the tarball the freeze produced — under a
# machine-local directory, after verifying its digest.
#
# The artifact is NOT claimed to be published: it is a local copy of a
# verified build, and the path it lands in is separate from the managed
# install, so `mise` keeps resolving the published release.
#
# Usage:
#   skill-graph-candidate.sh <tarball> <expected-sha256> [<version>]
#
# The tarball is the candidate's release asset
# (skill-graph-<target>.tar.gz); the digest is the sha256 the freeze
# recorded for it. Both are required: an unverified artifact is refused.
#
# Prints the installed binary's path on stdout, so a caller can point
# SKILL_GRAPH_BIN at it.
set -euo pipefail

artifact="${1:?usage: skill-graph-candidate.sh <tarball> <expected-sha256> [<version>]}"
expected="${2:?usage: skill-graph-candidate.sh <tarball> <expected-sha256> [<version>]}"
version="${3:-unknown}"

if ! [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
  printf 'the expected digest must be a sha256, got %s\n' "$expected" >&2
  exit 2
fi
if [ ! -f "$artifact" ]; then
  printf 'the candidate artifact is not there: %s\n' "$artifact" >&2
  exit 2
fi

got="$(sha256sum -- "$artifact" | awk '{print $1}')"
if [ "$got" != "$expected" ]; then
  printf 'the artifact digest does not match: %s != %s\n' "$got" "$expected" >&2
  exit 1
fi

root="${XDG_STATE_HOME:-$HOME/.local/state}/pc-setup/skill-graph-candidate"
dest="$root/$version"
binary="$dest/skill-graph"

if [ -x "$binary" ]; then
  installed="$(sha256sum -- "$binary" | awk '{print $1}')"
  if [ "$installed" = "$got" ]; then
    printf '%s\n' "$binary"
    exit 0
  fi
fi

rm -rf -- "$dest"
mkdir -p -- "$dest"
tar -xzf "$artifact" -C "$dest"

if [ ! -x "$binary" ]; then
  printf 'the artifact does not contain an executable skill-graph: %s\n' "$artifact" >&2
  exit 1
fi
printf 'installed the candidate %s (%s)\n' "$version" "$binary" >&2
printf '%s\n' "$binary"
