#!/usr/bin/env python3
"""Stage and explicitly select an Azure Linux 4 ISO kernel with verified ENA."""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import runpy
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
# The installed guest kit keeps its established filenames.
if Path(__file__).name == "kernel-transition.py":
    NITRO_PREFLIGHT = HERE / "nitro-preflight.py"
else:
    NITRO_PREFLIGHT = HERE.parents[1] / "guest" / "nitro_preflight.py"
CHECK = runpy.run_path(str(NITRO_PREFLIGHT))
BOOT = Path("/boot")
CONFIG = BOOT / "grub2/grub.cfg"
STATE = Path("/var/lib/iso-ami/kernel-transition")
ENA_EVIDENCE = STATE.parent / "ena.json"
SECURE_BOOT = Path("/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c")
SHA256 = re.compile(r"[0-9a-f]{64}")
VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+")


def run(arguments, *, timeout=120):
    return subprocess.run(arguments, check=True, text=True, stdout=subprocess.PIPE,
                          timeout=timeout, env={**os.environ, "LC_ALL": "C"}).stdout


def os_identity(paths=(Path("/etc/os-release"), Path("/usr/lib/os-release"))):
    for path in paths:
        try:
            contents = path.read_text(encoding="utf-8")
        except FileNotFoundError:
            continue
        values = {}
        for line in contents.splitlines():
            key, separator, value = line.partition("=")
            if separator and key in {"ID", "VERSION_ID"}:
                tokens = shlex.split(value)
                if len(tokens) != 1:
                    raise ValueError(f"invalid {key} in {path}")
                values[key] = tokens[0]
        return values
    raise ValueError("cannot read the guest operating-system identity")


def require_platform():
    version = os_identity()
    if os.geteuid() != 0 or platform.machine() != "x86_64" or version.get("ID") != "azurelinux" or version.get("VERSION_ID") != "4.0":
        raise ValueError("run as root in an Azure Linux 4 x86_64 guest")
    if not Path("/sys/firmware/efi").is_dir() or Path("/.autorelabel").exists():
        raise ValueError("boot in UEFI and complete the guest SELinux relabel first")
    # Microsoft's ISO currently has no supported Secure Boot trust route for this ENA build.
    if SECURE_BOOT.exists():
        if SECURE_BOOT.read_bytes()[4:] != b"\x00":
            raise ValueError("this kernel transition does not qualify Secure Boot")
    lockdown = Path("/sys/kernel/security/lockdown")
    if lockdown.exists() and "[none]" not in lockdown.read_text():
        raise ValueError("active kernel lockdown is unsupported for this ENA transition")
    if run(["findmnt", "-n", "-o", "TARGET", "--target", str(BOOT)]).strip() != str(BOOT):
        raise ValueError("mount the ISO-installed separate /boot partition before operating")


def regular(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022 or not info.st_size:
        raise ValueError(f"unsafe or empty root-owned file: {path}")
    return info


def digest(path):
    regular(path)
    checksum = hashlib.sha256()
    with path.open("rb") as data:
        for chunk in iter(lambda: data.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def durable_rename(source, destination):
    with source.open("rb") as file:
        os.fsync(file.fileno())
    os.replace(source, destination)
    fd = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def atomic_text(destination, content):
    original = regular(destination) if destination.exists() or destination.is_symlink() else None
    fd, temporary = tempfile.mkstemp(prefix=".iso-ami-", dir=destination.parent)
    path = Path(temporary)
    try:
        with os.fdopen(fd, "w") as file:
            if original:
                os.fchmod(file.fileno(), stat.S_IMODE(original.st_mode))
            file.write(content)
        if original and destination == CONFIG and run(["getenforce"]).strip() in {"Enforcing", "Permissive"}:
            run(["matchpathcon", "-V", str(destination)])
            run(["chcon", "--reference", str(destination), str(path)])
        durable_rename(path, destination)
    finally:
        path.unlink(missing_ok=True)


def state_lock():
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = STATE.lstat()
    parent = STATE.parent.lstat()
    if (not stat.S_ISDIR(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o700 or info.st_uid != 0
            or not stat.S_ISDIR(parent.st_mode) or parent.st_uid != 0 or parent.st_mode & 0o022
            or STATE.resolve() != STATE):
        raise ValueError("kernel transition state directory must be private, root-owned and non-symlinked")
    fd = os.open(STATE / "lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return os.fdopen(fd, "rb")
    except BaseException:
        os.close(fd)
        raise


def load_state():
    path = STATE / "transaction.json"
    if not path.exists() and not path.is_symlink():
        return None
    regular(path)
    value = json.loads(path.read_text())
    if value["schema"] != 1 or value["status"] not in {"checkpointed", "staged", "committed", "rolled_back"}:
        raise ValueError("invalid transaction state")
    return value


def write_state(value):
    atomic_text(STATE / "transaction.json", json.dumps(value, indent=2) + "\n")


def inspect_boot(config, release, *, image=None, ena=None):
    with tempfile.NamedTemporaryFile(mode="w", prefix="grub-", dir=STATE) as staged:
        staged.write(config)
        staged.flush()
        run(["grub2-script-check", staged.name])
        report = CHECK["assess"](Path("/"), release, grub_config=Path(staged.name), initramfs=image, ena=ena)
    if not report["ready"]:
        raise ValueError("boot readiness failed: " + "; ".join(report["errors"]))
    return report


def candidate_config(config, target):
    header, (primary, rescue, *_) = CHECK["read_grub"](config)
    current = primary["release"]
    if current == target:
        raise ValueError("target must be different from the current default")

    def retarget(entry):
        return entry["text"].replace(f"linux /vmlinuz-{current} ", f"linux /vmlinuz-{target} ").replace(
            f"initrd /initramfs-{current}.img\n", f"initrd /initramfs-{target}.img\n")

    fallback = primary["text"].replace('menuentry "Azure Linux"', f'menuentry "Azure Linux (rollback {current})"', 1)
    return header + retarget(primary) + retarget(rescue) + fallback + CHECK["FIRMWARE_ENTRY"]


def verify_ena(release, version, source_sha256):
    fd, temporary = tempfile.mkstemp(prefix="ena-", dir=STATE)
    os.close(fd)
    path = Path(temporary)
    try:
        run(["bash", str(HERE / "ena.sh"), "--verify", "--kernel-release", release,
             "--version", version, "--sha256", source_sha256, "--evidence", str(path)])
        result = json.loads(path.read_text())
        if not (result["kernel_release"] == release and result["source_sha256"] == source_sha256
                and isinstance(result["matched_symbol_crcs"], int) and result["matched_symbol_crcs"] > 0
                and SHA256.fullmatch(result["module_sha256"])):
            raise ValueError("ENA verification did not report the target and module digest")
        return result
    finally:
        path.unlink(missing_ok=True)


def verify_files(config, release, version, source_sha256, *, ena_in_image):
    if not CHECK["RELEASE"].fullmatch(release):
        raise ValueError("invalid stored kernel release")
    ena = verify_ena(release, version, source_sha256)["module_sha256"]
    boot = inspect_boot(config, release, ena=ena if ena_in_image else None)
    return {"kernel_sha256": digest(BOOT / f"vmlinuz-{release}"),
            "initramfs_sha256": digest(BOOT / f"initramfs-{release}.img"), "ena_sha256": ena, "boot": boot}


def build_target(release, version, source_sha256, config):
    # kernel_postinst runs DKMS autoinstall internally without the CLI's global post-transaction hook.
    sources = sorted(path for path in Path("/var/lib/dkms").glob("*/*/source") if path.is_symlink() or path.exists())
    if sources != [Path(f"/var/lib/dkms/ena/{version}/source")]:
        raise ValueError("automatic staging supports only the previously registered, pinned ENA DKMS source")
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW
    with os.fdopen(os.open("/run/lock/iso-ami-ena.lock", flags, 0o600), "rb") as lock:
        info = os.fstat(lock.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError("unsafe ENA lock file")
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(["dkms", "kernel_postinst", "-k", release], timeout=1800)
        run(["depmod", "-a", release])
    ena = verify_ena(release, version, source_sha256)["module_sha256"]
    controller, core = CHECK["kernel_config"](Path("/"), release)
    drivers = ["ena"]
    if controller == "m":
        drivers.append("nvme")
    if core == "m":
        drivers.append("nvme_core")
    fd, filename = tempfile.mkstemp(prefix=".iso-ami-initramfs-", dir=BOOT)
    os.close(fd)
    image = Path(filename)
    try:
        run(["dracut", "--force", "--no-hostonly", "--add-drivers", " ".join(drivers), str(image), release], timeout=600)
        inspect_boot(config, release, image=image, ena=ena)
        destination = BOOT / f"initramfs-{release}.img"
        if destination.exists() or destination.is_symlink():
            regular(destination)
        durable_rename(image, destination)
        if run(["getenforce"]).strip() in {"Enforcing", "Permissive"}:
            run(["restorecon", "-F", str(destination)])
            run(["matchpathcon", "-V", str(destination)])
    finally:
        image.unlink(missing_ok=True)


def read_boot_config():
    regular(CONFIG)
    return CONFIG.read_text()


def stage_kernel_image(target):
    source = Path(f"/usr/lib/modules/{target}/vmlinuz")
    checksum = digest(source)
    destination = BOOT / f"vmlinuz-{target}"
    if destination.exists() or destination.is_symlink():
        if digest(destination) != checksum:
            raise ValueError("target /boot kernel differs from the package kernel image")
        return
    fd, temporary = tempfile.mkstemp(prefix=".iso-ami-vmlinuz-", dir=BOOT)
    path = Path(temporary)
    try:
        with os.fdopen(fd, "wb") as output, source.open("rb") as input_file:
            shutil.copyfileobj(input_file, output)
        if digest(path) != checksum:
            raise ValueError("package kernel image changed while copying to /boot")
        durable_rename(path, destination)
        if run(["getenforce"]).strip() in {"Enforcing", "Permissive"}:
            run(["restorecon", "-F", str(destination)])
            run(["matchpathcon", "-V", str(destination)])
    finally:
        path.unlink(missing_ok=True)


def checkpoint(args, existing):
    before = read_boot_config()
    current = platform.release()
    if not VERSION.fullmatch(args.ena_version) or not SHA256.fullmatch(args.ena_sha256):
        raise ValueError("exact ENA version and pinned source SHA-256 required")
    if existing and existing["status"] == "staged":
        raise ValueError("there is already a staged transition; commit or roll back that transaction")
    if existing and existing["status"] == "committed" and existing.get("confirmed_release") != current:
        raise ValueError("first boot and confirm the committed default or roll back the preceding transition")
    old = verify_files(before, current, args.ena_version, args.ena_sha256, ena_in_image=False)
    existing_boot = {"schema": 1, "status": "checkpointed", "previous_release": current,
                     "previous_config": before, "previous_evidence": old,
                     "ena_version": args.ena_version, "ena_sha256": args.ena_sha256}
    if existing and existing["status"] == "checkpointed" and existing != existing_boot:
        raise ValueError("the protected boot choice has changed since the checkpoint")
    write_state(existing_boot)
    return existing_boot


def stage(args, existing):
    if not existing or existing["status"] != "checkpointed":
        raise ValueError("take a checkpoint of the running default before installing update RPMs")
    if not CHECK["RELEASE"].fullmatch(args.kernel_release):
        raise ValueError("exact target x86_64 kernel release required")
    before = read_boot_config()
    current = platform.release()
    if (current != existing["previous_release"] or before != existing["previous_config"]
            or args.ena_version != existing["ena_version"] or args.ena_sha256 != existing["ena_sha256"]):
        raise ValueError("running default, GRUB configuration or ENA pin differs from the checkpoint")
    old = verify_files(before, current, args.ena_version, args.ena_sha256, ena_in_image=False)
    if old != existing["previous_evidence"]:
        raise ValueError("the checkpointed kernel or its boot artifacts changed during package preparation")
    target = args.kernel_release
    after = candidate_config(before, target)
    run(["rpm", "-q", f"kernel-core-{target}", f"kernel-devel-{target}"])
    stage_kernel_image(target)
    build_target(target, args.ena_version, args.ena_sha256, after)
    new = verify_files(after, target, args.ena_version, args.ena_sha256, ena_in_image=True)
    if read_boot_config() != before or verify_files(before, current, args.ena_version, args.ena_sha256, ena_in_image=False) != old:
        raise ValueError("the previous boot choice or its files changed during staging")
    state = {"schema": 1, "status": "staged", "previous_release": current, "target_release": target,
             "previous_config": before, "target_config": after, "previous_evidence": old,
             "target_evidence": new, "ena_version": args.ena_version, "ena_sha256": args.ena_sha256}
    write_state(state)
    return state


def change_default(state, action):
    if not state:
        raise ValueError("there is no staged kernel transition")
    forward = action == "commit"
    if forward and state["status"] not in {"staged", "committed"}:
        raise ValueError("stage the checkpointed or rolled-back transaction before committing")
    before, after = state["previous_config"], state.get("target_config")
    active = read_boot_config()
    if active not in (before, after):
        raise ValueError("GRUB configuration changed outside the recorded transition")
    release = state["target_release"] if forward else state["previous_release"]
    selected = after if forward else before
    saved = state["target_evidence"] if forward else state["previous_evidence"]
    actual = verify_files(selected, release, state["ena_version"], state["ena_sha256"], ena_in_image=forward)
    if actual != saved or read_boot_config() != active:
        raise ValueError("staged boot artifacts or configuration changed; refusing to change the default")
    if forward:
        # Rollback must remain available until the new kernel is proven on a subsequent boot.
        previous = verify_files(before, state["previous_release"], state["ena_version"], state["ena_sha256"], ena_in_image=False)
        if previous != state["previous_evidence"]:
            raise ValueError("the previous boot artifacts are no longer a verified fallback")
    if active != selected:
        if read_boot_config() != active:
            raise ValueError("GRUB configuration changed during verification")
        atomic_text(CONFIG, selected)
    if read_boot_config() != selected:
        raise ValueError("boot default readback failed; inspect GRUB before rebooting")
    new_status = "committed" if forward else "rolled_back"
    if state["status"] != new_status:
        state.pop("confirmed_release", None)
    state["status"] = new_status
    write_state(state)
    return state


def confirm_default(state):
    if not state or state["status"] not in {"committed", "rolled_back"}:
        raise ValueError("commit or roll back a staged transition before confirming a boot")
    prefix = "target" if state["status"] == "committed" else "previous"
    release, config = state[f"{prefix}_release"], state[f"{prefix}_config"]
    if platform.release() != release or read_boot_config() != config:
        raise ValueError("the running kernel and boot default must both match the selected transition entry")
    actual = verify_files(config, release, state["ena_version"], state["ena_sha256"], ena_in_image=prefix == "target")
    boot = CHECK["assess"](Path("/"), release)
    if actual != state[f"{prefix}_evidence"] or not boot["ready"]:
        raise ValueError("post-boot verification no longer matches the selected recorded artifacts")
    evidence = verify_ena(release, state["ena_version"], state["ena_sha256"])
    if evidence["module_sha256"] != actual["ena_sha256"]:
        raise ValueError("effective ENA module changed during post-boot verification")
    atomic_text(ENA_EVIDENCE, json.dumps(evidence, indent=2) + "\n")
    state["confirmed_release"] = release
    write_state(state)
    return state


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    checkpoint_parser = sub.add_parser("checkpoint")
    stage_parser = sub.add_parser("stage")
    stage_parser.add_argument("--kernel-release", required=True)
    for command in (checkpoint_parser, stage_parser):
        command.add_argument("--ena-version", required=True)
        command.add_argument("--ena-sha256", required=True)
    for command in (checkpoint_parser, stage_parser, sub.add_parser("commit"), sub.add_parser("rollback"), sub.add_parser("confirm")):
        command.add_argument("--apply", action="store_true", required=True)
    sub.add_parser("status")
    args = parser.parse_args()
    try:
        require_platform()
        with state_lock():
            current = load_state()
            if args.action == "checkpoint":
                current = checkpoint(args, current)
            elif args.action == "stage":
                current = stage(args, current)
            elif args.action in {"commit", "rollback"}:
                current = change_default(current, args.action)
            elif args.action == "confirm":
                current = confirm_default(current)
            result = {"status": current["status"] if current else "none", "running_release": platform.release(),
                      "default_release": CHECK["read_grub"](read_boot_config())[1][0]["release"]}
            if current:
                result.update({key: current.get(key) for key in ("previous_release", "target_release", "target_evidence")})
                result["confirmed_release"] = current.get("confirmed_release")
            print(json.dumps(result, indent=2))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(f"kernel-transition: {error}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
