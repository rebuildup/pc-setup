#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# macOS ships bash 3.2, which has no mapfile/readarray. This script is the
# documented validation entrypoint on every platform, so it stays runnable with
# the system shell instead of requiring a separately installed bash.
shell_scripts=()
while IFS= read -r script; do
  shell_scripts+=("$script")
done < <(
  {
    find platforms scripts hoxay -type f -name '*.sh' -print
    printf '%s\n' bootstrap.sh
  } | sort
)

if [[ "${#shell_scripts[@]}" -eq 0 ]]; then
  printf 'No shell scripts found.\n' >&2
  exit 1
fi

printf 'Checking managed bootstrap checkout defaults...\n'
python3 - <<'PY'
from pathlib import Path

for path in ("bootstrap.sh", "bootstrap.ps1", "platforms/nixos/flake.nix"):
    source = Path(path).read_text(encoding="utf-8")
    assert "PC_SETUP_DEPLOY_DIR" in source, path
    assert "src/pc-setup" not in source and r"src\pc-setup" not in source, path
    assert "non-main bootstrap requires a separate PC_SETUP_DIR" in source, path

assert "$HOME/.local/share/pc-setup/deploy" in Path("bootstrap.sh").read_text(encoding="utf-8")
assert "$HOME/.local/share/pc-setup/deploy" in Path("platforms/nixos/flake.nix").read_text(encoding="utf-8")
assert r"pc-setup\deploy" in Path("bootstrap.ps1").read_text(encoding="utf-8")
PY

printf 'Checking bash syntax...\n'
for script in "${shell_scripts[@]}"; do
  bash -n "$script"
done

if ! command -v shellcheck >/dev/null 2>&1; then
  printf 'shellcheck is required for repository validation.\n' >&2
  exit 1
fi

printf 'Running ShellCheck...\n'
shellcheck "${shell_scripts[@]}"

printf 'Checking mise TOML syntax...\n'
python3 - <<'PY'
import tomllib
from pathlib import Path

for path in (Path("mise.toml"), Path(".config/mise.global.toml")):
    with path.open("rb") as fh:
        tomllib.load(fh)
PY

printf 'Checking CLI ownership scope contract...\n'
python3 - <<'PY'
import tomllib
from pathlib import Path

with Path(".config/mise.global.toml").open("rb") as fh:
    global_config = tomllib.load(fh)
with Path(".config/mise.global.lock").open("rb") as fh:
    global_lock = tomllib.load(fh)
with Path("mise.toml").open("rb") as fh:
    bootstrap = tomllib.load(fh)

project_or_optional = {"aws-cli", "gcloud", "supabase", "npm:playwright"}
for label, tools in (
    ("mise.global.toml", global_config.get("tools", {})),
    ("mise.global.lock", global_lock.get("tools", {})),
):
    unwanted = project_or_optional.intersection(tools)
    if unwanted:
        raise SystemExit(f"{label} contains project/optional CLI: {sorted(unwanted)}")

packages = bootstrap.get("bootstrap", {}).get("packages", {})
for package in ("winget:Google.CloudSDK", "winget:Amazon.AWSCLI"):
    if package in packages:
        raise SystemExit(f"optional cloud CLI is a mandatory host package: {package}")

if Path(".mise/locks/mise.global/npm-playwright").exists():
    raise SystemExit("orphaned global Playwright dependency sidecar")
PY

printf 'Checking machine-wide mise package scope...\n'
python3 - <<'PY'
import tomllib
from pathlib import Path

with Path(".config/mise.global.toml").open("rb") as fh:
    global_config = tomllib.load(fh)

packages = global_config.get("bootstrap", {}).get("packages", {})

# mise.global.toml is the machine-wide config on every OS. A package without an
# `os` condition would be applied by Windows and Linux bootstraps too, so the
# macOS-only scope is part of the contract rather than a local preference.
if not packages:
    raise SystemExit("mise.global.toml declares no [bootstrap.packages]")

for name, spec in packages.items():
    manager = name.split(":", 1)[0]
    if manager not in {"brew", "brew-cask"}:
        raise SystemExit(f"unexpected manager for {name}: {manager}")
    if not isinstance(spec, dict) or "os" not in spec:
        raise SystemExit(f"{name} must declare an explicit os condition")
    os_value = spec["os"]
    declared = {os_value} if isinstance(os_value, str) else set(os_value)
    if declared != {"macos"}:
        raise SystemExit(f"{name} must apply to macOS only, got {sorted(declared)}")

if any("docker-desktop" in name for name in packages):
    raise SystemExit(
        "Docker Desktop must stay out of the package set; containers use Colima"
    )

# Colima, Docker, Compose, Buildx and FFmpeg are system packages. As portable
# tools they would lose their os condition and land on every OS.
for name in global_config.get("tools", {}):
    if name in {"colima", "docker", "docker-compose", "docker-buildx", "ffmpeg"}:
        raise SystemExit(
            f"{name} belongs to [bootstrap.packages] with an os condition, not [tools]"
        )

# skill-graph is an optional recommendation aid, not a required tool, and
# upstream ships no Windows asset. A windows-capable entry makes `mise install`
# fail on Windows and takes shim-launched tools such as `claude` down with it
# (rebuildup/pc-setup#259, rebuildup/skill-graph#315), so the os condition is
# part of the contract. Revisit when upstream publishes Windows builds.
skill_graph = global_config.get("tools", {}).get("github:rebuildup/skill-graph")
if not isinstance(skill_graph, dict):
    raise SystemExit("mise.global.toml must declare github:rebuildup/skill-graph")
os_value = skill_graph.get("os")
declared = {os_value} if isinstance(os_value, str) else set(os_value or [])
if declared != {"linux", "macos"}:
    raise SystemExit(
        "github:rebuildup/skill-graph must be limited to linux and macos "
        f"(upstream ships no Windows asset), got {sorted(declared)}"
    )
PY

printf 'Checking ADR index...\n'
python3 - <<'PY'
import re
from pathlib import Path

adr_dir = Path("docs/adr")
index = Path("docs/adr-index.md").read_text(encoding="utf-8")

indexed = set(re.findall(r"\((?:\./)?(?:adr/)?(ADR-\d{4})\.md\)", index))
present = {path.stem for path in adr_dir.glob("ADR-*.md")}

# An ADR nobody can find from the index is an undocumented decision, and an
# index entry without a file is a broken link. Both directions have to hold.
missing = sorted(present - indexed)
if missing:
    raise SystemExit(f"ADR index is missing: {', '.join(missing)}")

stale = sorted(indexed - present)
if stale:
    raise SystemExit(f"ADR index references absent files: {', '.join(stale)}")
PY

printf 'Checking the machine-global mise apply rules...\n'
# scripts/toolchain/applyGlobalMise.sh has to write copies of the repository config and
# lock, never symlinks into the checkout. A symlink let `mise use -g` and an
# unlocked install modify the deployment checkout, and a dirty deployment
# checkout is refused by converge, so the machine stopped adopting `main`
# (rebuildup/pc-setup#282).
bash scripts/toolchain/testApplyGlobalMise.sh

printf 'Checking dev-hygiene tracked-content protection...\n'
# A build-output directory the checkout tracks is repository content, not
# regenerable output. Removing it loses tracked files and leaves the worktree
# diverged from its index (pc-setup#411).
bash scripts/testDevHygiene.sh

printf 'Checking the skill-graph candidate provisioning contract...\n'
# install/remove/reconcile must be verified against the freeze manifest and
# must never let a candidate shadow the managed mise install (pc-setup#445).
bash scripts/testSkillGraphCandidate.sh

printf 'Checking dev-hygiene worktree retirement...\n'
# A finished worktree is retired only when every gate holds; a worktree with
# uncommitted work or unpushed commits stays (pc-setup#414).
bash scripts/testDevHygieneWorktrees.sh

printf 'Running the install-rex failure-mode contract tests...\n'
# The official installer exits non-zero when its internal `rex server install`
# step fails (for example a host with systemd as PID 1 but no user manager).
# The script must distinguish that service-scope failure from a real install
# failure instead of letting `set -e` abort bootstrap or ignoring the status
# outright (rebuildup/pc-setup#460).
bash platforms/ubuntu-wsl/rex/testInstall.sh

printf 'Checking macOS container runtime contract...\n'
grep -Fq "bash \"\$repo_root/platforms/macos/containers/install.sh\"" scripts/apply-platform.sh
grep -Fq "mise -C \"\$HOME\" bootstrap packages apply" scripts/toolchain/applyGlobalMise.sh
grep -Fq 'provisioned but stopped' platforms/macos/containers/verify.sh

# Homebrew lives under different prefixes on Apple Silicon and Intel, so the
# scripts resolve formulae through mise instead of assuming one of them.
if grep -Eq '/opt/homebrew' platforms/macos/containers/*.sh; then
  printf 'container scripts must not hard-code a Homebrew prefix\n' >&2
  exit 1
fi

# The VM holds every image and volume, and a pinned DOCKER_HOST would leak the
# container daemon into unrelated sessions. Neither is acceptable here.
if grep -Eq 'colima (delete|reset)|export DOCKER_HOST|docker context use' platforms/macos/containers/*.sh; then
  printf 'container scripts must not destroy VM data, pin DOCKER_HOST or switch contexts\n' >&2
  exit 1
fi

# Verification reports a stopped VM as provisioned; starting it is the operator's
# decision, not a side effect of running a check.
if grep -Eq '^[[:space:]]*colima start' platforms/macos/containers/verify.sh; then
  printf 'verify must not start the Colima VM\n' >&2
  exit 1
fi

# Pins issue #162's fix: the git identity check must stay include-aware.
# `--global` alone does not expand [include], so a machine whose identity lives
# in ~/.gitconfig.local was warned about as unconfigured (a false warning).
printf 'Checking the Ubuntu/WSL git identity check is include-aware...\n'
grep -Fq 'git config --global --includes --get user.name' platforms/ubuntu-wsl/verify.sh
grep -Fq 'git config --global --includes --get user.email' platforms/ubuntu-wsl/verify.sh

# mise resolves [bootstrap.packages] itself. Prove on this host that the resolved
# set equals the set declared for this OS, which is what keeps a macOS-only entry
# from reaching Windows and Linux.
if command -v mise >/dev/null 2>&1; then
  printf 'Checking bootstrap package OS filtering through mise...\n'
  mise_scope_dir="$(mktemp -d)"
  trap 'rm -rf "$mise_scope_dir" || printf "warn: could not remove mise scope dir %s\n" "$mise_scope_dir" >&2' EXIT
  mkdir -p "$mise_scope_dir/config" "$mise_scope_dir/work"
  cp .config/mise.global.toml "$mise_scope_dir/config/config.toml"
  MISE_CONFIG_DIR="$mise_scope_dir/config" \
    mise -C "$mise_scope_dir/work" bootstrap status --json >"$mise_scope_dir/status.json"

  python3 - "$mise_scope_dir/status.json" <<'PY'
import json
import sys
import tomllib
from pathlib import Path

host = {"darwin": "macos", "linux": "linux", "win32": "windows"}[sys.platform]

with Path(".config/mise.global.toml").open("rb") as fh:
    packages = tomllib.load(fh).get("bootstrap", {}).get("packages", {})

expected = set()
for name, spec in packages.items():
    os_value = spec.get("os") if isinstance(spec, dict) else None
    declared = (
        set()
        if os_value is None
        else ({os_value} if isinstance(os_value, str) else set(os_value))
    )
    if not declared or host in declared:
        expected.add(name)

status = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
actual = {
    f"{manager}:{entry['package']}"
    for manager, group in status.get("packages", {}).items()
    for entry in group.get("packages", [])
}

if actual != expected:
    raise SystemExit(
        f"on {host} expected {sorted(expected)} but mise resolved {sorted(actual)}"
    )
print(f"ok      mise resolved {len(expected)} bootstrap package(s) on {host}")
PY
fi

printf 'Checking macOS keyboard contract...\n'
python3 - <<'PY'
import json
import plistlib
from pathlib import Path

usage = 0x700000000
expected = {
    usage + 0x2D: usage + 0x38,  # physical - -> /
    usage + 0x1A: usage + 0x0F,  # W -> L
    usage + 0x08: usage + 0x18,  # E -> U
    usage + 0x15: usage + 0x36,  # R -> ,
    usage + 0x17: usage + 0x37,  # T -> .
    usage + 0x1C: usage + 0x09,  # Y -> F
    usage + 0x18: usage + 0x1A,  # U -> W
    usage + 0x0C: usage + 0x15,  # I -> R
    usage + 0x12: usage + 0x1C,  # O -> Y
    usage + 0x04: usage + 0x08,  # A -> E
    usage + 0x16: usage + 0x0C,  # S -> I
    usage + 0x07: usage + 0x04,  # D -> A
    usage + 0x09: usage + 0x12,  # F -> O
    usage + 0x0A: usage + 0x2D,  # G -> -
    usage + 0x0B: usage + 0x0E,  # H -> K
    usage + 0x0D: usage + 0x17,  # J -> T
    usage + 0x0E: usage + 0x11,  # K -> N
    usage + 0x0F: usage + 0x16,  # L -> S
    usage + 0x33: usage + 0x0B,  # ; -> H
    usage + 0x05: usage + 0x33,  # B -> ;
    usage + 0x11: usage + 0x0A,  # N -> G
    usage + 0x10: usage + 0x07,  # M -> D
    usage + 0x36: usage + 0x10,  # , -> M
    usage + 0x37: usage + 0x0D,  # . -> J
    usage + 0x38: usage + 0x05,  # / -> B
}

mapping_path = Path("platforms/macos/keyboard/onishi.json")
with mapping_path.open(encoding="utf-8") as fh:
    entries = json.load(fh)["UserKeyMapping"]

mapping = {
    entry["HIDKeyboardModifierMappingSrc"]: entry["HIDKeyboardModifierMappingDst"]
    for entry in entries
}

assert len(mapping) == len(entries), "duplicate source HID usage in Onishi mapping"
assert mapping == expected, (mapping, expected)
assert usage + 0x35 not in mapping, "backtick must not map to slash"

plist_path = Path("platforms/macos/keyboard/dev.rebuildup.pc-setup.onishiKeymap.plist")
with plist_path.open("rb") as fh:
    plist = plistlib.load(fh)

assert plist["Label"] == "dev.rebuildup.pc-setup.onishi-keymap"
assert plist["RunAtLoad"] is True
assert plist["UserName"] == "root"
assert plist["ProgramArguments"] == ["/usr/local/libexec/pc-setup/macos-keyboard/apply-onishi.sh"]
# The helper runs for the life of the job to repair drift, so launchd must not
# restart it after a successful exit.
assert plist["KeepAlive"] == {"SuccessfulExit": False}
assert plist["ThrottleInterval"] == 30
# The Karabiner DriverKit virtual keyboard restores the mapping on every Kanata
# restart, not only on boot, so the poll interval is the repair latency.
watch_interval = int(plist["EnvironmentVariables"]["ONISHI_WATCH_INTERVAL"])
assert 1 <= watch_interval <= 60, "ONISHI_WATCH_INTERVAL must stay responsive"

# An apply that is not verified per keyboard event service silently leaves the
# machine on the raw US ANSI layout after boot, so the verification path is part
# of the contract rather than an implementation detail.
#
# `hidutil property --set` appends a registry entry instead of replacing one, so an
# apply that does not clear first converts every keystroke once per historical run.
# A second conversion of Kanata's already converted output arrives through the
# Karabiner DriverKit virtual keyboard, so the mapping must stay off that service
# while remaining on the physical keyboards.
helper_path = Path("platforms/macos/keyboard/apply-onishi.sh")
helper = helper_path.read_text(encoding="utf-8")

for required in (
    "--matching",
    "HIDKeyboardModifierMappingSrc",
    "verify_state",
    "clear_virtual_keyboard",
    "virtual_keyboard_entries",
    "physical_keyboard_entries",
):
    assert required in helper, f"apply-onishi.sh lost required verification: {required}"

# A global `hidutil property --set` writes the mapping onto every keyboard event
# service that exists at that moment, including the Karabiner DriverKit virtual
# keyboard once it registers. Scoping the apply to the physical keyboard is what
# keeps a later Kanata restart from reintroducing a second conversion, so the
# apply must never be issued without a match.
assert "physical_keyboard_matches" in helper, (
    "apply-onishi.sh must scope the apply to the physical keyboard"
)
apply_line = next(
    line for line in helper.splitlines() if '--set "$mapping_body"' in line
)
assert "--matching" in apply_line, (
    "the UserKeyMapping apply must be scoped with --matching"
)

# macOS ships bash 3.2, whose glob expansion turns a quoted `[{"` into `[[{`. The
# resulting match resolves to nothing and the helper reports an empty mapping, which
# `bash -n` cannot detect. A bracketed array literal in a match would be silently
# wrong for that reason.
match_block = helper.split("physical_keyboard_matches=(")[1].split("\n)")[0]
assert '[{"' not in match_block, (
    "physical keyboard matches must not use a bracketed array literal: bash 3.2 "
    "mangles `[{\"` into `[[{` and the match then resolves to nothing"
)

# A registry write is not visible to a following read, so verifying in the same
# breath as the set reads an empty mapping and re-applies on every attempt. That
# accumulation is what produced the historical duplicate mapping entries.
assert "physical_keyboard_entries" in helper
set_index = helper.index('--set "$mapping_body"')
verify_index = helper.index('-eq "$expected_entries"', set_index)
assert "/bin/sleep" in helper[set_index:verify_index], (
    "apply-onishi.sh must wait for the registry write to become visible"
)

# Re-applying on every attempt is what accumulates mapping entries, so the apply
# must be conditional on the physical keyboard not already carrying the mapping.
assert (
    'if [[ "$(physical_keyboard_entries)" -ne "$expected_entries" ]]' in helper
), "apply-onishi.sh must skip the apply when the mapping is already present"

# The virtual keyboard restores the mapping on every Kanata restart, so the helper
# has to keep checking for drift instead of exiting once the layout converges.
assert "while true" in helper, (
    "apply-onishi.sh must keep checking for drift after convergence"
)
assert "drift detected" in helper, (
    "apply-onishi.sh must report and repair drift"
)
assert "exit 0" not in helper.split("while true")[1], (
    "apply-onishi.sh must not exit after convergence; it has to survive Kanata "
    "restarts"
)

# A hidutil query against the Karabiner DriverKit virtual keyboard blocks until the
# DriverKit extension activates, which happens long after loginwindow starts
# accepting input. Convergence therefore has to establish the physical keyboard
# mapping without consulting the virtual keyboard, otherwise the login screen stays
# on raw US ANSI.
converge_body = helper.split("converge() {")[1].split("\n}")[0]
assert "clear_virtual_keyboard" not in converge_body, (
    "converge must not wait on the Kanata virtual keyboard; the login screen "
    "depends on the physical keyboard mapping being applied first"
)
assert "physical_keyboard_entries" in converge_body
assert "return 0" in converge_body

assert "ONISHI_VIRTUAL_KEYBOARD_MATCH" in helper, (
    "apply-onishi.sh must define the Kanata virtual keyboard match"
)
assert '{"UserKeyMapping":[]}' in helper, (
    "apply-onishi.sh must clear the Kanata virtual keyboard mapping"
)
PY

grep -Fq 'bash scripts/apply-platform.sh' mise.toml

printf 'Checking the devices sync failure classification...\n'
# The devices CLI distinguishes a temporarily unreachable machine (exit 75) from
# a permanent anomaly (exit 1). The converge records the first as pending, so
# the next tick retries it, and the second as an error (rebuildup/pc-setup#296).
grep -Fq 'rc" == 75' scripts/converge.sh
grep -Fq "record devices-sync pending" scripts/converge.sh
grep -Fq "record devices-sync error" scripts/converge.sh
grep -Fq 'code -eq 75' platforms/windows-11/converge.ps1
grep -Fq "Add-Step 'devices-sync' 'pending'" platforms/windows-11/converge.ps1
grep -Fq "Add-Step 'devices-sync' 'error'" platforms/windows-11/converge.ps1
# Transitional fallback: devices CLI builds older than the exit-code contract
# still report transient unreachability with this string (rebuildup/dotfiles#263).
grep -Fq "unavailable or rejected" scripts/converge.sh
grep -Fq "unavailable or rejected" platforms/windows-11/converge.ps1

printf 'Checking the guard adoption ordering contract...\n'
# guard adoption runs after mise apply and dotfiles link on both converge
# implementations, and records an explicit skip while the binary or the
# dotfiles-side sync is not provisioned (rebuildup/pc-setup#421).
grep -Fq 'adopt_guard' scripts/converge.sh
grep -Fq 'record guard-adopt skipped' scripts/converge.sh
grep -Fq 'record guard-adopt error' scripts/converge.sh
grep -Fq 'Invoke-GuardAdopt' platforms/windows-11/converge.ps1
grep -Fq "Add-Step 'guard-adopt' 'skipped'" platforms/windows-11/converge.ps1
grep -Fq "Add-Step 'guard-adopt' 'error'" platforms/windows-11/converge.ps1

printf 'Running the guard-adopt converge contract tests...\n'
# String presence cannot prove ordering or result propagation; the stub-based
# contract tests execute the real converge steps (rebuildup/pc-setup#421).
bash scripts/testGuardAdopt.sh
if command -v pwsh >/dev/null 2>&1; then
  pwsh -NoProfile -File platforms/windows-11/tests/testGuardAdopt.ps1
  pwsh -NoProfile -NonInteractive -File platforms/windows-11/tests/testHoxayLifecycle.ps1
else
  printf 'pwsh not found; windows converge contract test skipped locally\n'
fi

printf 'Running the hoxay plugin-set converge contract tests...\n'
# The pinned hoxay-plugins set converges as its own step on both converge
# implementations, independent of the hoxay GUI lifecycle
# (rebuildup/pc-setup#511). POSIX runs pluginSet.sh --all across the local
# herdr and every enabled SSH machine; Windows runs the local-only
# pluginSet.ps1. Unreachable or prerequisite-missing machines record
# pending (retried next tick), real failures record error — never silent
# skips. Classification keys on pluginSet.sh's exit code (0 ok, 4
# warnings-only, anything else error), never on output strings.
grep -Fq 'converge_hoxay_plugins' scripts/converge.sh
grep -Fq 'hoxay/runtime/pluginSet.sh' scripts/converge.sh
grep -Fq 'script" --all' scripts/converge.sh
grep -Fq 'record hoxay-plugin-set ok' scripts/converge.sh
grep -Fq 'record hoxay-plugin-set pending' scripts/converge.sh
grep -Fq 'record hoxay-plugin-set error' scripts/converge.sh
grep -Fq 'record hoxay-plugin-set skipped' scripts/converge.sh
if grep -Fq "grep -q 'ERROR'" scripts/converge.sh; then
  printf 'converge.sh must classify hoxay-plugin-set by exit code, not the ERROR string\n' >&2
  exit 1
fi
grep -Fq 'plugin_warned' hoxay/runtime/pluginSet.sh
grep -Fq 'exit 4' hoxay/runtime/pluginSet.sh
grep -Fq 'Invoke-HoxayPluginSet' platforms/windows-11/converge.ps1
grep -Fq "Add-Step 'hoxay-plugin-set'" platforms/windows-11/converge.ps1
grep -Fq 'pluginSet.ps1' platforms/windows-11/converge.ps1
bash hoxay/testPluginSetConverge.sh

printf 'Checking the isolated managed-install contract...\n'
# Isolated installs (explicit HOXAY_STATE_DIR/HOXAY_APPS_DIR overrides) must
# not mutate global Launch Services records, the shared plugin fleet, or
# relaunch outside the isolation env (rebuildup/pc-setup#568).
bash hoxay/testIsolatedInstall.sh

printf 'Checking the unattended Infisical machine identity contract...\n'
# devices sync must be able to run without an interactive user session: both
# converge implementations load an optional machine-local env file that may
# carry INFISICAL_UNIVERSAL_AUTH_CLIENT_ID / _SECRET, and never log its values
# (rebuildup/pc-setup#343).
grep -Fq 'machine-identity.env' scripts/converge.sh
grep -Fq 'PC_SETUP_SECRETS_ENV_FILE' scripts/converge.sh
# Plain KEY=value lines stay shell-local after `source`; the converge must
# export them or bun never sees the credentials (rebuildup/pc-setup#358).
grep -Fq 'export INFISICAL_UNIVERSAL_AUTH_CLIENT_ID' scripts/converge.sh
grep -Fq 'INFISICAL_UNIVERSAL_AUTH_CLIENT_ID' platforms/windows-11/converge.ps1
grep -Fq 'INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET' platforms/windows-11/converge.ps1
grep -Fq 'machine-identity.env' README.md

printf 'Checking macOS Kanata service contract...\n'
python3 - <<'PY'
import plistlib
from pathlib import Path

driver_path = Path("platforms/macos/kanata/karabinerVirtualHidDeviceDaemon.plist")
with driver_path.open("rb") as fh:
    driver = plistlib.load(fh)
assert driver["Label"] == "org.pqrs.Karabiner-VirtualHIDDevice-Daemon"
assert driver["UserName"] == "root"
assert driver["RunAtLoad"] is True
assert driver["KeepAlive"] is True

kanata_path = Path("platforms/macos/kanata/dev.rebuildup.pc-setup.plist.in")
with kanata_path.open("rb") as fh:
    kanata = plistlib.load(fh)
assert kanata["Label"] == "dev.rebuildup.pc-setup.kanata"
assert kanata["UserName"] == "root"
assert kanata["RunAtLoad"] is True
assert kanata["ProgramArguments"][0] == "__KANATA_BIN__"
assert kanata["ProgramArguments"][2] == "__KANATA_CONFIG__"
PY

grep -Fq 'kanata_version="1.12.0"' platforms/macos/kanata/install.sh
grep -Fq 'driver_version="6.2.0"' platforms/macos/kanata/install.sh
grep -Fq 'config_ref="0c02df504029d84bdaa145a70b2ac9719f5e9956"' platforms/macos/kanata/install.sh
grep -Fq '"brew:kanata" = { os = "macos" }' mise.toml
grep -Fq 'platforms/macos/kanata/install.sh' scripts/apply-platform.sh

printf 'Checking the Cua Driver contract...\n'
# Cua Driver is managed by a pinned wrapper around the official installer
# (pc-setup#480): the pin lives in the install script, agent wiring and TCC
# grants stay out of bootstrap, and verify checks the resolved version plus
# reports permission state without requiring it.
grep -Fq 'cua_driver_version="0.73.7"' platforms/macos/install-cuadriver.sh
grep -Fq 'CUA_DRIVER_NO_CONNECT=1' platforms/macos/install-cuadriver.sh
grep -Fq 'CUA_DRIVER_NO_MODIFY_PATH=1' platforms/macos/install-cuadriver.sh
grep -Fq 'platforms/macos/install-cuadriver.sh' scripts/apply-platform.sh
grep -Fq 'local/bin/cua-driver' platforms/macos/verify.sh

grep -Fq 'platforms/macos/install-cuavisor.sh' scripts/apply-platform.sh
grep -Fq '"route": "cua-driver-observe"' platforms/macos/cuavisor.py
grep -Fq 'OBSERVE_CALL_TOOLS' platforms/macos/cuavisor.py
grep -Fq 'killpg' platforms/macos/cuavisor.py
grep -Fq '"--direct"' platforms/macos/cuavisor.py
grep -Fq 'cua-driver-owned-mcp' platforms/macos/cuavisor.py
grep -Fq 'local/bin/cuavisor' platforms/macos/verify.sh
grep -Fq 'cuavisor-qualify.sh' platforms/macos/guide.md
grep -Fq 'setActivationPolicy' platforms/macos/cuavisor-qualify.sh
grep -Fq 'cuavisor-fixture' platforms/macos/cuavisor-qualify.sh
grep -Fq 'ACTION_CALL_TOOLS' platforms/macos/cuavisor.py
grep -Fq 'CUAVISOR_ACTION_PID' platforms/macos/cuavisor.py
grep -Fq 'validate_run_steps' platforms/macos/cuavisor.py
grep -Fq 'run_steps' platforms/macos/cuavisor-qualify.sh
grep -Fq 'set_value' platforms/macos/cuavisor.py
grep -Fq 'CUAVISOR_TARGETS' platforms/macos/cuavisor.py
grep -Fq 'targets.json' platforms/macos/cuavisor.py
grep -Fq 'CUAVISOR_ACTION_TARGET' platforms/macos/guide.md
grep -Fq 'fixture-config' platforms/macos/cuavisor-qualify.sh
grep -Fq 'set_value' platforms/macos/cuavisor-qualify.sh
python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' platforms/macos/cuavisor.py

printf 'Checking macOS hoxay install flavor resolution...\n'
python3 - <<'PYTEST'
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

with TemporaryDirectory() as tmp:
    state = Path(tmp) / "state"
    apps = Path(tmp) / "apps"
    env = {key: value for key, value in os.environ.items() if key != "HOXAY_FLAVOR"}
    env.update(HOXAY_STATE_DIR=str(state), HOXAY_APPS_DIR=str(apps))
    # A nonempty invalid ref stops at validation, before a checkout or build.
    def check(args, expected, **overrides):
        result = subprocess.run(
            ["bash", "hoxay/lifecycle/install.sh", *args, "invalid-ref"],
            env={**env, **overrides}, capture_output=True, text=True, timeout=10,
        )
        assert result.returncode == 1 and expected in result.stderr, result
        assert not (state / "current").exists() and not any(apps.iterdir())

    invalid_ref = "ref must be a v* tag or a full 40-char SHA"
    check(["--flavor", "cpui"], invalid_ref)
    check([], invalid_ref)
    (state / "flavor").write_text("invalid-saved-flavor\n")
    check([], "unknown flavor: invalid-saved-flavor")
    check(["--flavor", "cpui"], invalid_ref)
    check([], invalid_ref, HOXAY_FLAVOR="cpui")
PYTEST

printf 'Checking the hoxay launch-candidate sweep contract...\n'
# The hourly converge sweep re-asserts the #479 single-candidate contract
# between lifecycle runs: it must run before verify, stay Darwin-only, map
# the script exit codes onto step statuses, and never delete dev build files.
grep -Fq 'hoxay_launch_sweep' scripts/converge.sh
grep -Fq 'hoxay/lifecycle/sweep.sh' scripts/converge.sh
grep -Fq 'register_active_app' hoxay/lifecycle/sweep.sh
grep -Fq 'is_managed_bundle_id' hoxay/lifecycle/sweep.sh
if grep -Eq 'rm |unlink|delete' hoxay/lifecycle/sweep.sh; then
  printf 'sweep.sh must reconcile registrations, not delete files\n' >&2
  exit 1
fi


printf 'Checking continuous update train invariants...\n'
grep -Fq 'lock --global --bump' .github/workflows/update-train.yml
grep -Fq 'mise.global.lock' .github/workflows/update-train.yml
grep -Fq 'git diff --quiet -- .config/mise.global.toml' .github/workflows/update-train.yml
grep -Fq 'headRefOid,baseRefOid' .github/workflows/update-train.yml

# `mise lock` writes native dependency sidecars under .mise/locks/, and mise
# requires them beside the lockfile: `mise install --locked` refuses a lock whose
# sidecar is missing. Ignoring that directory would leave every lock-carrying
# checkout unable to install while the train happily published a lock nobody can
# consume, so the directory has to stay tracked.
if git check-ignore -q .mise/; then
  printf '.mise/ must stay tracked; mise install --locked needs its dependency sidecars\n' >&2
  exit 1
fi

# The train therefore accepts and publishes both pieces of generated state, and
# nothing else.
grep -Fq '.config/mise.global.lock | .mise | .mise/ | .mise/*' .github/workflows/update-train.yml
grep -Fq 'git add -- .config/mise.global.lock .mise' .github/workflows/update-train.yml

grep -Fq 'workflow_dispatch:' .github/workflows/ci.yml
grep -Fq 'PC_SETUP_MISE_SOURCE_LOCK_FILE' scripts/toolchain/applyGlobalMise.sh
grep -Fq -- '--locked' scripts/toolchain/applyGlobalMise.sh
grep -Fq 'PC_SETUP_MISE_SOURCE_LOCK_FILE' scripts/toolchain/applyGlobalMise.ps1
grep -Fq -- "'--locked'" scripts/toolchain/applyGlobalMise.ps1

# The train's failure point is npm dependency resolution, which `--dry-run`
# skips. CI has to resolve for real or it stays green while the train is red
# (issue #175), so the dry-run-only invocation must not come back.
if grep -Fq 'lock --global --bump --dry-run' .github/workflows/ci.yml; then
  printf 'CI must resolve the npm dependency graph for real, not with --dry-run\n' >&2
  exit 1
fi

# A hand-edited or stale lock can carry policy options the declared config no
# longer sets, and that stale lock is what a fresh machine installs from.
python3 scripts/toolchain/checkMisePolicySync.py .

printf 'Checking GitHub credential_command portability contract...\n'
python3 - <<'PY'
import tomllib
from pathlib import Path

# mise runs credential_command through its default inline shell -- `sh -o
# errexit -c` on Unix, `cmd /c` on Windows -- and substitutes nothing itself.
# A `$VAR` form therefore resolves on Unix only, and a `%VAR%` form resolves on
# Windows only, so the shared machine-wide file carries the Unix form and
# scripts/toolchain/windowsMiseConfig.ps1 rewrites it for the rendered Windows copy.
# Baking either spelling into the shared file breaks the other platform.
with Path(".config/mise.global.toml").open("rb") as fh:
    config = tomllib.load(fh)

command = config.get("settings", {}).get("github", {}).get("credential_command")
if command is None:
    raise SystemExit("mise.global.toml must declare settings.github.credential_command")

if "%MISE_CREDENTIAL_HOST%" in command:
    raise SystemExit(
        "mise.global.toml must not use the cmd.exe %MISE_CREDENTIAL_HOST% form: "
        "cmd.exe cannot be assumed on the Unix machines that also read this file"
    )

if "$MISE_CREDENTIAL_HOST" not in command:
    raise SystemExit(
        "credential_command must read the host from $MISE_CREDENTIAL_HOST; mise "
        f"sets it for the command and the shell expands it: {command!r}"
    )
print("ok      mise.global.toml carries the portable $MISE_CREDENTIAL_HOST form")
PY

grep -Fq '%MISE_CREDENTIAL_HOST%' scripts/toolchain/windowsMiseConfig.ps1
grep -Fq 'windowsMiseConfig.ps1' scripts/toolchain/applyGlobalMise.ps1

# The rewrite is the only thing standing between the shared Unix spelling and a
# Windows machine, so it has to be exercised rather than merely grepped for.
if command -v pwsh >/dev/null 2>&1; then
  printf 'Running Windows mise config renderer checks...\n'
  pwsh -NoProfile -NonInteractive -File scripts/toolchain/testWindowsMiseConfig.ps1
  printf 'Running machine-global mise config target checks...\n'
  pwsh -NoProfile -NonInteractive -File scripts/toolchain/testMiseConfigTarget.ps1
fi

# Both CI steps that run apply-global-mise.sh under a strict fake mise have to
# pin the lock source. A checkout carrying mise.global.lock would otherwise
# switch them to `install --locked`, which the fake mise rejects, so every train
# PR would fail CI for containing the very file it exists to publish.
locked_source_exports="$(grep -cF 'export PC_SETUP_MISE_SOURCE_LOCK_FILE' .github/workflows/ci.yml || printf '')"
if [[ "$locked_source_exports" -lt 2 ]]; then
  printf 'both apply-global-mise CI steps must pin PC_SETUP_MISE_SOURCE_LOCK_FILE\n' >&2
  exit 1
fi

printf 'Checking converge contracts...\n'
python3 - <<'PY'
import re
from pathlib import Path

# Source-level contracts for scripts/converge.sh (ADR-0016). Comment lines are
# ignored so documentation that names `mise upgrade` cannot trip the adoption check.
source = Path("scripts/converge.sh").read_text(encoding="utf-8")
code = "\n".join(line for line in source.splitlines() if not line.lstrip().startswith("#"))

def require(needle, why):
    if needle not in code:
        raise SystemExit(f"converge.sh is missing {needle!r}: {why}")

# Exit codes: 0 converged, 1 a step failed, 3 skipped or pending, 75 lock held.
require("return 75", "lock held by another run must exit 75")
if not re.search(r"exit_code_from_steps\(\) \{.*?return 1.*?return 3.*?\n\}", code, re.S):
    raise SystemExit("exit_code_from_steps must map error/fail to 1 and skipped/pending to 3")
require('exit "$rc"', "main must exit with the mapped code")

# Lock lifecycle: atomic mkdir, released on every exit through the EXIT trap.
for needle in ("acquire_lock() {", "release_lock() {", "trap finish_run EXIT", "trap - EXIT",
               'mkdir "$lock_dir"', 'rm -rf "$lock_dir"'):
    require(needle, "lock lifecycle")

# Re-exec handoff: the deployed copy continues the same run with these variables.
for needle in ("PC_SETUP_CONVERGE_REEXEC=1", "PC_SETUP_CONVERGE_DEPLOY_OK=1",
               'PC_SETUP_CONVERGE_LOG="$log_file"', 'exec bash "$deployed"',
               'PC_SETUP_CONVERGE_REEXEC:-0}" == 1'):
    require(needle, "re-exec handoff")

# Adoption ownership: converge only consumes committed state. It must never run
# mise upgrade/lock or resolve latest; those belong to the update train (ADR-0010).
forbidden = re.compile(r"\bmise(\s+-C\s+\S+)?\s+(upgrade|lock)\b|--latest|@latest\b")
match = forbidden.search(code)
if match:
    raise SystemExit(f"converge.sh must not adopt new versions: found {match.group(0)!r}")
require("MISE_LOCKED=1", "apply must consume the committed lock only")
print("ok      converge exit codes, lock lifecycle, re-exec handoff, consume-only adoption")

# Template contract: each template carries its managed-by marker, and the
# placeholders it contains are exactly the keys its installer substitutes.
placeholder = re.compile(r"__[A-Z_]+__")
key_in_line = re.compile(r'"(__[A-Z_]+__)(?:"\s*:|=)')
root = Path(".")

def read(path):
    return (root / path).read_text(encoding="utf-8")

plist = "platforms/macos/dev.rebuildup.pc-setup.converge.plist.in"
mac_installer = "platforms/macos/install-converge.sh"
wsl_dir = "platforms/ubuntu-wsl"
wsl_installer = f"{wsl_dir}/systemd/installConverge.sh"

checks = [
    (plist, mac_installer, None),
    (f"{wsl_dir}/systemd/converge.service.in", wsl_installer, "converge.service.in"),
    (f"{wsl_dir}/systemd/converge.timer.in", wsl_installer, "converge.timer.in"),
]

for template, installer, render_name in checks:
    text = read(template)
    installer_text = read(installer)
    marker = f"managed-by: rebuildup/pc-setup {installer}"
    if marker not in text:
        raise SystemExit(f"{template} must carry the marker line: {marker}")
    if render_name is None:
        keys = set(key_in_line.findall(installer_text))
    else:
        # The WSL installer renders each template on its own line, so the keys
        # are read from the render call for that template only.
        render_lines = [ln for ln in installer_text.splitlines()
                        if f"$template_dir/{render_name}" in ln and "render " in ln]
        if len(render_lines) != 1:
            raise SystemExit(f"{installer} must have exactly one render call for {render_name}")
        keys = set(key_in_line.findall(render_lines[0]))
    found = set(placeholder.findall(text))
    if found != keys:
        raise SystemExit(
            f"{template} placeholders {sorted(found)} do not match installer keys {sorted(keys)}"
        )
    print(f"ok      {template} marker and placeholders match {installer}")
PY

printf 'Checking the Windows PowerShell module path rules...\n'
if command -v pwsh >/dev/null 2>&1; then
  # Windows PowerShell 5.1 inherits PowerShell 7's PSModulePath when it is
  # started from a PowerShell 7 session and then loses its own cmdlets
  # (Get-FileHash, Import-PowerShellDataFile). The converge and verification
  # entry points restore the machine's module path (rebuildup/pc-setup#287).
  pwsh -NoProfile -NonInteractive -File scripts/testPsModulePath.ps1
fi

printf 'Checking the bare-wsl default environment contract...\n'
# A bare `wsl` launch must land on the development distro as the development
# user: the Windows converge pins the default distro (wsl-default step) and
# the in-distro bootstrap writes [user] default= into /etc/wsl.conf via
# platforms/ubuntu-wsl/configureDistribution.sh (rebuildup/pc-setup#400).
grep -Fq 'configureDistribution.sh' bootstrap.sh
grep -Fq 'wsl-default' platforms/windows-11/converge.ps1
grep -Fq 'Invoke-WslDefault' platforms/windows-11/converge.ps1
grep -Fq -- '--set-default' platforms/windows-11/converge.ps1
grep -Fq 'PC_SETUP_WSL_DEFAULT_DISTRO' platforms/windows-11/converge.ps1
grep -Fq '[user]' platforms/ubuntu-wsl/configureDistribution.sh

printf 'Checking executable bits...\n'
for script in "${shell_scripts[@]}"; do
  if [[ ! -x "$script" ]]; then
    printf 'Script is not executable: %s\n' "$script" >&2
    exit 1
  fi
done

printf 'Checking parent-shell activation UX...\n'
grep -Fq 'cannot modify the parent shell PATH' bootstrap.sh
grep -Fq 'source ~/.bashrc' bootstrap.sh
grep -Fq 'bootstrap.sh | bash && source ~/.bashrc' platforms/ubuntu-wsl/guide.md

printf 'Checking the Windows dotfiles sync rules...\n'
if command -v pwsh >/dev/null 2>&1; then
  # scripts/checkout/syncDotfiles.ps1 is the Windows counterpart of
  # scripts/checkout/syncDotfiles.sh. A linked git worktree, a dirty or
  # non-git path, and a checkout on an unexpected ref are all refused; a
  # checkout on the contract ref fast-forwards (rebuildup/pc-setup#537).
  # The script takes a Win32 file lock that only exists on Windows, so the
  # behavioural test is Windows-only; windows-latest CI runs it directly.
  case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN* | Windows_NT)
      pwsh -NoProfile -NonInteractive -File scripts/checkout/testSyncDotfiles.ps1
      ;;
    *)
      printf 'non-Windows host; Windows dotfiles sync contract test skipped locally\n'
      ;;
  esac
fi

printf 'Running the dotfiles sync contract tests...\n'
# The POSIX counterpart gets the same behavioural coverage, including the
# shared checkout update lock that serializes merge --ff-only against
# dotfiles' snippet-sync manifest transactions (rebuildup/pc-setup#545).
bash scripts/checkout/testSyncDotfiles.sh

printf 'All repository checks passed.\n'
