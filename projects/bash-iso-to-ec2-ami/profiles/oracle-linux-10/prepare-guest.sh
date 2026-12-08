#!/usr/bin/env bash

# Purpose: Prepare Oracle Linux 10 with the selected UEK, rebuilt ENA and AWS guest tools.
# Prerequisites: Oracle Linux 10 on x86_64, Enforcing SELinux, the read-only kit and official package access.
# Usage examples: bash prepare-guest.sh --kit /mnt/isoami-guest --apply
# Known limitations: EC2 networking, metadata, and SSH require separate AWS acceptance.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'prepare-guest: %s\n' "$*" >&2; exit 1; }
usage() {
    printf 'Usage: %s --kit DIR [--apply]\n' "${0##*/}"
    printf '%s\n' 'Prepare the Oracle Linux 10 guest booted with its selected UEK Release 8.'
}

kit=''
apply=false
while (( $# )); do
    case "$1" in
        --kit)
            (( $# >= 2 )) || fail '--kit requires a value'
            [[ -z $kit && -n $2 ]] || fail 'supply one nonempty --kit path'
            kit=$2
            shift 2
            ;;
        --apply)
            [[ $apply == false ]] || fail 'duplicate --apply'
            apply=true
            shift
            ;;
        --help|-h) usage; exit 0 ;;
        *) fail "unknown option: $1" ;;
    esac
done
[[ -n $kit ]] || fail 'supply --kit DIR'
kit=$(realpath -e -- "$kit") || fail 'cannot resolve the kit path'
[[ -d $kit ]] || fail 'the kit path must be a directory'
command -v jq >/dev/null || fail 'jq is required from the installation DVD'
for name in collect-evidence.sh console-evidence.sh iso-ami-console-evidence.service profile.json \
    ena.sh ena-source.pin install-aws-tools.sh; do
    [[ -f $kit/$name && -r $kit/$name && ! -L $kit/$name ]] || fail "unsafe or missing guest kit asset: $name"
done
version=$(jq -ers '
    select(length == 1) | .[0]
    | select(.id == "oracle-linux/10" and .guest.identity_id == "ol" and .guest.ena_provider == "kbuild" and .guest.kernel_family == "uek8")
    | .guest.identity_version | select(type == "string" and test("^10\\.[0-9]+$"))
' "$kit/profile.json") || fail 'profile.json must identify the selected Oracle Linux 10 UEK guest'
[[ ! -e $kit/rpms && ! -L $kit/rpms ]] || fail 'Oracle Linux uses its official repositories for OS packages'
ena_pin=$(jq -er '.guest.source_archive | [.version,.filename,.sha256] | @tsv' "$kit/profile.json")
[[ $(< "$kit/ena-source.pin") == "$ena_pin" ]] || fail 'the kit ENA pin conflicts with the guest profile'
IFS=$'\t' read -r ena_version ena_filename ena_digest <<< "$ena_pin"
[[ $ena_filename =~ ^[A-Za-z0-9][A-Za-z0-9._-]+\.tar\.gz$ &&
   -f $kit/$ena_filename && -r $kit/$ena_filename && ! -L $kit/$ena_filename ]] ||
    fail 'the kit does not contain its pinned ENA source archive'
if [[ $apply == false ]]; then
    printf '%s\n' 'Plan: build ENA against the selected UEK, regenerate the initramfs, configure EC2 cloud-init and install AWS CLI v2 and SSM Agent.'
    exit 0
fi

(( EUID == 0 )) || fail '--apply requires root inside the installed guest'
[[ $(uname -m) == x86_64 && -d /sys/firmware/efi ]] || fail 'the guest must boot in x86_64 UEFI mode'
if ! grep -Fqx -e 'ID=ol' -e 'ID="ol"' /etc/os-release ||
   ! grep -Fqx -e "VERSION_ID=$version" -e "VERSION_ID=\"$version\"" /etc/os-release; then
    fail 'the running guest does not match the pinned Oracle Linux release'
fi
for command_name in cloud-init dracut flock getenforce growpart lsinitrd matchpathcon modinfo modprobe \
    python3 resize2fs restorecon rpm systemctl grubby; do
    command -v "$command_name" >/dev/null || fail "required command missing: $command_name"
done
[[ $(getenforce) == Enforcing && ! -e /.autorelabel && ! -L /.autorelabel ]] ||
    fail 'complete the guest SELinux relabel and boot in Enforcing mode'
mkdir -p -- /run/lock
exec {guest_lock}>/run/lock/iso-ami-oracle-guest-prepare.lock
flock -n "$guest_lock" || fail 'another Oracle Linux guest preparation process is running'

kernel_release=$(uname -r)
[[ $kernel_release =~ ^6\.12\.[0-9]+-[0-9]+(\.[0-9]+)+\.el10uek\.x86_64$ ]] ||
    fail 'the preparation boot is not running UEK Release 8'
[[ $(jq -er '.kernel_release' /var/lib/iso-ami/repository-install.json) == "$kernel_release" &&
   $(grubby --default-kernel) == "/boot/vmlinuz-$kernel_release" ]] ||
    fail 'the running and default UEK do not match the repository transaction'
if ! [[ -f /etc/sysconfig/kernel && ! -L /etc/sysconfig/kernel ]] ||
    ! grep -Fxq 'DEFAULTKERNEL=kernel-uek-core' /etc/sysconfig/kernel ||
    ! grep -Fxq 'UPDATEDEFAULT=yes' /etc/sysconfig/kernel; then
    fail 'the installed kernel update policy does not persist UEK as the default'
fi
rpm -q -- "kernel-uek-devel-$kernel_release" >/dev/null ||
    fail 'the exact UEK development package is missing'
evidence=$(bash "$kit/collect-evidence.sh" --challenge prepare-local --profile oracle-linux/10) ||
    fail 'could not inspect the installed UEFI boot path'
jq -e '.esp_fallback == true' <<< "$evidence" >/dev/null ||
    fail 'the guest lacks a UEFI fallback loader'
ena_options=(--build-method kbuild --kernel-release "$kernel_release" --version "$ena_version"
    --sha256 "$ena_digest" --evidence /var/lib/iso-ami/ena.json)
bash "$kit/ena.sh" --install "${ena_options[@]}" --label-mode guest --source "$kit/$ena_filename" ||
    fail 'could not build and select the pinned ENA source for the running UEK'
modprobe ena || fail 'the running UEK could not load ENA'

declare -a drivers=()
declare -a module_files=()
for name in ena nvme nvme_core virtio_blk; do
    module=$(modinfo -k "$kernel_release" -F filename -- "$name") ||
        fail "the running UEK does not provide the required driver: $name"
    if [[ $module != '(builtin)' ]]; then
        [[ -f $module ]] || fail "the driver module is not available: $name"
        drivers+=("$name")
        module_files+=("${module##*/}")
    fi
done
dracut_arguments=(--force --no-hostonly --kver "$kernel_release")
if (( ${#drivers[@]} )); then dracut_arguments+=(--add-drivers "${drivers[*]}"); fi
dracut "${dracut_arguments[@]}" || fail 'could not generate the portable initramfs'
initramfs="/boot/initramfs-$kernel_release.img"
[[ -s $initramfs && ! -L $initramfs ]] || fail 'the regenerated initramfs is missing'
listing=$(lsinitrd "$initramfs") || fail 'cannot inspect the regenerated initramfs'
for module in "${module_files[@]}"; do
    stem="${module%%.ko*}.ko"
    awk -v module="$stem" '
        { name=$NF; sub(/^.*\//, "", name); sub(/\.(gz|xz|zst)$/, "", name) }
        name == module { found=1 }
        END { exit !found }
    ' <<< "$listing" || fail "the initramfs is missing the required driver: $stem"
done

bash "$kit/ena.sh" --verify "${ena_options[@]}" --check-initramfs ||
    fail 'the effective and initramfs ENA bytes do not match the selected build'

cloud_dropin=$(mktemp /run/iso-ami-oracle-cloud.XXXXXXXX) || fail 'cannot stage cloud-init settings'
trap 'rm -f -- "$cloud_dropin"' EXIT
cat > "$cloud_dropin" <<'CLOUD'
# Configured by the Oracle Linux 10 AMI guest profile.
datasource_list: [Ec2]
disable_root: true
ssh_pwauth: false
growpart:
  mode: auto
  devices: [/]
resize_rootfs: true
users: [default]
system_info:
  default_user:
    name: cloud-user
    shell: /bin/bash
    lock_passwd: true
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
CLOUD
cloud_config=/etc/cloud/cloud.cfg.d/99-iso-ami-ec2.cfg
install -D -m 0644 -- "$cloud_dropin" "$cloud_config"
[[ -f /usr/lib/systemd/system/cloud-init-local.service ]] || fail 'cloud-init-local.service is missing'
for unit in cloud-init-local.service cloud-init.service cloud-init-main.service cloud-init-network.service \
    cloud-config.service cloud-final.service cloud-init.target; do
    [[ -f /usr/lib/systemd/system/$unit ]] || continue
    state=$(systemctl --root=/ is-enabled "$unit" 2>/dev/null) || :
    case "$state" in
        enabled|static|indirect|alias) ;;
        disabled) systemctl --root=/ enable "$unit" || fail "could not enable $unit" ;;
        *) fail "unexpected cloud-init unit state: $unit ($state)" ;;
    esac
done
evidence=$(bash "$kit/collect-evidence.sh" --challenge prepare-local --profile oracle-linux/10) ||
    fail 'could not inspect the prepared cloud-init configuration'
jq -e '.cloud_init_ready == true' <<< "$evidence" >/dev/null ||
    fail 'the guest lacks the cloud-init EC2 datasource or persistent service configuration'

helper_dir=/usr/local/libexec/iso-ami
[[ ! -L $helper_dir ]] || fail 'unexpected symlink for installed guest helpers'
install -d -m 0755 -- "$helper_dir"
install -m 0755 -- "$kit/collect-evidence.sh" "$kit/console-evidence.sh" "$kit/ena.sh" "$helper_dir/"
install -m 0644 -- "$kit/profile.json" "$helper_dir/"
unit_path=/etc/systemd/system/iso-ami-console-evidence.service
install -m 0644 -- "$kit/iso-ami-console-evidence.service" "$unit_path"
systemctl --root=/ enable iso-ami-console-evidence.service
bash "$kit/install-aws-tools.sh" --kit "$kit" --package-manager dnf --reposdir /etc/iso-ami/repos \
    --repo isoami-ol10-baseos --repo isoami-ol10-appstream --repo isoami-ol10-uekr8 --apply {guest_lock}>&-
dnf --cacheonly --noplugins --releasever=10 --setopt=reposdir=/etc/iso-ami/repos \
    --repo=isoami-ol10-baseos --repo=isoami-ol10-appstream --repo=isoami-ol10-uekr8 \
    clean packages {guest_lock}>&- || fail 'could not clear cached Oracle RPMs'
restorecon -RFx -- "$helper_dir"
restorecon -F -- "$cloud_config" "$unit_path"
find "$helper_dir" -xdev -exec matchpathcon -V -- {} + >/dev/null ||
    fail 'installed helper labels differ from policy'
matchpathcon -V -- "$cloud_config" "$unit_path" >/dev/null ||
    fail 'the cloud configuration or evidence service label differs from policy'
printf '%s\n' 'Oracle Linux UEK guest preparation completed.'
