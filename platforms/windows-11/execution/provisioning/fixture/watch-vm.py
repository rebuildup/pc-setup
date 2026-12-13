#!/usr/bin/env python3
"""Watch fixture VM progress via the QEMU monitor (HMP over TCP).

Polls `info blockstats` and logs per-drive read/write bytes plus guest idle
time. hd0 = install target, hd1 = install media, cd1 = answer ISO.
A long hd1-read / hd0-empty stretch is normal (compatibility scan); a dead
guest shows as all idle counters climbing with no byte deltas.

Usage: python watch-vm.py [monitor-port] [interval-sec] [log-path]
"""
import datetime
import re
import socket
import sys
import time

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 4444
INTERVAL = int(sys.argv[2]) if len(sys.argv) > 2 else 300
LOG = sys.argv[3] if len(sys.argv) > 3 else "blockstats.log"


def snapshot() -> str:
    s = socket.create_connection(("127.0.0.1", PORT), 5)
    s.recv(4096)
    s.sendall(b"info blockstats\n")
    time.sleep(1.2)
    out = s.recv(65536).decode(errors="replace")
    s.close()
    out = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", out)
    vals = {}
    cur = None
    for line in out.splitlines():
        m = re.match(r"(hd\d|cd\d):", line.strip())
        if m:
            cur = m.group(1)
            vals[cur] = {"r": 0, "w": 0, "idle": 0}
            continue
        if cur:
            m = re.search(r"idle_time_ns=(\d+)", line)
            if m:
                vals[cur]["idle"] = int(m.group(1)) // 10**9
            m = re.search(r"Read:\s+(\d+)\s+(\d+)", line)
            if m:
                vals[cur]["r"] = int(m.group(1))
            m = re.search(r"Write:\s+(\d+)\s+(\d+)", line)
            if m:
                vals[cur]["w"] = int(m.group(1))
    parts = " ".join(
        f"{k}:r={v['r'] / 1e6:.0f}MB/w={v['w'] / 1e6:.0f}MB/i={v['idle']}s"
        for k, v in vals.items()
    )
    return f"{datetime.datetime.now():%H:%M:%S} {parts}"


with open(LOG, "a", encoding="utf-8") as log:
    while True:
        try:
            line = snapshot()
        except Exception as e:  # monitor down / VM off
            line = f"{datetime.datetime.now():%H:%M:%S} ERR {e}"
        print(line, flush=True)
        log.write(line + "\n")
        log.flush()
        time.sleep(INTERVAL)
