#!/usr/bin/env bash

# Purpose: Prepare the installed Azure Linux guest with pinned ENA and AWS assets.
# Prerequisites: An Azure Linux 4.0 guest and the verified read-only guest kit.
# Usage examples: bash prepare-guest.sh --kit /mnt/isoami-kit --apply
# Known limitations: Run inside the installed guest to use the guest kernel and SELinux policy.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail

usage() {
    printf 'Usage: %s --kit DIR [--repository] [--apply]\n' "${0##*/}"
    printf 'DIR must contain the profile ENA source pin and archive. Legacy offline preparation also requires rpms/.\n'
    printf 'Without --apply, validates the inputs and prints the intended work.\n'
}

fail() {
    printf 'prepare-guest: %s\n' "$*" >&2
    exit 1
}

kit=''
apply=false
repository=false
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
        --repository)
            [[ $repository == false ]] || fail 'duplicate --repository'
            repository=true
            shift
            ;;
        --help|-h) usage; exit 0 ;;
        *) fail "unknown option: $1" ;;
    esac
done
[[ -n $kit ]] || fail 'supply --kit DIR'
kit=$(realpath -e -- "$kit") || fail 'cannot resolve the kit path'
[[ -d $kit ]] || fail 'kit directory is missing'
# Fresh installations may acquire jq in the offline package transaction.
if [[ -f $kit/ena-source.pin && -r $kit/ena-source.pin ]]; then
    source_pin=$(< "$kit/ena-source.pin")
else
    command -v jq >/dev/null || fail 'kit/ena-source.pin is missing'
    source_pin=$(jq -er '.guest.source_archive | [.version,.filename,.sha256] | @tsv' \
        "$kit/profile.json") || fail 'cannot read the ENA pin from kit/profile.json'
fi
[[ $source_pin != *$'\n'* ]] || fail 'ENA source pin must contain one record'
IFS=$'\t' read -r ena_version ena_filename ena_digest extra <<< "$source_pin"
[[ -z $extra && $ena_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ &&
    $ena_filename =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && $ena_digest =~ ^[0-9a-f]{64}$ ]] ||
    fail 'invalid ENA source pin'
archive="$kit/$ena_filename"
[[ -r $archive && -f $archive ]] || fail 'pinned ENA source archive is missing'
checksum=$(sha256sum < "$archive")
[[ ${checksum%% *} == "$ena_digest" ]] || fail 'ENA source SHA-256 mismatch'
shopt -s nullglob
package_files=("$kit"/rpms/*.rpm)
if [[ $repository == false ]]; then
    (( ${#package_files[@]} > 0 )) || fail 'no offline RPMs found'
    for package in "${package_files[@]}"; do
        [[ -r $package && -f $package ]] || fail "unreadable RPM: $package"
    done
fi
printf 'ENA source SHA-256 verified. Local packages: %d\n' "${#package_files[@]}"
if [[ -d $kit/aws-cli ]]; then
    [[ -r $kit/install-awscli-zip.sh && -r $kit/aws-cli-zip.lock.json ]] || fail 'incomplete AWS CLI ZIP kit'
fi
ssm_version=
ssm_digest=
if [[ -e $kit/ssm || -L $kit/ssm ]]; then
    [[ -d $kit/ssm && -r $kit/ssm/ssm-agent.pin && -r $kit/install-ssm-agent.sh ]] || fail 'incomplete SSM Agent kit'
    ssm_pin=$(< "$kit/ssm/ssm-agent.pin")
    [[ $ssm_pin != *$'\n'* ]] || fail 'SSM Agent pin must contain one record'
    IFS=$'\t' read -r ssm_version ssm_digest extra <<< "$ssm_pin"
    [[ -z $extra && $ssm_version =~ ^[0-9]+(\.[0-9]+){3}$ && $ssm_digest =~ ^[0-9a-f]{64}$ ]] || fail 'invalid SSM Agent pin'
    for name in amazon-ssm-agent.rpm amazon-ssm-agent.rpm.sig amazon-ssm-agent.asc; do
        [[ -f $kit/ssm/$name && -r $kit/ssm/$name ]] || fail "missing SSM Agent input: $name"
    done
    checksum=$(sha256sum < "$kit/ssm/amazon-ssm-agent.rpm")
    [[ ${checksum%% *} == "$ssm_digest" ]] || fail 'SSM Agent RPM SHA-256 mismatch'
fi
if [[ $apply == false ]]; then
    if [[ $repository == true ]]; then
        printf 'Plan: verify the official repository installation and build ENA %s for the running kernel.\n' "$ena_version"
    else
        printf 'Plan: check the signed local RPMs, install matching prerequisites and install ENA %s with DKMS for the running kernel.\n' "$ena_version"
    fi
    printf 'Plan: when SELinux is active in the guest, restore and verify policy labels on the ENA source and installed module.\n'
    if [[ -n $ssm_version ]]; then
        printf 'Plan: verify AWS signatures and enable SSM Agent %s for next boot.\n' "$ssm_version"
    fi
    if [[ -d $kit/aws-cli ]]; then
        printf 'Plan: verify and install the pinned AWS CLI ZIP.\n'
    fi
    exit 0
fi

(( EUID == 0 )) || fail '--apply requires root inside the Azure Linux guest'
[[ $(uname -m) == x86_64 ]] || fail 'this profile requires x86_64'
if ! grep -Eq '^ID="?azurelinux"?$' /etc/os-release || ! grep -Eq '^VERSION_ID="?4\.0"?$' /etc/os-release; then
    fail '--apply supports Azure Linux 4.0 only'
fi
[[ ! -e /.autorelabel ]] || fail 'complete the guest SELinux autorelabel on a writable boot before preparing ENA'
[[ -f $kit/ena.sh && -r $kit/ena.sh ]] || fail 'kit/ena.sh is missing'
for helper in collect-evidence.sh nitro-preflight.py kernel-transition.py console-evidence.sh \
    iso-ami-console-evidence.service grow-root.sh iso-ami-grow-root.service profile.json; do
    [[ -f $kit/$helper && -r $kit/$helper ]] || fail "missing guest helper: $helper"
done
for command in dnf5 rpm rpmkeys flock; do
    command -v "$command" >/dev/null || fail "required command missing: $command"
done

kernel_release=$(uname -r)
lock_dir=/run/lock
mkdir -p -- "$lock_dir"
exec {guest_lock}>"$lock_dir/iso-ami-azure-linux-prepare.lock"
flock -n "$guest_lock" || fail 'another guest preparation process is running'

install_packages=()
if [[ $repository == true ]]; then
    manifest=/var/lib/iso-ami/repository-install.rpms
    report=/var/lib/iso-ami/repository-install.json
    [[ -s $manifest && ! -L $manifest && -s $report && ! -L $report ]] || fail 'repository installation evidence is missing'
    digest=$(sha256sum < "$manifest")
    jq -e --arg release "$kernel_release" --arg sha "${digest%% *}" '
        .schema == 1 and .kernel_release == $release and .rpm_manifest_sha256 == $sha
        and .repos == ["isoami-azurelinux-base"]
    ' "$report" >/dev/null || fail 'booted Azure Linux kernel differs from the repository installation'
    rpm -q -- "kernel-core-$kernel_release" "kernel-devel-$kernel_release" >/dev/null ||
        fail 'installed runtime and development packages do not match the booted kernel'
    [[ -f $kit/install-aws-tools.sh && -r $kit/install-aws-tools.sh && ! -L $kit/install-aws-tools.sh ]] ||
        fail 'kit/install-aws-tools.sh is missing'
else
    for package in "${package_files[@]}"; do
        rpmkeys --checksig -- "$package" || fail "RPM signature check failed: $package"
        metadata=$(rpm -qp --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}' -- "$package") || fail "cannot query RPM: $package"
        IFS=' ' read -r name release <<< "$metadata"
        case "$name" in
            amazon-ssm-agent)
                fail 'SSM Agent must use the dedicated signed kit inputs'
                ;;
            kernel-devel|kernel-devel-matched)
                [[ $release == "$kernel_release" ]] || fail "development RPM does not match $kernel_release: $name $release"
                ;;
            kernel|kernel-core|kernel-modules|kernel-modules-core|kernel-modules-extra|kernel-modules-extra-matched|kernel-modules-internal|kernel-uki-*)
                [[ $release == "$kernel_release" ]] || fail "runtime RPM does not match the installed kernel: $name $release"
                rpm -q -- "$name-$release" >/dev/null || fail "install the runtime package before guest preparation: $name-$release"
                continue
                ;;
        esac
        install_packages+=("$package")
    done
    (( ${#install_packages[@]} > 0 )) || fail 'no prerequisite RPMs to install'

    # Do not enable repositories or download packages. Use the guest RPM database's trusted keys.
    dnf5 --disable-repo='*' --disable-plugin='*' --setopt=localpkg_gpgcheck=1 --setopt=gpgcheck=1 \
        --assumeyes install "${install_packages[@]}" {guest_lock}>&-
fi
for command in blockdev cloud-init findmnt growpart lsblk lvs lvextend modprobe pvs pvresize resize2fs vgs; do
    command -v "$command" >/dev/null || fail "required root growth command missing: $command"
done
install -d -m 0755 -- /var/lib/iso-ami
bash "$kit/ena.sh" --install --label-mode guest --kernel-release "$kernel_release" \
    --source "$archive" --version "$ena_version" --sha256 "$ena_digest" \
    --evidence /var/lib/iso-ami/ena.json {guest_lock}>&-
ena_module_version=$(jq -er '.module_version | select(type == "string" and length > 0)' /var/lib/iso-ami/ena.json) ||
    fail 'the selected ENA module version is missing'
modprobe -- ena || fail 'the running Azure Linux kernel could not load ENA'
[[ -r /sys/module/ena/initstate && -r /sys/module/ena/version &&
    $(< /sys/module/ena/initstate) == live && $(< /sys/module/ena/version) == "$ena_module_version" ]] ||
    fail 'the running ENA module does not match the new build'
printf 'Loaded ENA %s on Azure Linux kernel %s.\n' "$ena_module_version" "$kernel_release"
if [[ $repository == true ]]; then
    drivers=(ena)
    for driver in nvme nvme_core virtio_blk; do
        module=$(modinfo -k "$kernel_release" -F filename -- "$driver") ||
            fail "missing driver for the selected kernel: $driver"
        if [[ $module != '(builtin)' ]]; then
            [[ -f $module ]] || fail "missing driver module: $driver"
            drivers+=("$driver")
        fi
    done
    dracut --force --no-hostonly --add lvm --add-drivers "${drivers[*]}" \
        "/boot/initramfs-$kernel_release.img" "$kernel_release" ||
        fail 'could not rebuild the NVMe-ready initramfs with ENA'
    bash "$kit/ena.sh" --verify --build-method dkms --check-initramfs --kernel-release "$kernel_release" \
        --version "$ena_version" --sha256 "$ena_digest" --evidence /var/lib/iso-ami/ena.json {guest_lock}>&- ||
        fail 'the effective ENA module and initramfs ENA module do not match'
    bash "$kit/install-aws-tools.sh" --kit "$kit" --package-manager dnf5 \
        --reposdir /etc/iso-ami/repos --repo isoami-azurelinux-base --apply {guest_lock}>&-
    dnf5 --cacheonly --disable-plugin='*' --setopt=reposdir=/etc/iso-ami/repos \
        --repo=isoami-azurelinux-base clean packages {guest_lock}>&- ||
        fail 'could not clear cached Azure Linux RPMs'
elif [[ -n $ssm_version ]]; then
    bash "$kit/install-ssm-agent.sh" "$kit/ssm/amazon-ssm-agent.rpm" "$kit/ssm/amazon-ssm-agent.rpm.sig" \
        "$kit/ssm/amazon-ssm-agent.asc" "$ssm_version" "$ssm_digest" {guest_lock}>&-
fi
helper_dir=/usr/local/libexec/iso-ami
[[ ! -L $helper_dir ]] || fail 'unexpected symlink for installed guest helpers'
install -d -m 0755 -- "$helper_dir"
install -m 0755 -- "$kit/collect-evidence.sh" "$kit/ena.sh" "$kit/nitro-preflight.py" \
    "$kit/kernel-transition.py" "$kit/console-evidence.sh" "$kit/grow-root.sh" "$helper_dir/"
install -m 0644 -- "$kit/profile.json" "$helper_dir/"
install -D -m 0644 -- "$kit/iso-ami-console-evidence.service" /etc/systemd/system/iso-ami-console-evidence.service
grow_config=/etc/cloud/cloud.cfg.d/98-isoami-lvm-grow.cfg
grow_service=/etc/systemd/system/iso-ami-grow-root.service
install -d -m 0755 -- /etc/cloud/cloud.cfg.d
cat > "$grow_config" <<'CLOUD'
growpart:
  mode: "off"
resize_rootfs: false
CLOUD
chmod 0644 -- "$grow_config"
install -D -m 0644 -- "$kit/iso-ami-grow-root.service" "$grow_service"
systemctl --root=/ enable iso-ami-console-evidence.service iso-ami-grow-root.service
if [[ $repository == false && -d $kit/aws-cli ]]; then
    bash "$kit/install-awscli-zip.sh" --fixtures "$kit/aws-cli" --apply {guest_lock}>&-
    install -m 0644 -- "$kit/aws-cli-zip.lock.json" "$helper_dir/"
fi
if selinuxenabled; then
    restorecon -RFx -- "$helper_dir"
    restorecon -F -- /etc/systemd/system/iso-ami-console-evidence.service "$grow_config" "$grow_service"
    find "$helper_dir" -xdev -exec matchpathcon -V -- {} + >/dev/null || fail 'installed helper labels differ from policy'
fi
