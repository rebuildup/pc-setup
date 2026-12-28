#!/usr/bin/env bash
# Behavioural check for scripts/toolchain/applyGlobalMise.sh.
#
# The rule that matters: the machine-global mise config and lock are copies of
# the repository's files, never symlinks into the checkout. A symlink made the
# deployment checkout part of the machine's mutable mise state, and a dirty
# deployment checkout is refused by converge, so the machine stopped adopting
# `main` (rebuildup/pc-setup#282).
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
apply_script="$repo_root/scripts/toolchain/applyGlobalMise.sh"

root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT

fake_bin="$root/bin"
mkdir -p "$fake_bin" "$root/user"

# A fake mise that records every invocation and succeeds. The apply only needs
# a working `mise` to reach the point where the config and lock are written.
cat > "$fake_bin/mise" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_MISE_LOG"
exit 0
SH
chmod +x "$fake_bin/mise"

# WSL fakes: cmd.exe reports a Windows profile and wslpath maps it under /mnt.
# With WSL_DISTRO_NAME set the apply must drop a managed miserc.toml that
# hides the Windows machine-global config from WSL config discovery
# (rebuildup/pc-setup#274).
cat > "$fake_bin/cmd.exe" <<'SH'
#!/usr/bin/env bash
printf 'D:\\tester\r\n'
SH
cat > "$fake_bin/wslpath" <<'SH'
#!/usr/bin/env bash
printf '/mnt/d/tester\n'
SH
chmod +x "$fake_bin/cmd.exe" "$fake_bin/wslpath"

export PATH="$fake_bin:$PATH"
export HOME="$root/user"
# CI runners set XDG_CONFIG_HOME globally (runner image /etc/environment),
# which would move the miserc target away from the fake HOME asserted below.
export XDG_CONFIG_HOME="$root/user/.config"
export WSL_DISTRO_NAME="Ubuntu"
export MISE_GLOBAL_CONFIG_FILE="$root/user/.config/mise/config.toml"
export FAKE_MISE_LOG="$root/mise.log"
export MISE_GITHUB_TOKEN="gho_ci_test_token"
export PC_SETUP_MISE_RETRY_DELAY_SECONDS=0

config_target="$MISE_GLOBAL_CONFIG_FILE"
lock_target="$(dirname "$config_target")/mise.lock"

source_config="$repo_root/.mise.global.toml"
source_lock="$repo_root/mise.global.lock"

config_hash_before="$(cksum < "$source_config")"
lock_hash_before="$(cksum < "$source_lock")"

printf '%s\n' '--- first apply ---'
"$apply_script" > "$root/apply.log" 2>&1 || {
  cat "$root/apply.log" >&2
  printf 'apply-global-mise.sh failed\n' >&2
  exit 1
}

if [[ -L "$config_target" ]]; then
  printf 'the machine-global config must not be a symlink into the checkout\n' >&2
  exit 1
fi
if [[ -L "$lock_target" ]]; then
  printf 'the machine-global lock must not be a symlink into the checkout\n' >&2
  exit 1
fi
if ! cmp -s "$source_config" "$config_target"; then
  printf 'the machine-global config does not match the repository config\n' >&2
  exit 1
fi
if ! cmp -s "$source_lock" "$lock_target"; then
  printf 'the machine-global lock does not match the repository lock\n' >&2
  exit 1
fi
printf 'ok      config and lock are copies of the repository files\n'

# The lock references its dependency sidecars relative to the lock file, so the
# sidecar tree has to sit next to the copied lock.
if [[ ! -d "$(dirname "$lock_target")/.mise/locks" ]]; then
  printf 'the dependency sidecars were not copied next to the lock\n' >&2
  exit 1
fi
printf 'ok      dependency sidecars sit next to the copied lock\n'

# On WSL the apply drops a managed miserc.toml that hides the Windows
# machine-global mise config from config discovery.
miserc_target="$(dirname "$config_target")/miserc.toml"
if [[ ! -f "$miserc_target" ]]; then
  printf 'the WSL apply did not write %s\n' "$miserc_target" >&2
  exit 1
fi
if ! grep -Fq 'ignored_config_paths = ["/mnt/d/tester/.config/mise"]' "$miserc_target"; then
  printf 'the miserc ignore path is wrong:\n' >&2
  cat "$miserc_target" >&2
  exit 1
fi
printf 'ok      the WSL miserc ignores the Windows mise config\n'

# A miserc the user wrote is never replaced.
printf 'ignored_config_paths = ["/elsewhere"]\n' > "$miserc_target"
"$apply_script" > "$root/apply-miserc.log" 2>&1 || {
  cat "$root/apply-miserc.log" >&2
  printf 'the apply must still succeed with an unmanaged miserc\n' >&2
  exit 1
}
if ! grep -Fq '"/elsewhere"' "$miserc_target"; then
  printf 'the unmanaged miserc was overwritten\n' >&2
  exit 1
fi
printf 'ok      an unmanaged miserc is left untouched\n'
: > "$miserc_target"

# The repository's tracked files must not be touched by the apply.
if [[ "$config_hash_before" != "$(cksum < "$source_config")" ]]; then
  printf 'the apply modified the repository config\n' >&2
  exit 1
fi
if [[ "$lock_hash_before" != "$(cksum < "$source_lock")" ]]; then
  printf 'the apply modified the repository lock\n' >&2
  exit 1
fi
printf 'ok      the repository files are untouched\n'

# A second apply must not change anything and must not add a backup.
backup_count_before="$(find "$(dirname "$config_target")" -maxdepth 1 -name 'config.toml.pc-setup-backup-*' -type f | wc -l | tr -d ' ')"
"$apply_script" > "$root/apply2.log" 2>&1 || {
  cat "$root/apply2.log" >&2
  printf 'the second apply failed\n' >&2
  exit 1
}
backup_count_after="$(find "$(dirname "$config_target")" -maxdepth 1 -name 'config.toml.pc-setup-backup-*' -type f | wc -l | tr -d ' ')"
if [[ "$backup_count_before" != "$backup_count_after" ]]; then
  printf 'the second apply created an extra backup (%s -> %s)\n' "$backup_count_before" "$backup_count_after" >&2
  exit 1
fi
printf 'ok      a repeated apply changes nothing\n'

# A config the user wrote is never replaced.
printf 'user = true\n' > "$config_target"
if "$apply_script" > "$root/apply3.log" 2>&1; then
  printf 'an unmanaged machine-global config must be refused\n' >&2
  exit 1
fi
if ! grep -Fxq 'user = true' "$config_target"; then
  printf 'the refused config was modified\n' >&2
  exit 1
fi
printf 'ok      an unmanaged config is refused and left untouched\n'

# Explicit first adoption (rebuildup/pc-setup#459): the opt-in flag backs up
# the unmanaged config and lock, installs the managed copies, and later runs
# need no flag because the managed marker is in place.
printf 'user = true\n' > "$config_target"
printf 'old-lock = true\n' > "$lock_target"
PC_SETUP_ADOPT_UNMANAGED_CONFIG=1 "$apply_script" > "$root/apply-adopt.log" 2>&1 || {
  cat "$root/apply-adopt.log" >&2
  printf 'the explicit adoption must succeed\n' >&2
  exit 1
}
if ! cmp -s "$source_config" "$config_target"; then
  printf 'the adopted config does not match the repository config\n' >&2
  exit 1
fi
if ! cmp -s "$source_lock" "$lock_target"; then
  printf 'the adopted lock does not match the repository lock\n' >&2
  exit 1
fi
config_backup_file="$(find "$(dirname "$config_target")" -maxdepth 1 -name 'config.toml.pc-setup-backup-*' -type f | sort | tail -n 1)"
if [[ -z "$config_backup_file" ]] || ! grep -Fxq 'user = true' "$config_backup_file"; then
  printf 'the unmanaged config was not preserved in a backup\n' >&2
  exit 1
fi
lock_backup_file="$(find "$(dirname "$lock_target")" -maxdepth 1 -name 'mise.lock.pc-setup-backup-*' -type f | sort | tail -n 1)"
if [[ -z "$lock_backup_file" ]] || ! grep -Fxq 'old-lock = true' "$lock_backup_file"; then
  printf 'the unmanaged lock was not preserved in a backup\n' >&2
  exit 1
fi
printf 'ok      explicit adoption replaces config and lock with backups\n'

# After adoption the machine is managed: a plain apply succeeds unaided.
"$apply_script" > "$root/apply-adopted.log" 2>&1 || {
  cat "$root/apply-adopted.log" >&2
  printf 'the post-adoption apply must succeed without the flag\n' >&2
  exit 1
}
printf 'ok      post-adoption applies need no flag\n'

# A zero-length config is the residue of an interrupted write. It has to be
# adopted, otherwise the machine cannot repair itself.
: > "$config_target"
"$apply_script" > "$root/apply4.log" 2>&1 || {
  cat "$root/apply4.log" >&2
  printf 'an empty machine-global config must be adoptable\n' >&2
  exit 1
}
if ! cmp -s "$source_config" "$config_target"; then
  printf 'the empty config was not replaced by the repository config\n' >&2
  exit 1
fi
printf 'ok      an empty config is adopted\n'

# The legacy symlink state is migrated to a copy. A symlink that points at a
# file this repository wrote carries the managed marker, so it is ours.
ln -sfn "$source_config" "$config_target"
ln -sfn "$source_lock" "$lock_target"
"$apply_script" > "$root/apply5.log" 2>&1 || {
  cat "$root/apply5.log" >&2
  printf 'the legacy symlink state must be migrated\n' >&2
  exit 1
}
if [[ -L "$config_target" ]] || [[ -L "$lock_target" ]]; then
  printf 'the legacy symlinks were not replaced by copies\n' >&2
  exit 1
fi
if ! cmp -s "$source_config" "$config_target"; then
  printf 'the migrated config does not match the repository config\n' >&2
  exit 1
fi
printf 'ok      the legacy symlink state is migrated to copies\n'

# When the repository no longer publishes a lock, the machine's copy is stale
# and has to go, otherwise mise keeps installing from an abandoned lock.
# Point the source lock at a missing path instead of deleting the tracked
# repository file: rm -f "$source_lock" used to remove mise.global.lock from
# the checkout itself and leave it dirty.
PC_SETUP_MISE_SOURCE_LOCK_FILE="$root/no-such-lock" "$apply_script" > "$root/apply6.log" 2>&1 || {
  cat "$root/apply6.log" >&2
  printf 'the apply must succeed without a committed lock\n' >&2
  exit 1
}
if [ -e "$lock_target" ]; then
  printf 'the stale machine-global lock copy was kept\n' >&2
  exit 1
fi
printf 'ok      a stale machine-global lock copy is removed\n'

# Outside WSL there is no /mnt config to hide, so no miserc is written.
home_plain="$root/home-plain"
mkdir -p "$home_plain"
HOME="$home_plain" \
MISE_GLOBAL_CONFIG_FILE="$home_plain/.config/mise/config.toml" \
WSL_DISTRO_NAME='' \
  "$apply_script" > "$root/apply7.log" 2>&1 || {
  cat "$root/apply7.log" >&2
  printf 'the non-WSL apply failed\n' >&2
  exit 1
}
if [[ -e "$home_plain/.config/mise/miserc.toml" ]]; then
  printf 'the non-WSL apply must not write a miserc\n' >&2
  exit 1
fi
printf 'ok      the non-WSL apply writes no miserc\n'

printf 'ok      machine-global mise apply rules verified\n'

# A different manager can use the very same shims/src suffix.
mkdir -p "$fake_bin/shims"
export PATH="$fake_bin/shims:$PATH"
printf '#!/bin/sh\nexit 77\n' > "$fake_bin/shims/src"
chmod +x "$fake_bin/shims/src"
"$apply_script" > "$root/collision.log" 2>&1
grep -Fq 'Source CLI is optional and was not applied' "$root/collision.log"
grep -Fq 'exit 77' "$fake_bin/shims/src"
if grep -Eq 'http:src|source.tanstack.com|sourceCli.mjs' "$source_config" "$source_lock" "$FAKE_MISE_LOG"; then
  printf 'Source must not be a global installation dependency\n' >&2
  exit 1
fi
