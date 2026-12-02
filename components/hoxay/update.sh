#!/usr/bin/env bash
# Update the stable hoxay install.
#
# Resolves the newest v* tag (or an explicit ref), installs it via
# install.sh into its own release dir, and flips `current` only after the
# build succeeds. The previously selected release stays on disk, so
# rollback.sh can restore it without a rebuild. A failed update leaves the
# running/selected stable version untouched.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=components/hoxay/common.sh
. "$HERE/common.sh"

migrate_legacy_state_dir
STATE_DIR="$(state_dir)"
CURRENT_FILE="$STATE_DIR/current"

if [[ -f "$CURRENT_FILE" ]]; then
  prev="$(cat "$CURRENT_FILE")"
  prev_commit="$(git -C "$STATE_DIR/releases/$prev" rev-parse HEAD 2>/dev/null || echo unknown)"
else
  prev=""; prev_commit=""
fi

# All arguments forward to install.sh: a ref, or a flavor switch such as
# `update.sh --flavor native` (the recorded flavor is kept otherwise).
"$HERE/install.sh" "$@"

# Record the superseded release for rollback (only after a successful switch).
if [[ -n "$prev" && -f "$CURRENT_FILE" ]]; then
  cur="$(cat "$CURRENT_FILE")"
  if [[ "$cur" != "$prev" ]]; then
    printf '%s\n' "$prev" > "$STATE_DIR/previous"
    printf 'previous=%s (%s)\ncurrent=%s\n' "$prev" "$prev_commit" "$cur"
  fi
fi

# Only after `previous` is recorded: older releases have no rollback value
# and each costs ~1.5 GiB (rebuildup/pc-setup#353).
prune_hoxay_releases "$STATE_DIR"
