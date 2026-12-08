#!/usr/bin/env bash

# Purpose: Prepare the installed Photon OS 5.0 guest with a verified kernel and AWS-ready boot configuration.
# Prerequisites: The x86_64 Photon 5.0 ISO install, UEFI, trusted read-only kit, and official TDNF repositories.
# Usage examples: bash prepare-guest.sh --kit /run/isoami-guest --apply
# Known limitations: Amazon EC2 networking, SSM registration, and AMI import need separate AWS acceptance.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'prepare-guest: %s\n' "$*" >&2; exit 1; }

replace_grub_environment() {
    local path=$1 current assignment stage
    shift
    local -a retained=()
    if [[ -e $path || -L $path ]]; then
        [[ -f $path && ! -L $path ]] || fail "unexpected GRUB environment type: $path"
        if [[ -s $path ]]; then
            current=$(grub2-editenv "$path" list) || fail "cannot read GRUB environment: $path"
            while IFS= read -r assignment; do
                [[ -n $assignment ]] || continue
                [[ $assignment =~ ^[a-zA-Z_][a-zA-Z_0-9]*= ]] ||
                    fail "invalid GRUB environment assignment: $path"
                retained+=("$assignment")
            done <<< "$current"
        fi
    fi
    # Photon RPMs ship short readable blocks. GRUB's set operation needs
    # the padding supplied by a freshly created environment.
    stage="$work/grub-environment"
    grub2-editenv "$stage" create || fail 'cannot create a padded GRUB environment'
    grub2-editenv "$stage" set "${retained[@]}" "$@" || fail 'cannot configure the padded GRUB environment'
    local boot_stage
    boot_stage=$(mktemp -- "${path%/*}/.isoami-grub.XXXXXXXX")
    if ! install -m 0600 -- "$stage" "$boot_stage" || ! mv -Tf -- "$boot_stage" "$path"; then
        rm -f -- "$boot_stage"
        fail "cannot replace GRUB environment: $path"
    fi
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    printf 'Usage: %s --kit DIR --apply\n' "${0##*/}"
    exit 0
fi
[[ $# == 3 && $1 == --kit && -n $2 && $3 == --apply ]] ||
    fail 'use --kit DIR --apply'
kit=$(realpath -e -- "$2") || fail 'cannot resolve the guest kit directory'
[[ -d $kit && $(uname -m) == x86_64 && -d /sys/firmware/efi && $EUID == 0 ]] ||
    fail 'apply requires root in the x86_64 UEFI guest'
if ! grep -Eq '^ID=("photon"|photon)$' /etc/os-release ||
   ! grep -Eq '^VERSION_ID=("5\.0"|5\.0)$' /etc/os-release; then
    fail 'this preparation requires VMware Photon OS 5.0'
fi
[[ ! -e $kit/rpms && ! -L $kit/rpms ]] || fail 'Photon preparation uses the signed official repositories'
for asset in profile.json ena.sh ena-source.pin collect-evidence.sh console-evidence.sh         iso-ami-console-evidence.service install-aws-tools.sh oci-rpm-policy.sh oci-rpm-install.sh         oci-rpm-policy.json oci-rpms.tsv photon-repositories.repo VMWARE-RPM-GPG-KEY-4096; do
    [[ -f $kit/$asset && -s $kit/$asset && ! -L $kit/$asset ]] || fail "missing guest kit asset: $asset"
done
mkdir -p -- /run/lock
exec {prepare_lock}>/run/lock/iso-ami-photon-prepare.lock
flock -n "$prepare_lock" || fail 'another Photon preparation is running'

work=$(mktemp -d -- /run/iso-ami-photon.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
state=/var/lib/iso-ami
install -d -m 0755 -- "$state" /etc/iso-ami/repos
install -m 0644 -- "$kit/photon-repositories.repo" /etc/iso-ami/repos/
install -m 0644 -- "$kit/VMWARE-RPM-GPG-KEY-4096" /etc/iso-ami/
cat > "$work/tdnf.conf" <<'CONF'
[main]
gpgcheck=1
installonly_limit=3
repodir=/etc/iso-ami/repos
cachedir=/var/cache/iso-ami-tdnf
CONF
install -m 0644 -- "$work/tdnf.conf" /etc/iso-ami/tdnf.conf
manager=(tdnf -c /etc/iso-ami/tdnf.conf --noplugins)
if ! command -v jq >/dev/null; then
    "${manager[@]}" -y install jq {prepare_lock}>&- || fail 'cannot install the native jq prerequisite'
fi

ena_pin=$(jq -ers '
    select(length == 1) | .[0]
    | select(.id == "photon-os/5.0" and .guest.identity_id == "photon"
        and .guest.identity_version == "5.0" and .guest.ena_provider == "kbuild"
        and (.guest.repository_ids | sort) == ["photon-release", "photon-updates"])
    | .guest.source_archive | [.version,.filename,.sha256] | @tsv
' "$kit/profile.json") || fail 'invalid Photon guest profile'
[[ $(< "$kit/ena-source.pin") == "$ena_pin" ]] || fail 'the kit ENA pin does not match the guest profile'
IFS=$'\t' read -r ena_version ena_filename ena_sha <<< "$ena_pin"
[[ $ena_filename =~ ^[A-Za-z0-9][A-Za-z0-9._-]+\.tar\.gz$ &&
   -f $kit/$ena_filename && ! -L $kit/$ena_filename ]] || fail 'missing pinned ENA source archive'

# Refresh stock RPMs and tools from the scoped repositories before selecting the kernel.
"${manager[@]}" -y --refresh update {prepare_lock}>&- || fail 'Photon repository update failed'
"${manager[@]}" -y install bc binutils cloud-init cloud-utils coreutils cpio curl diffutils dracut \
    e2fsprogs elfutils-libelf-devel gptfdisk \
    findutils gawk gcc gnupg grep grub2 gzip jq kmod libselinux-utils make \
    openssl-devel sed tar unzip util-linux {prepare_lock}>&- || fail 'cannot install Photon preparation dependencies'
for command in cloud-init dracut getenforce growpart grub2-editenv lsinitrd modinfo modprobe resize2fs rpm systemctl; do
    command -v "$command" >/dev/null || fail "missing Photon preparation tool: $command"
done

# shellcheck source=../../guest/oci-rpm-install.sh
source "$kit/oci-rpm-install.sh"
bash "$kit/oci-rpm-policy.sh" plan "$kit/oci-rpm-policy.json" "$kit/oci-rpms.tsv" photon-os/5.0 > "$work/oci-plan.json"
jq -er '.requests[]' "$work/oci-plan.json" > "$work/oci-requests"
# An unfiltered native query avoids the TDNF multi-target repoquery crash.
# The allowed repositories and required RPM identities are checked before install.
{ cat -- "$work/oci-requests"; printf '%s\n' linux.x86_64 linux-devel.x86_64; } > "$work/requests"
"${manager[@]}" --cacheonly -q --json repoquery --available \
    > "$work/available.json" {prepare_lock}>&- || fail 'native TDNF package query failed'
jq -er --rawfile requests "$work/requests" '
    ($requests | split("\n") | map(select(length > 0))) as $identities
    | select(type == "array" and length > 0)
    | .[]
    | (.Name + "." + .Arch) as $identity
    | select(($identities | index($identity)) != null)
    | select((.Name | test("^[A-Za-z0-9][A-Za-z0-9._+-]*$"))
        and (.Arch | IN("noarch", "x86_64")) and (.Repo | IN("photon-release","photon-updates")))
    | . as $rpm
    | (.Evr | capture("^(?:(?<epoch>[0-9]+):)?(?<version>[A-Za-z0-9._+~^]+)-(?<release>[A-Za-z0-9._+~^]+)$"))
    | [$rpm.Name, (.epoch // "0"), .version, .release, $rpm.Arch, $rpm.Repo] | @tsv
' "$work/available.json" > "$work/all-candidates.tsv" || fail 'cannot parse native TDNF candidates'
# TDNF does not offer DNF's --latest-limit. RPM's native comparator determines the
# order and retains identical NEVRAs that are present in both signed repositories.
rpm --eval '%{lua:
    local latest = {}
    for row in io.lines() do
        local name,epoch,version,release,arch = row:match("^(%S+)\t(%d+)\t(%S+)\t(%S+)\t(%S+)\t%S+$")
        if not name then error("invalid TDNF candidate row") end
        local key = name .. "." .. arch
        local current = latest[key]
        local order = 1
        if current then
            order = tonumber(epoch) - current.epoch
            if order == 0 then order = rpm.vercmp(version, current.version) end
            if order == 0 then order = rpm.vercmp(release, current.release) end
        end
        if order > 0 then
            latest[key] = {epoch=tonumber(epoch), version=version, release=release, rows={row}}
        elseif order == 0 then
            current.rows[#current.rows+1] = row
        end
    end
    for _, entry in pairs(latest) do
        for _, row in ipairs(entry.rows) do print(row .. "\n") end
    end
}' < "$work/all-candidates.tsv" | sed '/^$/d' | sort -u > "$work/latest.tsv" ||
    fail 'cannot order native TDNF candidates'
kernel=$(awk -F '\t' '$1 == "linux" && $5 == "x86_64" {print $3 "-" $4}' "$work/latest.tsv" | sort -u)
headers=$(awk -F '\t' '$1 == "linux-devel" && $5 == "x86_64" {print $3 "-" $4}' "$work/latest.tsv" | sort -u)
[[ $kernel =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+([.][0-9]+)*\.ph5$ && $headers == "$kernel" ]] ||
    fail 'official repositories do not provide a matching versioned Photon linux and linux-devel'
kernel_query=$(awk -F '\t' '$1 == "linux" && $5 == "x86_64" {print $2 ":" $3 "-" $4}' "$work/latest.tsv" | sort -u)
header_query=$(awk -F '\t' '$1 == "linux-devel" && $5 == "x86_64" {print $2 ":" $3 "-" $4}' "$work/latest.tsv" | sort -u)
[[ $kernel_query == "0:$kernel" && $header_query == "0:$kernel" ]] ||
    fail 'unexpected Photon kernel package epoch'
awk -F '\t' 'NR == FNR {request[$0]=1; next} ($1 "." $5) in request' \
    "$work/oci-requests" "$work/latest.tsv" > "$work/oci-candidates.tsv"
bash "$kit/oci-rpm-policy.sh" resolve "$work/oci-plan.json" "$work/oci-candidates.tsv" > "$work/oci-rpm-resolved.json"
jq -er '.packages[].nevra' "$work/oci-rpm-resolved.json" > "$work/oci-nevras"
mapfile -t targets < "$work/oci-nevras"
"${manager[@]}" -y --best install "linux-$kernel_query.x86_64" "linux-devel-$header_query.x86_64" "${targets[@]}" \
    {prepare_lock}>&- || fail 'cannot install the selected Photon kernel and OCI-derived RPMs'
for name in linux linux-devel; do
    rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' "$name" |
        grep -Fx -- "$kernel.x86_64" >/dev/null || fail "the selected $name RPM was not installed"
done

kernel_image="/boot/vmlinuz-$kernel"
kernel_config="/boot/linux-$kernel.cfg"
[[ -s $kernel_image && ! -L $kernel_image && -s $kernel_config && ! -L $kernel_config ]] ||
    fail 'the selected Photon kernel or GRUB environment was not installed'
[[ -s /boot/efi/EFI/BOOT/BOOTX64.EFI && ! -L /boot/efi/EFI/BOOT/BOOTX64.EFI ]] ||
    fail 'the Photon UEFI fallback loader is missing'
if [[ $(uname -r) == "$kernel" ]]; then
    label_mode=guest
else
    [[ $(getenforce) == Disabled ]] ||
        fail 'cross-kernel Photon guest preparation expects the stock disabled SELinux mode'
    label_mode=oci
fi
# The vendor ENA is already supplied under updates/. Name the replacement
# directory explicitly so depmod selects our matching checked build.
printf 'override ena %s updates/iso-ami\n' "$kernel" > "$work/ena.conf"
install -D -m 0644 -- "$work/ena.conf" /etc/depmod.d/99-iso-ami-ena-photon.conf
ena=(--build-method kbuild --kernel-release "$kernel" --version "$ena_version"
    --sha256 "$ena_sha" --evidence "$state/ena.json")
bash "$kit/ena.sh" --install "${ena[@]}" --label-mode "$label_mode" --source "$kit/$ena_filename" {prepare_lock}>&- ||
    fail 'cannot build the selected Photon kernel ENA module'

declare -a drivers=()
for name in ena nvme nvme_core virtio_blk; do
    module=$(modinfo -k "$kernel" -F filename -- "$name") || fail "missing driver: $name"
    if [[ $module != '(builtin)' ]]; then
        [[ -f $module && -s $module ]] || fail "missing driver module: $name"
        drivers+=("$name")
    fi
done
initramfs="/boot/initramfs-$kernel.img"
# Photon dracut strips modules by default, changing the verified Kbuild bytes.
dracut --force --no-hostonly --nostrip --add-drivers "${drivers[*]}" "$initramfs" "$kernel" {prepare_lock}>&- ||
    fail 'cannot build the portable Photon initramfs'
bash "$kit/ena.sh" --verify "${ena[@]}" --check-initramfs || fail 'the Photon initramfs lacks the selected ENA bytes'
[[ -L /boot/photon.cfg || ! -e /boot/photon.cfg ]] || fail 'unexpected Photon kernel selector type'
replace_grub_environment "$kernel_config" "photon_linux=vmlinuz-$kernel" "photon_initrd=${initramfs##*/}"
ln -sfnT -- "${kernel_config##*/}" /boot/photon.cfg
replace_grub_environment /boot/user.cfg 'user_cmdline=console=tty0 console=ttyS0,115200n8 rootwait'
systemctl --root=/ enable serial-getty@ttyS0.service

cat > "$work/cloud.cfg" <<'CLOUD'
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
    name: photon
    gecos: Photon OS EC2 user
    shell: /bin/bash
    lock_passwd: true
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
CLOUD
install -D -m 0644 -- "$work/cloud.cfg" /etc/cloud/cloud.cfg.d/99-iso-ami-ec2.cfg
for unit in cloud-init-local.service cloud-init.service cloud-init-main.service cloud-init-network.service \
    cloud-config.service cloud-final.service cloud-init.target; do
    [[ -f /usr/lib/systemd/system/$unit ]] || continue
    unit_state=$(systemctl --root=/ is-enabled "$unit" 2>/dev/null) || :
    case "$unit_state" in
        enabled|static|indirect|alias) ;;
        disabled) systemctl --root=/ enable "$unit" || fail "could not enable $unit" ;;
        *) fail "unexpected cloud-init unit state: $unit ($unit_state)" ;;
    esac
done

helper_dir=/usr/local/libexec/iso-ami
[[ ! -L $helper_dir ]] || fail 'unexpected guest helper directory'
install -d -m 0755 -- "$helper_dir"
install -m 0755 -- "$kit/collect-evidence.sh" "$kit/console-evidence.sh" "$kit/ena.sh" "$helper_dir/"
install -m 0644 -- "$kit/profile.json" "$helper_dir/"
install -D -m 0644 -- "$kit/iso-ami-console-evidence.service" /etc/systemd/system/iso-ami-console-evidence.service
systemctl --root=/ enable iso-ami-console-evidence.service
bash "$kit/install-aws-tools.sh" --kit "$kit" --package-manager tdnf --reposdir /etc/iso-ami/repos \
    --repo photon-release --repo photon-updates --apply {prepare_lock}>&- || fail 'cannot install verified AWS tools'
oci_rpm_record "$kit" "$work" "$state" || fail 'installed Photon OCI RPMs do not match the selected NEVRAs'
rpm -qa --qf '%{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$work/repository-install.rpms"
[[ -s $work/repository-install.rpms ]] || fail 'Photon package manifest is empty'
manifest_sha=$(sha256sum < "$work/repository-install.rpms")
jq -n --arg release "$kernel" --arg hash "${manifest_sha%% *}" \
    --slurpfile oci "$state/oci-rpm-install.json" '
    {schema:1,kernel_release:$release,repos:["photon-release","photon-updates"],
     rpm_manifest_sha256:$hash,
     oci_rpm:($oci[0] | {schema,profile_id,image,inventory_sha256,policy_sha256,resolved_sha256,counts})}
' > "$work/repository-install.json"
install -m 0644 -- "$work/repository-install.rpms" "$state/"
install -m 0644 -- "$work/repository-install.json" "$state/"
"${manager[@]}" --cacheonly clean packages {prepare_lock}>&- || fail 'could not clear cached Photon RPMs'

cat > "$work/ec2.network" <<'NETWORK'
[Match]
Name=e*

[Network]
DHCP=ipv4
NETWORK
install -D -m 0644 -- "$work/ec2.network" /etc/systemd/network/05-isoami-ec2.network
rm -f -- /etc/systemd/network/05-isoami-bootstrap.network
printf '%s\n' "Photon guest preparation completed for Linux $kernel."
