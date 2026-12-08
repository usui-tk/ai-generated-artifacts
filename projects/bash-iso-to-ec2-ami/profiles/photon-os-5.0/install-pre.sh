#!/usr/bin/env bash

# Purpose: Authorize only the empty QEMU VirtIO disk for Photon Kickstart.
# Prerequisites: Photon 5.0 installation media, an EFI boot, and the read-only seed.
# Usage examples: Invoked by the trusted Photon Kickstart before partitioning.
# Known limitations: Targets a single VirtIO block device named /dev/vda.
# AI generation info: OpenAI Codex, 2026-12-08.

set -Eeuo pipefail
export LC_ALL=C

fail() {
    if [[ -c /dev/ttyS0 ]]; then
        printf 'Photon Kickstart preflight: %s\n' "$*" > /dev/ttyS0 || :
    else
        printf 'Photon Kickstart preflight: %s\n' "$*" >&2
    fi
    exit 1
}

readonly seed=/mnt/ks media=/mnt/media
[[ -d /sys/firmware/efi ]] || fail 'the installer did not boot through UEFI'
[[ -c /dev/ttyS0 && -b /dev/sr0 && -b /dev/sr1 && -b /dev/vda ]] ||
    fail 'installation requires two optical drives, serial, and one VirtIO disk'
[[ $(findmnt -rn -M "$seed" -o SOURCE) == /dev/sr1 &&
   $(findmnt -rn -M "$media" -o SOURCE) == /dev/sr0 ]] || fail 'the installer and seed mounts do not match the optical drives'
for optical in "$seed" "$media"; do
    options=$(findmnt -rn -M "$optical" -o OPTIONS)
    [[ ",$options," == *,ro,* && $(findmnt -rn -M "$optical" -o FSTYPE) == iso9660 ]] ||
        fail 'both optical filesystems must be read-only ISO9660 mounts'
done
# The SCSI CD driver does not consistently expose a read-only block-device bit.
# Require the optical device type and the read-only ISO9660 mount instead.
[[ $(lsblk -dnro TYPE /dev/sr0) == rom && $(lsblk -dnro TYPE /dev/sr1) == rom &&
   $(blockdev --getro /dev/vda) == 0 ]] || fail 'unexpected optical device type or target access mode'
[[ $(blkid -s LABEL -o value /dev/sr1) == ISOAMI_KS ]] || fail 'unexpected seed volume label'
(cd -- "$seed" && sha256sum --strict --check --status SHA256SUMS) || fail 'seed manifest verification failed'
nonce=$(< "$seed/INSTALL_NONCE")
[[ $nonce =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] || fail 'invalid install challenge'
on_exit() {
    local status=$?
    if (( status != 0 )); then
        printf '\nISO_AMI_INSTALL_FAILED %s\n' "$nonce" > /dev/ttyS0 || :
    fi
}
trap on_exit EXIT
[[ $(blkid -s LABEL -o value /dev/sr0) == "$(< "$seed/INSTALL_LABEL")" &&
   -s $media/RPMS/repodata/repomd.xml ]] || fail 'the Photon ISO repository is absent'
block_devices=$(lsblk -dnro NAME,TYPE,MAJ:MIN) || fail 'cannot enumerate the installer block devices'
physical_disks=()
while read -r name type device; do
    [[ $type == disk && $device != 1:* ]] || continue
    [[ $name =~ ^[A-Za-z0-9_-]+$ ]] || fail 'invalid installer disk device name'
    physical_disks+=("$name")
done <<< "$block_devices"
if [[ ${physical_disks[*]:-} != vda ]]; then
    printf '\nPhoton Kickstart block devices (name, type, major:minor):\n%s\n' "$block_devices" > /dev/ttyS0
    fail 'the VM must expose exactly one hard disk named vda'
fi
[[ $(lsblk -nr -o TYPE /dev/vda) == disk ]] || fail 'the install disk is already partitioned'
signatures=$(wipefs --no-act --noheadings --output TYPE /dev/vda) || fail 'cannot inspect disk signatures'
[[ -z $signatures ]] || fail 'the install disk has a filesystem signature'
mounts=$(lsblk -nr -o MOUNTPOINTS /dev/vda) || fail 'cannot inspect disk mounts'
[[ -z $mounts ]] || fail 'the install disk is already mounted'
printf '\nISO_AMI_PHOTON_INSTALL_READY %s\n' "$nonce" > /dev/ttyS0
printf '%s\n' /dev/vda
