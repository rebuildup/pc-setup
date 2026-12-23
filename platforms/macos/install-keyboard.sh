#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf 'Skipping macOS keyboard setup on non-macOS host.\n'
  exit 0
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source_dir="$repo_root/platforms/macos/keyboard"
install_dir="/usr/local/libexec/pc-setup/macos-keyboard"
launch_daemons_dir="/Library/LaunchDaemons"
label="dev.rebuildup.pc-setup.onishi-keymap"
plist_name="dev.rebuildup.pc-setup.onishiKeymap.plist"
legacy_plist_name="$label.plist"
target_plist="$launch_daemons_dir/$plist_name"

# Remove the old per-user LaunchAgent from the first macOS implementation.
old_user_plist="$HOME/Library/LaunchAgents/$plist_name"
old_user_legacy_plist="$HOME/Library/LaunchAgents/$legacy_plist_name"
old_user_dir="$HOME/.local/libexec/pc-setup/macos-keyboard"
/bin/launchctl bootout "gui/$(id -u)" "$old_user_plist" >/dev/null 2>&1 \
  || printf 'note: bootout of %s returned nonzero (already unloaded?)\n' "$old_user_plist" >&2
/bin/launchctl bootout "gui/$(id -u)" "$old_user_legacy_plist" >/dev/null 2>&1 \
  || printf 'note: bootout of %s returned nonzero (already unloaded?)\n' "$old_user_legacy_plist" >&2
rm -f "$old_user_plist" "$old_user_legacy_plist"
rm -rf "$old_user_dir"

sudo mkdir -p "$install_dir" "$launch_daemons_dir"
sudo install -o root -g wheel -m 0755 "$source_dir/apply-onishi.sh" "$install_dir/apply-onishi.sh"
sudo install -o root -g wheel -m 0644 "$source_dir/onishi.json" "$install_dir/onishi.json"
sudo install -o root -g wheel -m 0644 "$source_dir/$plist_name" "$target_plist"
# Drop the pre-rename LaunchDaemon file so the deployed name matches the
# canonical plist_name; the running job is booted out below by label.
if [[ "$legacy_plist_name" != "$plist_name" ]]; then
  sudo rm -f "$launch_daemons_dir/$legacy_plist_name"
fi

# Bootout has to follow the install. Bootout first would stop the running job, but
# the job that bootstrap then starts is whichever helper was on disk at that moment,
# so replacing the file afterwards leaves the previous helper running. That is how an
# outdated helper survived an installer run and kept failing to converge.
sudo /bin/launchctl bootout "system/$label" >/dev/null 2>&1 \
  || printf 'note: bootout of system/%s returned nonzero (already unloaded?)\n' "$label" >&2
sudo /bin/launchctl bootstrap system "$target_plist"

# verify.sh checks the daemon with `sudo launchctl print system/<label>`. The
# converge LaunchAgent runs verify without a TTY, so the check needs a
# passwordless grant. sudo ignores sudoers.d files whose names contain a dot.
sudoers_target="/etc/sudoers.d/pc-setup-verify"
tmp_sudoers="$(mktemp -t pc-setup-sudoers)"
trap 'rm -f "$tmp_sudoers"' EXIT
# The installer itself runs under sudo, so `id -un` would render `root`.
# SUDO_USER carries the invoking user; fall back to id -un for direct root runs.
sudoers_user="${SUDO_USER:-$(id -un)}"
sed "s/__USERNAME__/$sudoers_user/" "$source_dir/dev.rebuildup.pc-setup.verify.sudoers.in" >"$tmp_sudoers"
if ! visudo -cf "$tmp_sudoers" >/dev/null; then
  printf 'rendered sudoers fragment failed validation; not installing\n' >&2
  exit 1
fi
sudo install -o root -g wheel -m 0440 "$tmp_sudoers" "$sudoers_target"

# The helper now runs for the life of the job, so it does not return. Waiting on it
# would block the installer forever.
printf 'Installed macOS Onishi keyboard LaunchDaemon: %s\n' "$target_plist"
printf 'Installed passwordless verify grant: %s\n' "$sudoers_target"
