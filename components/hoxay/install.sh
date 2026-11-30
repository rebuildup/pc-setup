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
# install `hoxay.app`, a pre-rename v0.7.0 installs `herdr-t3.app`. Both may
# exist side by side; the `current_app` pointer selects the active one and
# only the active one stays registered with Launch Services.
#
# Usage: install.sh [ref]
#   ref: a v* tag or a full commit SHA (default: newest v* tag on origin).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=components/hoxay/common.sh
. "$HERE/common.sh"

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

ref="$(resolve_ref "${1:-}")"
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

(cd "$target" \
  && env "${MISE_ISOLATED_ENV[@]}" mise install --locked >/dev/null \
  && bun install --frozen-lockfile \
  && CSC_IDENTITY_AUTO_DISCOVERY=false bun run desktop:pack) \
  || die "build failed for $name; installed app left untouched"

built="$(built_app_of "$target")"
[[ -n "$built" ]] || die "no .app built under $target/release"
[[ "$(bundle_id_of "$built")" == "$BUNDLE_ID" ]] \
  || die "built app has unexpected bundle id: $(bundle_id_of "$built")"

dst="$APPS_DIR/$(basename "$built")"
quit_running_apps
stage_app "$built" "$dst"
register_active_app "$dst"

printf '%s\n' "$name" > "$CURRENT_FILE"
printf '%s\n' "$dst" > "$APP_FILE"
printf '%s\n%s\n' "$name" "$commit" > "$INSTALLED_FILE"
log "installed $name ($commit) -> $dst"
