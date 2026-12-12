# Purpose: Observe a real KVM firmware boot up to the first NVMe read over QMP.
# Prerequisites: Linux, Python 3.9+, a trusted x86_64 QEMU executable and paired OVMF files.
# Usage examples: Invoked by host-check --verify-nested-kvm and the EC2 build presets.
# Known limitations: This does not start an OS or verify internal guest networking.
# AI generation info: OpenAI Codex, 2026-12-12.

import argparse
import json
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import tempfile
import time


class ProbeError(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise ProbeError(reason)


class Monitor:
    """One bounded, correlated QMP request at a time, skipping asynchronous events."""

    def __init__(self, proc, deadline):
        self.proc = proc
        self.deadline = deadline
        self.pending = b""
        self.seq = 0

    def remaining(self):
        seconds = self.deadline - time.monotonic()
        require(seconds > 0, "kvm-probe-timeout")
        return seconds

    def receive(self):
        while b"\n" not in self.pending:
            require(select.select([self.proc.stdout], [], [], self.remaining())[0], "kvm-probe-timeout")
            part = os.read(self.proc.stdout.fileno(), 16384)
            require(part, "kvm-qemu-exited")
            self.pending += part
            require(len(self.pending) <= 1048576, "kvm-qmp-oversize")
        line, self.pending = self.pending.split(b"\n", 1)
        obj = json.loads(line)
        require(isinstance(obj, dict), "kvm-qmp-invalid")
        return obj

    def command(self, name):
        self.seq += 1
        data = json.dumps({"execute": name, "id": self.seq}).encode() + b"\n"
        self.proc.stdin.write(data)
        self.proc.stdin.flush()
        while True:
            self.remaining()
            obj = self.receive()
            if "event" in obj and "id" not in obj and "return" not in obj and "error" not in obj:
                if (name == "quit" and obj["event"] == "SHUTDOWN" and
                        obj.get("data", {}).get("reason") == "host-qmp-quit" and
                        obj["data"].get("guest") is False):
                    continue
                require(obj["event"] not in ("SHUTDOWN", "GUEST_PANICKED", "BLOCK_IO_ERROR"),
                        "kvm-guest-stopped")
                continue
            require(type(obj.get("id")) is int and obj["id"] == self.seq, "kvm-qmp-id")
            require("return" in obj and "error" not in obj, "kvm-qmp-command")
            return obj["return"]

    def read_bytes(self):
        disks = self.command("query-blockstats")
        require(isinstance(disks, list), "kvm-blockstats-invalid")
        values = [d["stats"]["rd_bytes"] for d in disks if d.get("device") == "probe_disk"]
        require(len(values) == 1 and type(values[0]) is int and values[0] >= 0, "kvm-nvme-missing")
        return values[0]


def qemu_command(exe):
    # Never give this VM a host disk, network, installation ISO or a TCG fallback.
    return [
        exe, "-machine", "q35", "-accel", "kvm", "-cpu", "host", "-smp", "2", "-m", "512",
        "-S", "-nodefaults", "-display", "none", "-nic", "none", "-monitor", "none",
        "-serial", "none", "-no-reboot", "-no-shutdown", "-qmp", "stdio",
        "-drive", "if=pflash,format=raw,unit=0,readonly=on,file=code.fd",
        "-drive", "if=pflash,format=raw,unit=1,file=vars.fd",
        "-drive", "if=none,id=probe_disk,format=raw,file=nvme.raw",
        "-device", "nvme,drive=probe_disk,serial=ISOAMIPROBE,bootindex=1",
    ]


def stage(directory, code, variables):
    for source, name in [(code, "code.fd"), (variables, "vars.fd")]:
        require(source.is_file() and 0 < source.stat().st_size <= 64 * 1024 * 1024, "kvm-ovmf-invalid")
        shutil.copyfile(source, directory / name)
    with (directory / "nvme.raw").open("xb") as disk:
        disk.truncate(32 * 1024 * 1024)


def boot(monitor, result):
    result["phase"] = "greeting"
    hello = monitor.receive()
    require(isinstance(hello["QMP"]["version"]["qemu"], dict), "kvm-qmp-invalid")
    monitor.command("qmp_capabilities")
    result["phase"] = "accelerator"
    accel = monitor.command("query-kvm")
    require(accel.get("present") is True and accel.get("enabled") is True, "kvm-not-enabled")
    result["kvm_enabled"] = True
    result["phase"] = "prelaunch"
    state = monitor.command("query-status")
    require(state.get("running") is False and state.get("status") in ("prelaunch", "paused"),
            "kvm-not-paused")
    cpus = monitor.command("query-cpus-fast")
    require(isinstance(cpus, list) and len(cpus) == 2 and
            all(type(c.get("cpu-index")) is int for c in cpus) and
            {c["cpu-index"] for c in cpus} == {0, 1}, "kvm-vcpu-mismatch")
    result["vcpus"] = len(cpus)
    before = monitor.read_bytes()
    result["phase"] = "firmware"
    monitor.command("cont")
    while True:
        state = monitor.command("query-status")
        require(state.get("running") is True and state.get("status") == "running", "kvm-not-running")
        current = monitor.read_bytes()
        require(current >= before, "kvm-nvme-counter-reset")
        if current > before:
            result["nvme_read_bytes"] = current - before
            break
        time.sleep(min(0.1, monitor.remaining()))
    result["phase"] = "shutdown"
    monitor.command("quit")


def probe(args, result):
    require(args.qemu.is_absolute() and args.qemu.is_file() and os.access(args.qemu, os.X_OK),
            "kvm-qemu-unavailable")
    with tempfile.TemporaryDirectory(prefix="iso-ami-kvm-") as tmp:
        stage(Path(tmp), args.code, args.vars)
        result["phase"] = "launch"
        with subprocess.Popen(qemu_command(str(args.qemu)), cwd=tmp, start_new_session=True,
                              env={"PATH": os.environ.get("PATH", os.defpath), "LC_ALL": "C"},
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=None) as proc:
            try:
                qmp = Monitor(proc, time.monotonic() + args.timeout)
                boot(qmp, result)
                require(proc.wait(timeout=qmp.remaining()) == 0, "kvm-qemu-failed")
            finally:
                if proc.poll() is None:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    proc.wait()


def interrupted(_signum, _frame):
    raise ProbeError("kvm-probe-interrupted")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("qemu", "code", "vars"):
        parser.add_argument("--" + option, type=Path, required=True)
    parser.add_argument("--timeout", type=int, choices=range(1, 61), default=30)
    args = parser.parse_args()
    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, interrupted)
    os.umask(0o077)
    start = time.monotonic()
    result = {"passed": False, "phase": "staging", "blocker": None, "kvm_enabled": False,
              "machine": "q35", "firmware": "uefi", "vcpus": None, "nvme_read_bytes": 0}
    try:
        probe(args, result)
        result.update(passed=True, phase="complete")
    except ProbeError as exc:
        result["blocker"] = str(exc)
    except subprocess.TimeoutExpired:
        result["blocker"] = "kvm-probe-timeout"
    except (KeyError, TypeError, ValueError, AttributeError, RecursionError):
        result["blocker"] = "kvm-qmp-invalid"
    except OSError:
        result["blocker"] = "kvm-probe-io"
    result["elapsed_ms"] = int((time.monotonic() - start) * 1000)
    print(json.dumps(result, separators=(",", ":")))
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
