#!/usr/bin/env python3
"""Read-only readiness checks for the Azure Linux 4 ISO's static GRUB layout."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import subprocess
import sys
import tempfile


RELEASE = re.compile(r"[0-9][A-Za-z0-9._+-]*\.x86_64")
DEVICE = re.compile(r"(?:UUID|PARTUUID|LABEL|PARTLABEL)=[A-Za-z0-9][A-Za-z0-9_.:+-]*"
                    r"|/dev/disk/by-(?:uuid|partuuid|label|partlabel)/[A-Za-z0-9][A-Za-z0-9_.:+-]*"
                    r"|/dev/mapper/(?!control(?:$|/))[A-Za-z0-9][A-Za-z0-9_.+-]*")
GRUB_HEADER = re.compile(
    r"set default=0\nset timeout=[0-9]{1,3}\n"
    r"serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1\n"
    r"terminal_output console serial\nterminal_input console serial\n\n"
)
GRUB_ENTRY = re.compile(
    r'menuentry "Azure Linux(?P<title> \(rescue\)| \(rollback [A-Za-z0-9._+-]+\))?" \{\n'
    r"    search --no-floppy --fs-uuid --set=root (?P<boot_id>[A-Za-z0-9-]+)\n"
    r"    linux /vmlinuz-(?P<release>[A-Za-z0-9._+-]+) (?P<cmdline>[^\n]+)\n"
    r"    initrd /initramfs-(?P=release)\.img\n\}\n\n"
)
FIRMWARE_ENTRY = 'menuentry "UEFI Firmware Settings" --id "uefi-firmware" {\n    fwsetup\n}\n'
EFI_STUB = ("search --no-floppy --root-dev-only --fs-uuid --set=dev {boot_id}\n"
            "set prefix=($dev)/grub2\nexport $prefix\nconfigfile $prefix/grub.cfg\n")


def rooted(root, name):
    path = (root / name.lstrip("/")).resolve()
    if root not in path.parents:
        raise ValueError(f"path escapes guest root: {name}")
    return path


def read_grub(config):
    header = GRUB_HEADER.match(config)
    if not header:
        raise ValueError("unsupported GRUB default or serial layout")
    offset = header.end()
    entries = []
    while entry := GRUB_ENTRY.match(config, offset):
        fields = entry.groupdict()
        if not RELEASE.fullmatch(fields["release"]):
            raise ValueError("unsupported kernel in GRUB entry")
        if fields["title"] is None and entries:
            raise ValueError("more than one primary GRUB entry")
        if fields["title"] and fields["title"].startswith(" (rollback "):
            if fields["title"] != f" (rollback {fields['release']})":
                raise ValueError("rollback GRUB entry name and kernel differ")
        # The factory boot script contains no command substitutions or GRUB globals.
        if not re.fullmatch(r"[A-Za-z0-9_.:/,=+ @%-]+", fields["cmdline"]):
            raise ValueError("unsupported characters in GRUB kernel arguments")
        if fields["boot_id"] != (entries[0]["boot_id"] if entries else fields["boot_id"]):
            raise ValueError("GRUB entries use different boot filesystems")
        fields["text"] = entry[0]
        entries.append(fields)
        offset = entry.end()
    if (len(entries) not in (2, 3) or entries[0]["title"] is not None
            or entries[1]["title"] != " (rescue)" or entries[1]["release"] != entries[0]["release"]
            or (len(entries) == 3 and (entries[2]["title"] is None
                                     or not entries[2]["title"].startswith(" (rollback ")))
            or config[offset:] != FIRMWARE_ENTRY):
        raise ValueError("unsupported GRUB entries; expected Azure Linux ISO static GRUB")
    return header[0], entries


def fstab_root(text):
    roots = []
    for number, line in enumerate(text.splitlines(), 1):
        fields = line.split("#", maxsplit=1)[0].split()
        if not fields:
            continue
        if not 4 <= len(fields) <= 6:
            raise ValueError(f"malformed fstab record on line {number}")
        source, mountpoint = fields[:2]
        if source.startswith("/dev/") and not DEVICE.fullmatch(source):
            raise ValueError(f"non-portable fstab block device on line {number}")
        if mountpoint == "/":
            if not DEVICE.fullmatch(source):
                raise ValueError("root mount in fstab requires a stable local block identifier")
            roots.append(source)
    if len(roots) != 1:
        raise ValueError("fstab must contain exactly one root mount")
    return roots[0]


def cmdline_root(cmdline):
    words = shlex.split(cmdline, comments=False)
    roots = [word.removeprefix("root=") for word in words if word.startswith("root=")]
    if len(roots) != 1 or not DEVICE.fullmatch(roots[0]):
        raise ValueError("kernel arguments require exactly one stable root= identifier")
    if not any(re.fullmatch(r"console=ttyS0(?:,[0-9]+(?:[neo][5-8])?)?", word) for word in words):
        raise ValueError("kernel arguments do not enable the x86 EC2 serial console ttyS0")
    return roots[0]


def run(command, *, text=True, timeout=120):
    return subprocess.run(command, check=True, capture_output=True, text=text, timeout=timeout,
                          env={**os.environ, "LC_ALL": "C"}).stdout


def root_device(spec):
    if spec.startswith("/dev/"):
        path = Path(spec)
    else:
        tag, value = spec.split("=", 1)
        path = Path("/dev/disk") / f"by-{tag.lower()}" / value
    resolved = path.resolve(strict=True)
    if not resolved.is_block_device():
        raise ValueError(f"root identifier is not a block device: {spec}")
    return resolved


def same_root(first, second, *, live):
    if first == second:
        return True
    if not live:
        return False
    return root_device(first) == root_device(second)


def kernel_config(root, release):
    flags = {}
    for name in (f"/boot/config-{release}", f"/usr/lib/modules/{release}/config"):
        path = rooted(root, name)
        if path.is_file():
            current = dict(re.findall(r"^(CONFIG_(?:BLK_DEV_NVME|NVME_CORE))=([ymn])$", path.read_text(), re.M))
            if flags and flags != current:
                raise ValueError("installed NVMe kernel configurations disagree")
            flags = current
    controller, core = flags.get("CONFIG_BLK_DEV_NVME"), flags.get("CONFIG_NVME_CORE")
    if (controller, core) not in {("y", "y"), ("m", "y"), ("m", "m")}:
        raise ValueError("target kernel configuration does not prove NVMe controller and core support")
    return controller, core


def image_module_paths(listing, release, module):
    regex = re.compile(r"(?<!\S)((?:usr/)?lib/modules/" + re.escape(release)
                       + r"/(?:[A-Za-z0-9_.+-]+/)*" + module + r"\.ko(?:\.(?:gz|xz|zst))?)(?=\s|$)")
    return sorted(set(regex.findall(listing)))


def assess(root, release, *, grub_config=None, initramfs=None, ena=None):
    result = {"schema": 1, "kernel_release": release, "ready": False, "checks": {}, "errors": []}
    live = root == Path("/")
    check_live_boot = live and grub_config is None
    checks = result["checks"]
    try:
        root_spec = fstab_root(rooted(root, "/etc/fstab").read_text())
        checks["fstab"] = {"root": root_spec, "portable": True}
        config_path = grub_config or rooted(root, "/boot/grub2/grub.cfg")
        _, entries = read_grub(config_path.read_text())
        selected = entries[0]
        if selected["release"] != release:
            raise ValueError("boot default does not match the selected kernel")
        selected_root = cmdline_root(selected["cmdline"])
        if not same_root(root_spec, selected_root, live=live):
            raise ValueError("fstab and the GRUB boot default specify different roots")
        esp_stub = rooted(root, "/boot/efi/EFI/BOOT/grub.cfg")
        esp_bootloader = rooted(root, "/boot/efi/EFI/BOOT/BOOTX64.EFI")
        expected_stub = EFI_STUB.format(boot_id=selected["boot_id"])
        if (esp_stub.read_text() != expected_stub or not esp_bootloader.is_file() or not esp_bootloader.stat().st_size):
            raise ValueError("ESP fallback is missing or its GRUB stub differs from the selected boot filesystem")
        for vendor in ("azurelinux", "fedora"):
            stub = rooted(root, f"/boot/efi/EFI/{vendor}/grub.cfg")
            if stub.is_file() and stub.read_text() != expected_stub:
                raise ValueError(f"the EFI {vendor} boot path disagrees with the fallback GRUB stub")
        if live:
            mounted = run(["findmnt", "-n", "-o", "SOURCE", "--mountpoint", "/"]).strip()
            if not mounted.startswith("/dev/") or root_device(root_spec) != root_device(mounted):
                raise ValueError("the mounted root device differs from the selected stable identifier")
            if run(["findmnt", "-n", "-o", "UUID", "--mountpoint", "/boot"]).strip() != selected["boot_id"]:
                raise ValueError("the mounted /boot UUID differs from GRUB's search path")
            if run(["findmnt", "-n", "-o", "FSTYPE", "--mountpoint", "/boot/efi"]).strip() != "vfat":
                raise ValueError("the EFI system partition is not mounted as vfat")
        if check_live_boot:
            running_root = cmdline_root(Path("/proc/cmdline").read_text())
            if not same_root(root_spec, running_root, live=True):
                raise ValueError("running kernel and the persistent boot default use different roots")
        vmlinuz = rooted(root, f"/boot/vmlinuz-{release}")
        image = initramfs or rooted(root, f"/boot/initramfs-{release}.img")
        if not vmlinuz.is_file() or not vmlinuz.stat().st_size or not image.is_file() or not image.stat().st_size:
            raise ValueError("kernel or initramfs for the selected boot entry is missing")
        checks["boot"] = {"layout": "azure-linux-iso-static-grub", "root": selected_root,
                          "serial": "ttyS0", "esp_fallback_checked": True,
                          "running_cmdline_checked": check_live_boot}
        controller, core = kernel_config(root, release)
        listing = None
        if "m" in (controller, core) or ena:
            listing = run(["lsinitrd", str(image)])
        if controller == "m" and not image_module_paths(listing, release, "nvme"):
            raise ValueError("selected initramfs does not contain the target NVMe controller module")
        if core == "m" and not image_module_paths(listing, release, "nvme[-_]core"):
            raise ValueError("selected initramfs does not contain the target NVMe core module")
        checks["nvme"] = {"controller": "built-in" if controller == "y" else "initramfs",
                          "core": "built-in" if core == "y" else "initramfs"}
        if ena:
            candidates = image_module_paths(listing, release, "ena")
            if len(candidates) != 1:
                raise ValueError("selected initramfs must contain exactly one target ENA module")
            content = run(["lsinitrd", "-f", candidates[0], str(image)], text=False)
            if not content or hashlib.sha256(content).hexdigest() != ena:
                raise ValueError("ENA module in the initramfs differs from the effective DKMS module")
            checks["ena_initramfs"] = {"module": candidates[0], "sha256": ena}
        result["ready"] = True
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        result["errors"].append(str(error))
    return result


def atomic_json(destination, result):
    fd, name = tempfile.mkstemp(prefix=".nitro-preflight-", dir=destination.parent)
    try:
        with os.fdopen(fd, "w") as output:
            json.dump(result, output, indent=2)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(name, destination)
    finally:
        Path(name).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path("/"))
    parser.add_argument("--kernel-release")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    root = args.root.resolve()
    release = args.kernel_release or (platform.release() if root == Path("/") else "")
    if not root.is_dir() or not RELEASE.fullmatch(release):
        parser.error("a guest root and exact x86_64 kernel release are required; mounted roots need --kernel-release")
    if root == Path("/") and release != platform.release():
        parser.error("live verification requires the running kernel release")
    result = assess(root, release)
    if args.output:
        atomic_json(args.output, result)
    else:
        print(json.dumps(result, indent=2))
    sys.exit(0 if result["ready"] else 1)


if __name__ == "__main__":
    main()
