#!/usr/bin/env bash

# Purpose: Resolve and inspect the selected build host profile.
# Prerequisites: The main builder, Linux host metadata and the declared packages.
# Usage examples: Used by host-plan and host-check.
# Known limitations: Host readiness is specific to the machine running the check.
# AI generation info: OpenAI Codex, 2026-12-07.

# shellcheck shell=bash

# shellcheck source=lib/aws-cli.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/aws-cli.sh"
# shellcheck source=lib/qemu-network.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/qemu-network.sh"

# Parse whole kernel arguments consistently before setup and at every readiness gate.
host_selinux_boot_override() {
    [[ $1 =~ (^|[[:space:]])(selinux|enforcing)=0($|[[:space:]]) ]]
}

host_profile_path() {
    local id=$1 profile_dir expected_dir
    [[ $id =~ ^[a-z0-9][a-z0-9-]*/[0-9][a-z0-9.-]*$ ]] || die "Invalid build-host profile ID"
    expected_dir="$TOOL_ROOT/profiles/${id/\//-}"
    profile_dir=$(realpath -e -- "$expected_dir") || die "Unknown build-host profile: $id"
    [[ $profile_dir == "$expected_dir" ]] || die "Unexpected build-host profile path"
    [[ -f $profile_dir/host.json && ! -L $profile_dir/host.json ]] ||
        die "Build-host profile JSON unavailable: $id"
    printf '%s\n' "$profile_dir/host.json"
}

# Host manifests are trusted host.json files shipped under profiles/. They are never sourced.
host_validate_profile() {
    [[ -n ${HOST_PROFILE:-} && -f $HOST_PROFILE && -r $HOST_PROFILE ]] ||
        die "Select an explicit build-host profile."
    jq -se '
      def rpm_name: type == "string" and test("\\A[A-Za-z0-9][A-Za-z0-9_.+-]*\\z");
      def absolute_path: type == "string" and test("\\A/[^[:cntrl:]]+\\z");
      length == 1 and (.[0] |
        type == "object" and .schema == 1
        and (.id | type == "string" and test("\\A[a-z0-9-]+/[0-9]+\\z"))
        and (.status | IN("candidate", "preview", "unavailable"))
        and (.os.id | type == "string" and test("\\A[a-z0-9._-]+\\z"))
        and (.os.version_major | tostring | test("\\A[0-9]+\\z"))
        and .os.arch == "x86_64"
        and (.package_manager | IN("dnf", "dnf5"))
        and (.packages | type == "array" and all(.[]; rpm_name))
        and ((has("coreutils_alternate") | not) or (
            .coreutils_alternate == "coreutils-single"
            and (.packages | index("coreutils") != null and index("coreutils-single") == null)
            and (.aws_cli.package | IN("coreutils", "coreutils-single") | not)
        ))
        and ((.optional_packages // []) | type == "array" and all(.[]; rpm_name))
        and (.status == "unavailable" or (.packages | length > 0))
        and .selinux.required_mode == "enforcing"
        and (
            ((has("nested_vendor_support") or has("nested_vendor_warning")) | not)
            or ((.nested_vendor_support | type == "string" and test("\\A[a-z0-9]+(-[a-z0-9]+)*\\z"))
                and (.nested_vendor_warning | type == "boolean"))
        )
        and ((.paths.qemu_system // []) | type == "array" and all(.[]; absolute_path))
        and ((.paths.ovmf_code // []) | type == "array" and all(.[]; absolute_path))
        and ((.paths.ovmf_vars // []) | type == "array" and all(.[]; absolute_path))
        and ((.paths.ovmf_code // [] | length) == (.paths.ovmf_vars // [] | length))
        and (
            (.aws_cli.strategy == "native-awscli2" and (.aws_cli.package | rpm_name))
            or .aws_cli.strategy == "aws-official-zip"
        )
        and (.aws_cli.alternate == null or .aws_cli.alternate.strategy == "aws-official-zip")
      )
    ' "$HOST_PROFILE" >/dev/null || die "Invalid build-host profile: $HOST_PROFILE"
}

# Only an explicitly enabled, already installed provider may replace the
# logical requirement. An unusable installed alternate must not trigger a swap.
host_coreutils_provider() {
    local tool path owner
    if rpm -q -- coreutils >/dev/null 2>&1; then
        printf '%s\n' coreutils
    elif [[ $1 == coreutils-single ]] && rpm -q -- coreutils-single >/dev/null 2>&1; then
        for tool in stat realpath sha256sum readlink id mktemp timeout truncate; do
            path=$(type -P "$tool") || return 1
            [[ -f $path && -x $path ]] || return 1
            owner=$(rpm -qf --qf '%{NAME}\n' -- "$path" 2>/dev/null) || return 1
            [[ $owner == coreutils-single ]] || return 1
            "$path" --version >/dev/null 2>&1 || return 1
        done
        printf '%s\n' coreutils-single
    else
        printf '%s\n' none
    fi
}

# Do not interpret the os-release file as shell code.
host_os_value() {
    local key=$1 file=/etc/os-release line value
    [[ -r $file ]] || file=/usr/lib/os-release
    [[ -r $file ]] || return 1
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line == "$key="* ]] || continue
        value=${line#*=}
        case "$value" in
            \"*\") value=${value#\"}; value=${value%\"} ;;
            \'*\') value=${value#\'}; value=${value%\'} ;;
        esac
        [[ $value =~ ^[A-Za-z0-9._+-]+$ ]] || return 1
        printf '%s\n' "$value"
        return
    done < "$file"
    return 1
}

# A distribution can ship q35 and virtio support without PCI NVMe.
# An unknown listing defers to the mandatory runtime test, never qualifies KVM.
host_qemu_nvme_model() {
    local devices
    if ! devices=$(LC_ALL=C timeout -k 1s 5s "$1" -device help 2>&1) ||
       ! grep -Eq '^[[:space:]]*name "[^"]+", bus ' <<< "$devices"; then
        printf 'null\n'
    elif grep -Eq '^[[:space:]]*name "nvme", bus PCI([,[:space:]]|$)' <<< "$devices"; then
        printf 'true\n'
    else
        printf 'false\n'
    fi
}

host_qemu_system() {
    local candidate
    while IFS= read -r candidate; do
        if [[ -f $candidate && -x $candidate ]]; then
            printf '%s\n' "$candidate"
            return
        fi
    done < <(jq -r '.paths.qemu_system[]?' "$HOST_PROFILE")
    type -P qemu-system-x86_64
}

# OVMF code and variable candidates occupy matching array positions.
host_ovmf_file() {
    local part=$1 code vars index
    local -a codes=() templates=()
    case "$part" in ovmf_code|ovmf_vars) ;; *) return 1 ;; esac
    [[ -n ${HOST_PROFILE:-} && -r $HOST_PROFILE ]] || return 1
    mapfile -t codes < <(jq -r '.paths.ovmf_code[]?' "$HOST_PROFILE")
    mapfile -t templates < <(jq -r '.paths.ovmf_vars[]?' "$HOST_PROFILE")
    (( ${#codes[@]} == ${#templates[@]} )) || return 1
    for index in "${!codes[@]}"; do
        code=${codes[$index]}
        vars=${templates[$index]}
        [[ $code == /* && $vars == /* && -f $code && -r $code && -f $vars && -r $vars ]] || continue
        if [[ $part == ovmf_code ]]; then printf '%s\n' "$code"; else printf '%s\n' "$vars"; fi
        return
    done
    return 1
}

host_json_array() {
    if (( $# == 0 )); then
        printf '[]\n'
    else
        printf '%s\0' "$@" | jq -Rs 'split("\u0000")[:-1]'
    fi
}

host_report() {
    local purpose=${1:-all} allow_permissive=${2:-false} permissive_used=false
    local distribution version major architecture kernel_release expected_distribution expected_major expected_arch
    local kernel_args id status selinux_mode=unknown selinux_enabled=false identity=false
    local need_kvm=false need_qemu=false need_img=false need_iso_tool=false need_aws=false
    local need_firmware=false need_vmdk=false kvm=false aws_available=false aws_v2=false firmware_ready=false
    local system_qemu='' system_qemu_version='' aws_version='' ovmf_code='' ovmf_vars='' code_choice vars_choice
    local img_version='' vmdk_options vmdk_available=false aws_native='' aws_alternate=false aws_install_source=unavailable
    local aws_probe=null aws_zip_probe=null aws_blocker aws_executable='' skip_package=''
    local firmware=${VM_FIRMWARE:-uefi} package nevra name packages='[]'
    local nvme_model=null candidate
    local network=null network_requirement=none coreutils_alternate coreutils_provider=none
    local -a blockers=() missing=() required_commands=() packaged=() entries=()

    if [[ -z ${HOST_PROFILE:-} ]]; then
        jq -n --arg purpose "$purpose"             '{profile_id:null, purpose:$purpose, ready:false, blockers:["host-profile-required"]}'
        return
    fi
    host_validate_profile

    case "$purpose" in
        all|plan|build-only)
            need_kvm=true; need_qemu=true; need_img=true; need_iso_tool=true; need_firmware=true; need_vmdk=true
            if [[ $purpose != build-only ]]; then need_aws=true; fi ;;
        install|boot) need_kvm=true; need_qemu=true; need_img=true; need_firmware=true ;;
        export) need_img=true; need_vmdk=true ;;
        guest-kit) need_iso_tool=true ;;
        publish|smoke) need_aws=true ;;
        accept-guest) ;;
        *) die "Unsupported host readiness purpose: $purpose" ;;
    esac
    id=$(jq -r '.id' "$HOST_PROFILE")
    status=$(jq -r '.status' "$HOST_PROFILE")
    [[ $status != unavailable ]] || blockers+=(host-profile-unavailable)
    expected_distribution=$(jq -r '.os.id' "$HOST_PROFILE")
    expected_major=$(jq -r '.os.version_major' "$HOST_PROFILE")
    expected_arch=$(jq -r '.os.arch' "$HOST_PROFILE")
    distribution=$(host_os_value ID || :)
    version=$(host_os_value VERSION_ID || :)
    major=${version%%.*}
    architecture=$(uname -m)
    kernel_release=$(uname -r)
    if [[ $distribution == "$expected_distribution" &&
          $major == "$expected_major" && $architecture == "$expected_arch" ]]; then
        identity=true
    else
        blockers+=(host-identity-mismatch)
    fi

    if command -v getenforce >/dev/null 2>&1; then
        selinux_mode=$(getenforce 2>/dev/null || printf unknown)
    else
        missing+=(getenforce)
    fi
    if command -v selinuxenabled >/dev/null 2>&1; then
        if selinuxenabled >/dev/null 2>&1; then selinux_enabled=true; fi
    else
        missing+=(selinuxenabled)
    fi
    # A runtime exception never authorizes a kernel-level SELinux override.
    if ! kernel_args=$(cat /proc/cmdline); then
        blockers+=(selinux-boot-args-unreadable)
    elif host_selinux_boot_override "$kernel_args"; then
        blockers+=(selinux-boot-override)
    elif [[ $selinux_enabled == true && $selinux_mode == Permissive && $allow_permissive == true ]]; then
        permissive_used=true
        printf '%s\n' 'Warning: build-host SELinux is Permissive, as explicitly permitted.' >&2
    elif [[ $selinux_enabled != true || $selinux_mode != Enforcing ]]; then
        blockers+=(selinux-not-enforcing)
    fi

    aws_native=$(jq -r 'if .aws_cli.strategy == "native-awscli2" then .aws_cli.package else empty end' "$HOST_PROFILE")
    if [[ $purpose == build-only ]]; then
        skip_package=$aws_native
        aws_install_source=not-required
    else
        aws_alternate=$(jq -r '.aws_cli.alternate.strategy == "aws-official-zip" or .aws_cli.strategy == "aws-official-zip"' "$HOST_PROFILE")
        if [[ -n $aws_native ]]; then
            aws_probe=$(aws_cli_native_probe "$aws_native")
            aws_available=$(jq -r '.available' <<< "$aws_probe")
            aws_v2=$(jq -r '.v2' <<< "$aws_probe")
            aws_version=$(jq -r '.version' <<< "$aws_probe")
            if jq -e '.ready' <<< "$aws_probe" >/dev/null; then
                aws_install_source=native-rpm-verified
                aws_executable=$(jq -r '.resolved_path' <<< "$aws_probe")
            fi
        fi
        if [[ $aws_install_source == unavailable && $aws_alternate == true ]] &&
            aws_zip_probe=$(aws_cli_zip_probe 2>/dev/null); then
            aws_available=true
            aws_v2=true
            aws_version=$(jq -r '.version' <<< "$aws_zip_probe")
            aws_executable=$(jq -r '.resolved_path' <<< "$aws_zip_probe")
            aws_install_source=official-zip-verified
        else
            aws_zip_probe=null
        fi
        if [[ $need_aws == true && $aws_install_source == unavailable ]]; then
            while IFS= read -r aws_blocker; do blockers+=("$aws_blocker"); done < <(jq -r '.blockers[]?' <<< "$aws_probe")
            if [[ $aws_alternate == true ]]; then blockers+=(aws-cli-verified-zip-unavailable); fi
        fi
    fi
    mapfile -t packaged < <(jq -r --arg skip "$skip_package" '.packages[] | select(. != $skip)' "$HOST_PROFILE")
    if command -v rpm >/dev/null 2>&1; then
        coreutils_alternate=$(jq -r '.coreutils_alternate // ""' "$HOST_PROFILE")
        for package in "${packaged[@]}"; do
            if [[ $package == coreutils ]]; then
                if ! coreutils_provider=$(host_coreutils_provider "$coreutils_alternate"); then
                    blockers+=(coreutils-alternate-unusable)
                    coreutils_provider=none
                elif [[ $coreutils_provider == coreutils-single ]]; then
                    package=coreutils-single
                fi
            fi
            if nevra=$(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' -- "$package" 2>/dev/null) && [[ -n $nevra ]]; then
                entries+=("$(jq -cn --arg package "$package" --arg nevra "$nevra" '{name:$package,installed:true,nevra:$nevra}')")
            elif [[ $package == "$aws_native" && $aws_install_source == official-zip-verified ]]; then
                entries+=("$(jq -cn --arg package "$package" '{name:$package,installed:false,nevra:null,verified_zip_available:true}')")
            else
                blockers+=("missing-package:$package")
                entries+=("$(jq -cn --arg package "$package" '{name:$package,installed:false,nevra:null}')")
            fi
        done
    else
        missing+=(rpm)
        for package in "${packaged[@]}"; do
            entries+=("$(jq -cn --arg package "$package" '{name:$package,installed:null,nevra:null}')")
        done
    fi
    if (( ${#entries[@]} > 0 )); then packages=$(printf '%s\n' "${entries[@]}" | jq -cs '.'); fi

    if [[ $purpose == all || $purpose == plan ]]; then
        required_commands+=("$(jq -r '.package_manager' "$HOST_PROFILE")")
    fi
    if [[ $need_img == true ]]; then required_commands+=(qemu-img); fi
    if [[ $need_iso_tool == true ]]; then required_commands+=(xorriso); fi
    for name in "${required_commands[@]}"; do
        if ! command -v "$name" >/dev/null 2>&1; then missing+=("$name"); fi
    done

    if [[ $need_qemu == true ]]; then
        case "$purpose" in
            all|plan|build-only)
                if [[ ${REPOSITORY_UPDATES:-true} == true ]]; then network_requirement=repository; fi ;;
            install|boot)
                if [[ -r ${PROFILE:-} && -r ${CONFIG:-} ]] &&
                    { jq -e '.vm.network == "user-restricted"' "$PROFILE" >/dev/null ||
                      { [[ $purpose == boot && ${FRESH:-false} == false ]] &&
                        jq -e '.qemu.bootstrap_ssh_port != null' "$CONFIG" >/dev/null; }; }; then
                    network_requirement=slirp
                fi ;;
        esac
    fi
    if system_qemu=$(host_qemu_system); then
        if [[ $purpose == all && ( ${VERIFY_NESTED_KVM:-false} == true || ${EC2_PRESET:-false} == true ) ]]; then
            nvme_model=$(host_qemu_nvme_model "$system_qemu")
            if [[ $nvme_model == false ]]; then
                # Consider only other executable paths explicitly approved by this profile.
                while IFS= read -r candidate; do
                    [[ -f $candidate && -x $candidate && ! $candidate -ef $system_qemu ]] || continue
                    if [[ $(host_qemu_nvme_model "$candidate") == true ]]; then
                        system_qemu=$candidate
                        nvme_model=true
                        break
                    fi
                done < <(jq -r '.paths.qemu_system[]?' "$HOST_PROFILE")
                if [[ $nvme_model == false ]]; then blockers+=(qemu-nvme-model-unavailable); fi
            fi
        fi
        if system_qemu_version=$("$system_qemu" --version 2>&1) && [[ $system_qemu_version == QEMU* ]]; then
            if [[ $need_qemu == true ]]; then
                network=$(qemu_network_capabilities "$system_qemu")
                case "$network_requirement" in
                    repository)
                        jq -e '.repository_backend != null' <<< "$network" >/dev/null ||
                            blockers+=(qemu-repository-network-unavailable) ;;
                    slirp)
                        jq -e '.qemu_slirp' <<< "$network" >/dev/null ||
                            blockers+=(qemu-slirp-unavailable) ;;
                esac
            fi
        elif [[ $need_qemu == true ]]; then
            blockers+=(qemu-system-unusable)
        fi
    elif [[ $need_qemu == true ]]; then
        missing+=(qemu-system-x86_64)
    fi
    if command -v qemu-img >/dev/null 2>&1; then
        if img_version=$(qemu-img --version 2>&1) && [[ $img_version == qemu-img* ]]; then
            :
        elif [[ $need_img == true ]]; then
            blockers+=(qemu-img-unusable)
        fi
        if [[ $need_vmdk == true ]]; then
            if vmdk_options=$(qemu-img create -f vmdk -o help 2>&1) &&
               [[ $vmdk_options == *streamOptimized* ]]; then
                vmdk_available=true
            else
                blockers+=(qemu-img-stream-optimized-vmdk-unavailable)
            fi
        fi
    fi
    if [[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then kvm=true; fi
    if [[ $need_kvm == true && $kvm != true ]]; then blockers+=(kvm-device-unavailable); fi

    case "$firmware" in
        uefi)
            code_choice=${OVMF_CODE:-}
            vars_choice=${OVMF_VARS:-}
            if [[ -z $code_choice && -z $vars_choice ]]; then
                ovmf_code=$(host_ovmf_file ovmf_code || :)
                ovmf_vars=$(host_ovmf_file ovmf_vars || :)
            else
                ovmf_code=$code_choice
                ovmf_vars=$vars_choice
            fi
            if [[ -f $ovmf_code && -r $ovmf_code && -f $ovmf_vars && -r $ovmf_vars ]]; then firmware_ready=true; fi
            ;;
        bios)
            if [[ -z ${BIOS_ROM:-} || ( -f $BIOS_ROM && -r $BIOS_ROM ) ]]; then firmware_ready=true; fi
            ;;
    esac
    if [[ $need_firmware == true && $firmware_ready != true ]]; then blockers+=(firmware-unavailable); fi

    for name in "${missing[@]}"; do blockers+=("missing-command:$name"); done
    jq -n --arg id "$id" --arg status "$status" --arg purpose "$purpose" \
        --argjson blockers "$(host_json_array "${blockers[@]}")" \
        --argjson commands "$(host_json_array "${missing[@]}")" \
        --arg distro "$distribution" --arg version "$version" --arg major "$major" --arg arch "$architecture" --arg kernel "$kernel_release" \
        --arg expected_distro "$expected_distribution" --arg expected_major "$expected_major" --arg expected_arch "$expected_arch" \
        --argjson identity "$identity" --arg mode "$selinux_mode" --argjson enabled "$selinux_enabled" --argjson packages "$packages" \
        --argjson allow_permissive "$allow_permissive" --argjson permissive_used "$permissive_used" \
        --argjson kvm "$kvm" --arg qemu "$system_qemu" --arg qemu_version "$system_qemu_version" \
        --arg coreutils_provider "$coreutils_provider" --argjson nvme_model "$nvme_model" \
        --argjson network "$network" --arg network_requirement "$network_requirement" \
        --arg img_version "$img_version" --argjson vmdk "$vmdk_available" --argjson vmdk_checked "$need_vmdk" \
        --argjson aws_available "$aws_available" --argjson aws_v2 "$aws_v2" \
        --arg aws_version "$aws_version" --arg aws_install_source "$aws_install_source" --arg aws_executable "$aws_executable" \
        --argjson aws_probe "$aws_probe" --argjson aws_zip_probe "$aws_zip_probe" \
        --arg firmware "$firmware" --argjson firmware_ready "$firmware_ready" \
        --arg code "$ovmf_code" --arg vars "$ovmf_vars" '
      {
        profile_id:$id, profile_status:$status, purpose:$purpose, ready:($blockers|length==0), blockers:$blockers,
        os:{id:$distro,version_id:$version,version_major:$major,arch:$arch,kernel_release:$kernel,matches_profile:$identity,
            expected:{id:$expected_distro,version_major:$expected_major,arch:$expected_arch}},
        selinux:{mode:$mode,enabled:$enabled,required_mode:"Enforcing",
                 permissive_allowed:$allow_permissive,permissive_used:$permissive_used},
        warnings:(if $permissive_used then ["selinux-permissive-allowed"] else [] end),
        coreutils_provider:(if $coreutils_provider == "none" then null else $coreutils_provider end),
        packages:$packages, commands:$commands, kvm_device_access:$kvm, qemu_system:$qemu, qemu_version:$qemu_version, qemu_nvme_model:$nvme_model,
        network:(($network // {}) + {required:$network_requirement}),
        qemu_img:{version:$img_version,stream_optimized_vmdk:(if $vmdk_checked then $vmdk else null end)},
        aws_cli:{available:$aws_available,v2:$aws_v2,version:$aws_version,install_evidence:$aws_install_source,
                 executable:$aws_executable,native_provenance:$aws_probe,zip_provenance:$aws_zip_probe},
        firmware:{mode:$firmware,ready:$firmware_ready,ovmf_code:$code,ovmf_vars:$vars}
      }'
}

host_check() {
    local report
    report=$(host_report "$1" "$2")
    if ! jq -e '.ready' <<< "$report" >/dev/null; then
        jq -r '.blockers[] | "Build host: " + .' <<< "$report" >&2
        die "Build-host preflight failed ($1)."
    fi
    # Consumed by the CLI after the validated check.
    # shellcheck disable=SC2034
    HOST_EVIDENCE_JSON=$report
    HOST_QEMU_BIN=$(jq -r '.qemu_system' <<< "$report")
    HOST_AWS_CLI=$(jq -r '.aws_cli.executable' <<< "$report")
    export HOST_QEMU_BIN HOST_AWS_CLI
}

host_plan() {
    local report zip_lock
    host_validate_profile
    report=$(host_report all "$1")
    zip_lock=$(dirname -- "${BASH_SOURCE[0]}")/../config/aws-cli-zip.lock.json
    jq --argjson report "$report" --slurpfile lock "$zip_lock" '
      def aws_zip_verification: $lock[0] as $pin | {
        version:$pin.version, url:$pin.archive.url, signature_url:$pin.signature.url,
        archive_sha256:$pin.archive.sha256, signature_sha256:$pin.signature.sha256,
        pgp_fingerprint:$pin.signing_key.fingerprint, signing_key_filename:$pin.signing_key.filename,
        install_argv:["sudo","./tools/install-awscli-zip.sh","--fixtures","<directory>","--apply"],
        installation_guide:$pin.signing_key.documentation
      };
      . as $profile | {
        profile:$profile,
        host:$report,
        provision:{
          rpm_install_argv:
            (if .status == "unavailable" or ($report.blockers | index("coreutils-alternate-unusable")) then []
             else ["sudo",.package_manager,"install","--"]
               + (.packages | map(select(. != "coreutils" or $report.coreutils_provider != "coreutils-single")))
               + (if .aws_cli.strategy == "native-awscli2" and (.packages|index($profile.aws_cli.package)|not)
                  then [.aws_cli.package] else [] end)
             end),
          aws_cli:(.aws_cli |
            if .strategy == "aws-official-zip" then . + aws_zip_verification
            elif .alternate != null then .alternate += aws_zip_verification
            else . end)
        }
      }
    ' "$HOST_PROFILE"
}
