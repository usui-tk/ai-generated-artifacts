#!/usr/bin/env bash

# Purpose: Prepare a supported EC2 build host from its profile.
# Prerequisites: Bash, jq or the distribution Python, and root for --apply.
# Usage examples: tools/setup-build-host.sh --host-profile amazon-linux/2023 --plan
# Known limitations: Nested Virtualization and any required restart are operator actions.
# AI generation info: OpenAI Codex, 2026-12-08.

set -Eeuo pipefail
umask 077
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin

TOOL_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/host.sh
source "$TOOL_ROOT/lib/host.sh"
# shellcheck source=lib/kvm-setup.sh
source "$TOOL_ROOT/lib/kvm-setup.sh"

die() { printf 'Host setup: %s\n' "$*" >&2; exit 1; }

setup_usage() {
    printf '%s\n' 'Usage: setup-build-host.sh --host-profile ID (--plan|--apply) [--kvm-user NAME] [--allow-selinux-permissive] [--require-nested-cli] [--verify-default-kernel] [--aws-cli-fixtures DIR]' \
        '  --plan   Report the local state and packages to provision.' \
        '  --apply  Install missing packages and configure SELinux Enforcing by default.' \
        '  --kvm-user NAME  On apply, load the KVM module and grant local kvm membership if needed.' \
        '                   Verify EC2 and boot OVMF on KVM as NAME. Implies --require-nested-cli.' \
        '                   Check the publishing CLI S3 model offline before KVM provisioning.' \
        '  --allow-selinux-permissive  Prepare an active Permissive host for diagnostics with a warning.' \
        '  --require-nested-cli  Check the EC2 nested model offline. On apply, upgrade only the CLI RPM' \
        '                        if needed, then use a side-by-side signed ZIP if allowed and required.' \
        '  --verify-default-kernel  On apply, require the saved GRUB default to match the running kernel before and after setup.' \
        '  --aws-cli-fixtures DIR  Supply the pinned ZIP and detached signature for fallback.'
}

setup_is_root() { (( EUID == 0 )); }
setup_arch() { uname -m; }
setup_os_value() { host_os_value "$1"; }
setup_selinux_config() { printf '%s\n' /etc/selinux/config; }
setup_kernel_cmdline() { cat /proc/cmdline; }

# The build itself runs without root and may lack read access to the saved GRUB entry.
setup_check_default_kernel() {
    local running saved
    running=$(uname -r) || die 'Cannot read the running kernel.'
    saved=$(grubby --default-kernel) || die 'Cannot read the saved GRUB default kernel.'
    [[ -n $running && $saved == "/boot/vmlinuz-$running" ]] ||
        die 'The saved GRUB default does not match the running kernel.'
}

setup_selinux_runtime() {
    if command -v getenforce >/dev/null; then
        getenforce
    elif [[ -r /sys/fs/selinux/enforce ]]; then
        case $(</sys/fs/selinux/enforce) in
            1) printf '%s\n' Enforcing ;;
            0) printf '%s\n' Permissive ;;
            *) return 1 ;;
        esac
    else
        printf '%s\n' Disabled
    fi
}

setup_lock_host() {
    local lock=/run/iso-ami-host-setup.lock
    [[ ! -L $lock ]] || die "Untrusted lock: $lock"
    # Kept open while the setup process holds its lock.
    # shellcheck disable=SC2034
    exec {SETUP_LOCK_FD}>>"$lock"
    flock -x "$SETUP_LOCK_FD"
}

setup_configured_mode() {
    local config=$1
    [[ -f $config && ! -L $config && -r $config ]] || die "Expected a regular SELinux configuration file: $config"
    awk '
        /^[[:space:]]*SELINUX[[:space:]]*=/ {
            count++
            if ($0 !~ /^[[:space:]]*SELINUX=(enforcing|permissive|disabled)[[:space:]]*$/) exit 1
            sub(/^[[:space:]]*SELINUX=/, "")
            sub(/[[:space:]]+$/, "")
            mode = $0
        }
        END { if (count != 1 || !length(mode)) exit 1; print mode }
    ' "$config" || die "Expected exactly one active SELINUX= line in $config"
}

setup_restore_selinux_context() {
    chcon --reference="$2" -- "$1"
}

setup_persist_enforcing() (
    local config=$1 pending
    pending=$(mktemp -- "${config}.XXXXXX") || die 'Cannot stage the SELinux configuration.'
    trap 'rm -f -- "$pending"' EXIT
    cp --preserve=all -- "$config" "$pending" || die 'Cannot copy SELinux configuration metadata.'
    sed -E 's/^[[:space:]]*SELINUX=(permissive|disabled)[[:space:]]*$/SELINUX=enforcing/' "$config" >"$pending" ||
        die 'Cannot write the staged SELinux configuration.'
    [[ $(setup_configured_mode "$pending") == enforcing ]] || die 'Invalid staged SELinux configuration.'
    setup_restore_selinux_context "$pending" "$config" || die 'Cannot preserve the SELinux configuration label.'
    mv -fT -- "$pending" "$config" || die 'Cannot replace the SELinux configuration.'
)

setup_profile_fields() {
    if command -v jq >/dev/null; then
        host_validate_profile
        jq -cr '
            .id, .status, .os.id, (.os.version_major | tostring), .os.arch,
            .package_manager, .aws_cli.strategy,
            (if .aws_cli.strategy == "native-awscli2" then .aws_cli.package else "" end),
            (.aws_cli.alternate.strategy // ""), (.packages | tojson), (.coreutils_alternate // "none")
        ' "$HOST_PROFILE"
        return
    fi

    # Validate the whole manifest before RPM hosts use their system Python to bootstrap jq.
    command -v python3 >/dev/null || die 'Initial host setup requires jq or the distribution Python (python3).'
    python3 -I - "$HOST_PROFILE" <<'PY'
from decimal import Decimal, InvalidOperation
import json
import re
import sys

def matches(value, pattern):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def list_matches(value, pattern):
    return isinstance(value, list) and all(matches(item, pattern) for item in value)


def optional_list(obj, key):
    value = obj.get(key)
    return [] if value is None or value is False else value


def profile_fields(profile):
    if not isinstance(profile, dict):
        raise ValueError("Profile must be an object")
    schema = profile.get("schema")
    distro = profile.get("os")
    selinux = profile.get("selinux")
    aws = profile.get("aws_cli")
    paths = profile.get("paths")
    if paths is None:
        paths = {}
    if not all(isinstance(obj, dict) for obj in (distro, selinux, aws, paths)):
        raise ValueError("Profile sections must be objects")

    major = distro.get("version_major")
    if isinstance(major, Decimal):
        major = str(major)
    strategy = aws.get("strategy")
    package = aws.get("package") if strategy == "native-awscli2" else ""
    alternate = aws.get("alternate")
    packages = profile.get("packages")
    code = optional_list(paths, "ovmf_code")
    variables = optional_list(paths, "ovmf_vars")
    package_pattern = r"[A-Za-z0-9][A-Za-z0-9_.+-]*"
    path_pattern = r"/[^\x00-\x1f\x7f-\x9f\ud800-\udfff]+"
    if not (
        isinstance(schema, Decimal) and schema == 1
        and matches(profile.get("id"), r"[a-z0-9-]+/[0-9]+")
        and profile.get("status") in ("candidate", "preview", "unavailable")
        and matches(distro.get("id"), r"[a-z0-9._-]+")
        and matches(major, r"[0-9]+")
        and distro.get("arch") == "x86_64"
        and profile.get("package_manager") in ("dnf", "dnf5")
        and list_matches(packages, package_pattern)
        and ("coreutils_alternate" not in profile or (
            profile["coreutils_alternate"] == "coreutils-single"
            and "coreutils" in packages and "coreutils-single" not in packages
            and aws.get("package") not in ("coreutils", "coreutils-single")
        ))
        and list_matches(optional_list(profile, "optional_packages"), package_pattern)
        and (profile["status"] == "unavailable" or packages)
        and selinux.get("required_mode") == "enforcing"
        and (
            ("nested_vendor_support" not in profile and "nested_vendor_warning" not in profile)
            or (matches(profile.get("nested_vendor_support"), r"[a-z0-9]+(-[a-z0-9]+)*")
                and isinstance(profile.get("nested_vendor_warning"), bool))
        )
        and list_matches(optional_list(paths, "qemu_system"), path_pattern)
        and list_matches(code, path_pattern)
        and list_matches(variables, path_pattern)
        and len(code) == len(variables)
        and (strategy == "aws-official-zip" or (strategy == "native-awscli2" and matches(package, package_pattern)))
        and (alternate is None or (isinstance(alternate, dict) and alternate.get("strategy") == "aws-official-zip"))
    ):
        raise ValueError("Profile fields are invalid")
    return (
        profile["id"], profile["status"], distro["id"], major, distro["arch"],
        profile["package_manager"], strategy, package, "" if alternate is None else alternate["strategy"],
        json.dumps(packages, separators=(",", ":")), profile.get("coreutils_alternate", "none"),
    )


try:
    with open(sys.argv[1], encoding="utf-8-sig") as source:
        fields = profile_fields(json.load(source, parse_int=Decimal, parse_float=Decimal))
except (OSError, ValueError, InvalidOperation):
    raise SystemExit("Invalid host setup profile")
print(*fields, sep="\n")
PY
}

setup_report() {
    local operation=$1 status=$2 profile_id=$3 manager=$4 packages=$5 strategy=$6 package=$7 source=$8
    local runtime=$9 configured=${10} needs_change=${11} changed=${12} reboot=${13}
    local permissive_allowed=${14} permissive_used=${15} require_nested=${16} nested_model=${17} warnings='[]'
    if [[ $permissive_used == true ]]; then warnings='["selinux-permissive-allowed"]'; fi
    # All interpolated values are fixed enumerations, validated manifest identifiers, or pre-encoded JSON.
    printf '{"operation":"%s","status":"%s","profile_id":"%s","package_manager":"%s","packages":%s,' \
        "$operation" "$status" "$profile_id" "$manager" "$packages"
    if [[ ${22} == none ]]; then
        printf '"coreutils_provider":null,'
    else
        printf '"coreutils_provider":"%s",' "${22}"
    fi
    printf '"iso_acquisition_commands":["curl","gpg"],'
    printf '"verify_default_kernel":%s,"default_kernel_verified":%s,' "${18}" "${19}"
    printf '"nested_kvm":%s,' "${20}"
    printf '"aws_cli":{"strategy":"%s","package":"%s","verified_source":"%s",' "$strategy" "$package" "$source"
    printf '"require_nested_cli":%s,"nested_model":"%s","rpm_upgrade_requested":%s},' "$require_nested" "$nested_model" "${21}"
    printf '"selinux":{"runtime_mode":"%s","configured_mode":"%s","required_mode":"Enforcing",' "$runtime" "$configured"
    printf '"configuration_change_required":%s,"configuration_changed":%s,"reboot_required":%s,' \
        "$needs_change" "$changed" "$reboot"
    printf '"permissive_allowed":%s,"permissive_used":%s},"warnings":%s}\n' \
        "$permissive_allowed" "$permissive_used" "$warnings"
}

# An empty result only indicates absence when the enabled repositories supplied the
# known jq RPM and printed no warnings or errors during the refreshed query.
setup_native_cli_available() (
    local manager=$1 package=$2 results errors
    errors=$(mktemp) || exit 2
    trap 'rm -f -- "$errors"' EXIT
    if ! results=$("$manager" -q --refresh --setopt='*.skip_if_unavailable=False' \
            repoquery --available --arch=x86_64,noarch --qf '%{name}\n' -- "$package" jq 2>"$errors"); then
        cat -- "$errors" >&2
        exit 2
    fi
    cat -- "$errors" >&2
    if grep -Fxq -- "$package" <<<"$results"; then
        exit 0
    fi
    [[ ! -s $errors ]] || exit 2
    grep -Fxq -- jq <<<"$results" || exit 2
    exit 1
)

setup_install_zip() (
    local fixtures=$1 lock="$TOOL_ROOT/config/aws-cli-zip.lock.json"
    local version base suffix url stage
    if [[ -n $fixtures ]]; then
        bash "$TOOL_ROOT/tools/install-awscli-zip.sh" --fixtures "$fixtures" --apply >&2
        exit
    fi
    version=$(jq -er '.version | select(type == "string" and test("^2\\.[0-9]+\\.[0-9]+$"))' "$lock") ||
        die 'Invalid AWS CLI ZIP release lock.'
    base="awscli-exe-linux-x86_64-$version.zip"
    stage=$(mktemp -d -- /tmp/iso-ami-host-setup.XXXXXX) || die 'Cannot stage signed AWS CLI inputs.'
    trap 'rm -rf -- "$stage"' EXIT
    for suffix in archive signature; do
        url=$(jq -er --arg name "$base" --arg part "$suffix" '
            ($name + (if $part == "signature" then ".sig" else "" end)) as $file |
            .[$part] | select(.filename == $file and .url == ("https://awscli.amazonaws.com/" + $file)) | .url
        ' "$lock") || die 'Invalid AWS CLI ZIP download URL.'
        curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
            --connect-timeout 15 --max-time 300 --retry 2 --retry-max-time 600 \
            --output "$stage/${url##*/}" -- "$url" || die "Cannot fetch AWS CLI $suffix."
    done
    bash "$TOOL_ROOT/tools/install-awscli-zip.sh" --fixtures "$stage" --apply >&2
)

setup_install_command_providers() {
    local manager=$1 tool
    shift
    local -a missing=()
    for tool in "$@"; do
        if ! command -v "$tool" >/dev/null; then
            case "$tool" in
                modprobe|runuser|usermod) missing+=("/usr/sbin/$tool") ;;
                *) missing+=("/usr/bin/$tool") ;;
            esac
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        "$manager" -y install -- "${missing[@]}" >&2 || die 'Cannot install required tool providers.'
    fi
    for tool in "$@"; do
        command -v "$tool" >/dev/null || die "Required tool is still unavailable: $tool"
    done
}

setup_verified_native_cli() {
    local evidence
    evidence=$(aws_cli_native_probe "$1") || die 'Cannot inspect the installed native AWS CLI v2.'
    if ! jq -se 'length == 1 and .[0].ready == true' <<<"$evidence" >/dev/null; then
        jq -r '.blockers[]?' <<<"$evidence" >&2
        die 'The native AWS CLI v2 did not pass verification.'
    fi
    printf '%s\n' "$evidence"
}

# Only a valid skeleton with an absent field permits a change of CLI source.
# Run the verified executable with no credential chain or inherited AWS overrides.
setup_nested_model() (
    local cli stage model
    cli=$(jq -ser 'select(length==1) | .[0] | select(.ready==true)
        | .resolved_path | strings | select(startswith("/"))' <<<"$1") ||
        die 'Cannot identify a verified AWS CLI executable for the nested model check.'
    stage=$(mktemp -d -- /tmp/iso-ami-nested-model.XXXXXXXX) || die 'Cannot stage the AWS CLI model check.'
    trap 'rm -rf -- "$stage"' EXIT
    model=$(env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C "HOME=$stage" \
        AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true \
        AWS_CLI_AUTO_PROMPT=off AWS_PAGER= "$cli" --no-cli-pager --no-sign-request --region us-east-1 \
        ec2 run-instances --generate-cli-skeleton input) || die 'Cannot inspect the local AWS CLI run-instances model.'
    jq -ser 'select(length==1) | .[0] | select((.ImageId|type)=="string")
        | .CpuOptions | objects | if has("NestedVirtualization") then
            select((.NestedVirtualization|type)=="string") | "ready"
          else "missing" end' <<<"$model" || die 'Invalid AWS CLI run-instances model.'
)

setup_apply_aws_cli() {
    local manager=$1 strategy=$2 package=$3 alternate=$4 fixtures=$5 require_nested=$6 decision=0 evidence
    local source=official-zip-verified nested=not-checked model upgrade=false
    if [[ $strategy == native-awscli2 ]]; then
        if rpm -q -- "$package" >/dev/null 2>&1; then
            decision=0
        else
            setup_native_cli_available "$manager" "$package" || decision=$?
        fi
        case "$decision" in
            0)
                if ! rpm -q -- "$package" >/dev/null 2>&1; then
                    "$manager" -y install -- "$package" >&2 || die 'Native AWS CLI v2 RPM installation failed.'
                fi
                evidence=$(setup_verified_native_cli "$package") || return 1
                source=native-rpm-verified
                if [[ $require_nested == false ]]; then
                    printf '%s %s %s\n' "$source" "$nested" "$upgrade"
                    return
                fi
                model=$(setup_nested_model "$evidence") || return 1
                if [[ $model == missing ]]; then
                    upgrade=true
                    "$manager" -y --refresh --setopt='*.skip_if_unavailable=False' upgrade -- "$package" >&2 ||
                        die 'AWS CLI RPM upgrade failed. Check the enabled repositories before retrying.'
                    evidence=$(setup_verified_native_cli "$package") || return 1
                    model=$(setup_nested_model "$evidence") || return 1
                fi
                if [[ $model == ready ]]; then
                    printf '%s %s %s\n' "$source" "$source" "$upgrade"
                    return
                fi
                [[ $alternate == aws-official-zip ]] ||
                    die 'AWS CLI RPM lacks NestedVirtualization and this profile has no signed fallback.'
                printf '%s\n' 'Host setup: AWS CLI RPM lacks NestedVirtualization. Checking the side-by-side signed CLI.' >&2 ;;
            1) [[ $alternate == aws-official-zip ]] || die 'Native AWS CLI v2 unavailable and profile has no signed fallback.' ;;
            *) die 'Cannot determine native AWS CLI v2 RPM availability from the enabled repositories.' ;;
        esac
    fi

    if ! evidence=$(aws_cli_zip_probe 2>/dev/null); then
        setup_install_command_providers "$manager" unzip cmp
        setup_install_zip "$fixtures" || die 'Signed AWS CLI ZIP installation failed.'
        evidence=$(aws_cli_zip_probe) || die 'The managed AWS CLI ZIP did not pass verification.'
    fi
    if [[ $require_nested == true ]]; then
        model=$(setup_nested_model "$evidence") || return 1
        [[ $model == ready ]] || die 'The verified AWS CLI ZIP lacks NestedVirtualization. Review the CLI lock.'
        nested=official-zip-verified
    fi
    printf '%s %s %s\n' "$source" "$nested" "$upgrade"
}

# A companion ZIP for DescribeInstances cannot add S3 fields to a native publisher.
setup_check_publish_models() {
    local evidence cli report
    case "$1" in
        native-rpm-verified) evidence=$(setup_verified_native_cli "$2") || return 1 ;;
        official-zip-verified) evidence=$(aws_cli_zip_probe) || return 1 ;;
        *) die 'Unknown AWS CLI publishing source.' ;;
    esac
    cli=$(jq -ser 'select(length==1) | .[0] | select(.ready==true)
        | .resolved_path | strings | select(startswith("/"))' <<<"$evidence") ||
        die 'Cannot identify the verified publishing CLI.'
    if ! report=$(bash "$TOOL_ROOT/tools/check-awscli-model.sh" --s3-only "$cli") ||
        ! jq -se 'length==1 and (.[0] | .ready==true and .requests_sent==false and .checked>0)' <<<"$report" >/dev/null; then
        jq -r '.operations[]? | select(.ready != true) | [.operation, .missing_fields[]] | join(" ")' \
            <<<"$report" >&2 || :
        die 'Publishing CLI failed offline S3 model checks. Update the CLI through the host repository or use a current host image. The EC2 companion cannot replace the publisher.'
    fi
}

setup_evaluate_kvm() {
    local user=$1 profile=$2 allow=$3 preparation report uid rc=0
    local -a check=("$TOOL_ROOT/build-iso-to-ec2-ami.sh" host-check --host-profile "$profile" --verify-nested-kvm)
    if [[ $allow == true ]]; then check+=(--allow-selinux-permissive); fi
    if ! preparation=$(kvm_setup_prepare "$user"); then
        KVM_RESULT=$(jq -c '.blockers=["kvm-provisioning-failed"]' <<< "$KVM_RESULT")
        return 1
    fi
    uid=$(jq -ser --arg user "$user" 'select(length==1) | .[0] |
        select(.user==$user and .device_access==true) | .uid | select(type=="number" and .>0)' \
        <<< "$preparation") || return 1
    KVM_RESULT=$(jq -c --argjson p "$preparation" '.provisioning=$p' <<< "$KVM_RESULT") || return 1
    kvm_setup_validate_user "$user"
    report=$(kvm_as_user "$user" "${check[@]}") || rc=$?
    if ! jq -se --arg profile "$profile" --argjson uid "$uid" '
        length==1 and (.[0] | .profile_id==$profile and .nested_kvm.uid==$uid and
        (.blockers|type=="array") and (.nested_kvm.passed|type=="boolean"))' \
        <<< "$report" >/dev/null 2>&1; then
        KVM_RESULT=$(jq -c '.blockers=["kvm-user-report-invalid"]' <<< "$KVM_RESULT")
        return 1
    fi
    KVM_RESULT=$(jq -c --argjson base "$KVM_RESULT" '
        $base + {assessment:.nested_kvm,blockers:.blockers}' <<< "$report") || return 1
    if (( rc != 0 )) || ! jq -e '.ready==true and .blockers==[] and
        (.nested_kvm | .passed==true and .runtime.passed==true and .runtime.kvm_enabled==true
          and (.runtime.nvme_read_bytes|type=="number" and .>0)
          and .ec2.verified==true and .ec2.nested_virtualization=="enabled")' <<< "$report" >/dev/null; then
        KVM_RESULT=$(jq -c 'if .blockers==[] then .blockers=["kvm-user-check-failed"] else . end' <<< "$KVM_RESULT")
        return 1
    fi
}

setup_main() {
    local profile_id='' operation='' fixtures='' config runtime configured cmdline os version arch bootstrap
    local manager strategy package alternate packages entry aws_source=not-checked
    local require_nested=false nested_model=not-checked cli_selection rpm_upgrade_requested=false
    local verify_kernel=false kernel_verified=null coreutils_provider=none
    local kvm_user='' KVM_RESULT='{"requested":false,"user":null,"provisioning":null,"assessment":null,"blockers":[]}'
    local reboot=false needs_change=false changed=false status=planned
    local permissive_allowed=false permissive_used=false
    local -a profile=() missing=() required=()

    while (( $# > 0 )); do
        case "$1" in
            --host-profile)
                [[ $# -ge 2 && -n $2 && -z $profile_id ]] || die 'Supply one host profile ID.'
                profile_id=$2; shift ;;
            --plan|--apply)
                [[ -z $operation ]] || die 'Supply exactly one operation.'
                operation=${1#--} ;;
            --allow-selinux-permissive)
                [[ $permissive_allowed == false ]] || die 'Pass --allow-selinux-permissive once.'
                permissive_allowed=true ;;
            --require-nested-cli)
                [[ $require_nested == false ]] || die 'Pass --require-nested-cli once.'
                require_nested=true ;;
            --kvm-user)
                [[ $# -ge 2 && -n $2 && -z $kvm_user ]] || die 'Pass --kvm-user once with a local account name.'
                kvm_user=$2; shift ;;
            --verify-default-kernel)
                [[ $verify_kernel == false ]] || die 'Pass --verify-default-kernel once.'
                verify_kernel=true ;;
            --aws-cli-fixtures)
                [[ $# -ge 2 && -n $2 && -z $fixtures ]] || die 'Supply one fixture directory.'
                fixtures=$2; shift ;;
            -h|--help) setup_usage; return ;;
            *) die "Unsupported option: $1" ;;
        esac
        shift
    done
    if [[ -z $profile_id || -z $operation ]]; then
        setup_usage >&2
        return 2
    fi
    if [[ -n $fixtures ]]; then
        [[ $operation == apply && -d $fixtures ]] || die 'Use --aws-cli-fixtures with --apply and an existing directory.'
    fi
    if [[ $operation == apply ]]; then
        setup_is_root || die '--apply requires root.'
    fi
    if [[ -n $kvm_user ]]; then
        kvm_setup_validate_user "$kvm_user"
        require_nested=true
        # The username is restricted to a safe local account identifier before jq is installed.
        printf -v KVM_RESULT '{"requested":true,"user":"%s","provisioning":null,"assessment":null,"blockers":[]}' "$kvm_user"
    fi

    HOST_PROFILE=$(host_profile_path "$profile_id") || exit 1
    bootstrap=$(setup_profile_fields) || die 'Cannot read the host profile.'
    mapfile -t profile <<<"$bootstrap"
    [[ ${#profile[@]} == 11 && ${profile[0]} == "$profile_id" ]] || die 'Host profile ID does not match its directory.'
    [[ ${profile[1]} != unavailable ]] || die "Host profile unavailable: $profile_id"
    os=$(setup_os_value ID || :)
    version=$(setup_os_value VERSION_ID || :)
    arch=$(setup_arch) || die 'Cannot determine host architecture.'
    [[ $os == "${profile[2]}" && ${version%%.*} == "${profile[3]}" && $arch == "${profile[4]}" ]] ||
        die "Host identity $os/$version/$arch does not match $profile_id."
    manager=${profile[5]} strategy=${profile[6]} package=${profile[7]} alternate=${profile[8]} packages=${profile[9]}

    if [[ $operation == apply ]]; then
        command -v "$manager" >/dev/null || die "Package manager unavailable: $manager"
        command -v rpm >/dev/null || die 'RPM is required.'
        setup_lock_host || die 'Cannot acquire the host setup lock.'
    fi
    config=$(setup_selinux_config)
    configured=$(setup_configured_mode "$config") || exit 1
    runtime=$(setup_selinux_runtime) || die 'Cannot determine the running SELinux mode.'
    cmdline=$(setup_kernel_cmdline) || die 'Cannot read the kernel command line.'
    if host_selinux_boot_override "$cmdline"; then
        die 'SELinux is overridden by kernel boot arguments. Review the boot configuration first.'
    fi
    case "$runtime" in
        Enforcing) ;;
        Permissive)
            if [[ $permissive_allowed == true ]]; then
                [[ $configured != disabled ]] || die 'Cannot use the SELinux Permissive exception with SELINUX=disabled.'
                permissive_used=true
                printf '%s\n' 'Host setup: warning: SELinux Permissive exception in use for diagnostics.' >&2
            else
                reboot=true
            fi ;;
        *) die "SELinux is not active ($runtime). Enable SELinux and complete the OS relabel before applying setup." ;;
    esac
    if [[ $configured != enforcing && $permissive_used == false ]]; then needs_change=true; fi

    if [[ ${profile[10]} == coreutils-single ]] && command -v rpm >/dev/null; then
        coreutils_provider=$(host_coreutils_provider "${profile[10]}") ||
            die 'Installed coreutils-single is unusable. Inspect command ownership before changing packages.'
    fi
    if [[ $operation == apply ]]; then
        if [[ $verify_kernel == true ]]; then setup_check_default_kernel; fi
        if ! command -v jq >/dev/null; then
            "$manager" -y install -- jq >&2 || die 'Cannot install jq for host setup.'
            command -v jq >/dev/null || die 'jq is still unavailable.'
        fi
        host_validate_profile
        mapfile -t required < <(jq -r --arg aws "$package" '.packages[] | select(. != $aws)' "$HOST_PROFILE")
        for entry in "${required[@]}"; do
            if [[ $entry == coreutils && $coreutils_provider == coreutils-single ]]; then continue; fi
            rpm -q -- "$entry" >/dev/null 2>&1 || missing+=("$entry")
        done
        if (( ${#missing[@]} > 0 )); then
            "$manager" -y install -- "${missing[@]}" >&2 || die 'Host RPM installation failed.'
        fi
        for entry in "${missing[@]}"; do
            rpm -q -- "$entry" >/dev/null 2>&1 || die "Required host RPM is still missing: $entry"
        done
        if [[ ${profile[10]} == coreutils-single ]]; then
            coreutils_provider=$(host_coreutils_provider "${profile[10]}") ||
                die 'Installed coreutils-single failed verification after package setup.'
            [[ $coreutils_provider != none ]] || die 'Missing coreutils provider after package setup.'
        fi
        # The official ISO acquisition route needs HTTPS and signature verification.
        setup_install_command_providers "$manager" curl gpg
        cli_selection=$(setup_apply_aws_cli "$manager" "$strategy" "$package" "$alternate" "$fixtures" "$require_nested") || exit 1
        read -r aws_source nested_model rpm_upgrade_requested <<<"$cli_selection"
        if [[ -n $kvm_user ]]; then setup_check_publish_models "$aws_source" "$package" || exit 1; fi
        if [[ $needs_change == true ]]; then
            [[ $(setup_configured_mode "$config") == "$configured" ]] || die 'SELinux configuration changed during setup. Retry.'
            setup_persist_enforcing "$config" || exit 1
            configured=enforcing needs_change=false changed=true
        fi
        if [[ $verify_kernel == true ]]; then
            setup_check_default_kernel
            kernel_verified=true
        fi
        status=ready
        if [[ $reboot == true ]]; then
            status='reboot-required'
            printf '%s\n' 'Host setup: restart the host, then run host-check as the build user.' >&2
            if [[ -n $kvm_user ]]; then
                KVM_RESULT=$(jq -c '.blockers=["kvm-reapply-after-reboot"]' <<< "$KVM_RESULT")
                printf '%s\n' 'Host setup: KVM qualification pending. Reapply with --kvm-user after reboot.' >&2
            fi
        elif [[ -n $kvm_user ]]; then
            setup_install_command_providers "$manager" runuser modprobe usermod awk
            if ! setup_evaluate_kvm "$kvm_user" "$profile_id" "$permissive_allowed"; then
                status='kvm-failed'
                printf '%s\n' 'Host setup: nested KVM qualification failed. Inspect nested_kvm and stderr before building.' >&2
            fi
        fi
    fi
    setup_report "$operation" "$status" "$profile_id" "$manager" "$packages" "$strategy" "$package" "$aws_source" \
        "$runtime" "$configured" "$needs_change" "$changed" "$reboot" "$permissive_allowed" "$permissive_used" \
        "$require_nested" "$nested_model" "$verify_kernel" "$kernel_verified" "$KVM_RESULT" "$rpm_upgrade_requested" "$coreutils_provider"
    [[ $status != kvm-failed ]]
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    setup_main "$@"
fi
