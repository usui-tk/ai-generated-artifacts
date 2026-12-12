#!/usr/bin/env bash
# shellcheck shell=bash

# Purpose: Orchestrate unattended installation, guest verification, export, and optional AMI registration.
# Prerequisites: The main build script, an unattended guest profile, and verified build inputs.
# Usage examples: ./build-iso-to-ec2-ami.sh build --config build.json --apply
# Known limitations: An interrupted mutable VM phase requires a new run ID.
# AI generation info: OpenAI Codex, 2026-12-07.

build_checkpoint_write() {
    local phase=$1 disk_sha256=${2:-}
    jq -n --arg phase "$phase" --arg run "$RUN_ID" --arg profile "$PROFILE_ID" \
        --arg config "$build_config_sha256" --arg disk "$disk_sha256" '
        {schema:2,run_id:$run,profile_id:$profile,config_sha256:$config,phase:$phase,
         disk_sha256:(if $disk == "" then null else $disk end)}
    ' | state_write "$build_state"
}

build_checkpoint_read() {
    single_json "$build_state"
    jq -er --arg run "$RUN_ID" --arg profile "$PROFILE_ID" --arg config "$build_config_sha256" '
        select(.schema == 2 and .run_id == $run and .profile_id == $profile and .config_sha256 == $config)
        | select(if (.phase | IN("pending","installing")) then .disk_sha256 == null
                 elif (.phase | IN("installed","preparing","prepared")) then
                     (.disk_sha256 | type == "string" and test("^[a-f0-9]{64}$"))
                 else false end)
        | .phase
    ' "$build_state" || die "Invalid automation checkpoint or changed configuration. Restore the original settings or choose a new run_id."
}

build_serial_marker() {
    local serial=$1 operation=$2 nonce=$3
    [[ -f $serial && ! -L $serial ]] || die "No serial log for ${operation,,}. See $serial."
    awk -v success="ISO_AMI_${operation}_COMPLETE $nonce" -v failure="ISO_AMI_${operation}_FAILED $nonce" '
        { sub(/\r$/, "") }
        $0 == success { completions++ }
        $0 == failure { failures++ }
        END { exit (completions != 1 || failures != 0) }
    ' "$serial" || die "Guest ${operation,,} did not complete. See $serial. Choose a new run_id to retry."
}

build_install() (
    local nonce stage serial digest
    # Shared with the profile adapter and disk_install through Bash dynamic scope.
    local AUTO_INSTALL_MEDIA='' AUTO_INSTALL_SEED='' AUTO_INSTALL_SEED_SHA=''
    local AUTO_INSTALL_KERNEL='' AUTO_INSTALL_INITRD='' AUTO_INSTALL_APPEND=''
    nonce=$(cat /proc/sys/kernel/random/uuid)
    serial="$RUN_DIR/automation-install.serial.$nonce"
    stage=$(mktemp -d -- "$RUN_DIR/.automation-media.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    profile_auto_media "$stage" "$nonce" >&2
    [[ $AUTO_INSTALL_MEDIA == "$ISO" && -s $AUTO_INSTALL_SEED && -n $AUTO_INSTALL_SEED_SHA &&
       -s $AUTO_INSTALL_KERNEL && -s $AUTO_INSTALL_INITRD && -n $AUTO_INSTALL_APPEND ]] ||
        die "The unattended profile did not provide complete installer media."
    build_checkpoint_write installing
    log "Starting unattended installation. Serial log: $serial"
    ISOAMI_SERIAL_LOG="$serial" ISOAMI_VM_TIMEOUT="$build_install_timeout" disk_install >&2
    build_serial_marker "$serial" INSTALL "$nonce"
    digest=$(build_disk_digest)
    build_checkpoint_write installed "$digest"
)

build_prepare() {
    local nonce serial digest
    nonce=$(cat /proc/sys/kernel/random/uuid)
    serial="$RUN_DIR/automation-prepare.serial.$nonce"
    build_checkpoint_write preparing "$1"
    invalidate_guest
    log "Preparing the installed guest. Serial log: $serial"
    ISOAMI_SERIAL_LOG="$serial" ISOAMI_VM_TIMEOUT="$build_prepare_timeout" \
        ISOAMI_PREPARE_CHALLENGE="$nonce" disk_boot >&2
    build_serial_marker "$serial" PREPARE "$nonce"
    digest=$(build_disk_digest)
    build_checkpoint_write prepared "$digest"
}

build_disk_digest() {
    local disk="$RUN_DIR/install.qcow2"
    [[ -s $disk && ! -L $disk ]] || die "Automation requires the run's installed disk: $disk"
    sha256_file "$disk"
}

build_verify_guest() (
    local nonce serial stage EVIDENCE_FILE
    nonce=$(cat /proc/sys/kernel/random/uuid)
    serial="$RUN_DIR/automation-verify.serial.$nonce"
    stage=$(mktemp -d -- "$RUN_DIR/.automation-evidence.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    EVIDENCE_FILE="$stage/guest.json"
    log "Verifying a fresh boot of the prepared guest. Serial log: $serial"
    ISOAMI_SERIAL_LOG="$serial" ISOAMI_VM_TIMEOUT="$build_verify_timeout" fresh_boot >&2
    [[ -f $serial && ! -L $serial ]] || die "No serial log for guest verification. See $serial."
    awk '
        { sub(/\r$/, "") }
        /^ISO_AMI_GUEST_EVIDENCE / {
            sub(/^ISO_AMI_GUEST_EVIDENCE /, "")
            print
            evidence++
        }
        END { exit (evidence != 1) }
    ' "$serial" > "$EVIDENCE_FILE" ||
        die "Expected exactly one guest evidence message. See $serial."
    verify_guest_readiness "$EVIDENCE_FILE"
    accept_guest >&2
)

build_finalize_artifact() {
    record_phase guest-verification
    local evidence_seal=''
    if [[ ! -e $MANIFEST && ! -e $AWS_STATE && ! -e $RUN_DIR/image.vmdk && ! -e $GUEST_EVIDENCE ]]; then
        build_verify_guest
    fi
    verify_guest_binding
    if [[ -e $MANIFEST ]]; then
        evidence_seal=$(jq -er '.guest_evidence_sha256 // ""' "$MANIFEST")
    fi
    if [[ -z $evidence_seal ]]; then
        [[ ! -e $AWS_STATE ]] || die "The AWS journal exists without sealed guest evidence. Inspect the run before retrying."
        verify_guest_readiness "$GUEST_EVIDENCE"
        # The export backend accepts no arguments and reads inputs from the run.
        # shellcheck disable=SC2119
        record_phase export
        disk_export >&2
        seal_guest_evidence
    fi
    jq -e --arg run "$RUN_ID" --arg profile "$PROFILE_ID" --arg path "$RUN_DIR/image.vmdk" '
        .run_id == $run and .profile_id == $profile and .vmdk_path == $path
    ' "$MANIFEST" >/dev/null || die "The sealed artifact does not belong to this automated run."
    verify_publish_gate
}

build_local_result() {
    local path="$RUN_DIR/image.vmdk" digest
    [[ -s $path && ! -L $path ]] || die "The sealed VMDK is missing or empty: $path"
    digest=$(jq -er '.sha256 | select(type == "string" and test("^[a-f0-9]{64}$"))' "$MANIFEST") ||
        die "The sealed artifact manifest has no valid SHA-256."
    verify_file_hash "$path" "$digest"
    [[ -f $path.sha256 && $(cat -- "$path.sha256") == "$digest  image.vmdk" ]] ||
        die "The sealed VMDK checksum file is missing or differs from the manifest."
    jq -n --arg run "$RUN_ID" --arg profile "$PROFILE_ID" --arg dir "$RUN_DIR" --arg path "$path" \
        --arg digest "$digest" --arg manifest "$MANIFEST" --arg evidence "$GUEST_EVIDENCE" '
        {run_id:$run,profile_id:$profile,run_dir:$dir,artifact_path:$path,artifact_sha256:$digest,
         manifest_path:$manifest,guest_evidence_path:$evidence}
    '
}

build_publish() {
    record_phase publish
    aws_publish >&2
    if [[ $WITH_SMOKE == true ]]; then
        record_phase smoke
        aws_smoke >&2
        jq -e '.smoke_status=="guest-probe-ok"' "$AWS_STATE" >/dev/null ||
            die "The requested guest smoke check is incomplete."
    fi
    published_result
}

build_run() {
    local build_state="$RUN_DIR/automation-run.json" build_config_sha256
    local build_install_timeout build_prepare_timeout build_verify_timeout
    local config_scope timeouts phase path recorded digest BUILD_REPO_NETWORK=''
    [[ $APPLY == true ]] || die "build requires --apply"
    [[ -n $AUTOMATION_SCRIPT ]] || die "Profile $PROFILE_ID does not support unattended build."
    [[ -z $SEED_ISO && -z $BOOTSTRAP_SSH_PORT ]] ||
        die "Unattended build uses profile-managed media. Clear qemu.seed_iso, qemu.seed_sha256 and qemu.bootstrap_ssh_port."
    if [[ $REPOSITORY_UPDATES == true ]]; then
        [[ -z $RPM_DIR ]] || die "Official repository builds do not take guest.rpm_dir. Clear the offline RPM setting."
        [[ -z $GUEST_SOURCE || -f $GUEST_SOURCE ]] || die "Configured guest.source_archive is unreadable."
    else
        [[ -z $ENA_SCRIPT || ( -d $RPM_DIR && -f $GUEST_SOURCE ) ]] ||
            die "Offline unattended build requires a guest RPM directory and the pinned guest source archive."
    fi
    [[ $BOOT_EVIDENCE_REQUIRED == true ]] || die "Unattended build requires the profile's fresh-boot verification suite."
    need timeout

    config_scope=$(jq -ceS --arg boot "$BOOT_MODE" '
        {boot_mode:$boot, automation:{
            install_timeout_seconds:((.automation.install_timeout_seconds // 7200) | floor),
            prepare_timeout_seconds:((.automation.prepare_timeout_seconds // 3600) | floor),
            verify_timeout_seconds:((.automation.verify_timeout_seconds // 900) | floor)}}
    ' "$CONFIG")
    timeouts=$(jq -er '.automation | [.install_timeout_seconds,.prepare_timeout_seconds,.verify_timeout_seconds] | @tsv' <<< "$config_scope")
    read -r build_install_timeout build_prepare_timeout build_verify_timeout <<< "$timeouts"
    build_config_sha256=$(sha256sum <<< "$config_scope")
    build_config_sha256=${build_config_sha256%% *}

    # The trusted profile supplies the hooks referenced by both VM phases.
    # shellcheck source=/dev/null
    source "$AUTOMATION_SCRIPT"
    declare -F profile_auto_preflight profile_auto_media >/dev/null ||
        die "The unattended profile must define preflight and installer-media hooks."
    profile_auto_preflight >&2
    if [[ $BUILD_ONLY == true ]]; then
        open_operation build-only >&2
    else
        open_operation all >&2
    fi
    if [[ $REPOSITORY_UPDATES == true ]]; then
        # disk_launch reads the selected backend through the build scope.
        # shellcheck disable=SC2034
        BUILD_REPO_NETWORK=$(disk_repository_backend)
    fi
    for path in "$build_state" "$MANIFEST" "$AWS_STATE" "$GUEST_EVIDENCE" \
        "$RUN_DIR/image.vmdk" "$RUN_DIR/image.vmdk.sha256"; do
        [[ ! -L $path ]] || die "Unsafe automation state path: $path"
        [[ ! -e $path || -f $path ]] || die "Expected a regular automation state file: $path"
    done
    phase=pending
    if [[ -f $build_state ]]; then phase=$(build_checkpoint_read); fi
    case "$phase" in
        installing|preparing)
            die "The previous $phase phase did not reach a verified checkpoint. See the serial log in $RUN_DIR and choose a new run_id." ;;
        pending)
            ensure_unsealed
            for path in "$RUN_DIR/install.qcow2" "$RUN_DIR/OVMF_VARS.fd" "$RUN_DIR/image.vmdk.sha256" \
                "$GUEST_EVIDENCE" "$FRESH_STATE"; do
                [[ ! -e $path && ! -L $path ]] ||
                    die "Automation found existing disk or export state. Choose a new run_id."
            done ;;
        installed|prepared)
            recorded=$(jq -er .disk_sha256 "$build_state")
            digest=$(build_disk_digest)
            [[ $recorded == "$digest" ]] ||
                die "Installed disk changed after the last automation checkpoint. Choose a new run_id."
            if [[ $phase == installed ]]; then ensure_unsealed; fi ;;
    esac

    if [[ $BUILD_ONLY == false ]]; then
        if [[ $EC2_PRESET == true ]]; then
            check_ec2_origin
        elif [[ $WITH_SMOKE == true || ! -f $AWS_STATE ]]; then
            AWS_DISK_BOOT="$BOOT_MODE" aws_config_read --preflight >&2
        fi
        if [[ $WITH_SMOKE == true ]]; then aws_smoke_preflight >&2; fi
        if [[ ! -f $AWS_STATE ]]; then aws_verify_bucket >&2; fi
    fi
    record_phase media
    if [[ $FETCH_ISO == true ]]; then
        # shellcheck source=lib/build-presets.sh
        source "$TOOL_ROOT/lib/build-presets.sh"
        build_fetch_iso >&2
    fi
    verify_iso_input
    if [[ $phase != prepared ]]; then
        record_phase guest-kit
        build_guest_kit >&2
        if [[ $phase == pending ]]; then
            record_phase install
            build_checkpoint_write pending
            build_install
        fi
        recorded=$(jq -er .disk_sha256 "$build_state")
        record_phase prepare
        build_prepare "$recorded"
    fi
    build_finalize_artifact
    if [[ $BUILD_ONLY == true ]]; then
        build_local_result | state_write "$RUN_DIR/result.json"
        cat "$RUN_DIR/result.json"
    else
        build_publish
    fi
}
