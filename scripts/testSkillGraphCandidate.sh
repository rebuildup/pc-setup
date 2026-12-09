#!/usr/bin/env bash
# Contract test for scripts/toolchain/skillGraphCandidate.sh (pc-setup#445).
#
# The contract under test: a candidate is provisioned only from a verified
# freeze manifest + tarball pair, lands on a machine-local path separate
# from the managed mise install, is refused when it cannot exceed the
# managed install, is replaced rather than accumulated, and reconcile
# prunes it once the managed install catches up.
set -uo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/scripts/toolchain/skillGraphCandidate.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

[ -f "$script" ] || fail "skillGraphCandidate.sh not found at $script"
command -v python3 >/dev/null 2>&1 || fail "python3 is required for this test"

tmp="$(mktemp -d)" || fail "mktemp failed"
trap 'rm -rf "$tmp"' EXIT

export XDG_STATE_HOME="$tmp/state"
export XDG_DATA_HOME="$tmp/data"
unset MISE_DATA_DIR 2>/dev/null || true

mise_root="$tmp/data/mise/installs/github-rebuildup-skill-graph"
cand_root="$tmp/state/pc-setup/skill-graph-candidate"

# The fixture must name the artifact for the host this test runs on — the
# same target table skillGraphCandidate.sh host_target() uses.
case "$(uname -s)/$(uname -m)" in
  Linux/x86_64)                 target="x86_64-unknown-linux-gnu" ;;
  Linux/aarch64|Linux/arm64)    target="aarch64-unknown-linux-gnu" ;;
  Darwin/arm64|Darwin/aarch64)  target="aarch64-apple-darwin" ;;
  Darwin/x86_64)                target="x86_64-apple-darwin" ;;
  *) fail "unsupported test host: $(uname -s)/$(uname -m)" ;;
esac
artifact_name="skill-graph-$target.tar.gz"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" | awk '{print $1}'
  else
    shasum -a 256 -- "$1" | awk '{print $1}'
  fi
}

# make_artifact <version>: build a fake release tarball whose "binary"
# reports the given version, plus a manifest binding it.
make_artifact() {
  local ver="$1" name="$artifact_name"
  local stage="$tmp/build-$ver" outdir="$tmp/dist-$ver"
  mkdir -p "$stage" "$outdir"
  cat >"$stage/skill-graph" <<EOF
#!/usr/bin/env bash
echo "skill-graph $ver"
EOF
  chmod +x "$stage/skill-graph"
  tar -czf "$outdir/$name" -C "$stage" skill-graph
  local digest
  digest="$(sha256_of "$outdir/$name")"
  cat >"$outdir/manifest.json" <<EOF
{"artifacts": {"$name": {"channel": "release", "sha256": "$digest", "target": "$target"}}}
EOF
}

run() {
  bash "$script" "$@"
}

# make_managed <version>: a usable managed install — the version dir alone
# is not enough, the binary must be executable.
make_managed() {
  mkdir -p "$mise_root/$1"
  printf '#!/usr/bin/env bash\necho "skill-graph %s"\n' "$1" >"$mise_root/$1/skill-graph"
  chmod +x "$mise_root/$1/skill-graph"
}

# --- install + current -------------------------------------------------
make_artifact 9.9.0
installed="$(run install --manifest "$tmp/dist-9.9.0/manifest.json" --artifact "$tmp/dist-9.9.0/$artifact_name")"
[ "$installed" = "$cand_root/9.9.0/skill-graph" ] \
  || fail "install printed '$installed', expected $cand_root/9.9.0/skill-graph"
[ -x "$cand_root/9.9.0/skill-graph" ] || fail "installed binary is not executable"
[ "$(run current)" = "$installed" ] || fail "current does not report the installed candidate"

# --- idempotent reinstall ----------------------------------------------
again="$(run install --manifest "$tmp/dist-9.9.0/manifest.json" --artifact "$tmp/dist-9.9.0/$artifact_name")"
[ "$again" = "$installed" ] || fail "reinstall did not return the same path"

# --- digest mismatch is refused ----------------------------------------
sed 's/"sha256": ".\{4\}/"sha256": "0000/' "$tmp/dist-9.9.0/manifest.json" >"$tmp/bad-manifest.json"
if run install --manifest "$tmp/bad-manifest.json" --artifact "$tmp/dist-9.9.0/$artifact_name" >/dev/null 2>&1; then
  fail "install accepted a tarball whose digest does not match the manifest"
fi

# --- wrong filename is refused -----------------------------------------
cp "$tmp/dist-9.9.0/$artifact_name" "$tmp/renamed.tar.gz"
if run install --manifest "$tmp/dist-9.9.0/manifest.json" --artifact "$tmp/renamed.tar.gz" >/dev/null 2>&1; then
  fail "install accepted an artifact name the manifest does not name"
fi

# --- candidate not exceeding the managed install is refused -------------
make_managed 10.0.0
make_artifact 9.9.5
if run install --manifest "$tmp/dist-9.9.5/manifest.json" --artifact "$tmp/dist-9.9.5/$artifact_name" >/dev/null 2>&1; then
  fail "install accepted a candidate that does not exceed the managed install"
fi
# The existing candidate must be untouched by the refused install.
[ -x "$cand_root/9.9.0/skill-graph" ] || fail "refused install damaged the existing candidate"

# --- a shadowed candidate is invisible to current ----------------------
[ -z "$(run current)" ] || fail "current reports a candidate the managed install has passed"

# --- reconcile prunes the shadowed candidate ----------------------------
run reconcile >/dev/null
[ ! -e "$cand_root/9.9.0" ] || fail "reconcile kept a candidate the managed install has passed"

# --- replace, not accumulate --------------------------------------------
rm -rf "$mise_root"
make_managed 0.6.0
make_artifact 9.9.0
run install --manifest "$tmp/dist-9.9.0/manifest.json" --artifact "$tmp/dist-9.9.0/$artifact_name" >/dev/null
make_artifact 9.9.5
run install --manifest "$tmp/dist-9.9.5/manifest.json" --artifact "$tmp/dist-9.9.5/$artifact_name" >/dev/null
versions="$(cd -- "$cand_root" && printf '%s ' *)"
[ "$versions" = "9.9.5 " ] || fail "install accumulated candidates: $versions"

# --- remove returns to the managed install ------------------------------
run remove >/dev/null
[ ! -d "$cand_root" ] || fail "remove left the candidate root behind"
[ -z "$(run current)" ] || fail "current reports a candidate after remove"
run reconcile >/dev/null   # no candidate: must be a clean no-op

printf 'skillGraphCandidate.sh contract tests passed\n'
