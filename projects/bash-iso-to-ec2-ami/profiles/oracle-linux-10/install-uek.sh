#!/usr/bin/env bash

# Purpose: Resolve Oracle Linux 10 updates and select the matching latest UEK8 build environment.
# Prerequisites: Root in the Oracle Linux 10 x86_64 installer chroot or target OCI container.
# Usage examples: install-uek.sh --apply, or install-uek.sh --apply --packages-only for OCI.
# Known limitations: The ISO profile qualifies version 10.3. Crossing a minor version requires revising the profile.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'install-uek: %s\n' "$*" >&2; exit 1; }

set_uek_update_policy() (
    local path=/etc/sysconfig/kernel temporary line
    [[ ! -L $path && ( ! -e $path || -f $path ) ]] || fail 'unsafe kernel update policy file'
    install -d -m 0755 -- /etc/sysconfig
    temporary=$(mktemp -- /etc/sysconfig/.isoami-kernel.XXXXXXXX) || fail 'cannot stage the kernel update policy'
    trap 'rm -f -- "$temporary"' EXIT
    if [[ -f $path ]]; then
        while IFS= read -r line || [[ -n $line ]]; do
            if [[ ! $line =~ ^[[:space:]]*(export[[:space:]]+)?(DEFAULTKERNEL|UPDATEDEFAULT)[[:space:]]*= ]]; then
                printf '%s\n' "$line"
            fi
        done < "$path" > "$temporary"
    fi
    printf '%s\n' 'UPDATEDEFAULT=yes' 'DEFAULTKERNEL=kernel-uek-core' >> "$temporary"
    chmod 0644 -- "$temporary"
    mv -fT -- "$temporary" "$path"
)

packages_only=false
[[ ${1:-} == --apply ]] || fail 'use --apply inside the guest or disposable target container'
shift
if [[ ${1:-} == --packages-only ]]; then packages_only=true; shift; fi
(( $# == 0 && EUID == 0 )) || fail 'unexpected arguments or insufficient guest privilege'
if ! grep -Fqx -e 'ID=ol' -e 'ID="ol"' /etc/os-release ||
   ! grep -Eq '^VERSION_ID=("?10(\.[0-9]+)?"?)$' /etc/os-release ||
   [[ $(uname -m) != x86_64 ]]; then
    fail 'Oracle Linux 10 x86_64 is required'
fi
if [[ $packages_only == false && ! -d /sys/firmware/efi ]]; then
    fail 'UEFI installation is required to select the UEK boot entry'
fi
[[ -s /etc/pki/rpm-gpg/RPM-GPG-KEY-oracle ]] || fail 'the native Oracle RPM key is missing'
[[ -r /etc/iso-ami/repos/oracle-linux-10.repo ]] || fail 'the Oracle build repositories are missing'

assets=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=../../guest/oci-rpm-install.sh
source "$assets/oci-rpm-install.sh"
state=/var/lib/iso-ami
install -d -m 0755 -- "$state"
work=$(mktemp -d -- "$state/.repository.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

dnf_opts=(--releasever=10 --noplugins --setopt=reposdir=/etc/iso-ami/repos
    --setopt=install_weak_deps=False --setopt=best=True)
repos=(--repo=isoami-ol10-baseos --repo=isoami-ol10-appstream --repo=isoami-ol10-uekr8)
dnf "${dnf_opts[@]}" "${repos[@]}" --refresh makecache ||
    fail 'cannot refresh all required Oracle production repositories'
release=$(dnf "${dnf_opts[@]}" --repo=isoami-ol10-uekr8 -q repoquery \
    --arch=x86_64 --latest-limit=1 --queryformat '%{version}-%{release}.%{arch}' kernel-uek) ||
    fail 'cannot query the latest x86_64 UEK Release 8'
[[ $release =~ ^6\.12\.[0-9]+-[0-9]+(\.[0-9]+)+\.el10uek\.x86_64$ ]] ||
    fail 'UEK repository did not return one supported UEK Release 8 build'
kernel_packages=(kernel-uek kernel-uek-core kernel-uek-modules-core kernel-uek-modules kernel-uek-devel)
packages=()
for name in "${kernel_packages[@]}"; do packages+=("$name-$release"); done

oci_rpm_resolve "$assets" oracle-linux/10 "$work" dnf "${dnf_opts[@]}" "${repos[@]}" ||
    fail 'cannot resolve the official OCI-derived RPMs from the approved Oracle repositories'
mapfile -t oci_packages < "$work/oci-nevras"
dnf "${dnf_opts[@]}" "${repos[@]}" -y upgrade || fail 'cannot update the installation from the official Oracle repositories'
dnf "${dnf_opts[@]}" "${repos[@]}" -y install "${packages[@]}" "${oci_packages[@]}" \
    gcc make binutils elfutils-libelf-devel openssl-devel grubby dnf-plugins-core cloud-utils-growpart ||
    fail 'cannot install the matching UEK packages and ENA build prerequisites'
for item in "${packages[@]}"; do
    rpm -q -- "$item" >/dev/null || fail "selected UEK RPM was not installed: $item"
done
build_dir="/lib/modules/$release/build"
[[ -r $build_dir/Makefile && -s $build_dir/Module.symvers ]] ||
    fail 'the selected UEK build tree or symbol versions are missing'
kernel_update_policy=null
if [[ $packages_only == false ]]; then
    image="/boot/vmlinuz-$release"
    [[ -s $image && ! -L $image ]] || fail 'the selected UEK boot image is missing'
    grubby --update-kernel "$image" --remove-args 'console'
    grubby --update-kernel "$image" --args 'console=tty0 console=ttyS0,115200n8'
    grubby --set-default "$image"
    [[ $(grubby --default-kernel) == "$image" ]] || fail 'the saved default is not the selected UEK'
    set_uek_update_policy
    kernel_update_policy='{"default_kernel_package":"kernel-uek-core","update_default":true}'
    systemctl enable serial-getty@ttyS0.service
fi

oci_rpm_record "$assets" "$work" "$state" || fail 'cannot verify the installed OCI-derived RPMs'
rpm -qa --qf '%{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$work/repository-install.rpms"
[[ -s $work/repository-install.rpms ]] || fail 'the RPM inventory is empty'
manifest_sha=$(sha256sum < "$work/repository-install.rpms")
manifest_sha=${manifest_sha%% *}
jq -n --arg kernel_release "$release" --arg rpm_manifest_sha256 "$manifest_sha" \
    --argjson kernel_update_policy "$kernel_update_policy" \
    --slurpfile oci "$state/oci-rpm-install.json" '
    {schema:1, $kernel_release, repos:["isoami-ol10-baseos","isoami-ol10-appstream","isoami-ol10-uekr8"],
     $rpm_manifest_sha256, $kernel_update_policy,
     oci_rpm:($oci[0] | {schema,profile_id,image,inventory_sha256,policy_sha256,resolved_sha256,counts})}' > "$work/repository-install.json"
mv -fT -- "$work/repository-install.rpms" "$state/repository-install.rpms"
mv -fT -- "$work/repository-install.json" "$state/repository-install.json"
printf 'Oracle production repositories selected UEK %s\n' "$release"
