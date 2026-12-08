#!/usr/bin/env bash

# Purpose: Prepare an installed Oracle Linux guest during a challenge-bound UEFI boot.
# Prerequisites: The QEMU DMI serial challenge, enforcing SELinux, and a verified guest kit.
# Usage examples: Started by iso-ami-auto-prepare.service.
# Known limitations: The first-boot SELinux relabel must have completed.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail
export LC_ALL=C
umask 077

serial=/sys/class/dmi/id/product_serial
[[ -r $serial ]] || exit 0
serial=$(< "$serial")
[[ $serial =~ ^isoami-prepare-([a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12})$ ]] || exit 0
nonce=${BASH_REMATCH[1]}

kit=/run/isoami-guest
mounted=false
on_exit() {
    local status=$?
    if [[ $mounted == true ]]; then umount -- "$kit" || true; fi
    if (( status != 0 )); then
        printf '\nISO_AMI_PREPARE_FAILED %s\n' "$nonce" > /dev/ttyS0 || true
        systemctl --no-block poweroff || true
    fi
}
trap on_exit EXIT
trap 'exit 129' HUP
exec > /dev/ttyS0 2>&1
fail() { printf 'auto-prepare: %s\n' "$*" >&2; exit 1; }

[[ -d /sys/firmware/efi ]] || fail 'the preparation boot requires UEFI'
[[ ! -e /.autorelabel ]] || fail 'the guest SELinux relabel is still pending'
[[ $(getenforce) == Enforcing ]] || fail 'the guest must boot with enforcing SELinux'

media=/dev/disk/by-label/ISOAMI_GUEST
for (( attempt=0; attempt<30; attempt++ )); do
    [[ -b $media ]] && break
    sleep 1
done
source=$(readlink -e -- "$media") || fail 'the guest kit CD-ROM is missing'
[[ $source =~ ^/dev/sr[0-9]+$ && $(blkid -s LABEL -o value -- "$source") == ISOAMI_GUEST &&
   $(blockdev --getro "$source") == 1 ]] || fail 'the guest kit must be a read-only CD-ROM'
mkdir -m 0700 -- "$kit"
mount -t iso9660 -o ro,nodev,nosuid,noexec -- "$source" "$kit"
mounted=true
[[ -r $kit/prepare-guest.sh && -f $kit/prepare-guest.sh && ! -L $kit/prepare-guest.sh ]] ||
    fail 'the guest kit does not contain its preparation script'
# The cloud-init generator has already run. Re-enable it for future boots.
rm -- /etc/cloud/cloud-init.disabled
/bin/bash "$kit/prepare-guest.sh" --kit "$kit" --apply
umount -- "$kit"
mounted=false
rmdir -- "$kit"

# Leave cloud-init's machine identity and SSH host keys for the first instance boot.
cloud-init clean --logs --machine-id --seed
[[ ! -e /var/lib/cloud/seed && ! -L /var/lib/cloud/seed ]] || fail 'cloud-init seed cleanup was incomplete'
[[ -f /etc/machine-id && ! -L /etc/machine-id ]] || fail 'the systemd machine-id file is missing'
machine_id=$(< /etc/machine-id)
[[ -z $machine_id || $machine_id == uninitialized ]] || fail 'the systemd machine-id was retained'
rm -f -- /etc/ssh/ssh_host_*_key{,.pub}
systemctl --root=/ disable iso-ami-auto-prepare.service
rm -- /etc/systemd/system/iso-ami-auto-prepare.service /usr/local/libexec/iso-ami/auto-prepare.sh
sync
printf '\nISO_AMI_PREPARE_COMPLETE %s\n' "$nonce"
systemctl --no-block poweroff
