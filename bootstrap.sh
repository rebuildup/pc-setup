#!/usr/bin/env bash
set -euo pipefail

repo_url="${PC_SETUP_REPO_URL:-https://github.com/rebuildup/pc-setup.git}"
repo_ref="${PC_SETUP_REF:-main}"
deploy_dir="${PC_SETUP_DEPLOY_DIR:-$HOME/.local/share/pc-setup/deploy}"
target_dir="${PC_SETUP_DIR:-$deploy_dir}"
if [[ "$repo_ref" != main && ( -z "${PC_SETUP_DIR:-}" || "$target_dir" == "$deploy_dir" ) ]]; then
  printf 'non-main bootstrap requires a separate PC_SETUP_DIR\n' >&2
  exit 1
fi

log() {
  printf '\n==> %s\n' "$*"
}

install_git_if_needed() {
  if git --version >/dev/null 2>&1; then
    return
  fi

  case "$(uname -s)" in
    Linux)
      if [[ ! -r /etc/os-release ]]; then
        printf 'cannot detect Linux distribution; install Git manually and rerun\n' >&2
        exit 1
      fi

      # shellcheck disable=SC1091
      . /etc/os-release
      case "${ID:-}" in
        ubuntu|debian)
          log "Installing minimal bootstrap dependencies"
          sudo apt-get update
          sudo DEBIAN_FRONTEND=noninteractive apt-get install -y git curl ca-certificates
          ;;
        *)
          printf 'unsupported Linux bootstrap distribution: %s\n' "${ID:-unknown}" >&2
          printf 'install Git and mise, then run: mise bootstrap --from %s\n' "$repo_url" >&2
          exit 1
          ;;
      esac
      ;;
    Darwin)
      log "Git requires Apple Command Line Tools"
      xcode-select --install >/dev/null 2>&1 \
        || printf 'note: xcode-select --install returned nonzero (already installed or pending approval?)\n' >&2
      printf 'finish the Command Line Tools installation, then rerun this command\n' >&2
      exit 1
      ;;
    *)
      printf 'bootstrap.sh supports Linux/macOS; use bootstrap.ps1 on Windows\n' >&2
      exit 1
      ;;
  esac
}

install_mise_if_needed() {
  if command -v mise >/dev/null 2>&1; then
    return
  fi

  if ! command -v curl >/dev/null 2>&1; then
    printf 'curl is required to install mise\n' >&2
    exit 1
  fi

  local shell_name
  shell_name="$(basename "${SHELL:-/bin/bash}")"
  case "$shell_name" in
    bash|zsh|fish)
      ;;
    *)
      shell_name="bash"
      ;;
  esac

  log "Installing mise"
  curl -fsSL "https://mise.run/$shell_name" | sh
  export PATH="$HOME/.local/bin:$PATH"
}

prepare_host_package_manager() {
  local checkout_dir="$1"

  if [[ "$(uname -s)" != Linux ]]; then
    return
  fi

  local prepare_script="$checkout_dir/platforms/ubuntu-wsl/prepare-apt.sh"
  if [[ ! -f "$prepare_script" ]]; then
    printf 'APT preparation script is missing from checkout: %s\n' "$prepare_script" >&2
    exit 1
  fi

  log "Preparing APT repositories"
  bash "$prepare_script"

  local configure_script="$checkout_dir/platforms/ubuntu-wsl/configureDistribution.sh"
  if [[ ! -f "$configure_script" ]]; then
    printf 'WSL configuration script is missing from checkout: %s\n' "$configure_script" >&2
    exit 1
  fi

  log "Configuring WSL default user"
  bash "$configure_script"
}

install_git_if_needed
install_mise_if_needed

mise_bin="$(command -v mise 2>/dev/null)" || mise_bin=""
if [[ -z "$mise_bin" && -x "$HOME/.local/bin/mise" ]]; then
  mise_bin="$HOME/.local/bin/mise"
fi

if [[ -z "$mise_bin" ]]; then
  printf 'mise installation completed but the executable was not found\n' >&2
  exit 1
fi

run_mise_bootstrap() {
  if [[ -r /dev/tty && -w /dev/tty ]]; then
    "$mise_bin" bootstrap --yes </dev/tty
    return
  fi

  "$mise_bin" bootstrap --yes
}

print_shell_activation_hint() {
  printf '\nNOTE: bootstrap ran in a child process and cannot modify the parent shell PATH.\n'
  case "$(basename "${SHELL:-/bin/bash}")" in
    bash)
      printf 'Activate the installed mise tools in this shell with:\n'
      printf '  source ~/.bashrc\n'
      ;;
    zsh)
      printf 'Open a new shell, or source your zsh startup file before using mise-managed tools.\n'
      ;;
    *)
      printf 'Open a new shell before using mise-managed tools.\n'
      ;;
  esac
}

script_dir=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fi

if [[ -n "$script_dir" && -f "$script_dir/mise.toml" && -d "$script_dir/.git" ]]; then
  log "Applying pc-setup from current checkout"
  cd "$script_dir"
  prepare_host_package_manager "$script_dir"
  run_mise_bootstrap
  print_shell_activation_hint
  exit 0
fi

log "Preparing pc-setup checkout ($repo_ref)"
mkdir -p "$(dirname "$target_dir")"

if [[ ! -e "$target_dir" ]]; then
  git clone --branch "$repo_ref" --single-branch "$repo_url" "$target_dir"
elif [[ ! -d "$target_dir/.git" ]]; then
  printf 'refusing to overwrite non-git path: %s\n' "$target_dir" >&2
  exit 1
else
  current_origin="$(git -C "$target_dir" remote get-url origin 2>/dev/null)" || current_origin=""
  if [[ "$current_origin" != "$repo_url" ]]; then
    printf 'existing checkout has unexpected origin: %s\n' "$current_origin" >&2
    exit 1
  fi

  if [[ -n "$(git -C "$target_dir" status --porcelain)" ]]; then
    printf 'refusing to update dirty checkout: %s\n' "$target_dir" >&2
    exit 1
  fi
  if [[ "$target_dir" == "$deploy_dir" && "$(git -C "$target_dir" branch --show-current)" != main ]]; then
    printf 'managed deployment must be on main\n' >&2
    exit 1
  fi

  log "Updating existing pc-setup checkout to $repo_ref"
  git -C "$target_dir" fetch origin "$repo_ref"
  git -C "$target_dir" switch "$repo_ref"
  git -C "$target_dir" merge --ff-only "origin/$repo_ref"
  if [[ "$target_dir" == "$deploy_dir" && "$(git -C "$target_dir" rev-parse HEAD)" != "$(git -C "$target_dir" rev-parse "origin/$repo_ref")" ]]; then
    printf 'managed deployment contains unpublished commits\n' >&2
    exit 1
  fi
fi

cd "$target_dir"
prepare_host_package_manager "$target_dir"
run_mise_bootstrap
print_shell_activation_hint
