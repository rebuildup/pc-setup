#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf 'macOS verification must run on macOS.\n' >&2
  exit 1
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source_dir="$repo_root/platforms/macos/keyboard"
install_dir="/usr/local/libexec/pc-setup/macos-keyboard"
label="dev.rebuildup.pc-setup.onishi-keymap"
plist_name="dev.rebuildup.pc-setup.onishiKeymap.plist"
target_plist="/Library/LaunchDaemons/$plist_name"

for command in /usr/bin/hidutil /bin/launchctl; do
  if [[ ! -x "$command" ]]; then
    printf 'missing required command: %s\n' "$command" >&2
    exit 1
  fi
done

if [[ ! -x "$install_dir/apply-onishi.sh" ]]; then
  printf 'missing installed keyboard helper: %s\n' "$install_dir/apply-onishi.sh" >&2
  exit 1
fi

cmp "$source_dir/apply-onishi.sh" "$install_dir/apply-onishi.sh"
cmp "$source_dir/onishi.json" "$install_dir/onishi.json"
cmp "$source_dir/$plist_name" "$target_plist"

sudo /bin/launchctl print "system/$label" >/dev/null

mapping_output="$(/usr/bin/hidutil property --get UserKeyMapping)"
for critical_value in 30064771082 30064771117 30064771128 30064771077; do
  if ! grep -Fq "$critical_value" <<<"$mapping_output"; then
    printf 'active UserKeyMapping is missing critical HID value: %s\n' "$critical_value" >&2
    exit 1
  fi
done

# The global registry entry above only proves that the mapping was written once.
# The effective per-service mapping has to be checked as well: the physical
# keyboard must carry the full mapping while the Karabiner DriverKit virtual
# keyboard must carry none, because a mapping there would double-convert
# Kanata's already converted output.
expected_entries="$(/usr/bin/awk '/HIDKeyboardModifierMappingSrc/ { n++ } END { print n+0 }' "$install_dir/onishi.json")"
physical_match='{"PrimaryUsagePage":1,"PrimaryUsage":6,"Transport":"FIFO"}'
virtual_match='{"VendorID":0x16c0,"ProductID":0x27db}'

physical_entries="$(/usr/bin/hidutil property --matching "$physical_match" --get UserKeyMapping |
  /usr/bin/awk '/HIDKeyboardModifierMappingSrc/ { n++ } END { print n+0 }')"
virtual_entries="$(/usr/bin/hidutil property --matching "$virtual_match" --get UserKeyMapping 2>/dev/null |
  /usr/bin/awk '/HIDKeyboardModifierMappingSrc/ { n++ } END { print n+0 }')"

if [[ "$physical_entries" -eq 0 ]]; then
  printf 'no physical keyboard event service was detected.\n' >&2
  exit 1
fi
if [[ "$physical_entries" -ne "$expected_entries" ]]; then
  printf 'Onishi mapping reached %s of %s expected entries on the physical keyboard.\n' \
    "$physical_entries" "$expected_entries" >&2
  printf 'run: sudo %s\n' "$install_dir/apply-onishi.sh" >&2
  exit 1
fi
if [[ "$virtual_entries" -ne 0 ]]; then
  printf 'the Kanata virtual keyboard carries %s Onishi entries; it must carry none.\n' \
    "$virtual_entries" >&2
  printf 'run: sudo %s\n' "$install_dir/apply-onishi.sh" >&2
  exit 1
fi

printf 'Onishi mapping is active on the physical keyboard (%s entries).\n' "$physical_entries"

if [[ -e "$HOME/Library/LaunchAgents/$label.plist" ]]; then
  printf 'legacy per-user LaunchAgent still exists.\n' >&2
  exit 1
fi

# Cua Driver (pc-setup#480): the managed install must resolve to the adopted
# pin. TCC grants (Accessibility / Screen Recording) are owner-approved and
# reported below, but their absence is a warning, not a verify failure.
cua_cli="$HOME/.local/bin/cua-driver"
if [[ ! -x "$cua_cli" ]]; then
  printf 'cua-driver CLI missing; run platforms/macos/install-cuadriver.sh\n' >&2
  exit 1
fi

cua_expected="$(sed -n 's/^cua_driver_version="\(.*\)"$/\1/p' \
  "$repo_root/platforms/macos/install-cuadriver.sh")"
cua_actual="$("$cua_cli" --version 2>/dev/null | awk '{print $NF}')" || cua_actual=""
if [[ -z "$cua_expected" || "$cua_actual" != "$cua_expected" ]]; then
  printf 'cua-driver version is %s, expected %s\n' \
    "${cua_actual:-unknown}" "${cua_expected:-unreadable}" >&2
  exit 1
fi

cua_permissions="$("$cua_cli" permissions status 2>&1)" || cua_permissions=""
printf '%s\n' "$cua_permissions"
if grep -q '❌' <<<"$cua_permissions"; then
  printf 'WARN  cua-driver macOS permissions are not granted; grants need explicit owner approval (run: %s permissions grant)\n' \
    "$cua_cli" >&2
fi

# cuavisor (pc-setup#480): the admitted executor for the observe route must be
# installed and able to print its route record. Admission enforcement itself
# is exercised by running `cuavisor`, not by verify.
cuavisor="$HOME/.local/bin/cuavisor"
if [[ ! -x "$cuavisor" ]]; then
  printf 'cuavisor missing; run platforms/macos/install-cuavisor.sh\n' >&2
  exit 1
fi
if ! grep -q '"route": "cua-driver-observe"' < <("$cuavisor" --print-route 2>/dev/null); then
  printf 'cuavisor route record is not readable\n' >&2
  exit 1
fi

printf 'macOS keyboard verification passed.\n'
