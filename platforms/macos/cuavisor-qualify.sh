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
  osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null || printf ''
}

mkdir -p "$build_dir"
cat >"$fixture_src" <<'SWIFT'
import AppKit

// cuavisor observe/action-route qualification fixture (pc-setup#480).
// Accessory activation policy: the window is visible on the current space but
// never activates, so acting on it cannot disturb the user's foreground app.

final class FixtureTarget: NSObject {
    static var label: NSTextField?
    static var window: NSWindow?
    @objc func poke(_ sender: Any?) {
        FixtureTarget.label?.stringValue = "cuavisor action verified"
        FixtureTarget.window?.title = "cuavisor-fixture-clicked"
    }
}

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
FixtureTarget.label = label
FixtureTarget.window = window

let field = NSTextField(string: "")
field.placeholderString = "qualify-field"
field.frame = NSRect(x: 16, y: 88, width: 200, height: 24)
window.contentView?.addSubview(field)

let target = FixtureTarget()
let button = NSButton(title: "qualify-action", target: target, action: #selector(FixtureTarget.poke(_:)))
button.frame = NSRect(x: 16, y: 16, width: 140, height: 28)
window.contentView?.addSubview(button)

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
  if kill -0 "$fixture_pid" 2>/dev/null; then
    kill "$fixture_pid" 2>/dev/null \
      || printf 'warn: could not kill fixture pid %s\n' "$fixture_pid" >&2
    wait "$fixture_pid" 2>/dev/null \
      || printf 'warn: fixture pid %s wait returned nonzero\n' "$fixture_pid" >&2
  fi
}
trap cleanup EXIT

window_id=""
for _ in $(seq 1 40); do
  listing="$("$cuavisor" --timeout 20 owned list_windows 2>/dev/null)" || listing=""
  window_id="$(printf '%s\n' "$listing" | grep 'cuavisor-fixture' | grep -o 'window_id: [0-9]*' | grep -o '[0-9]*' | head -1)" || window_id=""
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

# --- action leg: fixture-scoped click admission -------------------------
# Deny paths first: no binding and out-of-contract arguments must refuse.
if env -u CUAVISOR_ACTION_PID -u CUAVISOR_ACTION_COMM \
    "$cuavisor" --timeout 15 owned click '{"pid":1,"element_token":"s00000000:0"}' >/dev/null 2>&1; then
  fail "action click was admitted without a fixture binding"
fi
printf 'ok    action click denied without CUAVISOR_ACTION_* binding\n'

fixture_comm="$(ps -p "$fixture_pid" -o comm= | tr -d '[:space:]')"
export CUAVISOR_ACTION_PID="$fixture_pid" CUAVISOR_ACTION_COMM="$fixture_comm" CUAVISOR_ACTION_WINDOW="$window_id"

# run_steps name-targeting resolves the button inside the bound fixture
# window in the same owned session — no cross-call snapshot token needed.
steps_out="$("$cuavisor" --timeout 30 owned run_steps "{\"pid\":$fixture_pid,\"window_id\":$window_id,\"steps\":[{\"click\":{\"role\":\"button\",\"name\":\"qualify-action\",\"post_action_wait\":\"none\"}}],\"observe\":{\"since\":null}}" 2>&1)" \
  || fail "owned run_steps click on fixture button failed: $steps_out"
grep -q 'cuavisor action verified' <<<"$steps_out" \
  || fail "run_steps observe did not show the fixture postcondition"
printf 'ok    owned run_steps clicked the fixture button; postcondition in same-session observe\n'

# set_value rides the same fixture binding as a run_steps step tool:
# name-targeted AX write on the fixture text field, read back by the
# same-session observe. A batch carrying set_value must still be denied
# without the binding.
if env -u CUAVISOR_ACTION_PID -u CUAVISOR_ACTION_COMM \
    "$cuavisor" --timeout 15 owned run_steps "{\"pid\":$fixture_pid,\"window_id\":$window_id,\"steps\":[{\"set_value\":{\"role\":\"textfield\",\"value\":\"denied\"}}]}" >/dev/null 2>&1; then
  fail "run_steps set_value was admitted without a fixture binding"
fi
printf 'ok    run_steps set_value denied without CUAVISOR_ACTION_* binding\n'

value_out="$("$cuavisor" --timeout 30 owned run_steps "{\"pid\":$fixture_pid,\"window_id\":$window_id,\"steps\":[{\"set_value\":{\"role\":\"textfield\",\"value\":\"qualified\"}}],\"observe\":{\"since\":null}}" 2>&1)" \
  || fail "owned run_steps set_value on fixture field failed: $value_out"
grep -q 'qualified' <<<"$value_out" \
  || fail "run_steps observe did not show the fixture field value"
printf 'ok    owned run_steps set_value wrote the fixture field; postcondition in same-session observe\n'

# --- config-declared target leg (pc-setup#501) --------------------------
# The same fixture admitted through an operator-declared targets.json
# instead of the ephemeral env binding. CUAVISOR_ACTION_TARGET resolves the
# entry and re-verifies pid/comm/window against the live process; the
# per-target tool subset is enforced for the batch and each step.
targets_file="$build_dir/targets.json"
cat >"$targets_file" <<JSON
{"version":1,"targets":[
  {"name":"fixture-config","match":{"comm":"$fixture_comm"},"pid":$fixture_pid,"window_id":$window_id,"tools":["click","set_value","run_steps"],"approved_by":"cuavisor-qualify","approved_at":"$(date -u +%F)"},
  {"name":"fixture-click-only","match":{"comm":"$fixture_comm"},"pid":$fixture_pid,"window_id":$window_id,"tools":["run_steps","click"]},
  {"name":"fixture-foreign-pid","match":{"comm":"$fixture_comm"},"pid":1,"tools":["click"]}
]}
JSON

config_deny() {
  env CUAVISOR_TARGETS="$targets_file" CUAVISOR_ACTION_TARGET="$1" \
    "$cuavisor" --timeout 15 owned "$2" "$3" >/dev/null 2>&1
}

if config_deny ghost run_steps "{\"pid\":$fixture_pid,\"window_id\":$window_id,\"steps\":[{\"click\":{\"role\":\"button\",\"name\":\"qualify-action\"}}]}"; then
  fail "action run_steps was admitted for an undeclared target name"
fi
printf 'ok    config target denied for an undeclared name\n'

if config_deny fixture-click-only run_steps "{\"pid\":$fixture_pid,\"window_id\":$window_id,\"steps\":[{\"set_value\":{\"role\":\"textfield\",\"value\":\"denied\"}}]}"; then
  fail "run_steps set_value was admitted for a target whose tools exclude it"
fi
printf 'ok    config target denied a step tool outside its declared subset\n'

if config_deny fixture-foreign-pid click "{\"pid\":1,\"element_token\":\"s00000000:0\"}"; then
  fail "action click was admitted against a pid/comm mismatch"
fi
printf 'ok    config target denied a pid that does not match the declared comm\n'

config_out="$(env CUAVISOR_TARGETS="$targets_file" CUAVISOR_ACTION_TARGET=fixture-config \
  "$cuavisor" --timeout 30 owned run_steps "{\"pid\":$fixture_pid,\"window_id\":$window_id,\"steps\":[{\"click\":{\"role\":\"button\",\"name\":\"qualify-action\",\"post_action_wait\":\"none\"}},{\"set_value\":{\"role\":\"textfield\",\"value\":\"config-ok\"}}],\"observe\":{\"since\":null}}" 2>&1)" \
  || fail "config-declared run_steps on fixture failed: $config_out"
grep -q 'config-ok' <<<"$config_out" \
  || fail "config-declared run_steps observe did not show the fixture field value"
printf 'ok    config-declared target admitted click+set_value; postcondition in same-session observe\n'

# hard-timeout leg: a two-step batch with delay_ms 2000 cannot finish
# inside a 1s deadline; the owned runtime must be SIGKILLed (exit 124,
# TIMEOUT_TERMINATED) and the next owned call must respawn cleanly.
if timeout_out="$("$cuavisor" --timeout 1 owned run_steps "{\"pid\":$fixture_pid,\"window_id\":$window_id,\"steps\":[{\"click\":{\"role\":\"button\",\"name\":\"qualify-action\",\"post_action_wait\":\"none\"}},{\"set_value\":{\"role\":\"textfield\",\"value\":\"timeout\"}}],\"delay_ms\":2000}" 2>&1)"; then
  fail "over-deadline run_steps unexpectedly succeeded: $timeout_out"
fi
grep -q 'TIMEOUT_TERMINATED' <<<"$timeout_out" \
  || fail "over-deadline run_steps did not report TIMEOUT_TERMINATED: $timeout_out"
printf 'ok    over-deadline owned run_steps killed at hard timeout (exit 124)\n'

"$cuavisor" --timeout 20 owned list_windows >/dev/null 2>&1 \
  || fail "owned runtime did not respawn cleanly after timeout kill"
printf 'ok    owned runtime respawned cleanly after timeout termination\n'

after="$(frontmost)"
[[ "$before" == "$after" ]] \
  || printf 'note  frontmost app changed during check: %s -> %s\n' "$before" "$after" >&2

if kill -0 "$fixture_pid" 2>/dev/null; then
  kill "$fixture_pid" 2>/dev/null \
    || printf 'warn: could not kill fixture pid %s\n' "$fixture_pid" >&2
  wait "$fixture_pid" 2>/dev/null \
    || printf 'warn: fixture pid %s wait returned nonzero\n' "$fixture_pid" >&2
fi
trap - EXIT
sleep 1
pgrep -f "$fixture_bin" >/dev/null 2>&1 && fail "fixture process still running after kill"
listing="$("$cuavisor" --timeout 20 owned list_windows 2>/dev/null)" || listing=""
grep -q 'cuavisor-fixture' <<<"$listing" && fail "fixture window still listed after kill"
printf 'ok    zero residual: fixture process and window are gone\n'
printf 'PASS  cuavisor observe route verified against a task-owned fixture window\n'
