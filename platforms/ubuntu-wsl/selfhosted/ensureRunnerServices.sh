#!/usr/bin/env bash
# Ensure the self-hosted GitHub Actions runners on this device run as systemd
# services, so a runner that dies comes back without a human (pc-setup#244).
#
# The unit itself is installed by the runner's own svc.sh, which is the
# runner's supported installation path. The custom template in this directory
# is what makes the difference: the stock template has no Restart= policy, so a
# service that exits stays down and the fleet silently loses capacity.
#
#   ensureRunnerServices.sh            install/refresh and enable (idempotent)
#   ensureRunnerServices.sh --status   report only, change nothing
#
# The runner directories are not managed here: this step only makes sure that
# an already provisioned runner is supervised by systemd, and that its unit
# carries the gitconfig isolation from actions.runner.service.template so CI
# jobs cannot rewrite the dotfiles-managed ~/.gitconfig (dotfiles#242).
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
template="$repo_root/platforms/ubuntu-wsl/selfhosted/actions.runner.service.template"
template_dir="${ACTIONS_RUNNER_TEMPLATE_DIR:-$HOME/.local/share/runner-templates}"
runners_glob="${ACTIONS_RUNNERS_GLOB:-$HOME/actions-runner-*}"

status_only=0
[[ "${1:-}" == "--status" ]] && status_only=1

if [[ ! -f "$template" ]]; then
  printf 'runner service template not found: %s\n' "$template" >&2
  exit 1
fi

# The runner installer reads the template from this path.
if [[ "$status_only" != 1 ]]; then
  mkdir -p "$template_dir"
  cp "$template" "$template_dir/actions.runner.service.template"
  chmod 644 "$template_dir/actions.runner.service.template"
fi

# Installing a unit needs privileges. Without them the step reports what it
# cannot do and leaves the runner as it is, instead of failing the converge.
if ! sudo -n true >/dev/null 2>&1; then
  printf 'privileged sudo not available; runner services are left as they are
'
  exit 0
fi

# Seed the runner-local global git config the unit's GIT_CONFIG_GLOBAL points
# at. It includes the real ~/.gitconfig so jobs keep the identity and
# credential chain, while `git config --global` writes inside a job land in
# this file instead of the dotfiles-managed one (rebuildup/dotfiles#242).
# An existing file is left alone: jobs may have added their own settings.
seed_runner_gitconfig() {
  local file="$1/gitconfig.ci"
  [[ -e "$file" ]] && return 0
  cat >"$file" <<EOF
# Runner-local global git config, seeded by pc-setup ensureRunnerServices.sh.
# Includes the dotfiles-managed global config; do not edit by hand.
[include]
	path = $HOME/.gitconfig
EOF
}

agent_name_of() {
  sed -n 's/.*"agentName"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" | head -1
}

installed=0
skipped=0
for dir in $runners_glob; do
  [[ -d "$dir" && -f "$dir/.runner" && -x "$dir/svc.sh" ]] || continue
  agent="$(agent_name_of "$dir/.runner")"
  if [[ -z "$agent" ]]; then
    printf 'runner without agentName, left alone: %s\n' "$dir"
    skipped=$((skipped + 1))
    continue
  fi
  if [[ "$status_only" != 1 ]]; then
    seed_runner_gitconfig "$dir"
  fi
  unit="$(systemctl list-unit-files 'actions.runner.*.service' --no-legend 2>/dev/null |
    awk -v a="$agent" '$1 ~ ("\\." a "\\.service$") { print $1; exit }')"
  if [[ -z "$unit" ]]; then
    if [[ "$status_only" == 1 ]]; then
      printf 'runner has no unit yet: %s\n' "$agent"
      skipped=$((skipped + 1))
      continue
    fi
    # The runner's own installer; it refuses to run without privileges.
    if ! (cd "$dir" && sudo -n env GITHUB_ACTIONS_RUNNER_SERVICE_TEMPLATE="$template_dir/actions.runner.service.template" ./svc.sh install >/dev/null 2>&1); then
      printf 'runner unit install failed (needs privileged sudo): %s\n' "$agent" >&2
      skipped=$((skipped + 1))
      continue
    fi
    unit="$(systemctl list-unit-files 'actions.runner.*.service' --no-legend 2>/dev/null |
      awk -v a="$agent" '$1 ~ ("\\." a "\\.service$") { print $1; exit }')"
    installed=$((installed + 1))
  fi
  if [[ -z "$unit" ]]; then
    printf 'runner unit not found after install: %s\n' "$agent" >&2
    skipped=$((skipped + 1))
    continue
  fi
  # A unit without the restart policy keeps the fleet down after a crash.
  # A unit without GIT_CONFIG_GLOBAL lets job-level `git config --global`
  # writes reach the dotfiles-managed ~/.gitconfig (rebuildup/dotfiles#242);
  # both cases are repaired by reinstalling from the current template.
  restart="$(systemctl show -p Restart --value "$unit" 2>/dev/null)" || restart=""
  env_lines="$(systemctl show -p Environment --value "$unit" 2>/dev/null)" || env_lines=""
  needs_refresh=0
  [[ "$restart" != "always" ]] && needs_refresh=1
  [[ "$env_lines" != *"GIT_CONFIG_GLOBAL="* ]] && needs_refresh=1
  if [[ "$needs_refresh" == 1 ]]; then
    if [[ "$status_only" == 1 ]]; then
      printf 'runner unit needs refresh (restart=%s gitconfig-isolation=%s): %s\n' \
        "$restart" "$( [[ "$env_lines" == *"GIT_CONFIG_GLOBAL="* ]] && echo yes || echo no )" "$unit"
      skipped=$((skipped + 1))
      continue
    fi
    if ! (cd "$dir" && sudo -n env GITHUB_ACTIONS_RUNNER_SERVICE_TEMPLATE="$template_dir/actions.runner.service.template" ./svc.sh install >/dev/null 2>&1); then
      printf 'runner unit refresh failed: %s\n' "$unit" >&2
      skipped=$((skipped + 1))
      continue
    fi
    printf 'refreshed runner unit (restart=%s -> always, gitconfig isolation): %s\n' "$restart" "$unit"
  fi
  if [[ "$status_only" == 1 ]]; then
    printf 'runner unit: %s enabled=%s active=%s restart=%s\n' \
      "$unit" "$(systemctl is-enabled "$unit" 2>/dev/null)" \
      "$(systemctl is-active "$unit" 2>/dev/null)" "$restart"
    continue
  fi
  sudo -n systemctl enable --now "$unit" >/dev/null 2>&1 ||
    printf 'runner unit could not be enabled: %s\n' "$unit" >&2
  printf 'runner unit: %s enabled=%s active=%s restart=%s\n' \
    "$unit" "$(systemctl is-enabled "$unit" 2>/dev/null)" \
    "$(systemctl is-active "$unit" 2>/dev/null)" \
    "$(systemctl show -p Restart --value "$unit" 2>/dev/null)"
done

printf 'runner services: %s installed, %s skipped\n' "$installed" "$skipped"
