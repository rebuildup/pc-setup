#!/usr/bin/env bash
# Ensure /etc/wsl.conf selects the invoking user as the distro's default user,
# so a bare `wsl` launch lands on the development account instead of root.
# Idempotent: other sections and keys are preserved, and the file is only
# rewritten when the effective content changes. The change applies on the next
# distro start (`wsl --terminate <distro>` or `wsl --shutdown`).
set -euo pipefail

# /etc/wsl.conf is only consumed by the WSL init; on a native Linux host the
# file is meaningless, so leave the environment untouched there.
if [[ ! -e /proc/sys/fs/binfmt_misc/WSLInterop ]] && ! grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null && [[ -z "${WSL_INTEROP:-}" ]]; then
  printf '%s: not a WSL environment, nothing to configure\n' "$0"
  exit 0
fi

conf="/etc/wsl.conf"
target_user="${SUDO_USER:-${USER:-$(id -un)}}"

run_root() {
  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    "$@"
    return
  fi

  if ! command -v sudo >/dev/null 2>&1; then
    printf 'sudo is required to configure %s\n' "$conf" >&2
    exit 1
  fi

  sudo "$@"
}

if [[ -z "$target_user" || "$target_user" == "root" ]]; then
  printf 'refusing to set default user to empty/root; run as the development user\n' >&2
  exit 1
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
if [[ -f "$conf" ]]; then
  cp "$conf" "$tmp"
else
  : > "$tmp"
fi

awk -v user="$target_user" '
  /^\[/ {
    if ($0 == "[user]") {
      found_user = 1
      in_user = 1
      print
      print "default=" user
      next
    }
    in_user = 0
  }
  in_user && /^[[:space:]]*default[[:space:]]*=/ { next }
  { print }
  END {
    if (!found_user) {
      if (NR > 0) print ""
      print "[user]"
      print "default=" user
    }
  }
' "$tmp" > "$tmp.new" && mv "$tmp.new" "$tmp"

if ! grep -qx "default=$target_user" < <(awk '/^\[user\]/{f=1;next} /^\[/{f=0} f&&/^[[:space:]]*default[[:space:]]*=/{print;exit}' "$tmp" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'); then
  printf 'failed to render %s with default=%s\n' "$conf" "$target_user" >&2
  exit 1
fi

if [[ -f "$conf" ]] && cmp -s "$tmp" "$conf"; then
  printf '%s already selects default=%s\n' "$conf" "$target_user"
  exit 0
fi

run_root install -m 0644 "$tmp" "$conf"
printf 'set %s [user] default=%s (applies on next distro start)\n' "$conf" "$target_user"
