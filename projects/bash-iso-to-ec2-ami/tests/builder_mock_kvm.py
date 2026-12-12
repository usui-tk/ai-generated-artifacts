#!/usr/bin/env python3
"""QMP stdio peer for builder-test-kvm-probe.bats. Never starts a real VM."""
import json
import os
from pathlib import Path
import signal
import sys
import time


fixture = Path(__file__).resolve().parent
scenario = (fixture / "scenario").read_text().strip()
workdir = Path.cwd()
args = sys.argv[1:]
(fixture / "process.json").write_text(json.dumps({
    "cwd": str(workdir), "pid": os.getpid(), "argv": args,
    "private": (workdir.stat().st_mode & 0o077) == 0,
}))


def send(message):
    print(json.dumps(message), end="\r\n", flush=True)


def drive(index):
    return dict(pair.split("=", 1) for pair in args[index + 1].split(","))


# Refuse to touch anything except a copied, private test variable store.
drives = [drive(i) for i, arg in enumerate(args) if arg == "-drive"]
firmware = {item["unit"]: item for item in drives if item["if"] == "pflash"}
store = workdir / firmware["1"]["file"]
code = workdir / firmware["0"]["file"]
disk = workdir / next(d["file"] for d in drives if d.get("id") == "probe_disk")
if (not all(p.resolve().parent == workdir and p.is_file() for p in (store, code, disk))
        or firmware["0"].get("readonly") != "on" or workdir == fixture
        or store.samefile(fixture / "vars.fd") or code.samefile(fixture / "code.fd")
        or store.read_bytes() != b"fixture vars" or code.read_bytes() != b"fixture firmware"):
    raise SystemExit("unsafe or unexpected scratch drives")
store.write_bytes(b"simulated NVRAM update")

if scenario == "dead":
    raise SystemExit(17)
if scenario == "hang":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    time.sleep(8)
    raise SystemExit(18)
if scenario == "malformed":
    print("{not json", flush=True)
    raise SystemExit(0)

send({"QMP": {"version": {"qemu": {"major": 10, "minor": 0, "micro": 0},
                            "package": "fixture"}, "capabilities": []}})
running = False
for line in sys.stdin:
    request = json.loads(line)
    command, tag = request["execute"], request["id"]
    if command != "query-blockstats" or not running:
        with (fixture / "commands").open("a") as trace:
            print(command, file=trace)
    result = {}
    if command == "query-kvm":
        if scenario == "stale":
            tag = "not-the-request-id"
        elif scenario == "previous-id":
            tag -= 1
        if scenario == "qmp-error":
            send({"id": tag, "error": {"class": "GenericError", "desc": "query failed"}})
            continue
        result = {"present": True, "enabled": scenario != "disabled"}
    elif command == "query-cpus-fast":
        result = [{"cpu-index": 0}, {"cpu-index": 0 if scenario == "duplicate-cpu" else 1}]
    elif command == "query-status":
        active = running and scenario != "stuck"
        initial = "paused" if scenario == "paused" else "prelaunch"
        result = {"status": "running" if active else initial, "running": active, "singlestep": False}
        if not running:
            if scenario in ("already-running", "running-flag"):
                result["running"] = True
            if scenario in ("already-running", "running-status"):
                result["status"] = "running"
    elif command == "query-blockstats":
        # Nonzero baseline and background I/O on another drive must never suffice.
        delta = 4096 if running and scenario != "no-io" else 0
        result = [{"device": "other", "stats": {"rd_bytes": 2048 if running else 0}},
                  {"device": "probe_disk", "stats": {"rd_bytes": 512 + delta}}]
    elif command == "cont":
        running = True
        send({"event": "RESUME", "timestamp": {"seconds": 1, "microseconds": 0}})
    elif command not in ("qmp_capabilities", "quit"):
        raise SystemExit("unexpected QMP command")
    if command == "quit" or (command == "cont" and scenario == "premature-shutdown"):
        send({"event": "SHUTDOWN", "data": {"guest": False, "reason": "host-qmp-quit"},
              "timestamp": {"seconds": 2, "microseconds": 0}})
    send({"id": tag, "return": result})
    if command == "quit":
        if scenario == "failed-exit":
            raise SystemExit(19)
        break
