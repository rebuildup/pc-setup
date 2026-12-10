#!/usr/bin/env bash
set -euo pipefail

# Install cuavisor, the admitted deadline-bounded executor for the Cua Driver
# debug route (pc-setup#480). The tool is a user-level Python 3 script; it is
# copied into ~/.local/bin next to the cua-driver CLI it supervises. Re-runs
# are idempotent: an identical copy is left untouched.

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf 'Skipping macOS cuavisor setup on non-macOS host.\n'
  exit 0
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source_file="$repo_root/platforms/macos/cuavisor.py"
target_dir="$HOME/.local/bin"
target="$target_dir/cuavisor"

if [[ ! -f "$source_file" ]]; then
  printf 'FAIL  cuavisor source missing: %s\n' "$source_file" >&2
  exit 1
fi

mkdir -p "$target_dir"

if [[ -f "$target" ]] && cmp -s "$source_file" "$target"; then
  printf 'cuavisor already installed and identical: %s\n' "$target"
else
  install -m 755 "$source_file" "$target"
  printf 'installed %s -> %s\n' "$source_file" "$target"
fi

if ! "$target" --version >/dev/null 2>&1; then
  printf 'FAIL  %s does not run; check python3 availability\n' "$target" >&2
  exit 1
fi

printf 'cuavisor: %s\n' "$("$target" --version)"
