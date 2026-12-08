#!/usr/bin/env bash

# Purpose: Upgrade the Azure Linux 4 ISO target from Microsoft's production RPM repository.
# Prerequisites: Root in the Azure Linux 4 x86_64 installer target with official repository access.
# Usage examples: Called inside the installed target by the unattended Kickstart post script.
# Known limitations: Boot staging expects the pinned ISO's separate /boot and static GRUB configuration.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C
umask 022

fail() { printf 'install-repository-packages: %s\n' "$*" >&2; exit 1; }
[[ $# == 0 || ( $# == 1 && $1 == --packages-only ) ]] || fail 'expected no arguments or --packages-only'
(( EUID == 0 )) || fail 'requires root'
[[ $(uname -m) == x86_64 ]] || fail 'requires x86_64'
if ! grep -Eq '^ID="?azurelinux"?$' /etc/os-release || ! grep -Eq '^VERSION_ID="?4\.0"?$' /etc/os-release; then
    fail 'requires Azure Linux 4.0'
fi
assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=../../guest/oci-rpm-install.sh
source "$assets/oci-rpm-install.sh"
state=/var/lib/iso-ami
install -d -m 0755 -- "$state"
work=$(mktemp -d -- "$state/.repository.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
grub=/boot/grub2/grub.cfg
repo=isoami-azurelinux-base
reposdir=/etc/iso-ami/repos
boot_snapshot=''
if (( $# == 0 )); then
    [[ -s $grub && ! -L $grub && -s /boot/efi/EFI/BOOT/BOOTX64.EFI ]] ||
        fail 'the Azure Linux ISO bootloader has not been installed'
    boot_snapshot="$work/boot-grub.cfg"
    cp -- "$grub" "$boot_snapshot"
fi
install -D -m 0644 -- "$assets/azure-linux-base.repo" "$reposdir/azure-linux-base.repo"
install -D -m 0644 -- "$assets/azure-linux-4-signing-key.asc" /etc/pki/rpm-gpg/ISOAMI-azure-linux-4.asc
rpmkeys --import /etc/pki/rpm-gpg/ISOAMI-azure-linux-4.asc

dnf=(dnf5 "--setopt=reposdir=$reposdir" "--repo=$repo" '--disable-plugin=*'
     --setopt=installonly_limit=0 --setopt=localpkg_gpgcheck=1 --setopt=best=1)
if ! command -v jq >/dev/null; then
    "${dnf[@]}" --assumeyes install jq || fail 'cannot install jq from the approved Azure Linux repository'
fi
kernel=$("${dnf[@]}" --assumeyes --refresh repoquery --available --arch=x86_64 --latest-limit=1 \
    --queryformat='%{version}-%{release}.%{arch}\n' kernel ) ||
    fail 'could not query the latest production kernel'
[[ $kernel =~ ^[0-9]+\.[0-9]+\.[0-9]+-[A-Za-z0-9.+_]+\.azl4\.x86_64$ ]] ||
    fail 'the production repository did not resolve exactly one Azure Linux 4 x86_64 kernel'

# Keep the selected ABI fixed across the runtime and development packages.
kernel_names=(kernel kernel-core kernel-modules kernel-modules-core kernel-devel kernel-devel-matched)
exact_packages=()
for name in "${kernel_names[@]}"; do exact_packages+=("$name-$kernel"); done
roots=()
while IFS= read -r name; do
    [[ -z $name || $name == \#* ]] && continue
    [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9.+_-]*$ ]] || fail 'invalid package root'
    [[ $name != kernel-devel-matched ]] || continue
    roots+=("$name")
done < "$assets/packages.txt"
(( ${#roots[@]} > 0 )) || fail 'no Azure Linux package roots'
oci_rpm_resolve "$assets" azure-linux/4.0 "$work" "${dnf[@]}" ||
    fail 'cannot resolve the official OCI-derived RPMs from the approved Azure Linux repository'
mapfile -t oci_packages < "$work/oci-nevras"
"${dnf[@]}" --assumeyes upgrade
"${dnf[@]}" --assumeyes install "${exact_packages[@]}" "${roots[@]}" "${oci_packages[@]}"
rpm -q -- "${exact_packages[@]}"
[[ -s /usr/lib/modules/$kernel/vmlinuz && -d /usr/src/kernels/$kernel ]] ||
    fail 'installed kernel and build tree are incomplete'

if [[ -n $boot_snapshot ]]; then
    # The vendor installer uses a static two-entry GRUB file. Keep that layout
    # and retain the installer kernel as a fallback if the target has changed.
    python3 - "$assets" "$kernel" "$boot_snapshot" <<'PY'
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile

assets, target, snapshot = sys.argv[1:]
transition = runpy.run_path(str(Path(assets) / "kernel-transition.py"))
check = transition["CHECK"]
original = Path(snapshot).read_text()
current = check["read_grub"](original)[1][0]["release"]
candidate = original if target == current else transition["candidate_config"](original, target)
candidate = re.sub(
    r"(?m)^(    linux [^\n]+)$",
    lambda entry: re.sub(r" console=tty(?:0|S0)(?:,[^ ]+)?(?= |$)", "", entry[1])
    + " console=tty0 console=ttyS0,115200n8",
    candidate,
)
if check["read_grub"](candidate)[1][0]["release"] != target:
    raise ValueError("wrong Azure Linux default kernel")
transition["stage_kernel_image"](target)
root = Path("/")
controller, core = check["kernel_config"](root, target)
drivers = []
for name in ("virtio_blk", "virtio_pci", "nvme", "nvme_core"):
    built_in = (name == "nvme" and controller == "y") or (name == "nvme_core" and core == "y")
    if not built_in:
        filename = subprocess.check_output(["modinfo", "-k", target, "-F", "filename", name], text=True).strip()
        if filename != "(builtin)":
            if not Path(filename).is_file():
                raise ValueError(f"missing target kernel driver: {name}")
            drivers.append(name)
initramfs = ["dracut", "--force", "--no-hostonly", "--add", "lvm"]
if drivers:
    initramfs += ["--add-drivers", " ".join(drivers)]
subprocess.run([*initramfs, f"/boot/initramfs-{target}.img", target], check=True)
with tempfile.NamedTemporaryFile(mode="w", prefix="isoami-azure-grub-", dir="/run") as grub:
    grub.write(candidate)
    grub.flush()
    subprocess.run(["grub2-script-check", grub.name], check=True)
transition["atomic_text"](transition["CONFIG"], candidate)
PY
    systemctl --root=/ enable serial-getty@ttyS0.service
fi

oci_rpm_record "$assets" "$work" "$state" || fail 'cannot verify the installed OCI-derived RPMs'
rpm -qa --qf '%{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$work/repository-install.rpms"
digest=$(sha256sum < "$work/repository-install.rpms")
jq -n --arg kernel "$kernel" --arg repo "$repo" --arg sha "${digest%% *}" \
    --slurpfile oci "$state/oci-rpm-install.json" '
    {schema:1, kernel_release:$kernel, repos:[$repo], rpm_manifest_sha256:$sha,
     oci_rpm:($oci[0] | {schema,profile_id,image,inventory_sha256,policy_sha256,resolved_sha256,counts})}' > "$work/repository-install.json"
mv -fT -- "$work/repository-install.rpms" "$state/repository-install.rpms"
mv -fT -- "$work/repository-install.json" "$state/repository-install.json"
