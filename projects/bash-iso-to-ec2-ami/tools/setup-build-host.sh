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

die() { printf 'Host setup: %s\n' "$*" >&2; exit 1; }

setup_usage() {
    printf '%s\n' 'Usage: setup-build-host.sh --host-profile ID (--plan|--apply) [--allow-selinux-permissive] [--aws-cli-fixtures DIR]' \
        '  --plan   Report the local state and packages to provision.' \
        '  --apply  Install missing packages and configure SELinux Enforcing by default.' \
        '  --allow-selinux-permissive  Prepare an active Permissive host for diagnostics with a warning.' \
        '  --aws-cli-fixtures DIR  Supply the pinned ZIP and detached signature for fallback.'
}

setup_is_root() { (( EUID == 0 )); }
setup_arch() { uname -m; }
setup_os_value() { host_os_value "$1"; }
setup_selinux_config() { printf '%s\n' /etc/selinux/config; }
setup_kernel_cmdline() { cat /proc/cmdline; }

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
            (.aws_cli.alternate.strategy // ""), (.packages | tojson)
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
        and list_matches(optional_list(profile, "optional_packages"), package_pattern)
        and (profile["status"] == "unavailable" or packages)
        and selinux.get("required_mode") == "enforcing"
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
        json.dumps(packages, separators=(",", ":")),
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
    local permissive_allowed=${14} permissive_used=${15} warnings='[]'
    if [[ $permissive_used == true ]]; then warnings='["selinux-permissive-allowed"]'; fi
    # All interpolated values are fixed enumerations, validated manifest identifiers, or pre-encoded JSON.
    printf '{"operation":"%s","status":"%s","profile_id":"%s","package_manager":"%s","packages":%s,' \
        "$operation" "$status" "$profile_id" "$manager" "$packages"
    printf '"iso_acquisition_commands":["curl","gpg"],'
    printf '"aws_cli":{"strategy":"%s","package":"%s","verified_source":"%s"},' "$strategy" "$package" "$source"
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
        command -v "$tool" >/dev/null || missing+=("/usr/bin/$tool")
    done
    if (( ${#missing[@]} > 0 )); then
        "$manager" -y install -- "${missing[@]}" >&2 || die 'Cannot install required tool providers.'
    fi
    for tool in "$@"; do
        command -v "$tool" >/dev/null || die "Required tool is still unavailable: $tool"
    done
}

setup_apply_aws_cli() {
    local manager=$1 strategy=$2 package=$3 alternate=$4 fixtures=$5 decision=0 evidence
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
                evidence=$(aws_cli_native_probe "$package") || die 'Cannot inspect the installed native AWS CLI v2.'
                if ! jq -se 'length == 1 and .[0].ready == true' <<<"$evidence" >/dev/null; then
                    jq -r '.blockers[]?' <<<"$evidence" >&2
                    die 'The native AWS CLI v2 did not pass verification.'
                fi
                printf '%s\n' native-rpm-verified
                return ;;
            1) [[ $alternate == aws-official-zip ]] || die 'Native AWS CLI v2 unavailable and profile has no signed fallback.' ;;
            *) die 'Cannot determine native AWS CLI v2 RPM availability from the enabled repositories.' ;;
        esac
    fi

    if ! aws_cli_zip_probe >/dev/null 2>&1; then
        setup_install_command_providers "$manager" unzip cmp
        setup_install_zip "$fixtures" || die 'Signed AWS CLI ZIP installation failed.'
        aws_cli_zip_probe >/dev/null || die 'The managed AWS CLI ZIP did not pass verification.'
    fi
    printf '%s\n' official-zip-verified
}

setup_main() {
    local profile_id='' operation='' fixtures='' config runtime configured cmdline os version arch bootstrap
    local manager strategy package alternate packages entry aws_source=not-checked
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

    HOST_PROFILE=$(host_profile_path "$profile_id") || exit 1
    bootstrap=$(setup_profile_fields) || die 'Cannot read the host profile.'
    mapfile -t profile <<<"$bootstrap"
    [[ ${#profile[@]} == 10 && ${profile[0]} == "$profile_id" ]] || die 'Host profile ID does not match its directory.'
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
    case " $cmdline " in
        *' selinux=0 '*|*' enforcing=0 '*) die 'SELinux is overridden by kernel boot arguments. Review the boot configuration first.' ;;
    esac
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

    if [[ $operation == apply ]]; then
        if ! command -v jq >/dev/null; then
            "$manager" -y install -- jq >&2 || die 'Cannot install jq for host setup.'
            command -v jq >/dev/null || die 'jq is still unavailable.'
        fi
        host_validate_profile
        mapfile -t required < <(jq -r --arg aws "$package" '.packages[] | select(. != $aws)' "$HOST_PROFILE")
        for entry in "${required[@]}"; do
            rpm -q -- "$entry" >/dev/null 2>&1 || missing+=("$entry")
        done
        if (( ${#missing[@]} > 0 )); then
            "$manager" -y install -- "${missing[@]}" >&2 || die 'Host RPM installation failed.'
        fi
        for entry in "${missing[@]}"; do
            rpm -q -- "$entry" >/dev/null 2>&1 || die "Required host RPM is still missing: $entry"
        done
        # The official ISO acquisition route needs HTTPS and signature verification.
        setup_install_command_providers "$manager" curl gpg
        aws_source=$(setup_apply_aws_cli "$manager" "$strategy" "$package" "$alternate" "$fixtures") || exit 1
        if [[ $needs_change == true ]]; then
            [[ $(setup_configured_mode "$config") == "$configured" ]] || die 'SELinux configuration changed during setup. Retry.'
            setup_persist_enforcing "$config" || exit 1
            configured=enforcing needs_change=false changed=true
        fi
        status=ready
        if [[ $reboot == true ]]; then
            status='reboot-required'
            printf '%s\n' 'Host setup: restart the host, then run host-check as the build user.' >&2
        fi
    fi
    setup_report "$operation" "$status" "$profile_id" "$manager" "$packages" "$strategy" "$package" "$aws_source" \
        "$runtime" "$configured" "$needs_change" "$changed" "$reboot" "$permissive_allowed" "$permissive_used"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    setup_main "$@"
fi
