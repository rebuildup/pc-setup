#!/usr/bin/env bash
# hoxay stable install — native Electron app (macOS).
#
# Builds a verified release of rebuildup/hoxay into the managed state dir,
# then stages the resulting .app into ~/Applications so it behaves like a
# normal macOS app: Finder, Spotlight, Launch Services, Dock. `current`/
# `previous` pointers and per-ref release dirs are unchanged; rollback
# re-stages the previous .app. A failed install or update never disturbs the
# installed stable app.
#
# The staged bundle keeps the name the build produced: v0.8.0 and later
# install `hoxay.app`, a pre-rename v0.7.0 installs `herdr-t3.app`. The
# `current_app` pointer selects the active one; any other managed app in
# the apps dir is archived out of discovery (rebuildup/pc-setup#479).
#
# Usage: install.sh [--flavor electron|native|cpui|--native|--electron] [ref]
#   ref: a v* tag or a full commit SHA (default: newest v* tag on origin).
#   flavor: electron builds the desktop:pack bundle (default/web fallback);
#           native builds the GPUI shell via native:pack; cpui builds the
#           CPUI backend via native:pack -- --ui cpui. All three stage the
#           same hoxay.app product (rebuildup/pc-setup#394,
#           rebuildup/hoxay#1117). Defaults to the recorded install flavor
#           so update.sh keeps the same backend.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=hoxay/state.sh
. "$HERE/../state.sh"

REPO_URL="https://github.com/rebuildup/hoxay.git"

migrate_legacy_state_dir
STATE_DIR="$(state_dir)"
APPS_DIR="$(apps_dir)"
RELEASES_DIR="$STATE_DIR/releases"
CURRENT_FILE="$STATE_DIR/current"
APP_FILE="$STATE_DIR/current_app"
INSTALLED_FILE="$STATE_DIR/installed"
LOG_DIR="$STATE_DIR/logs"
mkdir -p "$RELEASES_DIR" "$LOG_DIR" "$APPS_DIR"
# Release checkouts carry built .app bundles under the state dir; keep the
# whole managed subtree out of the Spotlight index so only the staged app
# in the apps dir is a launch candidate (rebuildup/pc-setup#479).
ensure_never_index "$STATE_DIR"

# Product flavor: electron (web fallback), native (GPUI shell, the
# canonical desktop path per hoxay ADR-0040) or cpui (the CPUI backend,
# rebuildup/hoxay#1007). Resolution order:
# --flavor/--native/--electron flag, HOXAY_FLAVOR env, the recorded
# install flavor, then the default — native for a fresh install, electron
# for a legacy managed install that predates flavor recording (an
# existing `current` pointer means the user already runs electron and a
# silent backend switch would be wrong). The chosen flavor is written
# back to $STATE_DIR/flavor so update.sh keeps the same backend.
flavor_fallback="electron"
[[ -f "$CURRENT_FILE" ]] || flavor_fallback="native"
flavor="${HOXAY_FLAVOR:-}"
if [[ -z "$flavor" && -f "$STATE_DIR/flavor" ]]; then
  flavor="$(cat "$STATE_DIR/flavor")"
fi
flavor="${flavor:-$flavor_fallback}"
ref_arg=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --flavor)
      [[ $# -ge 2 ]] || die "--flavor needs electron, native or cpui"
      flavor="$2"; shift 2 ;;
    --flavor=*)
      flavor="${1#--flavor=}"; shift ;;
    --native) flavor="native"; shift ;;
    --electron) flavor="electron"; shift ;;
    *)
      [[ -z "$ref_arg" ]] || die "unexpected argument: $1"
      ref_arg="$1"; shift ;;
  esac
done
[[ "$flavor" == "electron" || "$flavor" == "native" || "$flavor" == "cpui" ]] \
  || die "unknown flavor: $flavor (expected electron, native or cpui)"

resolve_ref() {
  local ref="${1:-}"
  if [[ -z "$ref" ]]; then
    # Stable release tags only: sort -V would let a prerelease tag like
    # v1.1.0-rc.1 win auto-selection.
    ref="$(git ls-remote --tags "$REPO_URL" 'refs/tags/v*' \
      | awk -F/ '{print $3}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)"
    [[ -n "$ref" ]] || die "no stable v* tag found on $REPO_URL"
  fi
  if [[ "$ref" =~ ^v[0-9] ]]; then
    git ls-remote --exit-code --tags "$REPO_URL" "refs/tags/$ref" >/dev/null \
      || die "tag $ref not found on $REPO_URL"
  elif [[ ! "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    die "ref must be a v* tag or a full 40-char SHA (got: $ref)"
  fi
  printf '%s' "$ref"
}

ref="$(resolve_ref "$ref_arg")"
name="$(printf '%s' "$ref" | tr '/:' '__')"
target="$RELEASES_DIR/$name"

if [[ ! -d "$target/.git" ]]; then
  log "cloning $ref into $target"
  git clone --quiet "$REPO_URL" "$target"
else
  # The repository was renamed. A clone made before the rename still points
  # at the old URL, which only redirects, so keep the managed origin canonical.
  git -C "$target" remote set-url origin "$REPO_URL"
  git -C "$target" fetch --quiet --tags origin
fi

git -C "$target" checkout --quiet "$ref"
commit="$(git -C "$target" rev-parse HEAD)"
log "building $name ($commit)"

# `mise install --locked` must see only the checkout's own mise.toml /
# mise.lock. On managed machines the user-global config
# (~/.config/mise/config.toml, a copy of pc-setup's mise.global.toml)
# is also discovered as an ancestor config and pins machine-global tools
# that are absent from the repo lockfile, failing --locked installs
# (rebuildup/pc-setup#245). Point the global config at an empty file and
# ignore the user config locations; the data dir (installs, trust) is
# untouched so already-installed tool versions are reused.
MISE_EMPTY_GLOBAL="$STATE_DIR/mise-empty-global.toml"
: > "$MISE_EMPTY_GLOBAL"
# mise compares the CANONICAL path of a discovered config file against the
# ignore list. The global config is a copy of the repository's config, so the
# directory exclusion is enough for a managed machine; a config that is
# symlinked into the user config dir (a machine that still uses the old
# symlink layout) has to be ignored by its real path too — excluding the
# directory alone would not keep the global pins out of the build
# (rebuildup/pc-setup#245).
# ~/.tool-versions is read by mise's ancestor discovery as well, and the
# managed state dir lives under the home directory — a tool pinned there
# that the repo lockfile does not know would fail `--locked` too.
MISE_IGNORED_PATHS=("$HOME/.config/mise" "$HOME/.tool-versions")
mise_user_config="$HOME/.config/mise/config.toml"
if [[ -e "$mise_user_config" ]]; then
  mise_user_config_real="$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$mise_user_config" 2>/dev/null || true)"
  if [[ -n "$mise_user_config_real" && "$mise_user_config_real" != "$mise_user_config" ]]; then
    MISE_IGNORED_PATHS+=("$mise_user_config_real")
  fi
fi
MISE_IGNORED_CONFIG_PATHS_VALUE="$(IFS=:; echo "${MISE_IGNORED_PATHS[*]}")${MISE_IGNORED_CONFIG_PATHS:+:$MISE_IGNORED_CONFIG_PATHS}"
MISE_ISOLATED_ENV=(
  "MISE_GLOBAL_CONFIG_FILE=$MISE_EMPTY_GLOBAL"
  "MISE_IGNORED_CONFIG_PATHS=$MISE_IGNORED_CONFIG_PATHS_VALUE"
)

if [[ "$flavor" == "native" || "$flavor" == "cpui" ]]; then
  # Native shells: scripts/build/native.ts builds herdr-ui (GPUI) or
  # ui-cpui (--ui cpui, hoxay#1007) and stages native-dist.noindex/
  # hoxay.app or hoxay-cpui.app (ad-hoc signed; .noindex keeps build
  # output out of the Spotlight index, hoxay#1145). Requires the Rust
  # toolchain
  # the repo mise.toml pins (hoxay #734).
  pack_args=()
  [[ "$flavor" == "cpui" ]] && pack_args=(-- --ui cpui)
  (cd "$target" \
    && env "${MISE_ISOLATED_ENV[@]}" mise install --locked >/dev/null \
    && bun install --frozen-lockfile \
    && bun run native:pack ${pack_args[@]+"${pack_args[@]}"}) \
    || die "$flavor build failed for $name; installed app left untouched"
else
  (cd "$target" \
    && env "${MISE_ISOLATED_ENV[@]}" mise install --locked >/dev/null \
    && bun install --frozen-lockfile \
    && CSC_IDENTITY_AUTO_DISCOVERY=false bun run desktop:pack) \
    || die "build failed for $name; installed app left untouched"
fi

built="$(built_app_of "$target" "$flavor")"
[[ -n "$built" ]] || die "no $flavor .app built under $target"
expected_bid="$(bundle_id_for_flavor "$flavor")"
[[ "$(bundle_id_of "$built")" == "$expected_bid" ]] \
  || die "built app has unexpected bundle id: $(bundle_id_of "$built")"

dst="$APPS_DIR/$(staged_app_name "$built")"
quit_running_apps
stage_app "$built" "$dst"
register_active_app "$dst"
# The in-checkout build output is an artifact, never a launch candidate:
# keep it unregistered even if a previous flow opened it directly.
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -u "$built" >/dev/null 2>&1 || true
fi

prev_current=""
[[ -f "$CURRENT_FILE" ]] && prev_current="$(cat "$CURRENT_FILE")"
printf '%s\n' "$name" > "$CURRENT_FILE"
printf '%s\n' "$dst" > "$APP_FILE"
printf '%s\n%s\n' "$name" "$commit" > "$INSTALLED_FILE"
printf '%s\n' "$flavor" > "$STATE_DIR/flavor"
log "installed $name ($commit, $flavor) -> $dst"

# Record the superseded release for rollback and prune stale generations.
# update.sh delegates here and repeats both steps idempotently; direct
# install.sh runs (pinned-SHA redeploys, flavor migrations) hit the same
# accumulation otherwise (rebuildup/hoxay#977). `previous` is written
# before pruning so the superseded release is never deleted first.
if [[ -n "$prev_current" && "$prev_current" != "$name" ]]; then
  printf '%s\n' "$prev_current" > "$STATE_DIR/previous"
fi
prune_hoxay_releases "$STATE_DIR"

# Converge the pinned hoxay-plugins set on this host and every enabled
# SSH machine in the local herdr registry (pc-setup#511). Plugin state
# is per herdr installation, so this covers all sessions on each
# target. Converge is best-effort: a plugin or remote failure must not
# roll back a successful app install — rerun runtime/pluginSet.sh
# --all (or --check) to inspect.
plugin_set="$HERE/../runtime/pluginSet.sh"
if [[ -x "$plugin_set" ]]; then
  "$plugin_set" --all \
    || log "WARN: plugin converge incomplete — run hoxay/runtime/pluginSet.sh --all"
else
  log "WARN: runtime/pluginSet.sh missing — plugins not converged"
fi
