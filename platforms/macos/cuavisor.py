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
    "enforcer_version": "0.2.0",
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
    "qualification_stage": "pre-tcc; observe-class only; NOT_RUN for actions",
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


def owned_main(argv, timeout):
    if not argv:
        print(
            "usage: cuavisor [--timeout SECONDS] owned <observe-tool> [json-arguments]\n"
            "Runs one OBSERVE_CALL_TOOLS entry on an owned `mcp --direct` runtime; "
            "the runtime is terminated when the call returns.",
            file=sys.stderr,
        )
        return 64
    tool = argv[0]
    if tool not in OBSERVE_CALL_TOOLS:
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
