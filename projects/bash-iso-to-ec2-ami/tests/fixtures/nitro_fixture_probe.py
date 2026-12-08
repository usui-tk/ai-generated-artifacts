#!/usr/bin/env python3
"""Expose guest test inputs and observations without touching the host boot files."""

import argparse
import json
from pathlib import Path
import runpy
import sys
from types import SimpleNamespace


PROJECT = Path(__file__).resolve().parents[2]
GUEST = PROJECT / "guest"
TRANSITION = PROJECT / "profiles" / "azure-linux-4.0" / "kernel_transition.py"
TRANSITION_OPERATIONS = {"checkpoint", "stage", "commit", "rollback", "confirm"}
TRANSITION_READS = (
    "read_boot_config", "verify_files", "run", "stage_kernel_image",
    "build_target", "verify_ena",
)
TRANSITION_WRITES = ("atomic_text", "write_state")


def observe_transition(guest, request, action):
    calls = []
    responses = request["responses"]

    def record(name):
        def instrument(*args, **kwargs):
            offset = sum(record["name"] == name for record in calls)
            calls.append({"name": name, "args": list(args), "kwargs": kwargs})
            if name in TRANSITION_WRITES:
                return None
            sequence = responses.get(name, [])
            if offset >= len(sequence):
                raise RuntimeError(f"unexpected call to {name}")
            answer = sequence[offset]
            if "error" in answer:
                raise ValueError(answer["error"])
            return answer["value"]
        return instrument

    release = request["running_release"]
    settings = {name: record(name) for name in TRANSITION_READS + TRANSITION_WRITES}
    settings["platform"] = SimpleNamespace(release=lambda: release)
    check = guest["checkpoint"].__globals__["CHECK"]
    settings["CHECK"] = {**check, "assess": record("assess")}
    state = request["state"]
    arguments = SimpleNamespace(**request.get("arguments", {}))
    name = {
        "checkpoint": "checkpoint", "stage": "stage", "commit": "change_default",
        "rollback": "change_default", "confirm": "confirm_default",
    }[action]
    function = guest[name]
    # Every action runs in a fresh process with all file mutations and commands mocked.
    function.__globals__.update(settings)
    result = error = None
    try:
        if action in {"checkpoint", "stage"}:
            result = function(arguments, state)
        elif action in {"commit", "rollback"}:
            result = function(state, action)
        else:
            result = function(state)
    except ValueError as exc:
        error = {"type": type(exc).__name__, "message": str(exc)}
    print(json.dumps({"result": result, "state": state, "error": error, "calls": calls},
                     default=str))
    return 1 if error else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=sorted(TRANSITION_OPERATIONS | {"assess", "candidate"}))
    args = parser.parse_args()
    request = json.load(sys.stdin)
    if args.action == "assess":
        root = Path(request["root"]).resolve()
        if root == Path("/") or not root.is_dir():
            parser.error("assess needs a temporary guest root")
        preflight = runpy.run_path(str(GUEST / "nitro_preflight.py"))
        print(json.dumps(preflight["assess"](root, request["kernel_release"], ena=request["ena"])))
        return 0

    guest = runpy.run_path(str(TRANSITION))
    if args.action == "candidate":
        candidate = guest["candidate_config"](request["config"], request["kernel_release"])
        parse = guest["CHECK"]["read_grub"]
        print(json.dumps({"candidate": candidate, "entries": parse(candidate)[1],
                          "previous_entries": parse(request["config"])[1]}))
        return 0

    return observe_transition(guest, request, args.action)


if __name__ == "__main__":
    sys.exit(main())
