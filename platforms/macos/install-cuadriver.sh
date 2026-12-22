#!/usr/bin/env bash
set -euo pipefail

# Install Cua Driver (https://cua.ai/docs/cua-driver) through the official
# standalone installer, pinned to the adopted release (pc-setup#480).
#
# The official channel is the curl installer, which downloads the pinned
# GitHub release, verifies it against the release SHA256SUMS (and the Sigstore
# bundle when cosign is present), installs CuaDriver.app into /Applications,
# and links the CLI into ~/.local/bin. pc-setup owns only the pin and the
# flag policy:
#
#   CUA_DRIVER_RS_VERSION   adopted release pin (bump deliberately, like the
#                           kanata pins in platforms/macos/kanata/install.sh)
#   --no-modify-path        ~/.local/bin is already managed PATH; never let the
#                           installer append export lines to shell rc files
#   --no-connect            do not run `cua-driver connect` or the interactive
#                           permission guide. Agent wiring (skill links, MCP
#                           registrations) is a separate, per-harness decision;
#                           macOS TCC grants require explicit owner approval
#   --no-test               the built-in smoke test is not a substitute for
#                           the read-only checks in platforms/macos/verify.sh
#
# Re-running converges: the installer stages each version atomically and keeps
# the five most recent releases under ~/.cua-driver.

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf 'Skipping macOS Cua Driver setup on non-macOS host.\n'
  exit 0
fi

cua_driver_version="0.73.7"
installer_url="https://cua.ai/driver/install.sh"

log() {
  printf '\n==> %s\n' "$*"
}

log "Installing Cua Driver $cua_driver_version via the official installer"

installer_script="$(mktemp -t cua-driver-install.XXXXXX)"
trap 'rm -f "$installer_script"' EXIT

if ! curl -fsSL --retry 3 "$installer_url" -o "$installer_script"; then
  printf 'FAIL  could not download %s\n' "$installer_url" >&2
  exit 1
fi

CUA_DRIVER_RS_VERSION="$cua_driver_version" \
CUA_DRIVER_NO_MODIFY_PATH=1 \
CUA_DRIVER_NO_CONNECT=1 \
CUA_DRIVER_NO_TEST=1 \
  /bin/bash "$installer_script"

cli="$HOME/.local/bin/cua-driver"
if [[ ! -x "$cli" ]]; then
  printf 'FAIL  %s is missing after install; check ~/.local/bin on PATH\n' "$cli" >&2
  exit 1
fi

installed_version="$("$cli" --version 2>/dev/null | head -n 1)" || installed_version=""
printf 'cua-driver: %s\n' "${installed_version:-unknown}"

# The official skill pack is part of the managed baseline so agents can reach
# the documented non-interfering operation contract (pc-setup#480). The command
# is idempotent: existing agent links are left untouched. Agent dirs that do
# not exist are skipped by the tool itself. MCP registrations stay opt-in per
# harness (`cua-driver connect` / `mcp-config`), never part of bootstrap.
if ! "$cli" skills install; then
  printf 'WARN  cua-driver skills install failed; CLI is usable, skill links may be missing\n' >&2
fi
