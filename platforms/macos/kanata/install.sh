#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf 'Skipping macOS Kanata setup on non-macOS host.\n'
  exit 0
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
source_dir="$repo_root/platforms/macos/kanata"

kanata_version="1.12.0"
driver_version="6.2.0"
config_ref="0c02df504029d84bdaa145a70b2ac9719f5e9956"
config_url="https://raw.githubusercontent.com/rebuildup/key-map-kanata/$config_ref/mac/kanata-us.kbd"

driver_manager="/Applications/.Karabiner-VirtualHIDDevice-Manager.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Manager"
driver_daemon="/Library/Application Support/org.pqrs/Karabiner-DriverKit-VirtualHIDDevice/Applications/Karabiner-VirtualHIDDevice-Daemon.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Daemon"
driver_pkg_url="https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/releases/download/v$driver_version/Karabiner-DriverKit-VirtualHIDDevice-$driver_version.pkg"

config_dir="/usr/local/etc/pc-setup/kanata"
config_path="$config_dir/kanata-us.kbd"
source_ref_path="$config_dir/SOURCE_REF"

driver_label="org.pqrs.Karabiner-VirtualHIDDevice-Daemon"
driver_plist="/Library/LaunchDaemons/$driver_label.plist"
kanata_label="dev.rebuildup.pc-setup.kanata"
kanata_plist="/Library/LaunchDaemons/$kanata_label.plist"

find_kanata() {
  if [[ -n "${PC_SETUP_KANATA_BIN:-}" && -x "$PC_SETUP_KANATA_BIN" ]]; then
    printf '%s\n' "$PC_SETUP_KANATA_BIN"
    return
  fi

  if command -v kanata >/dev/null 2>&1; then
    command -v kanata
    return
  fi

  for candidate in     /opt/homebrew/opt/kanata/bin/kanata     /usr/local/opt/kanata/bin/kanata; do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return
    fi
  done

  return 1
}

kanata_bin="$(find_kanata)" || kanata_bin=""
if [[ -z "$kanata_bin" ]]; then
  printf 'Kanata is not installed. Expected brew:kanata from mise bootstrap packages.\n' >&2
  exit 1
fi

kanata_bin="$(python3 - "$kanata_bin" <<'PY'
import os
import sys
print(os.path.realpath(sys.argv[1]))
PY
)"

kanata_report=""
if ! kanata_report="$("$kanata_bin" --version 2>&1)"; then
  printf 'cannot run %s --version:\n%s\n' "$kanata_bin" "$kanata_report" >&2
  exit 1
fi
if ! grep -Fq "$kanata_version" <<<"$kanata_report"; then
  printf 'Kanata/DriverKit pair is pinned: expected Kanata %s at %s.\n' "$kanata_version" "$kanata_bin" >&2
  printf '%s\n' "$kanata_report" >&2
  exit 1
fi

if [[ ! -x "$driver_manager" || ! -x "$driver_daemon" ]]; then
  pkg="$(mktemp -t karabiner-vhid).pkg"
  trap 'rm -f "$pkg"' EXIT
  printf 'Installing Karabiner DriverKit VirtualHIDDevice %s...\n' "$driver_version"
  curl -fsSL "$driver_pkg_url" -o "$pkg"
  sudo /usr/sbin/installer -pkg "$pkg" -target /
fi

if [[ ! -x "$driver_manager" || ! -x "$driver_daemon" ]]; then
  printf 'Karabiner VirtualHIDDevice installation is incomplete.\n' >&2
  exit 1
fi

installed_driver_version="$(defaults read "/Applications/.Karabiner-VirtualHIDDevice-Manager.app/Contents/Info.plist" CFBundleVersion 2>/dev/null)" || installed_driver_version=""
if [[ -n "$installed_driver_version" && "$installed_driver_version" != "$driver_version" ]]; then
  printf 'Expected DriverKit %s, found %s. Refusing an unverified Kanata/driver pair.\n' "$driver_version" "$installed_driver_version" >&2
  exit 1
fi

# Activation can require a one-time approval under
# System Settings > General > Login Items & Extensions > Driver Extensions.
sudo "$driver_manager" forceActivate || printf 'note: driver activation returned nonzero; approve the extension in System Settings if prompted\n' >&2

tmp_config="$(mktemp -t pc-setup-kanata-config)"
tmp_plist="$(mktemp -t pc-setup-kanata-plist)"
trap 'rm -f "$tmp_config" "$tmp_plist"' EXIT
curl -fsSL "$config_url" -o "$tmp_config"

sudo mkdir -p "$config_dir"
sudo install -o root -g wheel -m 0644 "$tmp_config" "$config_path"
printf '%s\n' "$config_ref" | sudo tee "$source_ref_path" >/dev/null
sudo chown root:wheel "$source_ref_path"
sudo chmod 0644 "$source_ref_path"

python3 - "$source_dir/dev.rebuildup.pc-setup.plist.in" "$tmp_plist" "$kanata_bin" "$config_path" <<'PY'
from pathlib import Path
import sys

template = Path(sys.argv[1]).read_text(encoding="utf-8")
rendered = template.replace("__KANATA_BIN__", sys.argv[3]).replace("__KANATA_CONFIG__", sys.argv[4])
if "__KANATA_" in rendered:
    raise SystemExit("unexpanded Kanata plist placeholder")
Path(sys.argv[2]).write_text(rendered, encoding="utf-8")
PY

sudo install -o root -g wheel -m 0644   "$source_dir/karabinerVirtualHidDeviceDaemon.plist"   "$driver_plist"
sudo install -o root -g wheel -m 0644 "$tmp_plist" "$kanata_plist"
sudo install -o root -g wheel -m 0644 "$source_dir/dev.rebuildup.pc-setup.newsyslog.conf" "/etc/newsyslog.d/dev.rebuildup.pc-setup.kanata.conf"

if sudo /bin/launchctl print "system/$driver_label" >/dev/null 2>&1; then
  sudo /bin/launchctl bootout "system/$driver_label" >/dev/null 2>&1 \
    || printf 'warn: could not bootout %s\n' "$driver_label" >&2
fi
sudo /bin/launchctl bootstrap system "$driver_plist"

if sudo /bin/launchctl print "system/$kanata_label" >/dev/null 2>&1; then
  sudo /bin/launchctl bootout "system/$kanata_label" >/dev/null 2>&1 \
    || printf 'warn: could not bootout %s\n' "$kanata_label" >&2
fi
sudo /bin/launchctl bootstrap system "$kanata_plist"

printf 'Installed persistent macOS keyboard services.\n'
printf '  Kanata: %s\n' "$kanata_bin"
printf '  Config: %s @ %s\n' "$config_path" "$config_ref"
printf '  DriverKit: %s\n' "$driver_version"
printf '\n'
printf 'The exact Kanata binary above must remain enabled in both:\n'
printf '  System Settings > Privacy & Security > Accessibility\n'
printf '  System Settings > Privacy & Security > Input Monitoring\n'
printf 'Then rerun this installer or kickstart system/%s.\n' "$kanata_label"
