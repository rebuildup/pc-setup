#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

case "$(uname -s)" in
  Darwin)
    bash "$repo_root/platforms/macos/install-keyboard.sh"
    bash "$repo_root/platforms/macos/kanata/install.sh"
    bash "$repo_root/platforms/macos/containers/install.sh"
    bash "$repo_root/platforms/macos/install-rex.sh"
    bash "$repo_root/platforms/macos/install-cuadriver.sh"
    bash "$repo_root/platforms/macos/install-cuavisor.sh"
    ;;
  Linux)
    bash "$repo_root/platforms/ubuntu-wsl/rex/install.sh"
    ;;
  *)
    ;;
esac
