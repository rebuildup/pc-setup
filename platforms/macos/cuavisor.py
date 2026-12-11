#!/usr/bin/env python3
"""cuavisor — admitted, deadline-bounded executor for the Cua Driver route.

Implements the debug-execution hard-timeout admission contract for the
read-only observation class of `cua-driver` (pc-setup#480). The wrapper is
the enforcement point, not a convenience alias:

- deny by default: only the OBSERVE allowlist below may run; every action,
  lifecycle, configuration, permission and update subcommand is refused
  before exec, including `call` tools outside the read-only set
- bounded deadline: the child runs in its own process group and is
  SIGKILLed at the monotonic deadline; group emptiness is verified before
  the run is recorded as terminated
- run records: every admitted or denied attempt writes a JSON record under
  ~/.local/state/pc-setup/cuavisor/runs/ so qualification evidence accumulates

Known containment gap (recorded, not hidden): the CLI client is bounded by
process group, but `cua-driver` may start or attach to its shared daemon,
which is outside per-run containment on macOS (no Job Object/cgroup
equivalent). Service-side lifecycle stays an operator concern
(`cua-driver stop`/`serve`); the route is therefore qualified only for
bounded read-only calls until a stronger boundary is demonstrated.
"""

import json
import os
import re
import select
import signal
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

DRIVER = os.environ.get("CUAVISOR_DRIVER", os.path.expanduser("~/.local/bin/cua-driver"))
STATE_DIR = Path(os.environ.get(
    "CUAVISOR_STATE_DIR",
    os.path.expanduser("~/.local/state/pc-setup/cuavisor"),
))
DEFAULT_TIMEOUT = 30.0
MAX_TIMEOUT = 300.0
KILL_GRACE = 5.0
# Run records are qualification evidence, not an archive: keep the state dir
# bounded by dropping records older than this many days on every emit.
RUN_RETENTION_DAYS = 14
MCP_PROTOCOL_VERSION = "2025-06-18"

# Read-only `call` tools: observation and diagnostics only. Anything that
# injects input, mutates app/window/clipboard/session state, records,
# launches or kills is absent by design until the route is qualified.
OBSERVE_CALL_TOOLS = {
    "list_apps",
    "list_windows",
    "get_window_state",
    "get_desktop_state",
    "get_browser_state",
    "verify_state",
    "get_agent_cursor_state",
    "get_config",
    "get_cursor_position",
    "get_guide",
    "get_recording_state",
    "get_screen_size",
    "get_session",
    "list_sessions",
    "health_report",
    "check_permissions",
    "check_for_update",
    "page",
    "parse_visual_regions",
}

# Action-class tools admitted only through `owned` mode AND only against a
# fixture target bound by CUAVISOR_ACTION_PID / CUAVISOR_ACTION_COMM (see
# validate_action_args). The initial set is deliberately minimal: semantic
# AX actions on snapshot element tokens — no pixel/coordinate input, no
# keyboard injection, no launch/kill/clipboard/batch surfaces.
ACTION_CALL_TOOLS = {"click", "run_steps"}

# Per-tool argument contract for action admission. Anything outside `allowed`
# (notably x/y pixel paths, delivery_mode, capture_id, debug_image_out,
# modifier, count, foreground_fallback, app/window name-targeting) is refused
# before exec.
ACTION_ARG_RULES = {
    "click": {
        "allowed": {
            "element_token", "pid", "window_id", "session",
            "post_action_wait", "action", "button", "ui_tree_revision",
            "role", "name", "nth", "timeout_ms",
        },
        "required": {"pid"},
        "values": {
            "post_action_wait": {"default", "none"},
            "action": {"press"},
            "button": {"left"},
        },
    },
    "set_value": {
        "allowed": {
            "element_token", "pid", "window_id", "session",
            "post_action_wait", "ui_tree_revision", "value",
            "role", "name", "nth", "timeout_ms",
        },
        "required": {"value"},
        "values": {
            "post_action_wait": {"default", "none"},
        },
    },
    "run_steps": {
        "allowed": {"steps", "pid", "window_id", "session", "observe", "delay_ms"},
        "required": {"steps", "pid"},
        "values": {},
        "step_tools": {"click", "set_value"},
    },
}

# Top-level subcommands admitted without `call`. Each entry is an exact argv
# prefix; the first element is the subcommand. Anything else is denied.
OBSERVE_SUBCOMMANDS = {
    ("--version",), ("--help",), ("-h",), ("help",),
    ("status",), ("doctor",), ("diagnose",), ("manifest",),
    ("list-tools",), ("describe",),
    ("skills", "status"), ("skills", "path"),
    ("channel", "status"),
    ("check-update",),
    ("permissions", "status"),
    ("perception", "parse"),
    ("extension", "list"), ("extension", "status"), ("extension", "inspect"),
    ("cursor-theme", "list"), ("cursor-theme", "inspect"),
    ("history", "status"), ("history", "list"), ("history", "show"),
}

# Substrings that deny an otherwise admitted argv element. Applied to every
# token so a JSON payload cannot smuggle an apply/foreground path through an
# observe command.
FORBIDDEN_TOKENS = (
    "foreground", "--apply", "dangerously", "bypass",
    "delivery_mode", "bring_to_front",
)

ROUTE = {
    "route": "cua-driver-observe",
    "enforcer": "cuavisor",
    "enforcer_version": "0.3.0",
    "backend": "cua-driver",
    "platform": "macos",
    "qualified_capabilities": ["observe"],
    "denied_capabilities": [
        "input", "activation", "foreground", "clipboard", "recording",
        "launch", "terminate", "config", "permissions-grant", "update",
        "mcp", "serve", "session-lifecycle",
    ],
    "containment": (
        "process-group SIGKILL of the CLI client at the monotonic deadline; "
        "shared daemon/service side is outside per-run containment "
        "(macOS has no unprivileged Job Object/cgroup equivalent)"
    ),
    "deadline": {"default_seconds": DEFAULT_TIMEOUT, "max_seconds": MAX_TIMEOUT},
    "output_root": str(STATE_DIR / "runs"),
    "qualification_stage": "observe qualified; action qualified for fixture binding and config-declared targets",
    "action_admission": (
        "CUAVISOR_ACTION_TARGET resolves an operator-declared entry in "
        "targets.json (comm path required; optional pid/window_id/bundle_id "
        "pins and per-target tool subset); CUAVISOR_ACTION_PID/COMM remains "
        "the ephemeral fixture binding. Both are re-verified against live "
        "processes before exec; undeclared targets are denied"
    ),
}


def prune_run_records(runs, now):
    cutoff = now - RUN_RETENTION_DAYS * 86400
    for path in runs.glob("*.json"):
        try:
            if path.stat().st_mtime < cutoff:
                path.unlink()
        except OSError:
            pass


def emit_record(record):
    runs = STATE_DIR / "runs"
    runs.mkdir(parents=True, exist_ok=True)
    prune_run_records(runs, time.time())
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    path = runs / f"{stamp}-{os.getpid()}.json"
    path.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
    return path


def base_record(argv):
    return {
        "recorded_at": datetime.now(timezone.utc).isoformat(),
        "route": ROUTE["route"],
        "enforcer_version": ROUTE["enforcer_version"],
        "backend": ROUTE["backend"],
        "argv": argv,
        "driver": DRIVER,
    }


def denied(reason, argv):
    record = base_record(argv)
    record.update({"outcome": "denied", "reason": reason})
    emit_record(record)
    print(f"cuavisor: denied: {reason}", file=sys.stderr)
    return 2


def classify(argv):
    """Return None when admitted, else a denial reason string."""
    if not argv:
        return "empty argv"
    for token in argv:
        lowered = token.lower()
        if any(bad in lowered for bad in FORBIDDEN_TOKENS):
            return f"forbidden token in argument: {token!r}"
    if argv[0] == "call":
        if len(argv) < 2:
            return "call requires a tool name"
        tool = argv[1]
        if tool not in OBSERVE_CALL_TOOLS:
            return f"call tool not in observe allowlist: {tool}"
        return None
    for width in range(len(argv), 0, -1):
        prefix = tuple(argv[:width])
        if prefix in OBSERVE_SUBCOMMANDS:
            return None
    return f"subcommand not in observe allowlist: {argv[0]}"


def terminate_group(proc):
    """SIGKILL the child's process group and verify it is empty."""
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        proc.wait(timeout=KILL_GRACE)
    except subprocess.TimeoutExpired:
        pass
    residual = False
    try:
        os.killpg(proc.pid, 0)
        residual = True
    except ProcessLookupError:
        residual = False
    except PermissionError:
        residual = True
    return residual


def finish_record(record, outcome, started, **extra):
    record.update({
        "outcome": outcome,
        "elapsed_seconds": round(time.monotonic() - started, 3),
        "containment_gap": ROUTE["containment"],
    })
    record.update(extra)
    emit_record(record)


def owned_mcp_exec(tool, arguments, timeout):
    """Run one observe tool on an owned `mcp --direct` runtime.

    The runtime lives inside the child's process group, so the monotonic
    deadline and SIGKILL contain the whole backend — unlike the shared
    daemon route. The runtime is always terminated after the exchange:
    owned means owned, including on success.
    """
    record = base_record(["mcp", "--direct", "tools/call", tool])
    record.update({
        "route": "cua-driver-owned-mcp",
        "mode": "owned-mcp",
        "tool": tool,
        "deadline_seconds": timeout,
    })
    started = time.monotonic()
    deadline = started + timeout
    try:
        proc = subprocess.Popen(
            [DRIVER, "mcp", "--direct"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            start_new_session=True,
        )
    except OSError as exc:
        finish_record(record, "error", started,
                      error=f"spawn failed: {exc}")
        print(f"cuavisor: spawn failed: {exc}", file=sys.stderr)
        return 127

    def send(obj):
        proc.stdin.write(json.dumps(obj).encode() + b"\n")
        proc.stdin.flush()

    def read_response(rid):
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return "timeout"
            ready, _, _ = select.select([proc.stdout], [], [], remaining)
            if not ready:
                return "timeout"
            line = proc.stdout.readline()
            if not line:
                return "eof"
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if isinstance(msg, dict) and msg.get("id") == rid:
                return msg

    outcome = "error"
    result_text = None
    rpc_error = None
    try:
        send({
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "cuavisor", "version": ROUTE["enforcer_version"]},
            },
        })
        init = read_response(1)
        if init == "timeout":
            outcome = "timeout"
        elif init in ("eof", None) or not isinstance(init, dict):
            outcome = "eof" if init == "eof" else "error"
        elif "error" in init:
            rpc_error = init["error"]
            outcome = "mcp_error"
        else:
            send({"jsonrpc": "2.0", "method": "notifications/initialized"})
            send({
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": {"name": tool, "arguments": arguments},
            })
            resp = read_response(2)
            if resp == "timeout":
                outcome = "timeout"
            elif resp == "eof" or not isinstance(resp, dict):
                outcome = "eof" if resp == "eof" else "error"
            elif "error" in resp:
                rpc_error = resp["error"]
                outcome = "mcp_error"
            else:
                result = resp.get("result") or {}
                content = result.get("content") or []
                texts = [c.get("text", "") for c in content
                         if isinstance(c, dict) and c.get("type") == "text"]
                result_text = "\n".join(texts)
                outcome = "tool_error" if result.get("isError") else "completed"
    except (BrokenPipeError, OSError) as exc:
        outcome = "error"
        rpc_error = {"message": f"transport failed: {exc}"}
    finally:
        # Owned runtime: always terminate, success or failure.
        residual = terminate_group(proc)

    timed_out = outcome == "timeout"
    if timed_out:
        final = "cleanup_pending" if residual else "timeout_terminated"
    elif outcome == "eof":
        final = "cleanup_pending" if residual else "error"
    elif residual:
        final = "cleanup_pending"
    else:
        final = outcome
    finish_record(record, final, started,
                  exit_code=None, timed_out=timed_out,
                  residual_process_group=residual,
                  rpc_error=rpc_error)

    if final == "cleanup_pending":
        print("cuavisor: CLEANUP_PENDING: owned process group not verifiably empty",
              file=sys.stderr)
        return 3
    if timed_out:
        print(f"cuavisor: TIMEOUT_TERMINATED after {timeout}s", file=sys.stderr)
        return 124
    if outcome in ("mcp_error", "tool_error", "error", "eof"):
        if outcome == "eof":
            detail = "runtime closed stdout before responding"
        else:
            detail = rpc_error or result_text or outcome
        print(f"cuavisor: {outcome}: {detail}", file=sys.stderr)
        return 1
    try:
        parsed = json.loads(result_text)
        print(json.dumps(parsed, indent=2, sort_keys=True))
    except (ValueError, TypeError):
        print(result_text)
    return 0


def fixture_target_comm(pid):
    """Executable path of pid, or None when the process is gone."""
    try:
        out = subprocess.run(
            ["ps", "-p", str(pid), "-o", "comm="],
            capture_output=True, text=True, timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    comm = out.stdout.strip()
    return comm or None


def targets_path():
    return os.environ.get(
        "CUAVISOR_TARGETS",
        os.path.expanduser("~/.config/cuavisor/targets.json"),
    )


def _valid_target_entry(entry):
    """Schema check for one targets.json entry; returns a normalized dict or
    None. Fail closed: any malformed entry is dropped, never partially
    admitted."""
    if not isinstance(entry, dict):
        return None
    name = entry.get("name")
    match = entry.get("match")
    if not isinstance(name, str) or not name.strip():
        return None
    if not isinstance(match, dict):
        return None
    comm = match.get("comm")
    if not isinstance(comm, str) or not comm.startswith("/"):
        return None
    tools = entry.get("tools")
    # ACTION_ARG_RULES (not ACTION_CALL_TOOLS): set_value is declarable so a
    # target can admit it as a run_steps step tool without exposing it as a
    # top-level owned tool.
    if (not isinstance(tools, list) or not tools
            or any(t not in ACTION_ARG_RULES for t in tools)):
        return None
    pid = entry.get("pid")
    if pid is not None and (not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0):
        return None
    window_id = entry.get("window_id")
    if window_id is not None and (not isinstance(window_id, int) or isinstance(window_id, bool) or window_id <= 0):
        return None
    bundle_id = entry.get("bundle_id")
    if bundle_id is not None and (not isinstance(bundle_id, str) or not bundle_id.strip()):
        return None
    return {
        "name": name,
        "comm": comm,
        "pid": pid,
        "window_id": window_id,
        "bundle_id": bundle_id,
        "tools": set(tools),
    }


def load_action_targets():
    """Operator-declared action targets. A missing, unreadable or malformed
    file admits nothing — config targets are opt-in per entry."""
    try:
        data = json.loads(Path(targets_path()).read_text())
    except (OSError, ValueError):
        return {}
    entries = data.get("targets") if isinstance(data, dict) else None
    if not isinstance(entries, list):
        return {}
    return {t["name"]: t for e in entries if (t := _valid_target_entry(e)) is not None}


def processes_with_comm(comm):
    """Live pids whose `ps -o comm=` path equals comm exactly."""
    try:
        out = subprocess.run(
            ["ps", "-axo", "pid=,comm="],
            capture_output=True, text=True, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return []
    pids = []
    for line in out.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        pid_s, _, path = line.partition(" ")
        if path.strip() == comm and pid_s.isdigit():
            pids.append(int(pid_s))
    return pids


def bundle_id_of(pid):
    """Bundle id of pid via lsappinfo, or None when not resolvable."""
    try:
        out = subprocess.run(
            ["lsappinfo", "info", "-only", "bundleid", str(pid)],
            capture_output=True, text=True, timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    m = re.search(r'"bundleID"\s*=\s*"([^"]+)"', out.stdout)
    return m.group(1) if m else None


def resolve_config_target(name):
    """Resolve a declared target to a live admission. Returns
    (admission, None) or (None, denial-reason). Every declared pin is
    re-verified against the live process before admission."""
    targets = load_action_targets()
    entry = targets.get(name)
    if entry is None:
        return None, f"no admitted action target named {name!r} in {targets_path()}"
    pid = entry["pid"]
    if pid is not None:
        comm = fixture_target_comm(pid)
        if comm is None:
            return None, f"admitted target {name!r} pid {pid} is not running"
        if comm != entry["comm"]:
            return None, f"admitted target {name!r} pid {pid} comm {comm!r} != declared {entry['comm']!r}"
    else:
        pids = processes_with_comm(entry["comm"])
        if len(pids) != 1:
            return None, (
                f"admitted target {name!r} requires exactly one live process "
                f"with comm {entry['comm']!r}; found {len(pids)}"
            )
        pid = pids[0]
    if entry["bundle_id"] is not None:
        actual = bundle_id_of(pid)
        if actual != entry["bundle_id"]:
            return None, f"admitted target {name!r} bundle id {actual!r} != declared {entry['bundle_id']!r}"
    return {
        "pid": str(pid),
        "comm": entry["comm"],
        "window": str(entry["window_id"]) if entry["window_id"] is not None else None,
        "tools": entry["tools"],
        "name": name,
    }, None


def _action_admission():
    """Resolve the action binding for this call. CUAVISOR_ACTION_TARGET names
    a config-declared target; otherwise the ephemeral fixture env binding
    (CUAVISOR_ACTION_PID/COMM[/WINDOW]) applies. Returns (admission, reason)."""
    target_name = os.environ.get("CUAVISOR_ACTION_TARGET", "")
    if target_name:
        return resolve_config_target(target_name)
    target_pid = os.environ.get("CUAVISOR_ACTION_PID", "")
    target_comm = os.environ.get("CUAVISOR_ACTION_COMM", "")
    bound_window = os.environ.get("CUAVISOR_ACTION_WINDOW", "")
    if not target_pid or not target_comm:
        return None, (
            "action tool requires CUAVISOR_ACTION_TARGET (config-declared "
            "target) or CUAVISOR_ACTION_PID/COMM fixture binding"
        )
    return {
        "pid": target_pid,
        "comm": target_comm,
        "window": bound_window or None,
        "tools": None,  # fixture binding admits the full minimal action set
        "name": "fixture-env",
    }, None


def validate_action_args(tool, arguments, admission):
    """Fixture-scoped admission for action tools. Returns a denial reason or
    None. The target must resolve to a live process whose executable path
    matches the binding — qualification fixtures or operator-declared
    config targets, never arbitrary user apps."""
    rules = ACTION_ARG_RULES.get(tool)
    if rules is None:
        return f"no argument contract for action tool: {tool}"
    unknown = set(arguments) - rules["allowed"]
    if unknown:
        return f"action arguments outside allowlist: {sorted(unknown)}"
    missing = rules["required"] - set(arguments)
    if missing:
        return f"action arguments missing required keys: {sorted(missing)}"
    for key, choices in rules["values"].items():
        if key in arguments and arguments[key] not in choices:
            return f"action argument {key}={arguments[key]!r} not in {sorted(choices)}"
    serialized = json.dumps(arguments).lower()
    for bad in FORBIDDEN_TOKENS:
        if bad in serialized:
            return f"forbidden token in action arguments: {bad!r}"
    if admission["tools"] is not None and tool not in admission["tools"]:
        return f"action tool {tool} is not admitted for target {admission['name']!r}"

    if tool == "run_steps":
        return validate_run_steps(arguments, admission)
    if tool == "set_value":
        return _check_set_value(arguments, admission)
    return _check_click(arguments, admission)


def _check_target(arguments, admission):
    """Shared pid/window/comm binding for action arguments."""
    try:
        bound_pid = int(admission["pid"])
    except (TypeError, ValueError):
        return f"{admission['name']}: bound pid {admission['pid']!r} is not an integer"
    if arguments.get("pid") != bound_pid:
        return f"action target pid {arguments.get('pid')} does not match bound pid {bound_pid} ({admission['name']})"
    if admission["window"] and str(arguments.get("window_id")) != admission["window"]:
        return f"action target window_id does not match bound window {admission['window']} ({admission['name']})"
    comm = fixture_target_comm(bound_pid)
    if comm is None:
        return f"bound pid {bound_pid} ({admission['name']}) is not running"
    if comm != admission["comm"]:
        return f"bound pid {bound_pid} comm {comm!r} does not match {admission['comm']!r} ({admission['name']})"
    return None


def _check_click(arguments, admission):
    if not ({"element_token", "role", "name"} & set(arguments)):
        return "click requires element_token or a role/name target"
    return _check_target(arguments, admission)


def _check_set_value(arguments, admission):
    if not ({"element_token", "role", "name"} & set(arguments)):
        return "set_value requires element_token or a role/name target"
    if not isinstance(arguments.get("value"), str) or not arguments["value"]:
        return "set_value requires a non-empty string value"
    return _check_target(arguments, admission)


def validate_run_steps(arguments, admission):
    """Bounded batch admission: every step must be a whitelisted action tool
    admitted for this target whose own arguments satisfy the same binding
    as a direct call."""
    steps = arguments.get("steps")
    if not isinstance(steps, list) or not steps:
        return "run_steps requires a non-empty steps array"
    if len(steps) > 8:
        return "run_steps batch too large for qualification (max 8)"
    try:
        bound_pid = int(admission["pid"])
    except (TypeError, ValueError):
        return f"{admission['name']}: bound pid {admission['pid']!r} is not an integer"
    if arguments.get("pid") != bound_pid:
        return f"run_steps pid {arguments.get('pid')} does not match bound pid {bound_pid} ({admission['name']})"
    observe = arguments.get("observe")
    if observe is not None and not isinstance(observe, dict):
        return "run_steps observe must be an object"
    for i, step in enumerate(steps):
        if not isinstance(step, dict):
            return f"run_steps step {i} is not an object"
        tool_names = [k for k in step if k in ACTION_ARG_RULES]
        if "tool" in step:
            inner_tool = step["tool"]
            inner_args = step.get("args")
        elif len(step) == 1 and tool_names:
            inner_tool = tool_names[0]
            inner_args = step[inner_tool]
        else:
            return f"run_steps step {i} has no admitted action tool"
        if inner_tool not in ACTION_ARG_RULES.get("run_steps", {}).get("step_tools", set()):
            return f"run_steps step {i} tool not admitted: {inner_tool}"
        if admission["tools"] is not None and inner_tool not in admission["tools"]:
            return f"run_steps step {i} tool {inner_tool} is not admitted for target {admission['name']!r}"
        if inner_args is None:
            inner_args = {k: v for k, v in step.items() if k != "tool"}
        if not isinstance(inner_args, dict):
            return f"run_steps step {i} args are not an object"
        inner_args = dict(inner_args)
        inner_args.setdefault("pid", bound_pid)
        if "window_id" not in inner_args and "window_id" in arguments:
            inner_args["window_id"] = arguments["window_id"]
        reason = validate_action_args(inner_tool, inner_args, admission)
        if reason is not None:
            return f"run_steps step {i}: {reason}"
    return _check_target({"pid": bound_pid, "window_id": arguments.get("window_id")}, admission)


def owned_main(argv, timeout):
    if not argv:
        print(
            "usage: cuavisor [--timeout SECONDS] owned <observe-tool> [json-arguments]\n"
            "       cuavisor [--timeout SECONDS] owned <action-tool> <json-arguments>\n"
            "Runs one tool on an owned `mcp --direct` runtime; the runtime is "
            "terminated when the call returns. Action tools additionally require "
            "CUAVISOR_ACTION_TARGET naming an operator-declared target in "
            "targets.json, or CUAVISOR_ACTION_PID/COMM (and optionally "
            "CUAVISOR_ACTION_WINDOW) binding the call to a live fixture process.",
            file=sys.stderr,
        )
        return 64
    tool = argv[0]
    is_action = tool in ACTION_CALL_TOOLS
    if tool not in OBSERVE_CALL_TOOLS and not is_action:
        return denied(f"owned tool not in observe allowlist: {tool}", ["owned", *argv])
    arguments = {}
    if len(argv) > 1:
        try:
            arguments = json.loads(argv[1])
        except ValueError:
            print("cuavisor: owned arguments must be a JSON object", file=sys.stderr)
            return 64
        if not isinstance(arguments, dict):
            print("cuavisor: owned arguments must be a JSON object", file=sys.stderr)
            return 64
    if len(argv) > 2:
        print("cuavisor: owned accepts at most one JSON arguments object", file=sys.stderr)
        return 64
    serialized = json.dumps(arguments).lower()
    for bad in FORBIDDEN_TOKENS:
        if bad in serialized:
            return denied(f"forbidden token in owned arguments: {bad!r}", ["owned", *argv])
    if is_action:
        admission, admission_reason = _action_admission()
        if admission_reason is not None:
            return denied(admission_reason, ["owned", *argv])
        reason = validate_action_args(tool, arguments, admission)
        if reason is not None:
            return denied(reason, ["owned", *argv])
    return owned_mcp_exec(tool, arguments, timeout)


def bounded_exec(argv, timeout):
    record = base_record(argv)
    record["deadline_seconds"] = timeout
    started = time.monotonic()
    try:
        proc = subprocess.Popen(
            [DRIVER, *argv],
            stdin=subprocess.DEVNULL,  # observe calls never read operator input
            start_new_session=True,  # own process group == own pgid
        )
    except OSError as exc:
        record.update({
            "outcome": "error",
            "error": f"spawn failed: {exc}",
            "elapsed_seconds": round(time.monotonic() - started, 3),
        })
        emit_record(record)
        print(f"cuavisor: spawn failed: {exc}", file=sys.stderr)
        return 127

    deadline = started + timeout
    timed_out = False
    while proc.poll() is None:
        if time.monotonic() >= deadline:
            timed_out = True
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            break
        time.sleep(0.05)

    try:
        rc = proc.wait(timeout=KILL_GRACE)
    except subprocess.TimeoutExpired:
        rc = None

    # Residual check: the child's process group must be empty. A live group
    # after SIGKILL+wait means cleanup could not be proven -> CLEANUP_PENDING.
    residual = False
    try:
        os.killpg(proc.pid, 0)
        residual = True
    except ProcessLookupError:
        residual = False
    except PermissionError:
        residual = True

    elapsed = round(time.monotonic() - started, 3)
    if timed_out:
        outcome = "cleanup_pending" if residual or rc is None else "timeout_terminated"
    elif rc is None:
        outcome = "cleanup_pending"
    else:
        outcome = "completed"
    record.update({
        "outcome": outcome,
        "exit_code": rc,
        "timed_out": timed_out,
        "residual_process_group": residual,
        "elapsed_seconds": elapsed,
        "containment_gap": ROUTE["containment"],
    })
    emit_record(record)
    if outcome == "cleanup_pending":
        print("cuavisor: CLEANUP_PENDING: owned process group not verifiably empty",
              file=sys.stderr)
        return 3
    if timed_out:
        print(f"cuavisor: TIMEOUT_TERMINATED after {timeout}s", file=sys.stderr)
        return 124
    return rc if rc is not None else 3


def main(argv):
    args = list(argv)
    timeout = DEFAULT_TIMEOUT
    while args and args[0].startswith("--"):
        flag = args.pop(0)
        if flag == "--":
            break
        if flag == "--print-route":
            print(json.dumps(ROUTE, indent=2, sort_keys=True))
            return 0
        if flag == "--version":
            print(f"cuavisor {ROUTE['enforcer_version']} (backend: {ROUTE['backend']})")
            return 0
        if flag == "--timeout":
            if not args:
                print("cuavisor: --timeout requires a value", file=sys.stderr)
                return 64
            try:
                timeout = float(args.pop(0))
            except ValueError:
                print("cuavisor: --timeout must be a number", file=sys.stderr)
                return 64
            continue
        if flag.startswith("--timeout="):
            try:
                timeout = float(flag.split("=", 1)[1])
            except ValueError:
                print("cuavisor: --timeout must be a number", file=sys.stderr)
                return 64
            continue
        print(f"cuavisor: unknown flag {flag}", file=sys.stderr)
        return 64
    if not args:
        print(
            "usage: cuavisor [--timeout SECONDS] [--print-route] [--version] "
            "-- <cua-driver args>\n"
            "       cuavisor [--timeout SECONDS] <cua-driver args>\n"
            "       cuavisor [--timeout SECONDS] owned <observe-tool> [json-arguments]\n"
            "Only the read-only observe allowlist is admitted; use `--` before "
            "driver flags such as --version. `owned` runs one observe tool on an "
            "owned `mcp --direct` runtime that is always terminated afterwards.",
            file=sys.stderr,
        )
        return 64
    if not os.path.exists(DRIVER):
        print(f"cuavisor: driver not found at {DRIVER}", file=sys.stderr)
        return 127
    timeout = min(max(timeout, 1.0), MAX_TIMEOUT)
    if args[0] == "owned":
        return owned_main(args[1:], timeout)
    reason = classify(args)
    if reason is not None:
        return denied(reason, args)
    return bounded_exec(args, timeout)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
