#!/usr/bin/env bash

# Purpose: Set up the first installed Photon boot and report the installation checkpoint.
# Prerequisites: An installed Photon 5.0 target, a mounted EFI partition, and the staged seed inputs.
# Usage examples: Executed inside the target by Photon Kickstart.
# Known limitations: The first boot uses a run-owned guest kit to finish preparation.
# AI generation info: OpenAI Codex, 2026-12-08.

set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() {
    printf 'Photon Kickstart post-install: %s\n' "$*" >&2
    exit 1
}

[[ -c /dev/ttyS0 ]] || fail 'serial device unavailable'
nonce=$(< /tmp/isoami-install-nonce)
[[ $nonce =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] || fail 'invalid install challenge'
on_exit() {
    local status=$?
    if (( status != 0 )); then
        printf '\nISO_AMI_INSTALL_FAILED %s\n' "$nonce" > /dev/ttyS0 || :
    fi
}
trap on_exit EXIT

if ! grep -Eq '^ID="?photon"?$' /etc/os-release ||
   ! grep -Eq '^VERSION_ID="?5\.0"?$' /etc/os-release; then
    fail 'the installed guest is not Photon 5.0'
fi
[[ -s /boot/efi/EFI/BOOT/BOOTX64.EFI && -s /boot/grub2/grub.cfg && -s /boot/photon.cfg ]] ||
    fail 'Photon EFI fallback or GRUB configuration is missing'
[[ $(findmnt -nr -M /boot/efi -o FSTYPE) == vfat ]] || fail 'the EFI partition is not mounted'
usermod --password '*' root
[[ $(getent shadow root | cut -d: -f2) == '*' ]] || fail 'root password authentication must be locked'
[[ ! -e /root/.ssh/authorized_keys && ! -L /root/.ssh/authorized_keys ]] || fail 'Kickstart must not seed root SSH access'

install -D -m 0755 /tmp/isoami-auto-prepare.sh /usr/local/libexec/iso-ami/auto-prepare.sh
install -D -m 0644 /tmp/isoami-auto-prepare.service /etc/systemd/system/iso-ami-auto-prepare.service
install -d -m 0755 /etc/cloud /etc/systemd/network
touch /etc/cloud/cloud-init.disabled
cat > /etc/systemd/network/05-isoami-bootstrap.network <<'NETWORK'
[Match]
Name=e*

[Network]
DHCP=ipv4
NETWORK
ln -sfn ../run/systemd/resolve/resolv.conf /etc/resolv.conf
systemctl --root=/ enable systemd-networkd.service systemd-resolved.service iso-ami-auto-prepare.service serial-getty@ttyS0.service
rm -- /tmp/isoami-auto-prepare.sh /tmp/isoami-auto-prepare.service /tmp/isoami-install-nonce
sync
printf '\nISO_AMI_INSTALL_COMPLETE %s\n' "$nonce" > /dev/ttyS0
