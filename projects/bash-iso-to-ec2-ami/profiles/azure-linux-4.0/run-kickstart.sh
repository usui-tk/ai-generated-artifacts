#!/usr/bin/env bash

# Purpose: Run the Azure Linux 4 installer with the seed Kickstart in a disposable VM.
# Prerequisites: The stock UEFI installer booted to its live environment with the seed mounted.
# Usage examples: bash /mnt/isoami-ks/run-kickstart.sh --apply --target /dev/vda
# Known limitations: This installer targets /dev/vda and overwrites its contents.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail
export LC_ALL=C

fail() { printf 'run-kickstart: %s\n' "$*" >&2; exit 1; }

[[ $# -ge 3 && $1 == --apply && $2 == --target && $3 == /dev/vda ]] ||
    fail 'Usage in the disposable Azure Linux live VM: bash /mnt/isoami-ks/run-kickstart.sh --apply --target /dev/vda'
shift 3
interface=--text
case "$#:${1:-}" in
    0:) ;;
    1:--unattended) interface=--cmdline ;;
    *) fail 'Invalid Kickstart arguments' ;;
esac
(( EUID == 0 )) || fail 'the live installer requires root'
[[ -d /sys/firmware/efi ]] || fail 'the live VM must use UEFI'
[[ -d /run && ! -L /run && -r /proc/cmdline ]] || fail 'the live environment is unavailable'
if grep -Eq '(^|[[:space:]])(azl\.autoinstall(=[^[:space:]]*)?|inst\.ks=[^[:space:]]*)([[:space:]]|$)' /proc/cmdline; then
    fail 'boot the stock installer through Try without an inst.ks argument'
fi
[[ -x /usr/sbin/anaconda && -x /root/post-install.sh && -x /root/post-bootloader.sh &&
   -r /opt/azl-offline-repo/repodata/repomd.xml ]] || fail 'expected Azure Linux offline installer components are unavailable'
seed=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
format=$(findmnt -rn --mountpoint "$seed" -o FSTYPE) || fail 'mount the seed ISO at its own mount point'
options=$(findmnt -rn --mountpoint "$seed" -o OPTIONS) || fail 'seed mount options are unavailable'
source=$(findmnt -rn --mountpoint "$seed" -o SOURCE) || fail 'seed source is unavailable'
[[ $format == iso9660 && ,$options, == *,ro,* && $source =~ ^/dev/sr[0-9]+$ ]] || fail 'mount the seed read-only as a virtual CD-ROM'
[[ $(blkid -s LABEL -o value -- "$source") == ISOAMI_KS ]] || fail 'invalid seed media label'
(cd -- "$seed" && sha256sum --strict --check --status SHA256SUMS) || fail 'the seed does not match its manifest'

[[ -b /dev/vda && $(lsblk -dn -o NAME,TYPE | awk '$2 == "disk" { print $1 }') == vda ]] ||
    fail 'the live VM must have just one writable-installation candidate, /dev/vda'
[[ $(lsblk -nr -o TYPE /dev/vda) == disk ]] || fail 'refusing to install over a partitioned disk'
signatures=$(wipefs --no-act --noheadings --output TYPE /dev/vda) || fail 'cannot inspect the destination disk'
[[ -z $signatures ]] || fail 'refusing to install over a disk with an existing signature'
mounts=$(lsblk -nr -o MOUNTPOINTS /dev/vda) || fail 'cannot check destination mounts'
[[ -z $mounts ]] || fail 'refusing to install over a mounted device'

lock=/run/isoami-kickstart-approved
(set -o noclobber; printf '%s\n' /dev/vda > "$lock") || fail 'another Kickstart operation or approval marker exists'
trap 'rm -f -- "$lock"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Match the stock launcher: use only the packaged offline repository during installation.
for repo_file in /etc/yum.repos.d/*.repo; do
    [[ -f $repo_file && ! -L $repo_file ]] || continue
    sed -i -E 's/^enabled[[:space:]]*=[[:space:]]*.*/enabled=0/' "$repo_file"
done
mkdir -p -- /run/install
/usr/sbin/anaconda "$interface" --kickstart="$seed/azure-linux-4.ks"
