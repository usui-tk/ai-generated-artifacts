#!/usr/bin/env bash

# Purpose: Prepare the installed Azure Linux guest in a challenge-bound boot.
# Prerequisites: QEMU DMI serial challenge, verified guest kit, and official repository access.
# Usage examples: Started by iso-ami-auto-prepare.service.
# Known limitations: The base installation and its SELinux relabel must be complete.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail
export LC_ALL=C
umask 077

serial=/sys/class/dmi/id/product_serial
[[ -r $serial ]] || exit 0
serial=$(< "$serial")
[[ $serial =~ ^isoami-prepare-([0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})$ ]] || exit 0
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

# The temporary QEMU adapter may have a different name from the EC2 device.
# Match Ethernet by type, after any more specific cloud-init configuration.
install -d -m 0755 -- /etc/systemd/network /etc/cloud/cloud.cfg.d
cat > /etc/systemd/network/99-isoami-ec2.network <<'NETWORK'
[Match]
Type=ether

[Network]
DHCP=yes
NETWORK
cat > /etc/cloud/cloud.cfg.d/99-isoami-ec2.cfg <<'CLOUD'
datasource_list: [Ec2]
disable_root: true
ssh_pwauth: false
CLOUD
chmod 0644 -- /etc/systemd/network/99-isoami-ec2.network /etc/cloud/cloud.cfg.d/99-isoami-ec2.cfg
restorecon -F -- /etc/systemd/network/99-isoami-ec2.network /etc/cloud/cloud.cfg.d/99-isoami-ec2.cfg
systemctl start systemd-networkd.service systemd-resolved.service
networkctl reload
for (( attempt=0; attempt<30; attempt++ )); do
    if timeout 2 getent ahostsv4 packages.microsoft.com >/dev/null; then break; fi
    sleep 1
done
(( attempt < 30 )) || fail 'the preparation network has no DNS access to the Microsoft repository'

/bin/bash "$kit/prepare-guest.sh" --kit "$kit" --repository --apply
umount -- "$kit"
mounted=false
rmdir -- "$kit"

systemctl --root=/ disable iso-ami-auto-prepare.service
rm -- /etc/systemd/system/iso-ami-auto-prepare.service /usr/local/libexec/iso-ami/auto-prepare.sh
# Leave identity and host keys to the next instance's first boot. The
# fresh-boot verification runs over an overlay and cannot repopulate these
# in the source image.
cloud-init clean --logs --machine-id
rm -f -- /etc/ssh/ssh_host_*_key{,.pub}
# Preserve the installed module's signature and the public certificate.
rm -f -- /var/lib/dkms/mok.key
sync
printf '\nISO_AMI_PREPARE_COMPLETE %s\n' "$nonce"
systemctl --no-block poweroff
