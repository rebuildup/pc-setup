#!/usr/bin/env bash
# Behavioural check for platforms/ubuntu-wsl/rex/install.sh.
#
# The rules that matter (rebuildup/pc-setup#460):
# - A login/SSH/agent context can lack XDG_RUNTIME_DIR even though the systemd
#   user manager runs. When the user bus socket exists the script exports a
#   working XDG_RUNTIME_DIR so the installer's internal `rex server install`
#   and the explicit step can use the user units.
# - The official installer exits non-zero when its internal `rex server
#   install` fails. The script must tell a service-scope failure (binary
#   placed and runnable -> warn, keep the documented fallback or repair the
#   environment) apart from a real install failure (no working binary -> exit
#   1), and must never blanket-ignore a non-zero installer status.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
install_script="$repo_root/platforms/ubuntu-wsl/rex/install.sh"

root="$(mktemp -d)"
trap 'rm -rf "$root" || printf "warn: could not remove fixture dir %s\n" "$root" >&2' EXIT

fake_bin="$root/bin"
fake_home="$root/home"
mkdir -p "$fake_bin" "$fake_home"

os_release="$root/os-release"
cat > "$os_release" <<'EOF'
PRETTY_NAME="Ubuntu 24.04"
ID=ubuntu
EOF

# rex payload the fake installer places. `version` prints a version line and
# every invocation is appended to FAKE_REX_LOG so tests can prove whether the
# script reached `rex server install`.
payload="$root/rex-stub"
cat > "$payload" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_REX_LOG:-/dev/null}"
if [[ "${1:-}" == "version" ]]; then
  printf 'rex 0.0.0-test\n'
fi
exit 0
SH
chmod +x "$payload"

# Payload whose `version` produces nothing: installed but not runnable.
broken_payload="$root/rex-broken"
cat > "$broken_payload" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$broken_payload"

# Payload whose `server install` fails while `version` still works.
fail_server_payload="$root/rex-fail-server"
cat > "$fail_server_payload" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_REX_LOG:-/dev/null}"
if [[ "${1:-}" == "version" ]]; then
  printf 'rex 0.0.0-test\n'
  exit 0
fi
if [[ "${1:-}" == "server" ]]; then
  exit 1
fi
exit 0
SH
chmod +x "$fail_server_payload"

# The official installer stand-in. FAKE_INSTALL_PLACEMENT selects the payload
# (empty places nothing); FAKE_INSTALL_EXIT selects its exit status, which is
# how the real installer's internal `rex server install` failure is modelled.
fake_installer="$root/fake-installer.sh"
# Runs under `sh -s` (dash on CI), so it must stay POSIX.
cat > "$fake_installer" <<'SH'
#!/bin/sh
set -eu
if [ -n "${FAKE_INSTALL_PLACEMENT:-}" ]; then
  mkdir -p "$HOME/.local/bin"
  cp "$FAKE_INSTALL_PLACEMENT" "$HOME/.local/bin/rex"
  chmod 755 "$HOME/.local/bin/rex"
fi
exit "${FAKE_INSTALL_EXIT:-0}"
SH

# `curl` emits the fake installer; install.sh pipes it into `sh -s`.
cat > "$fake_bin/curl" <<'SH'
#!/usr/bin/env bash
cat "$FAKE_INSTALLER_SCRIPT"
SH

# systemctl stub modelling the user-manager reachability matrix:
#   ambient — `systemctl --user` works with the ambient environment
#   xdg     — works only once XDG_RUNTIME_DIR points at FAKE_XDG_DIR
#   none    — always fails (user manager absent or bus unreachable)
cat > "$fake_bin/systemctl" <<'SH'
#!/usr/bin/env bash
case "${FAKE_SYSTEMCTL_MODE:-none}" in
  ambient)
    exit 0
    ;;
  xdg)
    if [[ -n "${FAKE_XDG_DIR:-}" && "${XDG_RUNTIME_DIR:-}" == "${FAKE_XDG_DIR}" ]]; then
      exit 0
    fi
    exit 1
    ;;
  *)
    exit 1
    ;;
esac
SH
chmod +x "$fake_bin/curl" "$fake_bin/systemctl"

# A real unix socket standing in for /run/user/<uid>/bus. The script tests
# `-S`, which a regular file cannot satisfy.
xdg_dir="$root/xdg-runtime"
mkdir -p "$xdg_dir"
python3 - "$xdg_dir/bus" <<'PY' &
import socket
import sys
import time

sock = socket.socket(socket.AF_UNIX)
sock.bind(sys.argv[1])
sock.listen(1)
time.sleep(600)
PY
bus_pid=$!
disown "$bus_pid" 2>/dev/null \
  || printf 'note: bus pid %s is not a shell job; already detached\n' "$bus_pid" >&2
# The bind is asynchronous; wait for the socket file before any scenario runs.
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
  [[ -S "$xdg_dir/bus" ]] && break
  sleep 0.1
done
if [[ ! -S "$xdg_dir/bus" ]]; then
  printf 'the bus socket fixture was not created\n' >&2
  exit 1
fi
trap 'kill "$bus_pid" 2>/dev/null || printf "warn: could not kill bus pid %s\n" "$bus_pid" >&2; rm -rf "$root" || printf "warn: could not remove fixture dir %s\n" "$root" >&2' EXIT

rex_log="$root/rex.log"

run_install() {
  # $1 payload path ("" places nothing), $2 installer exit status,
  # $3 systemctl mode (ambient|xdg|none), $4 XDG candidate dir ("" = host default)
  # Empty $4 leaves PC_SETUP_XDG_RUNTIME_DIR empty, which the script's
  # ${VAR:-default} treats as unset (bash 3.2 has no safe empty-array expand).
  env -i \
    PATH="$fake_bin:/usr/bin:/bin" \
    HOME="$fake_home" \
    PC_SETUP_OS_RELEASE_FILE="$os_release" \
    FAKE_INSTALLER_SCRIPT="$fake_installer" \
    FAKE_INSTALL_PLACEMENT="$1" \
    FAKE_INSTALL_EXIT="$2" \
    FAKE_SYSTEMCTL_MODE="$3" \
    FAKE_XDG_DIR="${4:-}" \
    PC_SETUP_XDG_RUNTIME_DIR="${4:-}" \
    FAKE_REX_LOG="$rex_log" \
    bash "$install_script"
}

expect_log() {
  # $1 description, $2 expected substring, $3 file
  if ! grep -Fq "$2" "$3"; then
    printf '%s: expected %q in:\n' "$1" "$2" >&2
    cat "$3" >&2
    exit 1
  fi
}

# --- installer succeeds and the user bus works ambiently: full systemd path ---
: > "$rex_log"
run_install "$payload" 0 ambient > "$root/out1.log" 2>&1 || {
  cat "$root/out1.log" >&2
  printf 'a clean install with a user bus must succeed\n' >&2
  exit 1
}
expect_log 'the script reports the installed rex' 'ok      rex ->' "$root/out1.log"
expect_log 'rex server install ran under systemd' 'server install' "$rex_log"
printf 'ok      clean install enables the systemd user units\n'

# --- env vars missing but the user manager runs: repair and persist ---
# Hoody's shape when the bus exists: ambient `systemctl --user` fails, the
# bus socket is present, and pointing XDG_RUNTIME_DIR at it restores the
# user units — so the explicit `rex server install` still runs.
rm -f "$fake_home/.local/bin/rex"
: > "$rex_log"
run_install "$payload" 0 xdg "$xdg_dir" > "$root/out2.log" 2>&1 || {
  cat "$root/out2.log" >&2
  printf 'a missing XDG_RUNTIME_DIR with a reachable bus must not abort\n' >&2
  exit 1
}
expect_log 'the XDG repair is reported' 'exported XDG_RUNTIME_DIR' "$root/out2.log"
expect_log 'rex server install ran after the repair' 'server install' "$rex_log"
printf 'ok      a missing XDG_RUNTIME_DIR is repaired when the bus is reachable\n'

# --- same repair, but the installer itself reported failure ---
# The installer's internal `rex server install` failed before our repair
# could matter upstream; the outcome check keeps the run alive and the
# explicit step still establishes the user units.
rm -f "$fake_home/.local/bin/rex"
: > "$rex_log"
run_install "$payload" 1 xdg "$xdg_dir" > "$root/out3.log" 2>&1 || {
  cat "$root/out3.log" >&2
  printf 'a service-scope installer failure must not abort the script\n' >&2
  exit 1
}
expect_log 'the installer failure is surfaced' 'exited non-zero but placed a working rex binary' "$root/out3.log"
expect_log 'rex server install ran after the repair' 'server install' "$rex_log"
printf 'ok      installer failure + bus repair still reaches rex server install\n'

# --- installer fails after placing a working binary, no user bus ---
# The user manager is genuinely absent: warn and keep the documented
# `rex server start` fallback instead of aborting bootstrap.
rm -f "$fake_home/.local/bin/rex"
: > "$rex_log"
run_install "$payload" 1 none > "$root/out4.log" 2>&1 || {
  cat "$root/out4.log" >&2
  printf 'a post-placement installer failure must not abort the script\n' >&2
  exit 1
}
expect_log 'the installer failure is surfaced' 'exited non-zero but placed a working rex binary' "$root/out4.log"
expect_log 'the missing user bus is surfaced' 'no reachable systemd user session' "$root/out4.log"
if grep -Fq 'server install' "$rex_log"; then
  printf 'rex server install must not run without a user bus\n' >&2
  exit 1
fi
printf 'ok      a service-scope installer failure warns and falls back\n'

# --- xdg mode but no bus socket: repair must not fire, fallback stays ---
rm -f "$fake_home/.local/bin/rex"
run_install "$payload" 0 xdg "$root/no-such-dir" > "$root/out5.log" 2>&1 || {
  cat "$root/out5.log" >&2
  printf 'a bus-less host must still complete the install\n' >&2
  exit 1
}
if grep -Fq 'exported XDG_RUNTIME_DIR' "$root/out5.log"; then
  printf 'XDG_RUNTIME_DIR must not be exported without a bus socket\n' >&2
  exit 1
fi
expect_log 'the fallback is reported' 'no reachable systemd user session' "$root/out5.log"
printf 'ok      no bus socket means no repair and the manual fallback\n'

# --- installer fails and places nothing: a real install failure ---
rm -f "$fake_home/.local/bin/rex"
if run_install '' 1 none > "$root/out6.log" 2>&1; then
  printf 'an installer failure without a binary must exit non-zero\n' >&2
  exit 1
fi
expect_log 'the failure is reported' 'failed and no working rex binary was found' "$root/out6.log"
printf 'ok      a download/place failure is a hard error\n'

# --- installer succeeds but places nothing: also a hard error ---
if run_install '' 0 none > "$root/out7.log" 2>&1; then
  printf 'an installer that places no binary must exit non-zero\n' >&2
  exit 1
fi
expect_log 'the failure is reported' 'finished and no working rex binary was found' "$root/out7.log"
printf 'ok      a silent no-op install is a hard error\n'

# --- installer succeeds but the payload does not run: a hard error ---
if run_install "$broken_payload" 0 none > "$root/out8.log" 2>&1; then
  printf 'a rex binary that does not run must exit non-zero\n' >&2
  exit 1
fi
expect_log 'the failure is reported' 'does not run' "$root/out8.log"
printf 'ok      a broken rex binary is a hard error\n'

# --- user bus present but `rex server install` itself fails: warn only ---
: > "$rex_log"
run_install "$fail_server_payload" 0 ambient > "$root/out9.log" 2>&1 || {
  cat "$root/out9.log" >&2
  printf 'a failing rex server install must not abort the script\n' >&2
  exit 1
}
expect_log 'the server install failure is surfaced' 'rex server install failed' "$root/out9.log"
printf 'ok      a failing rex server install warns and continues\n'

# --- unsupported distribution: skipped before any install attempt ---
cat > "$root/os-release-fedora" <<'EOF'
ID=fedora
EOF
if env -i \
  PATH="$fake_bin:/usr/bin:/bin" \
  HOME="$fake_home" \
  PC_SETUP_OS_RELEASE_FILE="$root/os-release-fedora" \
  FAKE_INSTALLER_SCRIPT="$fake_installer" \
  bash "$install_script" > "$root/out10.log" 2>&1; then
  :
else
  printf 'an unsupported distribution must exit 0\n' >&2
  exit 1
fi
expect_log 'the skip is reported' 'skipping Rex install on unsupported distribution' "$root/out10.log"
printf 'ok      unsupported distributions are skipped\n'

# --- rerun is idempotent ---
run_install "$payload" 0 ambient > "$root/out11.log" 2>&1 || {
  cat "$root/out11.log" >&2
  printf 'a repeated install must succeed\n' >&2
  exit 1
}
printf 'ok      a repeated install converges\n'

printf 'ok      install.sh failure-mode contract verified\n'
