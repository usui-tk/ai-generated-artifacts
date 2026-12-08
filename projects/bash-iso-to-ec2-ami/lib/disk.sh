#!/usr/bin/env bash

# Purpose: Create, boot, and export virtual target disks.
# Prerequisites: The main builder, verified paths, QEMU and the selected firmware.
# Usage examples: Used by install, boot and export.
# Known limitations: Fresh boots use scratch disk and firmware overlays.
# AI generation info: OpenAI Codex, 2026-12-07.

# shellcheck shell=bash

# shellcheck source=lib/qemu-network.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/qemu-network.sh"

disk_profile_value() {
    jq -er "$1" "$PROFILE"
}

disk_config_value() {
    jq -r "$1" "$CONFIG"
}

disk_require_unsealed() {
    [[ ! -e "$RUN_DIR/image.vmdk" && ! -e "$RUN_DIR/artifact.json" ]] ||
        die "Run is sealed. Start a new run to modify the installed disk."
}

disk_firmware_file() {
    local key="$1" value
    case "$key" in
        ovmf_code) value="${OVMF_CODE:-}" ;;
        ovmf_vars) value="${OVMF_VARS:-}" ;;
        *) die "Unknown UEFI firmware setting: $key" ;;
    esac
    [[ -n "$value" ]] || value=$(disk_config_value ".qemu.$key // empty")
    if [[ -n "$value" && "$value" != /* ]]; then
        value=$(realpath -m -- "$(dirname -- "$CONFIG")/$value")
    fi
    [[ "$value" == /* && -f "$value" && -r "$value" ]] ||
        die "Set qemu.$key to a readable absolute path for this UEFI firmware."
    printf '%s\n' "$value"
}

disk_firmware_mode() {
    local firmware boot_mode
    firmware=$(disk_profile_value '.vm.firmware // "uefi"')
    boot_mode=$(disk_profile_value '.target.boot_mode // "uefi"')
    case "$firmware:$boot_mode" in
        uefi:uefi) ;;
        bios:legacy-bios)
            jq -e '.target.bios_reason | type == "string" and test("\\S")' "$PROFILE" > /dev/null ||
                die "A Legacy BIOS profile must document its distribution or cloud constraint in target.bios_reason."
            ;;
        *) die "Profile firmware and target boot mode differ or are unsupported." ;;
    esac
    printf '%s\n' "$firmware"
}

disk_bios_rom() {
    local path="${BIOS_ROM:-}"
    [[ -n "$path" ]] || path=$(disk_config_value '.qemu.bios_rom // empty')
    [[ -n "$path" ]] || return 0
    if [[ "$path" != /* ]]; then
        path=$(realpath -m -- "$(dirname -- "$CONFIG")/$path")
    fi
    [[ -f "$path" && -r "$path" ]] || die "Set qemu.bios_rom to a readable SeaBIOS ROM file."
    printf '%s\n' "$path"
}

disk_prepare_vars() {
    local target="$1" source
    source=$(disk_firmware_file ovmf_vars)
    install -m 0600 -- "$source" "$target"
}

disk_validate_seed() {
    local seed="$1" expected="$2" digest
    [[ "$seed" == /* && -f "$seed" && -r "$seed" ]] || die "Seed ISO is unreadable: $seed"
    [[ "$expected" =~ ^[a-f0-9]{64}$ ]] || die "Seed ISO SHA-256 must use lowercase hexadecimal."
    digest=$(sha256sum < "$seed")
    [[ "${digest%% *}" == "$expected" ]] || die "Seed ISO SHA-256 mismatch: $seed"
    printf '%s\n' "$seed"
}

disk_seed_iso() {
    local seed expected
    seed="${SEED_ISO:-}"
    expected="${SEED_SHA:-}"
    [[ -n "$seed" ]] || seed=$(disk_config_value '.qemu.seed_iso // empty')
    [[ -n "$expected" ]] || expected=$(disk_config_value '.qemu.seed_sha256 // empty | ascii_downcase')
    if [[ -z "$seed" && -z "$expected" ]]; then
        return 0
    fi
    if [[ -n "$seed" && "$seed" != /* ]]; then
        seed=$(realpath -m -- "$(dirname -- "$CONFIG")/$seed")
    fi
    disk_validate_seed "$seed" "$expected"
}

disk_boot_seed_iso() {
    local kit="$RUN_DIR/guest-kit.iso" seal="$RUN_DIR/guest-kit.sha256" digest
    if [[ -e "$kit" || -e "$seal" ]]; then
        [[ -f "$seal" ]] || die "Guest-kit ISO has no SHA-256 seal."
        read -r digest _ < "$seal" || die "Could not read the guest-kit SHA-256."
        disk_validate_seed "$kit" "$digest"
    else
        disk_seed_iso
    fi
}

disk_check_accelerator() {
    local accelerator="$1"
    case "$accelerator" in
        kvm)
            [[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]] ||
                die "KVM is required. Enable EC2 Nested Virtualization and grant access to /dev/kvm."
            ;;
        tcg)
            [[ "$(disk_config_value '.qemu.allow_tcg // false')" == true ]] ||
                die "TCG requires explicit qemu.allow_tcg=true for a local diagnostic run."
            log "Running with TCG. This does not validate EC2 Nested Virtualization."
            ;;
        *) die "Unsupported QEMU accelerator: $accelerator" ;;
    esac
}

disk_check_space() {
    local stage="$1" minimum="$2" reference="$3" available
    if ! available=$(df -B1 --output=avail -- "$RUN_DIR" 2>/dev/null | awk 'NR == 2 { print $1 }') ||
        [[ ! "$available" =~ ^[0-9]{1,18}$ ]]; then
        log "$stage capacity: the workspace free-space check was unavailable."
        return
    fi
    log "$stage capacity: $available bytes available on the workspace filesystem."
    if [[ "$minimum" =~ ^[1-9][0-9]{0,17}$ ]] && (( available < minimum )); then
        die "$stage needs at least $minimum bytes according to qemu-img measure."
    fi
    if (( available == 0 )); then die "$stage cannot start with a full workspace filesystem."; fi
    if [[ "$reference" =~ ^[1-9][0-9]{0,17}$ ]] && (( available < reference )); then
        log "$stage capacity: free space is below the $reference-byte reference. Actual allocation depends on guest writes and VMDK compression."
    fi
}

# The foreground operation retains its console. Stop the timer whenever it returns.
disk_with_progress() (
    local stage="$1" interval="${ISOAMI_HEARTBEAT_SECONDS:-60}" timer status=0
    shift
    [[ $interval =~ ^[1-9][0-9]{0,2}$ ]] || interval=60
    (
        pend=''
        trap '[[ -z $pend ]] || kill "$pend" 2>/dev/null || true; exit 0' TERM INT
        while :; do
            sleep "$interval" & pend=$!
            wait "$pend" || exit 0
            pend=''
            log "$stage still running (${SECONDS}s elapsed in this shell)."
        done
    ) </dev/null & timer=$!
    trap 'kill "$timer" 2>/dev/null || true; wait "$timer" 2>/dev/null || true' EXIT
    "$@" || status=$?
    return "$status"
)

disk_repository_backend() {
    local capabilities
    capabilities=$(qemu_network_capabilities "${HOST_QEMU_BIN:-qemu-system-x86_64}") ||
        die "Cannot inspect QEMU network support"
    jq -e '.inspected' <<< "$capabilities" >/dev/null || die "Cannot inspect QEMU network support"
    jq -er '.repository_backend // empty' <<< "$capabilities" ||
        die "Official repository builds require QEMU stream networking with passt or the SLIRP user backend"
}

disk_launch() (
    local disk="$1" vars="$2" media="$3" bus_override="$4" seed="$5"
    local boot_kind="${6:-installer}" bootstrap_port='' network_options
    local machine accelerator cpu vcpus memory network console disk_bus
    local code disk_option media_option cd_device seed_device bootindex vnc_number architecture net_backends firmware rom qemu_bin
    local passt_dir passt_pid i
    local -a command

    architecture=$(disk_profile_value '.target.architecture')
    [[ "$architecture" == x86_64 ]] || die "The prototype QEMU backend requires an x86_64 profile."
    [[ "$(uname -m)" == x86_64 ]] || die "The prototype QEMU backend requires an x86_64 host."
    machine=$(disk_profile_value '.vm.machine // "q35"')
    accelerator=$(disk_profile_value '.vm.accelerator // "kvm"')
    cpu=$(disk_profile_value '.vm.cpu // "host"')
    vcpus=$(disk_profile_value '.vm.vcpus // 2')
    memory=$(disk_profile_value '.vm.memory_mib // 4096')
    disk_bus=$(disk_profile_value '.vm.disk_bus // "virtio"')
    network=$(disk_profile_value '.vm.network // "none"')
    console=$(disk_profile_value '.vm.console // "serial"')
    [[ "$machine" =~ ^[A-Za-z0-9_.-]+$ && "$cpu" =~ ^[A-Za-z0-9_.-]+$ ]] ||
        die "Invalid QEMU machine or CPU name."
    [[ "$vcpus" =~ ^[1-9][0-9]*$ && "$memory" =~ ^[1-9][0-9]*$ ]] ||
        die "Invalid QEMU vCPU count or memory."
    disk_check_accelerator "$accelerator"
    qemu_bin=${HOST_QEMU_BIN:-qemu-system-x86_64}
    need "$qemu_bin"

    command=("$qemu_bin" -machine "$machine" -accel "$accelerator" -cpu "$cpu"
        -smp "$vcpus" -m "$memory"
        -sandbox "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny")
    # The installed guest can reboot once to finish its first-boot SELinux relabel.
    if [[ ${COMMAND:-} != build || -z ${ISOAMI_PREPARE_CHALLENGE:-} ]]; then
        command+=(-no-reboot)
    fi

    firmware=$(disk_firmware_mode) || return
    if [[ "$firmware" == uefi ]]; then
        code=$(disk_firmware_file ovmf_code) || return
        [[ -s "$vars" && -w "$vars" && ! -L "$vars" ]] ||
            die "Missing writable run-owned QEMU variable store: $vars"
        command+=(
            -drive "if=pflash,unit=0,format=raw,readonly=on,file=${code//,/,,}"
            -drive "if=pflash,unit=1,format=raw,file=${vars//,/,,}")
    else
        # QEMU's x86 q35 machine uses SeaBIOS when firmware is left to its defaults.
        rom=$(disk_bios_rom) || return
        if [[ -n "$rom" ]]; then command+=(-bios "$rom"); fi
    fi

    bootindex=1
    [[ -z "$media" ]] || bootindex=2
    disk_option="if=none,id=guestdisk,format=qcow2,file=${disk//,/,,}"
    command+=(-drive "$disk_option")
    case "${bus_override:-$disk_bus}" in
        virtio) command+=(-device "virtio-blk-pci,drive=guestdisk,bootindex=$bootindex") ;;
        nvme) command+=(-device "nvme,drive=guestdisk,serial=isoami,bootindex=$bootindex") ;;
        sata) command+=(-device "ide-hd,drive=guestdisk,bootindex=$bootindex") ;;
        *) die "Unsupported guest disk bus: ${bus_override:-$disk_bus}" ;;
    esac

    cd_device="ide-cd,drive=installer,bootindex=1"
    seed_device="ide-cd,drive=seed"
    if [[ ${COMMAND:-} == build && -n $media && -n $seed ]]; then
        cd_device+=,bus=ide.0
        seed_device+=,bus=ide.1
    fi
    if [[ -n "$media" ]]; then
        [[ -f "$media" && -r "$media" ]] || die "Installation ISO is unreadable: $media"
        media_option="if=none,id=installer,format=raw,media=cdrom,readonly=on,file=${media//,/,,}"
        command+=(-drive "$media_option" -device "$cd_device")
    fi
    if [[ -n "$seed" ]]; then
        command+=(
            -drive "if=none,id=seed,format=raw,media=cdrom,readonly=on,file=${seed//,/,,}"
            -device "$seed_device")
    fi

    if [[ ${COMMAND:-} == build && $boot_kind == installer ]]; then
        [[ $firmware == uefi && $media == "$ISO" && -n $seed &&
           -n ${AUTO_INSTALL_APPEND:-} && -s ${AUTO_INSTALL_KERNEL:-} && -s ${AUTO_INSTALL_INITRD:-} &&
           ! -L $AUTO_INSTALL_KERNEL && ! -L $AUTO_INSTALL_INITRD ]] ||
            die 'Invalid unattended installer kernel, initrd or media.'
        command+=(-kernel "$AUTO_INSTALL_KERNEL" -initrd "$AUTO_INSTALL_INITRD" -append "$AUTO_INSTALL_APPEND")
    fi

    if [[ ${COMMAND:-} == build && -n ${ISOAMI_PREPARE_CHALLENGE:-} ]]; then
        [[ $boot_kind == mutable && -z $media && -n $seed && -z ${ISOAMI_VALIDATION_CHALLENGE:-} &&
           $ISOAMI_PREPARE_CHALLENGE =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] ||
            die 'The guest preparation challenge needs a mutable disk boot and verified guest kit.'
        command+=(-smbios "type=1,serial=isoami-prepare-$ISOAMI_PREPARE_CHALLENGE")
    fi

    if [[ -n ${ISOAMI_VALIDATION_CHALLENGE:-} ]]; then
        [[ -z "$media" && -z "$seed" &&
            $ISOAMI_VALIDATION_CHALLENGE =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] ||
            die 'The guest validation challenge requires a valid UUID and a disk-only boot.'
        command+=(-smbios "type=1,serial=isoami-validation-$ISOAMI_VALIDATION_CHALLENGE")
    fi

    network_options='user,id=guestnet,restrict=on'
    if [[ ${COMMAND:-} == build && ${REPOSITORY_UPDATES:-false} == true ]]; then
        if [[ $boot_kind == fresh ||
              ( $boot_kind == installer && $(disk_profile_value '.installer.offline // false') == true ) ]]; then
            network=none
        elif [[ $BUILD_REPO_NETWORK == passt ]]; then
            network=repository-passt
        else
            network=repository-slirp
            network_options='user,id=guestnet,ipv6=off'
        fi
    fi
    if [[ "$boot_kind" == mutable ]]; then
        bootstrap_port=$(disk_config_value '.qemu.bootstrap_ssh_port // empty')
        if [[ -n "$bootstrap_port" ]]; then
            if [[ ! "$bootstrap_port" =~ ^[1-9][0-9]{3,4}$ ]] || (( bootstrap_port < 1024 || bootstrap_port > 65535 )); then
                die 'qemu.bootstrap_ssh_port must be a localhost port from 1024 to 65535.'
            fi
            network='user-restricted'
            network_options+=",hostfwd=tcp:127.0.0.1:$bootstrap_port-:22"
        fi
    fi
    case "$network" in
        none) command+=(-nic none) ;;
        user-restricted|repository-slirp)
            net_backends=$(qemu_network_capabilities "$qemu_bin") || die "Could not inspect QEMU network backends."
            jq -e '.qemu_slirp' <<< "$net_backends" >/dev/null ||
                die "This guest network needs a QEMU build with the SLIRP user backend."
            command+=(-netdev "$network_options" -device "virtio-net-pci,netdev=guestnet")
            [[ -z "$bootstrap_port" ]] || log "Bootstrap SSH listens on 127.0.0.1:$bootstrap_port for this mutable boot."
            ;;
        repository-passt)
            passt_dir=$(mktemp -d /tmp/isoami-passt.XXXXXXXX)
            passt -f -1 -4 --no-map-gw -t none -u none -s "$passt_dir/session.sock" >&2 &
            passt_pid=$!
            trap 'kill "$passt_pid" 2>/dev/null || true; wait "$passt_pid" 2>/dev/null || true; rm -rf -- "$passt_dir"' EXIT
            for ((i=0; i<50; i++)); do
                [[ -S $passt_dir/session.sock ]] && break
                kill -0 "$passt_pid" 2>/dev/null || break
                sleep 0.1
            done
            [[ -S $passt_dir/session.sock ]] || die "Could not start a private passt network socket"
            command+=(-netdev "stream,id=guestnet,server=off,addr.type=unix,addr.path=$passt_dir/session.sock"
                      -device "virtio-net-pci,netdev=guestnet")
            ;;
        *) die "Unsupported guest network: $network" ;;
    esac
    if [[ ${COMMAND:-} == build ]]; then
        local serial_log=${ISOAMI_SERIAL_LOG:-} vm_timeout=${ISOAMI_VM_TIMEOUT:-}
        [[ $serial_log == "$RUN_DIR/"* && ! -e $serial_log && ! -L $serial_log ]] ||
            die 'Automated QEMU needs a new run-owned serial log.'
        [[ $(realpath -m -- "$serial_log") == "$serial_log" ]] || die 'Unsafe automated QEMU serial log path.'
        [[ $vm_timeout =~ ^[1-9][0-9]{0,4}$ ]] || die 'Invalid automated QEMU timeout.'
        (( vm_timeout <= 14400 )) || die 'Invalid automated QEMU timeout.'
        need timeout
        command+=(-display none -monitor none -serial "file:$serial_log")
        timeout --foreground --kill-after=10s "${vm_timeout}s" "${command[@]}" < /dev/null
        return
    fi
    case "$console" in
        serial) command+=(-display none -serial mon:stdio) ;;
        vga | vnc)
            vnc_number=$(disk_config_value '.qemu.vnc_display // 0')
            [[ "$vnc_number" =~ ^([0-9]|[1-9][0-9])$ ]] || die "Invalid qemu.vnc_display (0-99)."
            command+=(-display none -vnc "127.0.0.1:$vnc_number" -serial mon:stdio)
            log "VNC is listening only on 127.0.0.1:$((5900 + vnc_number)). Use an SSH tunnel to connect."
            ;;
        *) die "Unsupported console: $console" ;;
    esac

    "${command[@]}"
)

disk_install() {
    local disk="$RUN_DIR/install.qcow2" vars="$RUN_DIR/OVMF_VARS.fd" size seed firmware resume=false
    local install_iso=$ISO
    local volume_measure='' minimum='' reference=''
    case "$#:${1:-}" in
        0:) ;;
        1:--resume) resume=true ;;
        *) die "Usage: install [--resume]" ;;
    esac
    disk_require_unsealed
    firmware=$(disk_firmware_mode) || return
    need qemu-img
    size=$(disk_profile_value '.vm.disk_gib // 16')
    [[ "$size" =~ ^[1-9][0-9]*$ ]] || die "Invalid guest disk size."
    disk_check_accelerator "$(disk_profile_value '.vm.accelerator // "kvm"')"
    need "${HOST_QEMU_BIN:-qemu-system-x86_64}"

    if [[ "$firmware" == uefi ]]; then
        disk_firmware_file ovmf_code > /dev/null || return
        disk_firmware_file ovmf_vars > /dev/null || return
    else
        disk_bios_rom > /dev/null || return
    fi
    if [[ ${COMMAND:-} == build ]]; then
        [[ $resume == false && ${AUTO_INSTALL_MEDIA:-} == "$ISO" ]] ||
            die 'Unattended installation requires the verified original ISO and a new disk.'
        seed=$(disk_validate_seed "${AUTO_INSTALL_SEED:-}" "${AUTO_INSTALL_SEED_SHA:-}") || return
        install_iso=$AUTO_INSTALL_MEDIA
    else
        seed=$(disk_seed_iso) || return
    fi

    if [[ -e "$disk" || -L "$disk" ]]; then
        [[ -f "$disk" && ! -L "$disk" && "$resume" == true ]] ||
            die "Installed disk already exists. Use install --resume to reopen its installer."
    else
        [[ "$resume" == false ]] || die "No install.qcow2 exists for this run."
        [[ ! -e "$vars" && ! -L "$vars" ]] || die "An orphaned UEFI variable store exists. Use a new run directory."
        if volume_measure=$(qemu-img measure -O qcow2 --output=json --size "${size}G" 2>/dev/null); then
            minimum=$(jq -r '.required // empty' <<< "$volume_measure")
            reference=$(jq -r '."fully-allocated" // empty' <<< "$volume_measure")
        fi
        disk_check_space 'Installation' "$minimum" "$reference"
        qemu-img create -f qcow2 "$disk" "${size}G" || die "Could not create the installation disk."
    fi
    if [[ "$firmware" == uefi && ! -e "$vars" && ! -L "$vars" ]]; then
        disk_prepare_vars "$vars" || die "Could not prepare the writable UEFI variable store."
    fi

    if [[ ${COMMAND:-} != build ]]; then
        log "Complete the installer in the guest console. Check its completion message before rebooting."
    fi
    disk_with_progress 'Installer VM' disk_launch "$disk" "$vars" "$install_iso" "" "$seed" || return
    if [[ ${COMMAND:-} != build ]]; then
        log "QEMU exited. Check installer outcome before running an ISO-free boot."
    fi
}

disk_boot() (
    local disk="$RUN_DIR/install.qcow2" vars="$RUN_DIR/OVMF_VARS.fd"
    local fresh=false bus="" staging="" seed="" firmware boot_kind=mutable
    while (($#)); do
        case "$1" in
            --fresh) fresh=true ;;
            --nvme) bus=nvme ;;
            *) die "Usage: boot [--fresh [--nvme]]" ;;
        esac
        shift
    done
    [[ -z "$bus" || "$fresh" == true ]] || die "--nvme requires --fresh to leave the original disk intact."
    [[ -s "$disk" && ! -L "$disk" ]] || die "A run-owned installation disk is required: $disk"
    firmware=$(disk_firmware_mode) || exit
    if [[ "$fresh" == true ]]; then
        boot_kind=fresh
        need qemu-img
        staging=$(mktemp -d "$RUN_DIR/.fresh-boot.XXXXXXXX")
        trap 'rm -rf -- "$staging"' EXIT
        qemu-img create -f qcow2 -F qcow2 -b "$disk" "$staging/boot.qcow2" ||
            die "Could not create the disposable boot overlay."
        disk="$staging/boot.qcow2"
        if [[ "$firmware" == uefi ]]; then
            vars="$staging/OVMF_VARS.fd"
            disk_prepare_vars "$vars" || die "Could not prepare a fresh UEFI variable store."
            log "This boot uses a disposable disk overlay and a fresh UEFI variable store."
        else
            log "This Legacy BIOS boot uses a disposable disk overlay without installation media."
        fi
    else
        disk_require_unsealed
        seed=$(disk_boot_seed_iso) || exit
        log "This boot writes to the original installation disk. Shut down the guest cleanly."
        [[ -z "$seed" ]] || log "Read-only guest preparation media: $seed"
    fi
    disk_launch "$disk" "$vars" "" "$bus" "$seed" "$boot_kind" || exit
    log "QEMU exited. Guest boot and shutdown are based on console evidence."
)

disk_export() (
    local input="$RUN_DIR/install.qcow2" output="$RUN_DIR/image.vmdk"
    local manifest="$RUN_DIR/artifact.json" evidence="$RUN_DIR/guest-evidence.json"
    local stage candidate digest size profile_id arch boot_mode accelerator ena_ready=false
    local source_info export_info recorded extent allocated conversion_measure='' minimum=''
    [[ $# -eq 0 ]] || die "Usage: export"
    [[ -s "$input" && ! -L "$input" ]] || die "A run-owned installation disk is required: $input"
    [[ ! -L "$output" && ! -L "$manifest" && ! -L "$RUN_DIR/image.vmdk.sha256" ]] ||
        die "Export paths must not be symlinks."
    disk_firmware_mode > /dev/null || exit
    need qemu-img

    profile_id=$(disk_profile_value '.id')
    arch=$(disk_profile_value '.target.architecture')
    boot_mode=$(disk_profile_value '.target.boot_mode // "uefi"')
    accelerator=$(disk_profile_value '.vm.accelerator // "kvm"')
    if [[ -e "$evidence" ]]; then
        ena_ready=$(jq -r '.ena_ready | if type == "boolean" then . else error("invalid ena_ready") end' "$evidence")
    fi

    stage=$(mktemp -d "$RUN_DIR/.disk-export.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    source_info="$stage/source.json"
    export_info="$stage/vmdk.json"
    qemu-img info -f qcow2 --output=json "$input" > "$source_info" ||
        die "Could not read qcow2 metadata."
    size=$(jq -er '
        select(.format == "qcow2" and (has("backing-filename") | not)
            and (.["format-specific"].data["data-file"]? == null))
        | .["virtual-size"] | select(type == "number" and . > 0 and . == floor)
    ' "$source_info") || die "The installed disk must be a standalone qcow2 file."
    qemu-img check -f qcow2 --output=json "$input" > "$stage/source-check.json" ||
        die "The qcow2 structural check failed."

    candidate="$output"
    if [[ ! -e "$output" ]]; then
        [[ ! -e "$manifest" && ! -e "$RUN_DIR/image.vmdk.sha256" ]] ||
            die "Export metadata exists but the VMDK is missing. Inspect this run before retrying."
        allocated=$(jq -r '."actual-size" // empty' "$source_info")
        if conversion_measure=$(qemu-img measure -f qcow2 -O vmdk -o subformat=streamOptimized --output=json "$input" 2>/dev/null); then
            minimum=$(jq -r '.required // empty' <<< "$conversion_measure")
        fi
        disk_check_space 'VMDK export' "$minimum" "$allocated"
        candidate="$stage/image.vmdk"
        disk_with_progress 'VMDK conversion' qemu-img convert -f qcow2 -O vmdk -o subformat=streamOptimized "$input" "$candidate" ||
            die "Conversion to streamOptimized VMDK failed."
    fi

    qemu-img check -f vmdk --output=json "$candidate" > "$stage/vmdk-check.json" ||
        die "The VMDK structural check failed."
    qemu-img info -f vmdk --output=json "$candidate" > "$export_info" ||
        die "Could not read VMDK metadata."
    jq -e --argjson size "$size" '
        .format == "vmdk" and .["virtual-size"] == $size
        and (has("backing-filename") | not)
        and .["format-specific"].data["create-type"] == "streamOptimized"
        and ((.["format-specific"].data.extents // []) | length == 1)
    ' "$export_info" > /dev/null || die "VMDK is not a standalone streamOptimized image of the expected size."
    extent=$(jq -er '.["format-specific"].data.extents[0].filename | strings' "$export_info")
    [[ "$extent" == /* ]] || extent="${candidate%/*}/$extent"
    [[ ! -L "$candidate" && "$(realpath -- "$extent")" == "$(realpath -- "$candidate")" ]] ||
        die "VMDK refers to an external extent."
    qemu-img compare -f qcow2 -F vmdk "$input" "$candidate" ||
        die "The VMDK differs from the stopped installed disk."
    digest=$(sha256sum < "$candidate")
    digest="${digest%% *}"

    if [[ -e "$manifest" ]]; then
        recorded=$(jq -er --arg p "$output" --arg id "$profile_id" --arg arch "$arch" \
            --arg boot "$boot_mode" --argjson size "$size" --argjson ena "$ena_ready" '
            select(.vmdk_path == $p and .profile_id == $id and .arch == $arch
                and .boot_mode == $boot and .virtual_size_bytes == $size and .ena_ready == $ena)
            | .sha256
        ' "$manifest") || die "Existing export manifest differs from the active run."
        [[ "$recorded" == "$digest" ]] || die "Existing VMDK does not match the recorded SHA-256."
    fi

    printf '%s  %s\n' "$digest" image.vmdk > "$stage/image.vmdk.sha256"
    jq -n --arg p "$output" --arg hash "$digest" --arg id "$profile_id" --arg image_arch "$arch" \
        --arg mode "$boot_mode" --arg accel "$accelerator" --arg run "$RUN_ID" \
        --argjson size "$size" --argjson ena "$ena_ready" '
        {schema_version: 1, run_id: $run, profile_id: $id, vmdk_path: $p,
         sha256: $hash, virtual_size_bytes: $size, arch: $image_arch, boot_mode: $mode,
         accelerator: $accel, ena_ready: $ena}
    ' > "$stage/artifact.json"

    if [[ "$candidate" != "$output" ]]; then
        mv -T -- "$candidate" "$output"
    fi
    mv -T -- "$stage/image.vmdk.sha256" "$RUN_DIR/image.vmdk.sha256"
    if [[ ! -e "$manifest" ]]; then
        mv -T -- "$stage/artifact.json" "$manifest"
    fi
    log "VMDK verified: $output"
    log "SHA-256: $digest"
)
