#!/usr/bin/env bash

# Purpose: Guard the Oracle Linux Kickstart target and finish its installed UEFI disk.
# Prerequisites: The official Oracle Linux DVD installer and its read-only seed ISO.
# Usage examples: Called from the profile Kickstart with pre, stage, or post.
# Known limitations: Only a newly created /dev/vda GPT target is eligible.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'install-stage: %s\n' "$*" >&2; exit 1; }

[[ $# == 1 && ( $1 == pre || $1 == stage || $1 == post ) ]] || fail 'expected pre, stage, or post'
phase=$1
seed=/run/isoami-ks
target=/mnt/sysroot
[[ -d /sys/firmware/efi ]] || fail 'the Oracle Linux installer must boot with UEFI'
seed_source=$(findmnt -rn --mountpoint "$seed" -o SOURCE) ||
    fail 'the Oracle Linux Kickstart seed is not mounted'
seed_options=$(findmnt -rn --mountpoint "$seed" -o OPTIONS) ||
    fail 'cannot read the Oracle Linux seed mount options'
[[ $seed_source =~ ^/dev/sr[0-9]+$ && ,$seed_options, == *,ro,* &&
   $(blkid -s LABEL -o value -- "$seed_source") == ISOAMI_KS &&
   $(blockdev --getro "$seed_source") == 1 ]] || fail 'the Kickstart seed is not a read-only CD-ROM'
(cd -- "$seed" && sha256sum --strict --check --status SHA256SUMS) ||
    fail 'the Kickstart seed does not match its manifest'
nonce=$(< "$seed/INSTALL_NONCE")
[[ $nonce =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] || fail 'invalid installer challenge'
on_exit() {
    local status=$?
    if (( status != 0 )); then
        printf '\nISO_AMI_INSTALL_FAILED %s\n' "$nonce" > /dev/ttyS0 || true
    fi
}
trap on_exit EXIT

if [[ $phase == pre ]]; then
    volume=$(< "$seed/INSTALL_LABEL")
    dvd=$(blkid -L "$volume") || fail 'the pinned Oracle Linux DVD is not attached'
    [[ $dvd =~ ^/dev/sr[0-9]+$ && $dvd != "$seed_source" && $(blockdev --getro "$dvd") == 1 ]] ||
        fail 'the Oracle Linux DVD must be a separate read-only CD-ROM'
    [[ -b /dev/vda && $(blockdev --getro /dev/vda) == 0 &&
        $(lsblk -dn -o NAME,TYPE | awk '$2 == "disk" { print $1 }') == vda ]] ||
        fail 'the installer must see only one writable install candidate, /dev/vda'
    [[ $(lsblk -nr -o TYPE /dev/vda) == disk ]] || fail 'the destination disk is already partitioned'
    signatures=$(wipefs --no-act --noheadings --output TYPE /dev/vda) || fail 'cannot inspect disk signatures'
    [[ -z $signatures ]] || fail 'the destination disk has an existing signature'
    mounts=$(lsblk -nr -o MOUNTPOINTS /dev/vda) || fail 'cannot inspect disk mounts'
    [[ -z $mounts ]] || fail 'the destination disk is already mounted'
    printf '\nISO_AMI_ORACLE_INSTALL_READY %s\n' "$nonce" > /dev/ttyS0
    exit 0
fi

esp="$target/boot/efi"
vendor="$esp/EFI/redhat"
fallback="$esp/EFI/BOOT"
mountpoint -q -- "$target" || fail 'the installed guest root is not mounted'
[[ $(findmnt -rn --mountpoint "$esp" -o FSTYPE) == vfat ]] || fail 'the installed UEFI ESP is not mounted'

uekinst=/usr/local/libexec/iso-ami/install-uek.sh
if [[ $phase == stage ]]; then
    install -D -m 0755 -- "$seed/install-uek.sh" "$target$uekinst"
    install -m 0644 -- "$seed/oci-rpm-policy.sh" "$seed/oci-rpm-install.sh" \
        "$seed/oci-rpm-policy.json" "$seed/oci-rpms.tsv" "$target${uekinst%/*}/"
    install -D -m 0644 -- "$seed/oracle-linux-10.repo" "$target/etc/iso-ami/repos/oracle-linux-10.repo"
    # Kickstart's chroot may lack DNS before the target NetworkManager starts.
    (
        [[ -d $target/etc && ! -L $target/etc && -s /etc/resolv.conf ]] ||
            fail 'the installer resolver or target configuration directory is missing'
        resolver="$target/etc/resolv.conf"
        resolver_stage=$(mktemp -d -- "$target/etc/.isoami-resolver.XXXXXXXX")
        restore_resolver=false
        cleanup_resolver() {
            if [[ $restore_resolver == true ]]; then
                if [[ -e $resolver_stage/original || -L $resolver_stage/original ]]; then
                    mv -Tf -- "$resolver_stage/original" "$resolver" || fail 'cannot restore the original target resolver'
                else
                    rm -f -- "$resolver" || fail 'cannot remove the temporary target resolver'
                fi
            fi
            rmdir -- "$resolver_stage"
        }
        trap cleanup_resolver EXIT
        if [[ -e $resolver || -L $resolver ]]; then
            [[ -f $resolver || -L $resolver ]] || fail 'unexpected target resolver type'
            mv -T -- "$resolver" "$resolver_stage/original"
        fi
        restore_resolver=true
        install -m 0644 -- /etc/resolv.conf "$resolver"
        chroot "$target" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LC_ALL=C \
            /bin/bash "$uekinst" --apply 2>&1 | tee /dev/ttyS0
        trap - EXIT
        cleanup_resolver
    )
    exit 0
fi

repository_evidence=/var/lib/iso-ami/repository-install.json
release=$(chroot "$target" jq -er '.kernel_release' "$repository_evidence") ||
    fail 'Oracle production repository installation did not complete'
[[ $release =~ ^6\.12\.[0-9]+-[0-9]+(\.[0-9]+)+\.el10uek\.x86_64$ &&
    $(chroot "$target" grubby --default-kernel) == "/boot/vmlinuz-$release" ]] ||
    fail 'the installed UEFI default is not the recorded UEK Release 8'
grep -Fqx -e 'VERSION_ID=10.3' -e 'VERSION_ID="10.3"' "$target/etc/os-release" ||
    fail 'Oracle BaseOS Latest moved beyond the qualified minor release (10.3)'
assets="$target${uekinst%/*}"
rm -- "$target$uekinst" "$assets/oci-rpm-policy.sh" "$assets/oci-rpm-install.sh" \
    "$assets/oci-rpm-policy.json" "$assets/oci-rpms.tsv"
for asset in "$vendor/shimx64.efi" "$vendor/grubx64.efi" "$vendor/grub.cfg" \
        "$target/boot/grub2/grub.cfg"; do
    [[ -f $asset && -s $asset && ! -L $asset ]] || fail "missing Oracle Linux boot asset: $asset"
done
shopt -s nullglob
entries=("$target"/boot/loader/entries/*.conf)
(( ${#entries[@]} > 0 )) || fail 'Oracle Linux did not install any Boot Loader Specification entries'

# Keep packaged EFI components in place. Complete a missing fallback chain
# with the disk's own vendor shim, GRUB binary, and GRUB redirect config.
mkdir -p -- "$fallback"
copy_fallback() {
    local source=$1 destination=$2
    if [[ ! -e $destination && ! -L $destination ]]; then
        cp -- "$source" "$destination"
    fi
    [[ -f $destination && -s $destination && ! -L $destination ]] ||
        fail "invalid Oracle Linux fallback asset: $destination"
}
copy_fallback "$vendor/shimx64.efi" "$fallback/BOOTX64.EFI"
copy_fallback "$vendor/grubx64.efi" "$fallback/grubx64.efi"
copy_fallback "$vendor/grub.cfg" "$fallback/grub.cfg"

install -D -m 0755 -- "$seed/auto-prepare.sh" "$target/usr/local/libexec/iso-ami/auto-prepare.sh"
install -D -m 0644 -- "$seed/auto-prepare.service" "$target/etc/systemd/system/iso-ami-auto-prepare.service"
systemctl --root="$target" enable iso-ami-auto-prepare.service
# Defer cloud-init instance initialization until the preparation boot finishes.
touch -- "$target/etc/cloud/cloud-init.disabled"
# Label the additional installed files with the guest's own policy on its first boot.
touch -- "$target/.autorelabel"
sync
printf '\nISO_AMI_INSTALL_COMPLETE %s\n' "$nonce" > /dev/ttyS0
