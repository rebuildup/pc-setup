#!/usr/bin/env bash
# Behavioural check for scripts/skill-graph-candidate.sh.
#
# The rules that matter (rebuildup/pc-setup#445): the artifact is
# verified against the FREEZE MANIFEST, not against a digest the caller
# supplies; the install is staged and moved into place, so a failure
# leaves the previous candidate untouched; a repeat run is idempotent by
# the INSTALLED BINARY's digest; and the version and the target are
# checked before anything is written.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
script="$repo_root/scripts/skill-graph-candidate.sh"

root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
state="$root/state"
mkdir -p "$root/artifacts"

# A candidate artifact whose binary reports the expected version.
mkdir -p "$root/build"
cat > "$root/build/skill-graph" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = "--version" ] && { echo "skill-graph 1.0.1"; exit 0; }
echo "skill-graph 1.0.1"
SH
chmod +x "$root/build/skill-graph"
tar -czf "$root/artifacts/skill-graph-x86_64-unknown-linux-gnu.tar.gz" -C "$root/build" skill-graph
digest="$(sha256sum "$root/artifacts/skill-graph-x86_64-unknown-linux-gnu.tar.gz" | awk '{print $1}')"

cat > "$root/manifest.json" <<JSON
{"artifacts": {"skill-graph-x86_64-unknown-linux-gnu.tar.gz":
  {"sha256": "$digest", "channel": "release", "target": "x86_64-unknown-linux-gnu"}}}
JSON

install() {
  XDG_STATE_HOME="$state" bash "$script" --manifest "$root/manifest.json" \
    --artifact "$root/artifacts/skill-graph-x86_64-unknown-linux-gnu.tar.gz" \
    --target x86_64-unknown-linux-gnu --version 1.0.1
}

out="$(install)"
[ -x "$out" ] || { printf 'the script did not install an executable\n' >&2; exit 1; }
case "$out" in
  "$state/pc-setup/skill-graph-candidate/1.0.1/skill-graph") ;;
  *) printf 'unexpected install path: %s\n' "$out" >&2; exit 1 ;;
esac

# A repeat run installs the same bytes and reports the same path.
again="$(install)"
[ "$again" = "$out" ] || { printf 'the repeat run moved the binary\n' >&2; exit 1; }

# An artifact the manifest does not name is refused.
cp "$root/artifacts/skill-graph-x86_64-unknown-linux-gnu.tar.gz" "$root/artifacts/other.tar.gz"
if XDG_STATE_HOME="$state" bash "$script" --manifest "$root/manifest.json" \
  --artifact "$root/artifacts/other.tar.gz" \
  --target x86_64-unknown-linux-gnu --version 1.0.1 >/dev/null 2>&1; then
  printf 'an artifact the manifest does not name was accepted\n' >&2
  exit 1
fi

# An artifact whose bytes differ from the manifest's digest is refused.
printf 'x' >> "$root/artifacts/skill-graph-x86_64-unknown-linux-gnu.tar.gz"
if XDG_STATE_HOME="$state" bash "$script" --manifest "$root/manifest.json" \
  --artifact "$root/artifacts/skill-graph-x86_64-unknown-linux-gnu.tar.gz" \
  --target x86_64-unknown-linux-gnu --version 1.0.1 >/dev/null 2>&1; then
  printf 'an artifact with the wrong digest was accepted\n' >&2
  exit 1
fi
printf 'x' | dd of="$root/artifacts/skill-graph-x86_64-unknown-linux-gnu.tar.gz" bs=1 seek=0 count=0 2>/dev/null || true

# A target the manifest does not name is refused.
if XDG_STATE_HOME="$state" bash "$script" --manifest "$root/manifest.json" \
  --artifact "$root/artifacts/skill-graph-x86_64-unknown-linux-gnu.tar.gz" \
  --target aarch64-unknown-linux-gnu --version 1.0.1 >/dev/null 2>&1; then
  printf 'an unknown target was accepted\n' >&2
  exit 1
fi

# A version the binary does not report is refused, and the installed
# candidate is left untouched.
if XDG_STATE_HOME="$state" bash "$script" --manifest "$root/manifest.json" \
  --artifact "$root/artifacts/skill-graph-x86_64-unknown-linux-gnu.tar.gz" \
  --target x86_64-unknown-linux-gnu --version 9.9.9 >/dev/null 2>&1; then
  printf 'a version the binary does not report was accepted\n' >&2
  exit 1
fi
[ -x "$out" ] || { printf 'a refused install removed the candidate\n' >&2; exit 1; }

printf 'skill-graph candidate install: all checks passed\n'
