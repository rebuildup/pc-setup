#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source_config="$repo_root/.mise.global.toml"
source_lock="${PC_SETUP_MISE_SOURCE_LOCK_FILE:-$repo_root/mise.global.lock}"
target_config="${MISE_GLOBAL_CONFIG_FILE:-$HOME/.config/mise/config.toml}"

# mise names a lockfile after the config file it belongs to: `mise.<env>.toml`
# becomes `mise.<env>.lock`, and everything else, including the default
# `config.toml`, becomes `mise.lock`. Deriving `<config>.lock` would link a file
# mise never reads, so `--locked` would fail as soon as the update train
# publishes mise.global.lock.
target_config_name="$(basename "$target_config")"
case "$target_config_name" in
  mise.*.toml) target_lock_name="${target_config_name%.toml}.lock" ;;
  *.local.toml) target_lock_name="mise.local.lock" ;;
  *) target_lock_name="mise.lock" ;;
esac
target_lock="${MISE_GLOBAL_LOCK_FILE:-$(dirname "$target_config")/$target_lock_name}"
managed_marker="# Managed by rebuildup/pc-setup."

if [[ ! -f "$source_config" ]]; then
  printf 'missing global mise source: %s\n' "$source_config" >&2
  exit 1
fi

# Reject unrelated names before mise can create a shim.
if current_src="$(command -v src)"; then
  wrapper="$HOME/.local/state/pc-setup/nix-user-baseline/bin/src"
  managed_src=""
  shim="${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}/shims/src"
  if [[ -x "$wrapper" && "$current_src" -ef "$wrapper" && "$(readlink -f "$wrapper")" == /nix/store/* ]]; then
    printf 'ok      existing NixOS user baseline wrapper\n'
  elif ! managed_src="$(mise -C "$HOME" which src 2>/dev/null)" ||
    [[ "$managed_src" != */installs/http-src/*/src ||
    ( "$current_src" != "$managed_src" && "$current_src" != "$shim" ) ]]; then
    printf 'src already exists outside managed Source, preserving %s\n' "$current_src" >&2
    exit 1
  fi
fi
mkdir -p "$(dirname "$target_config")"

# The machine-global config is a *copy* of the repository's config, not a
# symlink into it.
#
# A symlink made the deployment checkout part of the machine's mutable mise
# state: `mise use -g <tool>` writes into the global config, and an install
# that runs without MISE_LOCKED rewrites the global lock. Through a symlink
# both writes landed in the deployment checkout's tracked files, which made the
# checkout dirty, and a dirty deployment checkout is refused by converge
# (ADR-0016 §3). The result was a machine that stopped adopting `main` and
# stayed on whatever state it had. Copying keeps the checkout pristine and
# gives the machine its own writable copy, which is what Windows already did.
#
# The rules for the target are the same as on Windows
# (scripts/toolchain/miseConfigTarget.ps1): a config that holds content is only
# overwritten when this repository wrote it, a zero-length config is adopted,
# and the write replaces the target as a whole. A non-empty config without the
# managed marker is refused unless the operator opts in once with
# PC_SETUP_ADOPT_UNMANAGED_CONFIG=1; adoption keeps a timestamped backup of the
# unmanaged config and lock before replacing them (rebuildup/pc-setup#459).
config_state() {
  local path="$1" first_line
  if [[ ! -e "$path" ]]; then
    printf 'missing'
    return 0
  fi
  if [[ ! -s "$path" ]]; then
    printf 'empty'
    return 0
  fi
  first_line="$(head -n 1 "$path" 2>/dev/null)" || first_line=""
  if [[ "$first_line" == "$managed_marker" ]]; then
    printf 'managed'
    return 0
  fi
  printf 'unmanaged'
}

config_state_value="$(config_state "$target_config")"
if [[ "$config_state_value" == "unmanaged" ]]; then
  if [[ "${PC_SETUP_ADOPT_UNMANAGED_CONFIG:-0}" != "1" ]]; then
    printf 'refusing to overwrite unmanaged mise global config: %s\n' "$target_config" >&2
    printf 'set PC_SETUP_ADOPT_UNMANAGED_CONFIG=1 to adopt it once (the unmanaged file is backed up first)\n' >&2
    exit 1
  fi
  # From here on the target is treated as managed: the write below installs the
  # managed marker, and the lock copy belongs to this repository again.
  config_state_value="managed"
  printf 'adopt    replacing unmanaged mise global config (explicit adoption): %s\n' "$target_config" >&2
fi

if [[ -e "$target_config" ]] && ! cmp -s "$source_config" "$target_config"; then
  config_backup="${target_config}.pc-setup-backup-$(date +%Y%m%d-%H%M%S)"
  cp -p "$target_config" "$config_backup"
  printf 'backup  %s\n' "$config_backup"
fi

# Back up a differing existing lock before the config write below installs
# the managed marker. Once the marker is present a rerun treats the config
# as managed and would skip a later backup, so an interruption between the
# config write and the lock copy would lose the original lock.
if [[ -f "$source_lock" && -f "$target_lock" && ! -L "$target_lock" ]] \
  && ! cmp -s "$source_lock" "$target_lock"; then
  lock_backup="${target_lock}.pc-setup-backup-$(date +%Y%m%d-%H%M%S)"
  if ! cp -p "$target_lock" "$lock_backup"; then
    printf 'backup  failed for %s; leaving config untouched\n' "$target_lock" >&2
    exit 1
  fi
  printf 'backup  %s\n' "$lock_backup"
fi

# Replace the target as a whole: a truncated config would leave every mise shim
# unusable, and the managed marker guard above would refuse to repair it.
config_tmp="${target_config}.pc-setup-tmp.$$"
cp "$source_config" "$config_tmp"
mv -f "$config_tmp" "$target_config"
printf 'applied %s <- %s\n' "$target_config" "$source_config"

# WSL discovers mise config by walking up from the cwd, so a shell parked
# under /mnt/c reads the Windows machine-global config as a project config.
# Its [env] templates reference Windows-only variables (LOCALAPPDATA) and
# mise aborts before any tool resolves (rebuildup/pc-setup#274).
# ~/.config/mise/miserc.toml is read before config discovery, so ignoring the
# Windows config directory there keeps WSL shells on the WSL global config.
# Non-WSL POSIX systems have no /mnt/c config to hide and get no file.
# miserc.toml is a mise rc file, not part of the managed config: mise always
# reads it from the global mise config directory (~/.config/mise, or
# $XDG_CONFIG_HOME/mise), independent of MISE_GLOBAL_CONFIG_FILE. Placing it
# next to a custom config target would write a file mise never reads.
mise_config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/mise"
miserc_target="$mise_config_dir/miserc.toml"
miserc_ignore_path=""
if [[ -n "${WSL_DISTRO_NAME:-}" ]] && command -v wslpath >/dev/null 2>&1 && command -v cmd.exe >/dev/null 2>&1; then
  windows_profile="$(cmd.exe /c 'echo %USERPROFILE%' 2>/dev/null | tr -d '\r' | head -n 1)" || windows_profile=""
  if [[ -n "$windows_profile" ]]; then
    miserc_ignore_path="$(wslpath -u "$windows_profile" 2>/dev/null | sed 's|/$||; s|$|/.config/mise|')" || miserc_ignore_path=""
  fi
fi

if [[ -n "$miserc_ignore_path" ]]; then
  mkdir -p "$mise_config_dir"
  miserc_state="$(config_state "$miserc_target")"
  if [[ "$miserc_state" == "unmanaged" ]]; then
    printf 'warn    refusing to overwrite unmanaged mise miserc: %s\n' "$miserc_target" >&2
  else
    miserc_tmp="${miserc_target}.pc-setup-tmp.$$"
    {
      printf '%s\n' "$managed_marker"
      printf 'ignored_config_paths = ["%s"]\n' "$miserc_ignore_path"
    } > "$miserc_tmp"
    mv -f "$miserc_tmp" "$miserc_target"
    printf 'applied %s (ignores %s)\n' "$miserc_target" "$miserc_ignore_path"
  fi
fi

# The backup copies above are kept per content change, which made the config
# directory grow without bound. Keep the most recent ones and drop the rest.
config_backup_keep="${PC_SETUP_MISE_CONFIG_BACKUP_KEEP:-5}"
# macOS ships bash 3.2, which has no mapfile, so the list is read with a loop.
config_backup_index=0
while IFS= read -r stale_backup; do
  [[ -n "$stale_backup" ]] || continue
  config_backup_index=$((config_backup_index + 1))
  if [[ "$config_backup_index" -gt "$config_backup_keep" ]]; then
    rm -f "$stale_backup"
    printf 'pruned  %s\n' "$stale_backup"
  fi
done < <(find "$(dirname "$target_config")" -maxdepth 1 -name "$(basename "$target_config").pc-setup-backup-*" -type f 2>/dev/null | sort -r)

if [[ -f "$source_lock" ]]; then
  # The lock belongs to this script together with the machine-global config: the
  # managed marker on the config is the ownership proof. A lock that sits next
  # to a config this repository did not write is somebody else's and is never
  # replaced — except on the explicit first adoption above, where the unmanaged
  # lock is preserved as a timestamped backup before the managed copy lands.
  # The existing lock was already backed up above, before the managed marker
  # could make a rerun skip the backup.
  if [[ -f "$target_lock" && ! -L "$target_lock" && "$config_state_value" != "managed" && "$config_state_value" != "empty" ]]; then
    printf 'refusing to overwrite unmanaged mise global lock: %s\n' "$target_lock" >&2
    exit 1
  fi
  lock_tmp="${target_lock}.pc-setup-tmp.$$"
  cp "$source_lock" "$lock_tmp"
  mv -f "$lock_tmp" "$target_lock"
  printf 'applied %s <- %s\n' "$target_lock" "$source_lock"

  # The lock references its dependency sidecars by a path relative to the lock
  # file (`aube = { path = ".mise/locks/mise.global/<tool>/<version>" }`), so
  # the sidecar tree has to sit next to the lock. The lock is a copy now, so
  # mise resolves those paths against the config directory.
  source_sidecars="$repo_root/.mise"
  target_sidecars="$(dirname "$target_lock")/.mise"
  if [[ -d "$source_sidecars" ]]; then
    sidecars_tmp="${target_sidecars}.pc-setup-tmp.$$"
    rm -rf "$sidecars_tmp"
    cp -R "$source_sidecars" "$sidecars_tmp"
    rm -rf "$target_sidecars"
    mv -f "$sidecars_tmp" "$target_sidecars"
    printf 'applied %s <- %s\n' "$target_sidecars" "$source_sidecars"
  fi
elif [[ -L "$target_lock" ]]; then
  rm "$target_lock"
  printf 'removed stale managed mise global lock link: %s\n' "$target_lock"
elif [[ -f "$target_lock" && ( "$config_state_value" == "managed" || "$config_state_value" == "empty" ) ]]; then
  # The machine's lock is a copy of the repository's lock. When the repository
  # no longer publishes one, the copy is stale and has to go, otherwise mise
  # keeps installing from a lock the repository abandoned.
  rm -f "$target_lock"
  printf 'removed the stale mise global lock copy: %s\n' "$target_lock"
fi

export MISE_HTTP_TIMEOUT="${MISE_HTTP_TIMEOUT:-120s}"
export MISE_HTTP_RETRIES="${MISE_HTTP_RETRIES:-5}"

# A plain `mise install` re-resolves every rolling selector and rewrites the lock
# it installs from, so the unlocked `mise install gh` bootstrap below replaces the
# committed lock before `--locked` is ever consulted (observed: 38393 -> 75443
# bytes) and the machine installs a different tool set than the repository pins.
# The lock the machine reads is a copy of the repository's lock, so that rewrite
# now lands in the copy and the repository's lock stays untouched. Lock reads for
# the rest of the run when a committed lock exists; a machine with no committed
# lock must still be able to create one.
if [[ -f "$source_lock" ]]; then
  export MISE_LOCKED=1
fi

prepare_github_auth_for_mise() {
  if [[ -n "${MISE_GITHUB_TOKEN:-}" || -n "${GITHUB_API_TOKEN:-}" || -n "${GITHUB_TOKEN:-}" ]]; then
    printf 'ok      mise GitHub authentication provided by environment\n'
    return
  fi

  # GitHub-backed tools may require authenticated API access for artifact
  # attestation verification. Install gh first so fresh machines can establish
  # authentication before the full mise install fan-out reaches github:* tools.
  mise -C "$HOME" install gh

  if ! mise -C "$HOME" exec gh -- gh auth status --hostname github.com >/dev/null 2>&1; then
    if [[ ! -t 0 && "${PC_SETUP_ALLOW_INTERACTIVE_AUTH:-0}" != "1" ]]; then
      printf 'GitHub authentication is required before installing GitHub-backed mise tools.\n' >&2
      printf 'Re-run interactively or set PC_SETUP_ALLOW_INTERACTIVE_AUTH=1.\n' >&2
      return 1
    fi

    local local_git_config="${PC_SETUP_GIT_LOCAL_CONFIG:-$HOME/.gitconfig.local}"
    mkdir -p "$(dirname "$local_git_config")"
    touch "$local_git_config"
    chmod 600 "$local_git_config"

    printf 'GitHub authentication is required before GitHub-backed tool installation.\n'
    GIT_CONFIG_GLOBAL="$local_git_config" \
      mise -C "$HOME" exec gh -- gh auth login --hostname github.com --git-protocol https --web
  fi

  local github_token
  github_token="$(mise -C "$HOME" exec gh -- gh auth token --hostname github.com)"
  if [[ -z "$github_token" ]]; then
    printf 'gh authentication succeeded but no GitHub token could be resolved for mise.\n' >&2
    return 1
  fi

  export MISE_GITHUB_TOKEN="$github_token"
  unset github_token
  printf 'ok      mise GitHub authentication prepared from gh\n'
}

prepare_github_auth_for_mise

# `mise bootstrap` snapshots configuration before it applies [bootstrap.packages],
# and on a fresh machine this script is what links the global config for the
# first time. Packages declared only in mise.global.toml would otherwise wait for
# a second bootstrap run, so apply them here: one bootstrap run converges.
# Packages scoped to another OS are filtered out by mise itself.
if ! mise -C "$HOME" bootstrap packages apply --yes; then
  printf 'mise bootstrap packages apply failed\n' >&2
  exit 1
fi

install_attempts="${PC_SETUP_MISE_INSTALL_ATTEMPTS:-2}"
retry_delay_seconds="${PC_SETUP_MISE_RETRY_DELAY_SECONDS:-5}"

if ! [[ "$install_attempts" =~ ^[1-9][0-9]*$ ]]; then
  printf 'PC_SETUP_MISE_INSTALL_ATTEMPTS must be a positive integer: %s\n' "$install_attempts" >&2
  exit 2
fi

install_args=(install)
if [[ -f "$source_lock" ]]; then
  install_args+=(--locked)
  printf 'ok      using committed mise global lock\n'
fi

last_status=1
for ((attempt = 1; attempt <= install_attempts; attempt++)); do
  if mise -C "$HOME" "${install_args[@]}"; then
    # Never publish a launcher for an unlocked bootstrap resolution.
    if [[ -f "$source_lock" ]]; then
      mise -C "$HOME" exec -- node "$repo_root/scripts/toolchain/forge/sourceCli.mjs"
      mise -C "$HOME" reshim
    else
      printf 'Source requires the committed global lock, skipping launcher setup\n' >&2
    fi
    exit 0
  else
    last_status=$?
  fi

  if ((attempt == install_attempts)); then
    break
  fi

  printf 'mise install failed (attempt %d/%d, exit %d); retrying in %ss with existing install state\n' \
    "$attempt" "$install_attempts" "$last_status" "$retry_delay_seconds" >&2
  sleep "$retry_delay_seconds"
done

printf 'mise install failed after %d attempt(s)\n' "$install_attempts" >&2
exit "$last_status"
