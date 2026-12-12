#!/usr/bin/env bash

# Purpose: Collect guest evidence for a disk-only validation boot.
# Prerequisites: Bash, jq, and a running guest with Linux system utilities.
# Usage examples: bash collect-evidence.sh --challenge TOKEN --profile azure-linux/4.0
# Known limitations: Evidence belongs to the running guest and its supplied boot challenge.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail

usage() {
    printf 'Usage: %s --challenge TOKEN --profile DISTRO/VERSION [--output FILE]\n' "${0##*/}"
}

fail() {
    printf 'collect-evidence: %s\n' "$*" >&2
    exit 1
}

challenge=''
profile_id=''
output=''
while (( $# )); do
    case "$1" in
        --challenge|--profile|--output)
            (( $# >= 2 )) || fail "$1 requires a value"
            [[ -n $2 ]] || fail "$1 requires a nonempty value"
            case "$1" in
                --challenge) [[ -z $challenge ]] || fail 'duplicate --challenge'; challenge=$2 ;;
                --profile) [[ -z $profile_id ]] || fail 'duplicate --profile'; profile_id=$2 ;;
                --output) [[ -z $output ]] || fail 'duplicate --output'; output=$2 ;;
            esac
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) fail "unknown option: $1" ;;
    esac
done
[[ $challenge =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || fail 'supply a valid --challenge token'
[[ $profile_id =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail 'supply --profile DISTRO/VERSION'
command -v jq >/dev/null || fail 'jq is required'

os_value() {
    local file=$1 name=$2 line value
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line == "$name="* ]]; then
            value=${line#*=}
            value=${value%$'\r'}
            case "$value" in
                \"*\") value=${value#\"}; value=${value%\"} ;;
                \'*\') value=${value#\'}; value=${value%\'} ;;
            esac
            [[ $value =~ ^[A-Za-z0-9._-]+$ ]] || return 1
            printf '%s\n' "$value"
            return
        fi
    done < "$file"
    return 1
}

kernel_option_builtin() {
    local option=$1 config
    for config in "/boot/config-$kernel_release" "/lib/modules/$kernel_release/config"; do
        if [[ -r $config ]] && grep -Fqx -- "$option=y" "$config"; then return 0; fi
    done
    if [[ -r /proc/config.gz ]] && command -v gzip >/dev/null; then
        gzip -cd /proc/config.gz | grep -Fx -- "$option=y" >/dev/null
        return
    fi
    return 1
}

module_matches_kernel() {
    local name=$1 filename vermagic
    filename=$(modinfo -k "$kernel_release" -F filename -- "$name" 2>/dev/null) || return 1
    [[ -n $filename ]] || return 1
    if [[ $filename == '(builtin)' ]]; then return 0; fi
    [[ -f $filename ]] || return 1
    vermagic=$(modinfo -k "$kernel_release" -F vermagic -- "$name" 2>/dev/null) || return 1
    [[ ${vermagic%% *} == "$kernel_release" ]]
}

has_ena() {
    local aliases
    command -v modinfo >/dev/null || return 1
    module_matches_kernel ena || return 1
    aliases=$(modinfo -k "$kernel_release" -F alias -- ena 2>/dev/null) || return 1
    grep -Eiq '^pci:v00001d0fd(00000051|00000ec2|00001ec2|0000ec20|0000ec21)' <<< "$aliases"
}

# Resolve the module used by modprobe for the running release. A kernel-owned
# driver must come from the kernel tree and match its installed RPM file digest.
kernel_ena_evidence() {
    local module kind=module relative file metadata owner packaged_release digest actual
    local -a rpm_paths
    module=$(modinfo -k "$kernel_release" -F filename -- ena 2>/dev/null) || return 1
    if [[ $module == '(builtin)' ]]; then
        kind=builtin
        rpm_paths=("/boot/config-$kernel_release" "/lib/modules/$kernel_release/config" "/usr/lib/modules/$kernel_release/config")
    else
        module=$(realpath -e -- "$module") || return 1
        file=${module##*/}
        [[ $file =~ ^ena\.ko(\.(gz|xz|zst))?$ ]] || return 1
        relative="modules/$kernel_release/kernel/drivers/net/ethernet/amazon/ena/$file"
        [[ $module == "/lib/$relative" || $module == "/usr/lib/$relative" ]] || return 1
        # Some RPMs record the pre-usrmerge path even though modinfo resolves
        # its canonical path under /usr/lib. Require both to address this file.
        rpm_paths=("/lib/$relative" "/usr/lib/$relative")
    fi
    for file in "${rpm_paths[@]}"; do
        [[ -f $file && ! -L $file ]] || continue
        if [[ $kind == module ]]; then
            [[ $(realpath -e -- "$file") == "$module" ]] || continue
        else
            grep -Fqx 'CONFIG_ENA_ETHERNET=y' "$file" || continue
        fi
        metadata=$(rpm -qf --qf '%{NAME}\t%{VERSION}-%{RELEASE}.%{ARCH}\n' -- "$file" 2>/dev/null) || continue
        [[ $metadata != *$'\n'* ]] || continue
        IFS=$'\t' read -r owner packaged_release <<< "$metadata"
        jq -en --argjson owners "$ena_kernel_packages" --arg owner "$owner" \
            '$owners | index($owner) != null' >/dev/null || continue
        [[ $packaged_release == "$kernel_release" ]] || continue
        digest=$(rpm -qf --qf '[%{FILENAMES}\t%{FILEDIGESTS}\n]' -- "$file" 2>/dev/null |
            awk -F '\t' -v path="$file" '$1 == path { digest=$2; hits++ } END {
                if (hits != 1) exit 1
                print digest
            }') || continue
        [[ $digest =~ ^[a-f0-9]{64}$ ]] || continue
        actual=$(sha256sum < "$file") || continue
        [[ ${actual%% *} == "$digest" ]] || continue
        jq -cn --arg release "$kernel_release" --arg kind "$kind" --arg owner "$owner" \
            --arg packaged "$packaged_release" --arg digest "$digest" '
            {schema:1,kernel_release:$release,kind:$kind,module_owner:$owner,packaged_release:$packaged,
             module_sha256:(if $kind == "module" then $digest else null end)}'
        return
    done
    return 1
}

# Bind the preparation result to the module selected for this boot.
ena_abi_evidence() (
    local evidence=/var/lib/iso-ami/ena.json module actual
    [[ -f $evidence && -r $evidence && ! -L $evidence ]] || return 1
    if [[ $ena_provider == kbuild || $ena_provider == dkms ]]; then
        local pin version digest verified
        local helper="$collector_dir/ena.sh"
        [[ -f $helper && -r $helper && ! -L $helper ]] || return 1
        pin=$(jq -er '
            .guest.source_archive
            | select((.version | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
                and (.sha256 | test("^[0-9a-f]{64}$")))
            | [.version,.sha256] | @tsv
        ' "$collector_profile") || return 1
        IFS=$'\t' read -r version digest <<< "$pin"
        verified=$(mktemp -- /run/iso-ami-ena-verified.XXXXXXXX) || return 1
        trap 'rm -f -- "$verified"' EXIT
        bash "$helper" --verify --build-method "$ena_provider" --check-initramfs \
            --kernel-release "$kernel_release" --version "$version" --sha256 "$digest" \
            --evidence "$verified" >/dev/null || return 1
        jq -ce --slurpfile prepared "$evidence" --arg method "$ena_provider" '
            . as $current
            | select(($prepared | length) == 1 and .build_method == $method
                and .initramfs_module_sha256 == .module_sha256
                and ($prepared[0] | .schema == 1 and .build_method == $method
                    and .kernel_release == $current.kernel_release and .source_sha256 == $current.source_sha256
                    and .module_sha256 == $current.module_sha256
                    and ($method != "kbuild" or .initramfs_sha256 == $current.initramfs_sha256)))
        ' "$verified"
        return
    fi
    module=$(modinfo -k "$kernel_release" -F filename -- ena 2>/dev/null) || return 1
    [[ -f $module ]] || return 1
    actual=$(sha256sum < "$module") || return 1
    jq -ces --arg kernel "$kernel_release" --arg digest "${actual%% *}" '
        select(length == 1) | .[0]
        | select(.schema == 1 and .kernel_release == $kernel and .module_sha256 == $digest
            and (.matched_symbol_crcs | type == "number" and . > 0))
    ' "$evidence"
)

has_nvme() {
    kernel_option_builtin CONFIG_BLK_DEV_NVME && return 0
    command -v modinfo >/dev/null && module_matches_kernel nvme
}

# Follow the block ancestry of the mounted root. An available driver does
# not by itself establish which physical disk backs the running guest.
has_nvme_root() {
    local root_device ancestry
    root_device=$(findmnt -nr -o MAJ:MIN --target / 2>/dev/null) || return 1
    [[ $root_device =~ ^[0-9]+:[0-9]+$ && -b /dev/block/$root_device ]] || return 1
    ancestry=$(lsblk --inverse --noheadings --raw --output TYPE,KNAME -- "/dev/block/$root_device") || return 1
    awk '
        $1 == "disk" {
            disks++
            if ($2 !~ /^nvme[0-9]+n[0-9]+$/ || NF != 2) failed = 1
        }
        END { exit (disks == 0 || failed == 1) }
    ' <<< "$ancestry"
}

has_cloud_init() {
    local state unit cmdline=''
    command -v cloud-init >/dev/null && command -v python3 >/dev/null || return 1
    [[ ! -e /etc/cloud/cloud-init.disabled && ! -L /etc/cloud/cloud-init.disabled ]] || return 1
    if [[ -r /proc/cmdline ]]; then IFS= read -r cmdline < /proc/cmdline || :; fi
    [[ " $cmdline " != *' cloud-init=disabled '* ]] || return 1
    if [[ $ena_provider == kernel || $ena_provider == kbuild ]]; then
        # A networkless validation boot may have no datasource. Inspect
        # the persistent stages and let the generator select EC2 at launch.
        command -v systemctl >/dev/null || return 1
        [[ -x /usr/lib/systemd/system-generators/cloud-init-generator ]] || return 1
        for unit in cloud-init.target cloud-init-local.service cloud-config.service cloud-final.service; do
            state=$(systemctl --root=/ is-enabled "$unit" 2>/dev/null) || :
            case "$state" in enabled|static|indirect|alias) ;; *) return 1 ;; esac
        done
        for unit in cloud-init.service cloud-init-main.service cloud-init-network.service; do
            [[ -f /usr/lib/systemd/system/$unit ]] || continue
            state=$(systemctl --root=/ is-enabled "$unit" 2>/dev/null) || :
            case "$state" in enabled|static|indirect|alias) ;; *) return 1 ;; esac
        done
    elif command -v systemctl >/dev/null && [[ -d /run/systemd/system ]]; then
        for unit in cloud-init.target cloud-init-local.service cloud-init.service cloud-init-main.service; do
            state=$(systemctl is-enabled "$unit" 2>/dev/null) || :
            [[ $state != masked && $state != masked-runtime ]] || return 1
        done
        state=$(systemctl is-enabled cloud-init.target 2>/dev/null) || :
        [[ $state != disabled ]] || return 1
        state=$(systemctl show -p LoadState --value cloud-init-local.service 2>/dev/null) || return 1
        [[ $state == loaded ]] || return 1
    fi
    python3 - "$ena_provider" <<'PY'
import importlib.util
import pathlib
import sys

try:
    import yaml
except ImportError:
    sys.exit(1)

try:
    ec2 = importlib.util.find_spec('cloudinit.sources.DataSourceEc2')
    if ec2 is None:
        sys.exit(1)
    root = pathlib.Path('/etc/cloud')
    paths = [root / 'cloud.cfg', *sorted((root / 'cloud.cfg.d').glob('*.cfg'))]
    effective = {}
    for path in paths:
        if not path.is_file():
            continue
        config = yaml.safe_load(path.read_text(encoding='utf-8'))
        if isinstance(config, dict):
            effective.update(config)
    datasources = effective.get('datasource_list')
    if sys.argv[1] in ('kernel', 'kbuild'):
        from cloudinit.sources.DataSourceEc2 import DataSourceEc2
        if datasources != ['Ec2'] or effective.get('disable_root') is not True or effective.get('ssh_pwauth') is not False:
            sys.exit(1)
    if datasources is not None and (not isinstance(datasources, list) or 'Ec2' not in datasources):
        sys.exit(1)
except (ImportError, OSError, ValueError, yaml.YAMLError):
    sys.exit(1)
PY
}

has_esp_fallback() {
    local mountpoint fs image
    [[ $boot_mode == uefi ]] || return 1
    command -v findmnt >/dev/null || return 1
    case "$architecture" in
        x86_64) image=BOOTX64.EFI ;;
        aarch64) image=BOOTAA64.EFI ;;
        *) return 1 ;;
    esac
    for mountpoint in /boot/efi /efi /boot; do
        fs=$(findmnt -n -o FSTYPE --mountpoint "$mountpoint" 2>/dev/null) || continue
        if [[ $fs == vfat && -s $mountpoint/EFI/BOOT/$image ]]; then return 0; fi
    done
    return 1
}

guest_selinux_mode() {
    local mode
    if command -v getenforce >/dev/null && mode=$(LC_ALL=C getenforce 2>/dev/null); then
        case "$mode" in
            Enforcing | Permissive | Disabled) printf '%s\n' "$mode"; return ;;
        esac
    fi
    if [[ -r /sys/fs/selinux/enforce ]]; then
        case $(< /sys/fs/selinux/enforce) in
            1) printf 'Enforcing\n'; return ;;
            0) printf 'Permissive\n'; return ;;
        esac
    fi
    printf 'Unknown\n'
}

ena_load_evidence() {
    local loaded=false version serial=/sys/class/dmi/id/product_serial
    [[ -r $serial && $(< "$serial") == "isoami-validation-$challenge" ]] || return 1
    if [[ $ena_ready == true ]] &&
        version=$(jq -er '.module_version | select(type == "string" and length > 0)' <<< "$ena_abi") &&
        command -v modprobe >/dev/null &&
        modprobe -- ena >&2 &&
        [[ -r /sys/module/ena/initstate && -r /sys/module/ena/version &&
            $(< /sys/module/ena/initstate) == live && $(< /sys/module/ena/version) == "$version" ]]; then
        loaded=true
    fi
    jq -cn --arg kernel_release "$kernel_release" --argjson loaded "$loaded" '{schema:1,$kernel_release,$loaded}'
}

release_file=/etc/os-release
[[ -r $release_file ]] || release_file=/usr/lib/os-release
[[ -r $release_file ]] || fail 'os-release is unreadable'
os_id=$(os_value "$release_file" ID) || fail 'could not read a valid distribution ID'
os_version=$(os_value "$release_file" VERSION_ID) || fail 'could not read a valid distribution version'
kernel_release=$(uname -r)
architecture=$(uname -m)
case "$architecture" in
    x86_64|amd64) architecture=x86_64 ;;
    aarch64|arm64) architecture=aarch64 ;;
    *) fail "unsupported architecture: $architecture" ;;
esac
boot_mode=legacy-bios
[[ ! -d /sys/firmware/efi ]] || boot_mode=uefi
root_uuid=''
if command -v findmnt >/dev/null; then
    root_uuid=$(findmnt -n -o UUID --target / 2>/dev/null) || root_uuid=''
fi
[[ $root_uuid =~ ^[A-Fa-f0-9-]+$ ]] || root_uuid=''

collector_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
collector_profile="$collector_dir/profile.json"
ena_provider=''
ena_kernel_packages='[]'
require_ena_load=false
kernel_update_package=''
if [[ -e $collector_profile || -L $collector_profile ]]; then
    [[ -f $collector_profile && ! -L $collector_profile ]] || fail 'unsafe installed profile'
    ena_provider=$(jq -ers --arg id "$profile_id" '
        select(length == 1 and .[0].id == $id) | .[0].guest.ena_provider // ""
        | select(IN("","kernel","dkms","kbuild"))
    ' "$collector_profile") || fail 'installed guest profile does not match the validation request'
    require_ena_load=$(jq -er '
        .guest | if has("require_ena_load") then .require_ena_load else false end
        | select(type == "boolean") | tostring
    ' "$collector_profile") || fail 'invalid ENA load policy'
    kernel_update_package=$(jq -er '
        .guest.kernel_update_package // ""
        | select(type == "string" and (. == "" or test("^[A-Za-z0-9][A-Za-z0-9_.+-]*$")))
    ' "$collector_profile") || fail 'invalid kernel update package policy'
    if [[ $ena_provider == kernel ]]; then
        ena_kernel_packages=$(jq -ce '
            .guest.ena_kernel_packages
            | select(type == "array" and length > 0 and (length == (unique | length))
                and all(.[]; type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._+-]*$")))
        ' "$collector_profile") || fail 'invalid kernel ENA package policy'
    fi
fi

# These are preflight observations inside the guest. They do not claim that an EC2 device was probed.
ena_ready=false
nvme_ready=false
cloud_init_ready=false
esp_fallback=false
selinux_autorelabel_pending=false
ssm_enabled=false
ssm_active=false
ssm_version=''
ena_abi=null
ena_kernel=null
ena_load=null
root_on_nvme=null
nitro_preflight=null
aws_cli_version=''
aws_cli_provider=''
repository_install=null
serial_console_ready=false
seed_access_clean=false
dkms_default_key_clean=false
if [[ $ena_provider == kernel ]]; then
    root_on_nvme=false
    if has_ena && ena_kernel=$(kernel_ena_evidence); then ena_ready=true; else ena_kernel=null; fi
    if has_nvme_root; then
        root_on_nvme=true
        has_nvme && nvme_ready=true
    fi
elif has_ena; then
    if ena_abi=$(ena_abi_evidence); then
        ena_ready=true
    else
        ena_abi=null
        if [[ $ena_provider == '' ]]; then ena_ready=true; fi
    fi
fi
if [[ $require_ena_load == true ]]; then
    ena_load=$(ena_load_evidence) || ena_load=null
fi
case "$ena_provider" in
    kbuild|dkms)
        root_on_nvme=false
        if has_nvme_root; then root_on_nvme=true; has_nvme && nvme_ready=true; fi ;;
    kernel) ;;
    *) has_nvme && nvme_ready=true ;;
esac
has_cloud_init && cloud_init_ready=true
has_esp_fallback && esp_fallback=true
if [[ -e /.autorelabel || -L /.autorelabel ]]; then selinux_autorelabel_pending=true; fi
if [[ ! -e /var/lib/dkms/mok.key && ! -L /var/lib/dkms/mok.key ]]; then dkms_default_key_clean=true; fi
if [[ -r /etc/passwd && ! -e /home/isoami-build && ! -L /home/isoami-build &&
    ! -e /etc/sudoers.d/90-isoami-build && ! -L /etc/sudoers.d/90-isoami-build ]]; then
    if ! grep -q '^isoami-build:' /etc/passwd; then seed_access_clean=true; fi
fi
if [[ $ena_provider == kernel || $ena_provider == kbuild ]] &&
   [[ -e /dev/disk/by-label/ISOAMI_KS || -L /dev/disk/by-label/ISOAMI_KS ||
      -e /dev/disk/by-label/ISOAMI_GUEST || -L /dev/disk/by-label/ISOAMI_GUEST ]]; then
    seed_access_clean=false
fi
nitro_helper=/usr/local/libexec/iso-ami/nitro-preflight.py
if [[ -r $nitro_helper ]] && command -v python3 >/dev/null; then
    nitro_preflight=$(python3 "$nitro_helper") || :
    if ! jq -se 'length == 1 and (.[0] | type == "object")' <<< "$nitro_preflight" >/dev/null; then
        nitro_preflight=null
    fi
fi
guest_cli_lock=/usr/local/libexec/iso-ami/aws-cli-zip.lock.json
cli_proof=/usr/local/libexec/iso-ami/aws-cli-proof.sh
if [[ -f $cli_proof && ! -L $cli_proof ]]; then
    if aws_cli=$(bash "$cli_proof"); then
        aws_cli_provider=$(jq -er '.provider | select(IN("rpm","aws-zip"))' <<< "$aws_cli") || aws_cli_provider=''
        aws_cli_version=$(jq -er '.version | select(test("^2[.][0-9]+[.][0-9]+$"))' <<< "$aws_cli") || aws_cli_version=''
    fi
elif [[ -r $guest_cli_lock ]]; then
    pinned_cli=$(jq -er '.version | select(type == "string" and test("^2\\.[0-9]+\\.[0-9]+$"))' "$guest_cli_lock") || pinned_cli=''
    if [[ -n $pinned_cli && -x /opt/iso-ami/aws-cli/$pinned_cli/bin/aws ]]; then
        if cli_output=$(/opt/iso-ami/aws-cli/"$pinned_cli"/bin/aws --version 2>&1) &&
            [[ ${cli_output%% *} == "aws-cli/$pinned_cli" ]]; then
            aws_cli_version=$pinned_cli
        fi
    fi
fi
repo_receipt=/var/lib/iso-ami/repository-install.json
repo_manifest=/var/lib/iso-ami/repository-install.rpms
oci_receipt=/var/lib/iso-ami/oci-rpm-install.json
oci_resolved=/var/lib/iso-ami/oci-rpm-resolved.json
oci_policy=/var/lib/iso-ami/oci-rpm-policy.sh
if [[ -f $repo_receipt && ! -L $repo_receipt && -s $repo_manifest && ! -L $repo_manifest ]] &&
    repo_digest=$(sha256sum < "$repo_manifest"); then
    repository_install=$(jq -ces --arg sha "${repo_digest%% *}" '
        select(length == 1) | .[0]
        | select(type == "object" and .schema == 1 and .rpm_manifest_sha256 == $sha)
        | {schema,kernel_release,repos,rpm_manifest_sha256,oci_rpm,kernel_update_policy}
    ' "$repo_receipt") || repository_install=null
fi
if [[ $repository_install != null && -n $kernel_update_package ]]; then
    kernel_config=/etc/sysconfig/kernel
    if ! [[ -f $kernel_config && ! -L $kernel_config ]] ||
        ! actual_policy=$(grep -E '^[[:space:]]*(export[[:space:]]+)?(DEFAULTKERNEL|UPDATEDEFAULT)[[:space:]]*=' \
            "$kernel_config" | LC_ALL=C sort) ||
        [[ $actual_policy != "DEFAULTKERNEL=$kernel_update_package"$'\nUPDATEDEFAULT=yes' ]] ||
        ! jq -e --arg package "$kernel_update_package" '
            .kernel_update_policy == {default_kernel_package:$package, update_default:true}
        ' <<< "$repository_install" >/dev/null; then
        repository_install=null
    fi
fi
if [[ $repository_install != null ]] && jq -e '.oci_rpm != null' <<< "$repository_install" >/dev/null; then
    # Recheck the actual booted RPMDB. Package installation evidence alone can be stale.
    if ! (
        [[ -s $oci_receipt && ! -L $oci_receipt && -s $oci_resolved && ! -L $oci_resolved &&
           -f $oci_policy && ! -L $oci_policy ]] || exit 1
        work=$(mktemp -d -- /run/isoami-oci-rpm.XXXXXXXX) || exit 1
        trap 'rm -rf -- "$work"' EXIT
        LC_ALL=C rpm -qa --qf '%{NAME}\t%{EPOCHNUM}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\n' > "$work/rpms.tsv" || exit 1
        bash "$oci_policy" verify "$oci_resolved" "$work/rpms.tsv" > "$work/current.json" || exit 1
        jq -e --slurpfile recorded "$oci_receipt" --slurpfile current "$work/current.json" '
            ($current | length == 1) and $recorded == $current and
            .oci_rpm == ($current[0] | {schema,profile_id,image,inventory_sha256,policy_sha256,resolved_sha256,counts})
        ' <<< "$repository_install" >/dev/null
    ); then
        repository_install=null
    fi
fi
if command -v systemctl >/dev/null && [[ -d /run/systemd/system ]]; then
    if [[ $(LC_ALL=C systemctl is-enabled amazon-ssm-agent.service 2>/dev/null || :) == enabled ]]; then
        ssm_enabled=true
    fi
    if systemctl is-active --quiet amazon-ssm-agent.service 2>/dev/null; then ssm_active=true; fi
    if [[ -r /proc/cmdline && -c /dev/ttyS0 ]] &&
        grep -Eq '(^|[[:space:]])console=ttyS0([,[:space:]]|$)' /proc/cmdline &&
        [[ $(systemctl is-enabled serial-getty@ttyS0.service 2>/dev/null || :) == enabled ]]; then
        serial_console_ready=true
    fi
fi
if command -v rpm >/dev/null; then
    ssm_version=$(rpm -q --qf '%{VERSION}\n' -- amazon-ssm-agent 2>/dev/null) || ssm_version=''
    [[ $ssm_version =~ ^[0-9]+(\.[0-9]+){3}$ ]] || ssm_version=''
fi

result=$(jq -n \
    --arg challenge "$challenge" --arg profile_id "$profile_id" \
    --arg os_id "$os_id" --arg os_version "$os_version" \
    --arg kernel_release "$kernel_release" --arg architecture "$architecture" \
    --arg boot_mode "$boot_mode" --arg root_uuid "$root_uuid" \
    --arg selinux_mode "$(guest_selinux_mode)" \
    --arg checked_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    --argjson ena_ready "$ena_ready" --argjson nvme_ready "$nvme_ready" \
    --argjson cloud_init_ready "$cloud_init_ready" --argjson esp_fallback "$esp_fallback" \
    --argjson selinux_autorelabel_pending "$selinux_autorelabel_pending" \
    --argjson ssm_enabled "$ssm_enabled" --argjson ssm_active "$ssm_active" \
    --arg ssm_version "$ssm_version" \
    --argjson ena_abi "$ena_abi" \
    --arg ena_provider "$ena_provider" --argjson ena_kernel "$ena_kernel" --argjson ena_load "$ena_load" \
    --argjson root_on_nvme "$root_on_nvme" \
    --argjson nitro_preflight "$nitro_preflight" \
    --arg aws_cli_version "$aws_cli_version" --arg aws_cli_provider "$aws_cli_provider" \
    --argjson repository_install "$repository_install" --argjson serial_console_ready "$serial_console_ready" \
    --argjson seed_access_clean "$seed_access_clean" \
    --argjson dkms_default_key_clean "$dkms_default_key_clean" \
    '{schema:1, $challenge, $profile_id, $os_id, $os_version, $kernel_release,
      $architecture, $boot_mode, $ena_ready, $nvme_ready, $cloud_init_ready,
      $esp_fallback, $root_uuid, $selinux_mode, $selinux_autorelabel_pending, $checked_at,
      $ena_abi,$ena_kernel,$ena_load,$root_on_nvme,$nitro_preflight,$seed_access_clean,$dkms_default_key_clean,
      ena_provider:($ena_provider | if . == "" then null else . end),
      aws_cli_version:($aws_cli_version | if . == "" then null else . end),
      aws_cli_provider:($aws_cli_provider | if . == "" then null else . end),
      repository_install:$repository_install,serial_console_ready:$serial_console_ready,
      ssm_service:{enabled:$ssm_enabled,active:$ssm_active,
        installed_version:($ssm_version | if . == "" then null else . end)}}')
if [[ -z $output ]]; then
    printf '%s\n' "$result"
else
    output_dir=$(dirname -- "$output")
    temporary=''
    trap 'if [[ -n $temporary ]]; then rm -f -- "$temporary"; fi' EXIT
    temporary=$(mktemp -- "$output_dir/.iso-ami-evidence.XXXXXXXX") || fail 'cannot create evidence file'
    printf '%s\n' "$result" > "$temporary"
    ln -T -- "$temporary" "$output" || fail 'cannot write evidence file (existing files are preserved)'
fi
