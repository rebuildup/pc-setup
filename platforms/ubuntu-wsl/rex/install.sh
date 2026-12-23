#!/usr/bin/env bash
set -euo pipefail

# Install Rex (https://www.superlogical.com/rex) for the current user.
#
# The official installer is used with --user so no sudo or third-party apt
# repository is required: the rex binary lands in ~/.local/bin, which is the
# only path the installer writes outside the server setup. When systemd is
# running, the installer itself also runs `rex server install`, which enables
# the rex.socket/rex.service systemd user units and lingering. This script
# repeats that step explicitly so the persistence contract does not depend on
# installer internals; `rex server install` is documented as safe to re-run.
#
# Only the preview channel is published today (stable returns 404), so the
# channel is pinned explicitly. See docs/adr/ADR-0026.md.
#
# PC_SETUP_OS_RELEASE_FILE overrides /etc/os-release for contract tests.

log() {
  printf '\n==> %s\n' "$*"
}

warn() {
  printf 'WARN  %s\n' "$*" >&2
}

os_release_file="${PC_SETUP_OS_RELEASE_FILE:-/etc/os-release}"
if [[ ! -r "$os_release_file" ]]; then
  warn "cannot detect the distribution; skipping Rex install"
  exit 0
fi

# shellcheck disable=SC1090
. "$os_release_file"

case "${ID:-}" in
  ubuntu|debian)
    ;;
  *)
    printf 'skipping Rex install on unsupported distribution: %s\n' "${ID:-unknown}"
    exit 0
    ;;
esac

# A login/SSH/agent context can lack XDG_RUNTIME_DIR even though the systemd
# user manager is running (rebuildup/pc-setup#460). When the user bus socket
# exists, point systemd at it so both the installer's internal `rex server
# install` and the explicit step below can use the user units. PC_SETUP_
# XDG_RUNTIME_DIR overrides the candidate for contract tests.
if command -v systemctl >/dev/null 2>&1 && ! systemctl --user list-units >/dev/null 2>&1; then
  candidate_xdg_runtime_dir="${PC_SETUP_XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  if [[ -S "$candidate_xdg_runtime_dir/bus" ]] && \
    XDG_RUNTIME_DIR="$candidate_xdg_runtime_dir" systemctl --user list-units >/dev/null 2>&1; then
    export XDG_RUNTIME_DIR="$candidate_xdg_runtime_dir"
    log "systemd user manager reachable at $candidate_xdg_runtime_dir; exported XDG_RUNTIME_DIR"
  fi
fi

log "Installing Rex (preview channel, user scope)"
# The official installer runs `rex server install` itself when systemd is
# detected, and exits non-zero when that step fails (for example on a host
# where the systemd user manager is absent even though PID 1 is systemd).
# The exit status alone cannot distinguish a download/checksum/place
# failure from a service-setup failure, so the status is captured and the
# installed binary is verified by outcome below instead of aborting here.
installer_failed=0
rex_mtime() {
  # GNU stat on Linux, BSD stat on macOS contract-test hosts.
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || printf ''
}
rex_mtime_before=""
if [[ -f "$HOME/.local/bin/rex" ]]; then
  rex_mtime_before="$(rex_mtime "$HOME/.local/bin/rex")"
fi
if ! curl -fsSL https://pkgs.superlogical.com/rex/install.sh | sh -s -- --user --channel preview; then
  installer_failed=1
fi

# The installer exits non-zero both when the download/place steps fail and
# when only the post-install server setup fails. Only the latter — detected
# by ~/.local/bin/rex having been (re)written by this run — may downgrade to
# a warning; a failure that left only a pre-existing binary is an install
# failure and must stop the run.
rex_placed=0
if [[ -f "$HOME/.local/bin/rex" ]]; then
  rex_mtime_after="$(rex_mtime "$HOME/.local/bin/rex")"
  if [[ -n "$rex_mtime_after" && "$rex_mtime_after" != "$rex_mtime_before" ]]; then
    rex_placed=1
  fi
fi

rex_bin=""
for candidate in "$HOME/.local/bin/rex" "$(command -v rex 2>/dev/null || printf '')"; do
  if [[ -n "$candidate" && -x "$candidate" ]]; then
    rex_bin="$candidate"
    break
  fi
done

if [[ -z "$rex_bin" ]]; then
  printf 'Rex installer %s and no working rex binary was found.\n' \
    "$([[ "$installer_failed" == 1 ]] && printf 'failed' || printf 'finished')" >&2
  printf 'Check that ~/.local/bin exists and is on PATH, then rerun.\n' >&2
  exit 1
fi

rex_version="$("$rex_bin" version 2>/dev/null | head -n 1)" || rex_version=""
if [[ -z "$rex_version" ]]; then
  printf 'the rex binary at %s does not run; rerun after fixing the install.\n' "$rex_bin" >&2
  exit 1
fi

if [[ "$installer_failed" == 1 ]]; then
  if [[ "$rex_placed" == 1 ]]; then
    warn "the official installer exited non-zero but placed a working rex binary; treating the failure as server setup, not installation"
  else
    printf 'the official installer failed and only a pre-existing rex binary was found; installation did not complete.\n' >&2
    exit 1
  fi
fi

printf 'ok      rex -> %s (%s)\n' "$rex_bin" "$rex_version"

if [[ ":$PATH:" != *":$HOME/.local/bin:"* ]]; then
  warn "$HOME/.local/bin is not on PATH in this shell; add it to your shell profile"
fi

# `rex server install` needs a systemd user session. Without one (for example
# WSL without systemd, or most containers) the documented fallback is a
# per-boot `rex server start`, so this stays a warning rather than a failure.
if command -v systemctl >/dev/null 2>&1 && systemctl --user list-units >/dev/null 2>&1; then
  log "Enabling the Rex server at boot (systemd user units)"
  if ! "$rex_bin" server install; then
    warn "rex server install failed; run it manually: rex server install"
  fi
else
  warn "no reachable systemd user session (user manager absent or bus unreachable); start the server manually with: rex server start"
fi
