%post --nochroot --interpreter=/bin/bash --erroronfail --log=/mnt/sysroot/var/log/isoami-kickstart-auto.log
set -eu
seed=/run/isoami-ks
target=/mnt/sysroot
test -s "$target/boot/efi/EFI/BOOT/BOOTX64.EFI"
test -f "$target/.autorelabel"

# The ISO bootstraps a UEFI-installable system. Update the target from the
# official repository while Anaconda's writable filesystems are still mounted.
stage=$(mktemp -d "$target/tmp/isoami-azure-repository.XXXXXXXX")
restore_resolver=false
cleanup() {
    if [[ $restore_resolver == true ]]; then
        rm -f -- "$target/etc/resolv.conf"
        if [[ -e $stage/resolv.original || -L $stage/resolv.original ]]; then
            mv -T -- "$stage/resolv.original" "$target/etc/resolv.conf"
        fi
    fi
    rm -rf -- "$stage"
}
trap cleanup EXIT
install -m 0644 -- "$seed/install-repository-packages.sh" "$seed/azure-linux-base.repo" \
    "$seed/azure-linux-4-signing-key.asc" "$seed/packages.txt" "$seed/kernel-transition.py" \
    "$seed/nitro-preflight.py" "$seed/oci-rpm-policy.json" "$seed/oci-rpms.tsv" \
    "$seed/oci-rpm-policy.sh" "$seed/oci-rpm-install.sh" "$stage/"
if [[ -e $target/etc/resolv.conf || -L $target/etc/resolv.conf ]]; then
    mv -T -- "$target/etc/resolv.conf" "$stage/resolv.original"
fi
restore_resolver=true
install -m 0644 -- /etc/resolv.conf "$target/etc/resolv.conf"
chroot "$target" /bin/bash "${stage#"$target"}/install-repository-packages.sh"
cleanup
trap - EXIT

install -D -m 0755 "$seed/auto-prepare.sh" "$target/usr/local/libexec/iso-ami/auto-prepare.sh"
install -D -m 0644 "$seed/auto-prepare.service" "$target/etc/systemd/system/iso-ami-auto-prepare.service"
systemctl --root="$target" enable iso-ami-auto-prepare.service
nonce=$(cat "$seed/INSTALL_NONCE")
sync
printf '\nISO_AMI_INSTALL_COMPLETE %s\n' "$nonce" > /dev/ttyS0
%end
