#!/usr/bin/env bats
# Purpose: Verify VM lifecycle, disk export, and AMI publishing with test doubles.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, Python 3, and GNU coreutils.
# Usage examples: bats --filter test_export_verified_stream_optimized_vmdk tests/builder-test-lifecycle.bats
# Known limitations: The lifecycle tests need bubblewrap. AWS and QEMU are simulated.
# AI generation info: OpenAI Codex, 2026-12-07.

# shellcheck source=lib/builder-lib-fixture.sh
source "$BATS_TEST_DIRNAME/lib/builder-lib-fixture.sh"

setup() {
    bats_require_minimum_version 1.14.0
    set -o pipefail
    # Bats populates these snapshot variables after run.
    status=255 output='' stderr=''
    builder_setup
}

# bats test_tags=regression,builder,lifecycle
function test_run_cannot_switch_build_host_profiles { #@test
    builder_sandbox_setup
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 0 ]]
    cp -- "$RUN_DIR/run.json" "$ROOT/original-state.json"
    jq -e '.host_profile_id == "amazon-linux/2023"' "$ROOT/original-state.json"
    builder_config '.host_profile = "amazon-linux/2027"'
    printf 'ID=amzn\nVERSION_ID="2027.0.20261204"\n' > "$OS_RELEASE"
    run --separate-stderr builder_sandbox_cli boot
    assert_builder_rejection
    [[ $stderr == *'Run inputs or profile changed'* ]]
    cmp -- "$RUN_DIR/run.json" "$ROOT/original-state.json"
    builder_calls qemu-system-x86_64 | jq -e 'length == 1'
}

# bats test_tags=regression,builder,lifecycle
function test_publish_rejects_changed_accepted_guest_evidence { #@test
    builder_sandbox_setup
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli boot --fresh --nvme
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli challenge
    [[ $status -eq 0 ]]
    builder_accepted_evidence "$output" > "$ROOT/guest.json"
    run --separate-stderr builder_sandbox_cli accept-guest --evidence "$ROOT/guest.json"
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli export
    [[ $status -eq 0 ]]
    printf '\n' >> "$RUN_DIR/guest-evidence.json"
    run --separate-stderr builder_sandbox_cli publish --apply
    assert_builder_rejection
    [[ $stderr == *'SHA-256 mismatch'* ]]
    builder_calls aws | jq -e 'length == 0'
}

# bats test_tags=regression,builder,lifecycle
function test_complete_simulated_uefi_workflow_and_proof_gates { #@test
    builder_sandbox_setup
    # The jq variables are intentionally literal shell arguments.
    # shellcheck disable=SC2016
    builder_config --arg work "${WORK_ROOT##*/}" --arg iso "${ISO##*/}" \
        --arg code "${OVMF_CODE##*/}" --arg vars "${OVMF_VARS##*/}" \
        '.work_root = $work | .iso.path = $iso | .qemu.ovmf_code = $code | .qemu.ovmf_vars = $vars'
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -eq 0 ]]
    jq -e '.firmware == "uefi"' <<< "$output"
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli boot
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli boot --fresh --nvme
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli challenge
    [[ $status -eq 0 ]]
    builder_accepted_evidence "$output" > "$ROOT/expected-guest.json"
    local bad_evidence
    for bad_evidence in '.boot_mode = "legacy-bios"' '.challenge = "unrelated"' \
        '.esp_fallback = false' '.architecture = "aarch64"'; do
        jq "$bad_evidence" "$ROOT/expected-guest.json" > "$ROOT/guest.json"
        run --separate-stderr builder_sandbox_cli accept-guest --evidence "$ROOT/guest.json"
        assert_builder_rejection
    done
    cp -- "$ROOT/expected-guest.json" "$ROOT/guest.json"
    run --separate-stderr builder_sandbox_cli accept-guest --evidence "$ROOT/guest.json"
    [[ $status -eq 0 ]]
    cp -- "$RUN_DIR/install.qcow2" "$ROOT/original-disk.qcow2"
    printf 'tampered stopped disk\n' > "$RUN_DIR/install.qcow2"
    run --separate-stderr builder_sandbox_cli export
    assert_builder_rejection
    cp -- "$ROOT/original-disk.qcow2" "$RUN_DIR/install.qcow2"
    run --separate-stderr builder_sandbox_cli export
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli publish --apply
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli smoke --apply
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli status
    [[ $status -eq 0 ]]
    jq -e '
        .artifact.boot_mode == "uefi" and
        .guest_evidence.selinux_mode == "Permissive" and
        .guest_evidence.selinux_autorelabel_pending == false and
        .aws.ami_available == true and
        .aws.smoke_status == "control-plane-ok-guest-unverified"
    ' <<< "$output"
    builder_calls qemu-system-x86_64 | jq -e '
        length == 3 and
        any(.[0][]; contains("media=cdrom")) and
        (any(.[1][]; contains("media=cdrom")) | not) and
        any(.[2][]; contains("nvme,drive=guestdisk"))
    '
    run --separate-stderr builder_sandbox_cli boot
    assert_builder_rejection
}

# bats test_tags=regression,builder,lifecycle
function test_explicit_bios_simulated_workflow_keeps_uefi_assets_out { #@test
    builder_sandbox_setup
    local profile
    profile=$(builder_profile_override legacy-bios bios kvm 'Fixture lacks UEFI')
    builder_stage_profile "$profile"
    builder_config '.qemu = {}'
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli boot --fresh --nvme
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli challenge
    [[ $status -eq 0 ]]
    builder_accepted_evidence "$output" > "$ROOT/expected-guest.json"
    cp -- "$ROOT/expected-guest.json" "$ROOT/guest.json"
    run --separate-stderr builder_sandbox_cli accept-guest --evidence "$ROOT/guest.json"
    assert_builder_rejection
    jq '.boot_mode = "legacy-bios" | .esp_fallback = false' \
        "$ROOT/expected-guest.json" > "$ROOT/guest.json"
    run --separate-stderr builder_sandbox_cli accept-guest --evidence "$ROOT/guest.json"
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli export
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli publish --apply
    [[ $status -eq 0 ]]
    jq -e '.boot_mode == "legacy-bios"' "$RUN_DIR/artifact.json"
    [[ ! -e $RUN_DIR/OVMF_VARS.fd ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 2 and (any(.[][]; contains("pflash")) | not)'
    assert_legacy_bios_registration
}

assert_legacy_bios_registration() {
    builder_calls aws | jq -e '
        map(select(.[2] == "register-image"))[0] as $call |
        ($call | index("--boot-mode")) as $flag |
        $flag != null and $call[$flag + 1] == "legacy-bios"
    '
}

# bats test_tags=regression,builder,disk
function test_export_verified_stream_optimized_vmdk { #@test
    builder_write_install_disk
    run --separate-stderr builder_backend disk.sh disk_export
    [[ $status -eq 0 ]]
    local artifact=$RUN_DIR/image.vmdk hash
    hash=$(builder_digest "$artifact")
    jq --arg path "$artifact" --arg digest "$hash" -e '
        .vmdk_path == $path and .sha256 == $digest and
        .virtual_size_bytes == 17179869184 and .boot_mode == "uefi" and .ena_ready == true
    ' "$RUN_DIR/artifact.json"
    builder_calls qemu-img | jq -e '
        map(select(.[1] == "compare"))[0] | index("qcow2") != null and index("vmdk") != null
    '
}

# bats test_tags=regression,builder,disk
function test_existing_export_remains_same_on_retry { #@test
    builder_write_install_disk
    run --separate-stderr builder_backend disk.sh disk_export
    [[ $status -eq 0 ]]
    run --separate-stderr builder_backend disk.sh disk_export
    [[ $status -eq 0 ]]
    builder_calls qemu-img | jq -e '
        map(.[1]) | (map(select(. == "convert")) | length == 1) and (map(select(. == "compare")) | length == 2)
    '
}

# bats test_tags=regression,builder,disk
function test_existing_tampered_export_is_rejected { #@test
    builder_write_install_disk
    run --separate-stderr builder_backend disk.sh disk_export
    [[ $status -eq 0 ]]
    cp -- "$RUN_DIR/artifact.json" "$ROOT/original-manifest.json"
    printf 'tampered image' > "$RUN_DIR/image.vmdk"
    run --separate-stderr builder_backend disk.sh disk_export
    assert_builder_rejection
    cmp -- "$RUN_DIR/artifact.json" "$ROOT/original-manifest.json"
}

# bats test_tags=regression,builder,disk
function test_legacy_bios_target_is_rejected_for_uefi_profile { #@test
    builder_write_install_disk
    local profile
    profile=$(builder_profile_override legacy-bios uefi kvm)
    BUILDER_PROFILE=$profile run --separate-stderr builder_backend disk.sh disk_export
    assert_builder_rejection
    [[ ! -e $RUN_DIR/image.vmdk ]]
}

# bats test_tags=regression,builder,disk
function test_bios_target_requires_justification_in_backend { #@test
    builder_write_install_disk
    local profile
    profile=$(builder_profile_override legacy-bios bios kvm)
    BUILDER_PROFILE=$profile run --separate-stderr builder_backend disk.sh disk_export
    assert_builder_rejection
    [[ ! -e $RUN_DIR/image.vmdk ]]
}

# bats test_tags=regression,builder,disk
function test_explicit_bios_target_carries_boot_mode_in_manifest { #@test
    builder_write_install_disk
    local profile
    profile=$(builder_profile_override legacy-bios bios kvm 'Fixture lacks UEFI')
    BUILDER_PROFILE=$profile run --separate-stderr builder_backend disk.sh disk_export
    [[ $status -eq 0 ]]
    jq -e '.boot_mode == "legacy-bios"' "$RUN_DIR/artifact.json"
}

# bats test_tags=regression,builder,disk
function test_tcg_requires_explicit_authorization { #@test
    mkdir -- "$RUN_DIR"
    local profile
    profile=$(builder_profile_override uefi uefi tcg)
    BUILDER_PROFILE=$profile run --separate-stderr builder_backend disk.sh disk_install
    assert_builder_rejection
    [[ ! -e $RUN_DIR/install.qcow2 ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
}

# bats test_tags=regression,builder,disk
function test_install_and_fresh_boot_have_distinct_devices { #@test
    mkdir -- "$RUN_DIR"
    local profile
    profile=$(builder_profile_override uefi uefi tcg)
    builder_config '.qemu.allow_tcg = true'
    BUILDER_PROFILE=$profile MOCK_SCENARIO=mock-tcg run --separate-stderr builder_backend disk.sh disk_install
    [[ $status -eq 0 ]]
    BUILDER_PROFILE=$profile MOCK_SCENARIO=mock-tcg run --separate-stderr \
        builder_backend disk.sh disk_boot --fresh --nvme
    [[ $status -eq 0 ]]
    builder_calls qemu-system-x86_64 | jq --arg media "media=cdrom,readonly=on,file=$ISO" -e '
        length == 2 and
        (.[0] as $install | ($install | index("-nic")) as $nic | $nic != null and $install[$nic + 1] == "none") and
        any(.[0][]; contains($media)) and
        (any(.[1][]; contains("media=cdrom")) | not) and
        any(.[1][]; contains("nvme,drive=guestdisk")) and
        any(.[1][]; contains("boot.qcow2"))
    '
    local -a fresh=()
    shopt -s nullglob
    fresh=("$RUN_DIR"/.fresh-boot.*)
    [[ ${#fresh[@]} -eq 0 ]]
}

assert_builder_rejection() {
    # Legacy subprocess timeout raised instead of returning an expected rejection.
    if [[ $status -eq 124 ]]; then
        printf 'Timed out before the builder could reject the input\n' >&2
        return 1
    fi
    [[ $status -ne 0 ]]
}

assert_export_rejected() {
    local fixture=$1
    builder_write_install_disk
    MOCK_SCENARIO=$fixture run --separate-stderr builder_backend disk.sh disk_export
    assert_builder_rejection
    [[ ! -e $RUN_DIR/image.vmdk ]]
    [[ ! -e $RUN_DIR/artifact.json ]]
}

# bats test_tags=regression,builder,disk
function test_export_rejects_backing_file { #@test
    assert_export_rejected backing-file
}

# bats test_tags=regression,builder,disk
function test_export_rejects_corrupt_input { #@test
    assert_export_rejected corrupt-qcow
}

# bats test_tags=regression,builder,disk
function test_export_rejects_conversion_failure { #@test
    assert_export_rejected convert-fails
}

# bats test_tags=regression,builder,disk
function test_export_rejects_wrong_vmdk_subformat { #@test
    assert_export_rejected bad-subformat
}

# bats test_tags=regression,builder,disk
function test_export_rejects_wrong_vmdk_size { #@test
    assert_export_rejected wrong-size
}

# bats test_tags=regression,builder,disk
function test_export_rejects_different_logical_blocks { #@test
    assert_export_rejected compare-fails
}

# bats test_tags=regression,builder,publisher
function test_publish_rejects_bios_artifact_for_uefi_profile { #@test
    builder_write_manifest true legacy-bios
    run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    builder_calls aws | jq -e 'length == 0'
}

# bats test_tags=regression,builder,publisher
function test_publish_rejects_bios_profile_without_justification { #@test
    builder_write_manifest true legacy-bios
    local profile
    profile=$(builder_profile_override legacy-bios bios kvm)
    BUILDER_PROFILE=$profile run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    builder_calls aws | jq -e 'length == 0'
}

# bats test_tags=regression,builder,publisher
function test_publish_private_ami_with_explicit_bios_profile { #@test
    builder_write_manifest true legacy-bios
    local profile
    profile=$(builder_profile_override legacy-bios bios kvm 'Fixture lacks UEFI')
    BUILDER_PROFILE=$profile run --separate-stderr builder_backend aws.sh aws_publish
    [[ $status -eq 0 ]]
    assert_legacy_bios_registration
}

assert_no_publish_mutation() {
    builder_calls aws | jq -e 'any(.[]; .[2] == "put-object" or .[2] == "import-snapshot" or .[2] == "register-image") | not'
}

# bats test_tags=regression,builder,publisher
function test_publish_rejects_modified_artifact { #@test
    local artifact
    artifact=$(builder_write_manifest)
    printf 'modified after export\n' > "$artifact"
    run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    assert_no_publish_mutation
}

# bats test_tags=regression,builder,publisher
function test_publish_rejects_wrong_account { #@test
    builder_write_manifest
    MOCK_SCENARIO=wrong-account run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    assert_no_publish_mutation
}

# bats test_tags=regression,builder,publisher
function test_publish_rejects_missing_ena_readiness { #@test
    builder_write_manifest false
    run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    assert_no_publish_mutation
}

# bats test_tags=regression,builder,publisher
function test_publish_success_and_repeat_without_duplicates { #@test
    builder_write_manifest
    run --separate-stderr builder_backend aws.sh aws_publish
    [[ $status -eq 0 ]]
    run --separate-stderr builder_backend aws.sh aws_publish
    [[ $status -eq 0 ]]
    builder_calls aws | jq -e '
        map(select(index("--dry-run") == null) | .[2]) as $calls |
        all(("put-object", "import-snapshot", "create-tags", "register-image");
            . as $op | [$calls[] | select(. == $op)] | length == 1)
    '
    jq -e --slurpfile state "$RUN_DIR/aws-state.json" '
        .Snapshots[0].Tags | any(.[]; .Key == "Name" and .Value == ($state[0].ami_name + "-root"))
    ' "$RUN_DIR/aws-snapshot.json"
}

# bats test_tags=regression,builder,publisher
function test_snapshot_tag_permission_and_ancestry_before_registration { #@test
    builder_write_manifest
    MOCK_SCENARIO=snapshot-tag-denied run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    [[ $stderr == *"Cannot tag the verified imported snapshot"* ]]
    jq -e '(.snapshot_id | startswith("snap-")) and .ami_id == null' "$RUN_DIR/aws-state.json"
    MOCK_SCENARIO=different-import-snapshot run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    [[ $stderr == *"not the result of this run's import task"* ]]
    MOCK_SCENARIO=conflicting-snapshot-tag run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    [[ $stderr == *"conflicting run tags"* ]]
    builder_calls aws | jq -e '
        map(.[2]) | ([.[] | select(. == "create-tags")] | length == 1) and index("register-image") == null
    '
    run --separate-stderr builder_backend aws.sh aws_publish
    [[ $status -eq 0 ]]
    jq -e '.ami_available' "$RUN_DIR/aws-state.json"
}

# bats test_tags=regression,builder,publisher
function test_register_requires_dry_run_permission { #@test
    builder_write_manifest
    MOCK_SCENARIO=register-permission-denied run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    builder_calls aws | jq -e 'map(select(.[2] == "register-image")) | length == 1 and (.[0] | index("--dry-run")) != null'
}

# bats test_tags=regression,builder,publisher
function test_publish_blocks_import_when_s3_checksum_does_not_match { #@test
    builder_write_manifest
    MOCK_SCENARIO=bad-s3-hash run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    builder_calls aws | jq -e 'map(.[2]) | index("put-object") != null and index("import-snapshot") == null'
}

assert_bucket_rejected() {
    local fixture=$1
    builder_write_manifest
    MOCK_SCENARIO=$fixture run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    builder_calls aws | jq -e '
        map(.[2]) | index("get-public-access-block") != null and
        index("put-object") == null and index("import-snapshot") == null
    '
}

# bats test_tags=regression,builder,publisher
function test_publish_rejects_insufficient_bucket_public_access_block { #@test
    assert_bucket_rejected public-access-block-incomplete
}

# bats test_tags=regression,builder,publisher
function test_publish_rejects_public_bucket_policy { #@test
    assert_bucket_rejected public-bucket-policy
}

# bats test_tags=regression,builder,publisher
function test_publish_rejects_policy_status_access_denied { #@test
    assert_bucket_rejected bucket-policy-access-denied
}

# bats test_tags=regression,builder,publisher
function test_publish_accepts_bucket_with_no_policy_and_public_access_block { #@test
    builder_write_manifest
    MOCK_SCENARIO=no-bucket-policy run --separate-stderr builder_backend aws.sh aws_publish
    [[ $status -eq 0 ]]
    builder_calls aws | jq -e 'map(.[2]) | index("get-bucket-policy-status") != null'
}

# bats test_tags=regression,builder,publisher
function test_publish_rejects_ami_that_is_not_private { #@test
    builder_write_manifest
    MOCK_SCENARIO=public-ami run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    jq -e '.ami_available == false' "$RUN_DIR/aws-state.json"
}

# bats test_tags=regression,builder,publisher
function test_smoke_is_idempotent_and_stops_at_control_plane_evidence { #@test
    builder_write_manifest
    run --separate-stderr builder_backend aws.sh aws_publish
    [[ $status -eq 0 ]]
    run --separate-stderr builder_backend aws.sh aws_smoke
    [[ $status -eq 0 ]]
    run --separate-stderr builder_backend aws.sh aws_smoke
    [[ $status -eq 0 ]]
    builder_calls aws | jq -e '
        map(select(.[2] == "run-instances")) |
        length == 1 and (.[0] | index("HttpEndpoint=enabled,HttpTokens=required,HttpPutResponseHopLimit=1")) != null and
        (.[0] as $call | ($call | index("--network-interfaces")) as $flag |
            $flag != null and ($call[$flag + 1] | fromjson | .[0].AssociatePublicIpAddress == false))
    '
    jq -e '.smoke_status == "control-plane-ok-guest-unverified"' "$RUN_DIR/aws-state.json"
}

# bats test_tags=regression,builder,publisher
function test_publish_reports_snapshot_service_failure { #@test
    builder_write_manifest
    MOCK_SCENARIO=import-fails run --separate-stderr builder_backend aws.sh aws_publish
    assert_builder_rejection
    builder_calls aws | jq -e 'map(.[2]) | index("import-snapshot") != null and index("register-image") == null'
}
