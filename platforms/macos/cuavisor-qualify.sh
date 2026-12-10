#!/usr/bin/env bash
set -euo pipefail

# Observe-route qualification check for cuavisor (pc-setup#480).
#
# Builds the accessory-policy fixture below into .tmp/, launches it without
# activation, and proves the owned `mcp --direct` runtime can enumerate and
# AX-read the task-owned window, then verifies zero residual processes/windows
# after teardown. Read-only: no input is injected and no user application is
# touched.
#
# Usage: cuavisor-qualify.sh
# Exit:  0 = qualified observe path verified; 1 = check failed; 2 = prerequisites missing.

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf 'cuavisor-qualify is macOS-only.\n' >&2
  exit 2
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cuavisor="${CUAVISOR:-$HOME/.local/bin/cuavisor}"
build_dir="$repo_root/.tmp/cuavisor-fixture"
fixture_src="$build_dir/fixture.swift"
fixture_bin="$build_dir/fixture"
fixture_log="$build_dir/fixture.log"

fail() { printf 'FAIL  %s\n' "$1" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || { printf 'missing prerequisite: %s\n' "$1" >&2; exit 2; }; }

need swiftc
[[ -x "$cuavisor" ]] || { printf 'missing prerequisite: %s (run install-cuavisor.sh)\n' "$cuavisor" >&2; exit 2; }

frontmost() {
  osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null || true
}

mkdir -p "$build_dir"
cat >"$fixture_src" <<'SWIFT'
import AppKit

// cuavisor observe-route qualification fixture (pc-setup#480).
// Accessory activation policy: the window is visible on the current space but
// never activates, so observing it cannot disturb the user's foreground app.

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let window = NSWindow(
    contentRect: NSRect(x: 200, y: 200, width: 320, height: 120),
    styleMask: [.titled],
    backing: .buffered,
    defer: false
)
window.title = "cuavisor-fixture"

let label = NSTextField(labelWithString: "cuavisor owned-runtime fixture")
label.frame = NSRect(x: 16, y: 56, width: 288, height: 24)
window.contentView?.addSubview(label)

window.orderFront(nil)
print("fixture-ready")
fflush(stdout)
app.run()
SWIFT

if ! swiftc -O -o "$fixture_bin" "$fixture_src" 2>"$build_dir/build.log"; then
  printf 'FAIL  fixture build failed; see %s\n' "$build_dir/build.log" >&2
  exit 1
fi

before="$(frontmost)"
"$fixture_bin" >"$fixture_log" 2>&1 &
fixture_pid=$!
cleanup() {
  kill "$fixture_pid" 2>/dev/null || true
  wait "$fixture_pid" 2>/dev/null || true
}
trap cleanup EXIT

window_id=""
for _ in $(seq 1 40); do
  listing="$("$cuavisor" --timeout 20 owned list_windows 2>/dev/null || true)"
  window_id="$(printf '%s\n' "$listing" | grep 'cuavisor-fixture' | grep -o 'window_id: [0-9]*' | grep -o '[0-9]*' | head -1 || true)"
  [[ -n "$window_id" ]] && break
  sleep 0.5
done
[[ -n "$window_id" ]] || fail "fixture window did not appear in owned list_windows"
printf 'ok    fixture window enumerated (pid %s, window_id %s)\n' "$fixture_pid" "$window_id"

state="$("$cuavisor" --timeout 30 owned get_window_state "{\"pid\":$fixture_pid,\"window_id\":$window_id}" 2>/dev/null)" \
  || fail "owned get_window_state failed"
grep -q 'AXStaticText = "cuavisor owned-runtime fixture"' <<<"$state" \
  || fail "AX tree did not contain the fixture label"
grep -q 'AXWindow "cuavisor-fixture"' <<<"$state" \
  || fail "AX tree did not contain the fixture window"
printf 'ok    owned get_window_state returned the fixture AX tree\n'

after="$(frontmost)"
[[ "$before" == "$after" ]] \
  || printf 'note  frontmost app changed during check: %s -> %s\n' "$before" "$after" >&2

kill "$fixture_pid" 2>/dev/null || true
wait "$fixture_pid" 2>/dev/null || true
trap - EXIT
sleep 1
pgrep -f "$fixture_bin" >/dev/null 2>&1 && fail "fixture process still running after kill"
listing="$("$cuavisor" --timeout 20 owned list_windows 2>/dev/null || true)"
grep -q 'cuavisor-fixture' <<<"$listing" && fail "fixture window still listed after kill"
printf 'ok    zero residual: fixture process and window are gone\n'
printf 'PASS  cuavisor observe route verified against a task-owned fixture window\n'
