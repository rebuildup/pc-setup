#!/usr/bin/env bash
# Behavioural check for scripts/apply-global-mise.sh.
#
# The rule that matters: the machine-global mise config and lock are copies of
# the repository's files, never symlinks into the checkout. A symlink made the
# deployment checkout part of the machine's mutable mise state, and a dirty
# deployment checkout is refused by converge, so the machine stopped adopting
# `main` (rebuildup/pc-setup#282).
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
apply_script="$repo_root/scripts/apply-global-mise.sh"

root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT

fake_bin="$root/bin"
mkdir -p "$fake_bin" "$root/home"

# A fake mise that records every invocation and succeeds. The apply only needs
# a working `mise` to reach the point where the config and lock are written.
cat > "$fake_bin/mise" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_MISE_LOG"
exit 0
SH
chmod +x "$fake_bin/mise"

export PATH="$fake_bin:$PATH"
export HOME="$root/home"
export MISE_GLOBAL_CONFIG_FILE="$root/home/.config/mise/config.toml"
export FAKE_MISE_LOG="$root/mise.log"
export MISE_GITHUB_TOKEN="gho_ci_test_token"
export PC_SETUP_MISE_RETRY_DELAY_SECONDS=0

config_target="$MISE_GLOBAL_CONFIG_FILE"
lock_target="$(dirname "$config_target")/mise.lock"

source_config="$repo_root/mise.global.toml"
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

printf 'ok      machine-global mise apply rules verified\n'
