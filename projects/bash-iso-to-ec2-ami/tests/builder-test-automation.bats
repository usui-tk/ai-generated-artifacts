#!/usr/bin/env bats
# Purpose: Verify single-command AMI builds, proof gates, and restart behavior.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, GNU coreutils, bubblewrap and Python 3.9+ for existing tool doubles.
# Usage examples: bats tests/builder-test-automation.bats
# Known limitations: Uses local doubles for guest installs, QEMU, and AWS.
# AI generation info: OpenAI Codex, 2026-12-07.

# shellcheck source=lib/builder-lib-fixture.sh
source "$BATS_TEST_DIRNAME/lib/builder-lib-fixture.sh"

setup() {
    bats_require_minimum_version 1.14.0
    set -o pipefail
    # Bats populates these for each run.
    status=255 output='' stderr=''
    builder_setup
}

assert_automation_rejection() {
    if [[ $status -eq 124 ]]; then
        printf 'Timed out before the builder could report the failure\n' >&2
        return 1
    fi
    [[ $status -ne 0 ]]
}

automation_setup() {
    local stage=$ROOT/automated-project profile archive=$ROOT/ena-fixture.tar.gz
    builder_automation_sandbox_setup
    mkdir -- "$stage" "$ROOT/rpms"
    CLI_PATH=$stage/build-iso-to-ec2-ami.sh
    cp -a -- "$CLI" "$PROJECT/lib" "$PROJECT/profiles" "$PROJECT/guest" "$PROJECT/tools" "$PROJECT/config" "$stage/"
    profile=$stage/profiles/azure-linux-4.0/guest.json
    printf 'ENA source fixture (no compiler is invoked)\n' > "$archive"
    printf 'Offline signed RPM fixture (no RPM is installed)\n' > "$ROOT/rpms/offline-fixture.rpm"
    export MOCK_ENA_SHA
    MOCK_ENA_SHA=$(builder_digest "$archive")
    jq --arg iso "$(builder_digest "$ISO")" --arg source "$MOCK_ENA_SHA" \
        --argjson size "$(stat -c %s -- "$ISO")" '
        .media.sha256=$iso | .media.verification.size_bytes=$size | .guest.source_archive.sha256=$source
        | del(.guest.repository_updates,.guest.repository_ids,.guest.ena_provider,
              .guest.repository_package_manager,.guest.oci_inventory_stage)
    ' "$profile" > "$profile.next"
    mv -- "$profile.next" "$profile"
    # jq receives the filter from builder_config verbatim.
    # shellcheck disable=SC2016
    builder_config --arg source "$archive" --arg rpm_dir "$ROOT/rpms" '
        .profile="azure-linux/4.0" | .guest={rpm_dir:$rpm_dir,source_archive:$source} |
        .automation={install_timeout_seconds:10,prepare_timeout_seconds:10,verify_timeout_seconds:10}
    '
    # Replace the media preparation boundary in the isolated project. Keep all installer
    # arguments, disk handling, guest-kit assembly, evidence, and AWS state real.
    cat > "$stage/profiles/azure-linux-4.0/automation.sh" <<'ADAPTER'
profile_auto_preflight() { :; }

profile_auto_media() {
    local stage=$1 nonce=$2
    mkdir -p -- "$stage"
    AUTO_INSTALL_MEDIA=$ISO
    AUTO_INSTALL_SEED=$stage/install-seed.iso
    AUTO_INSTALL_KERNEL=$stage/installer-kernel
    AUTO_INSTALL_INITRD=$stage/installer-initrd
    AUTO_INSTALL_APPEND='console=ttyS0 fixture-autoinstall=1'
    printf 'mock installer kernel\n' > "$AUTO_INSTALL_KERNEL"
    printf 'mock installer initrd\n' > "$AUTO_INSTALL_INITRD"
    printf '%s\n' "$nonce" > "$AUTO_INSTALL_SEED"
    AUTO_INSTALL_SEED_SHA=$(sha256_file "$AUTO_INSTALL_SEED")
}
ADAPTER
    rm -- "$ROOT/bin/qemu-system-x86_64"
    ln -s -- "$PROJECT/tests/lib/builder-mock-automation-qemu.sh" "$ROOT/bin/qemu-system-x86_64"
}

automation_build() {
    builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" build --config "$CONFIG" --apply
}

automation_cloud_writes() {
    builder_calls aws | jq 'map(select((index("--dry-run") | not) and (.[2] | IN(
        "put-object", "create-multipart-upload", "upload-part", "complete-multipart-upload",
        "import-snapshot", "create-tags", "register-image", "modify-image-attribute", "run-instances"
    ))) | .[2])'
}

assert_no_automation_export() {
    [[ ! -e $RUN_DIR/guest-evidence.json && ! -e $RUN_DIR/image.vmdk && ! -e $RUN_DIR/image.vmdk.sha256 &&
        ! -e $RUN_DIR/artifact.json && ! -e $RUN_DIR/aws-state.json ]]
    automation_cloud_writes | jq -e '. == []'
}

# bats test_tags=regression,builder,automation
function test_build_requires_explicit_apply { #@test
    run --separate-stderr builder_cli build
    assert_automation_rejection
    [[ $stderr == *'build requires --apply'* ]]
    [[ ! -e $RUN_DIR ]]
    builder_calls aws | jq -e 'length == 0'
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
}

# bats test_tags=regression,builder,automation
function test_build_rejects_profile_without_automation { #@test
    builder_automation_sandbox_setup
    run --separate-stderr builder_sandbox_cli build --apply
    assert_automation_rejection
    [[ $stderr =~ [Aa]utomat|unattended ]]
    [[ ! -e $RUN_DIR/install.qcow2 ]]
    builder_calls aws | jq -e 'length == 0'
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
}

# bats test_tags=regression,builder,automation
function test_builder_validates_repository_profile_capabilities_with_another_id { #@test
    automation_setup
    local profiles="${CLI_PATH%/*}/profiles"
    mv -- "$profiles/azure-linux-4.0" "$profiles/independent-1"
    local profile="$profiles/independent-1/guest.json"
    jq '.id = "independent/1"
         | .guest.repository_updates = true | .guest.repository_ids = ["official"]
         | .guest.repository_package_manager = "dnf5" | .guest.oci_inventory_stage = "installer"
         | .guest.ena_provider = "dkms"' "$profile" > "$profile.new"
    mv -- "$profile.new" "$profile"
    builder_config '.profile = "independent/1" | del(.guest.rpm_dir)'
    run --separate-stderr builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" plan --config "$CONFIG"
    [[ $status -eq 0 ]] || { printf '%s\n' "$stderr" >&2; return 1; }
    jq -e '.profile_id == "independent/1" and .iso.verified' <<< "$output"
}

# bats test_tags=regression,builder,automation
function test_build_registers_private_ami_from_one_invocation { #@test
    automation_setup
    run --separate-stderr automation_build
    [[ $status -eq 0 ]]
    local -a logs=("$RUN_DIR"/build.stderr.*.log)
    [[ ${#logs[@]} -eq 1 && $(stat -c %a -- "${logs[0]}") == 600 ]]
    grep -F 'Private AMI is available:' "${logs[0]}"
    [[ $stderr == *'Private AMI is available:'* ]]
    jq -es --arg run "$RUN_DIR" 'length == 1 and (.[0] |
        .run_id == "test-run" and .run_dir == $run and .profile_id == "azure-linux/4.0" and
        .ami_id == "ami-00000000000000001" and
        .ami_available == true and .account_id == "123456789012" and .region == "ap-northeast-1" and
        .snapshot_id == "snap-00000000000000001" and .artifact_path == ($run + "/image.vmdk"))' <<< "$output"
    jq -e '.ami_available == true' "$RUN_DIR/aws-state.json"
    jq -e '.Images[0] | .State == "available" and .Public == false and .BootMode == "uefi"' "$RUN_DIR/aws-image.json"
    local disk_hash guest_hash vmdk_hash
    disk_hash=$(builder_digest "$RUN_DIR/install.qcow2")
    guest_hash=$(builder_digest "$RUN_DIR/guest-evidence.json")
    vmdk_hash=$(builder_digest "$RUN_DIR/image.vmdk")
    jq -e --arg disk "$disk_hash" '.disk_sha256 == $disk and .ena_ready and .nvme_ready and .cloud_init_ready' \
        "$RUN_DIR/guest-evidence.json"
    jq -e --arg guest "$guest_hash" --arg vmdk "$vmdk_hash" '.guest_evidence_sha256 == $guest and .sha256 == $vmdk' \
        "$RUN_DIR/artifact.json"
    builder_calls qemu-system-x86_64 | jq -e --arg iso "$ISO" '
        length == 3 and
        any(.[0][]; endswith("file=" + $iso)) and any(.[0][]; contains("install-seed.iso")) and
        (.[0] | index("-kernel") != null and index("-initrd") != null and index("-append") != null) and
        any(.[1][]; contains("guest-kit.iso")) and any(.[1][]; startswith("type=1,serial=isoami-prepare-")) and
        (.[0] | index("-no-reboot") != null) and (.[1] | index("-no-reboot") == null) and
        (.[2] | index("-no-reboot") != null) and
        (any(.[2][]; contains("media=cdrom")) | not) and
        any(.[2][]; contains("nvme,drive=guestdisk")) and any(.[2][]; contains("boot.qcow2")) and
        any(.[2][]; startswith("type=1,serial=isoami-validation-"))
    '
    builder_calls | jq -e '
        map(select(.[0] == "qemu-system-x86_64" or (.[0] == "aws" and .[2] == "get-bucket-policy-status"))) |
        .[0][0] == "aws" and .[1][0] == "qemu-system-x86_64"
    '
    automation_cloud_writes | jq -e '. == ["put-object", "import-snapshot", "create-tags", "register-image"]'
    local calls_before
    calls_before=$(builder_calls aws | jq 'length')
    run --separate-stderr builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" status --config "$CONFIG"
    [[ $status -eq 0 && $(builder_calls aws | jq 'length') == "$calls_before" ]]
    jq -e '.aws_resources |
        .basis == "local-journal" and .account_id == "123456789012" and .region == "ap-northeast-1"
        and .ami_id == "ami-00000000000000001" and .ami_name == "iso-to-ec2-ami-azure-linux-4.0-test-run"
        and .snapshot_id == "snap-00000000000000001" and .object.verified and .smoke_instance_ids == []
    ' <<< "$output"
}

# bats test_tags=regression,builder,automation
function test_build_resume_does_not_reinstall_or_register_again { #@test
    automation_setup
    run --separate-stderr automation_build
    [[ $status -eq 0 ]]
    local first_ami installed_hash
    first_ami=$(jq -er .ami_id <<< "$output")
    installed_hash=$(builder_digest "$RUN_DIR/install.qcow2")
    run --separate-stderr automation_build
    [[ $status -eq 0 ]]
    jq -es --arg ami "$first_ami" 'length == 1 and .[0].ami_id == $ami' <<< "$output"
    [[ $(builder_digest "$RUN_DIR/install.qcow2") == "$installed_hash" ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    automation_cloud_writes | jq -e '. == ["put-object", "import-snapshot", "create-tags", "register-image"]'
}

# bats test_tags=regression,builder,automation
function test_build_rejects_missing_guest_proof { #@test
    automation_setup
    MOCK_AUTOMATION_SCENARIO=missing-evidence run --separate-stderr automation_build
    assert_automation_rejection
    [[ $stderr =~ [Ee]vidence ]]
    assert_no_automation_export
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    local first_challenge
    first_challenge=$(jq -er .challenge "$RUN_DIR/fresh-boot.json")
    run --separate-stderr automation_build
    [[ $status -eq 0 ]]
    jq -e --arg old "$first_challenge" '.challenge != $old' "$RUN_DIR/guest-evidence.json"
    builder_calls qemu-system-x86_64 | jq -e 'length == 4 and any(.[3][]; startswith("type=1,serial=isoami-validation-"))'
    automation_cloud_writes | jq -e '. == ["put-object", "import-snapshot", "create-tags", "register-image"]'
}

# bats test_tags=regression,builder,automation
function test_build_rejects_duplicate_guest_proof { #@test
    automation_setup
    MOCK_AUTOMATION_SCENARIO=duplicate-evidence run --separate-stderr automation_build
    assert_automation_rejection
    [[ $stderr =~ [Ee]vidence ]]
    assert_no_automation_export
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
}

# bats test_tags=regression,builder,automation
function test_build_refuses_to_overwrite_a_preexisting_disk { #@test
    automation_setup
    mkdir -- "$RUN_DIR"
    printf 'manual install bytes\n' > "$RUN_DIR/install.qcow2"
    local disk_hash
    disk_hash=$(builder_digest "$RUN_DIR/install.qcow2")
    run --separate-stderr automation_build
    assert_automation_rejection
    [[ $stderr =~ [Dd]isk|install.qcow2 ]]
    [[ $(builder_digest "$RUN_DIR/install.qcow2") == "$disk_hash" ]]
    assert_no_automation_export
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
}

# bats test_tags=regression,builder,automation
function test_build_stops_on_failed_installer { #@test
    automation_setup
    MOCK_AUTOMATION_SCENARIO=failed-install run --separate-stderr automation_build
    assert_automation_rejection
    [[ $stderr == *'Guest install did not complete'* ]]
    local -a logs=("$RUN_DIR"/build.stderr.*.log)
    [[ ${#logs[@]} -eq 1 ]]
    grep -F 'Guest install did not complete' "${logs[0]}"
    jq -e '.phase == "installing"' "$RUN_DIR/automation-run.json"
    jq -e '.success==false and .phase=="install" and .exit_code!=0' "$RUN_DIR/result.json"
    assert_no_automation_export
    builder_calls qemu-system-x86_64 | jq -e 'length == 1'
    local disk_hash
    disk_hash=$(builder_digest "$RUN_DIR/install.qcow2")
    run --separate-stderr automation_build
    assert_automation_rejection
    logs=("$RUN_DIR"/build.stderr.*.log)
    [[ ${#logs[@]} -eq 2 ]]
    [[ $(builder_digest "$RUN_DIR/install.qcow2") == "$disk_hash" ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 1'
    assert_no_automation_export
}

# bats test_tags=regression,builder,automation
function test_build_rejects_unspecified_ssm_before_install_or_cloud_writes { #@test
    automation_setup
    run --separate-stderr builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" build --config "$CONFIG" --smoke --apply
    assert_automation_rejection
    [[ $stderr == *instance_profile_arn* ]]
    assert_no_automation_export
    builder_calls qemu-system-x86_64 | jq -e 'length==0'
    jq -e '.success==false and .phase=="preflight"' "$RUN_DIR/result.json"
}

# bats test_tags=regression,builder,automation
function test_build_only_fetches_pinned_media_without_aws_and_preserves_its_receipt { #@test
    automation_setup
    # A synthetic receipt replaces HTTPS. The CLI still checks the bytes against the profile.
    cat > "${CLI_PATH%/*}/tools/fetch-iso.sh" <<'FETCH'
#!/usr/bin/env bash
set -eu
[[ $1 == --profile && $2 == azure-linux/4.0 && $3 == --output && -f $4 ]]
digest=$(sha256sum < "$4")
jq -nc --arg p "$4" --arg sha "${digest%% *}" \
    '{schema_version:1,status:"existing-verified",path:$p,sha256:$sha,profile_id:"azure-linux/4.0"}'
FETCH
    run --separate-stderr builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" build --config "$CONFIG" \
        --build-only --fetch-iso --apply
    [[ $status == 0 ]] || { printf '%s\n' "$stderr"; return 1; }
    jq -se 'length==1 and .[0].profile_id=="azure-linux/4.0" and .[0].ami_id==null' <<< "$output"
    jq -e '.status=="existing-verified"' "$RUN_DIR/media-evidence.json"
    builder_calls aws | jq -e 'length==0'
}

# bats test_tags=regression,builder,automation
function test_build_retries_aws_import_without_reinstalling { #@test
    automation_setup
    MOCK_SCENARIO=import-submit-fails run --separate-stderr automation_build
    assert_automation_rejection
    [[ $stderr == *'ImportSnapshot submission failed'* ]]
    [[ -s $RUN_DIR/image.vmdk && -s $RUN_DIR/guest-evidence.json ]]
    automation_cloud_writes | jq -e '. == ["put-object", "import-snapshot"]'
    run --separate-stderr automation_build
    [[ $status -eq 0 ]]
    jq -es 'length == 1 and .[0].ami_id == "ami-00000000000000001"' <<< "$output"
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    automation_cloud_writes | jq -e '. == ["put-object", "import-snapshot", "import-snapshot", "create-tags", "register-image"]'
}

# bats test_tags=regression,builder,automation
function test_build_retries_failed_export_without_rebooting { #@test
    automation_setup
    MOCK_SCENARIO=convert-fails run --separate-stderr automation_build
    assert_automation_rejection
    [[ $stderr == *'Conversion to streamOptimized VMDK failed'* ]]
    [[ -s $RUN_DIR/guest-evidence.json && ! -e $RUN_DIR/image.vmdk && ! -e $RUN_DIR/image.vmdk.sha256 &&
        ! -e $RUN_DIR/artifact.json && ! -e $RUN_DIR/aws-state.json ]]
    automation_cloud_writes | jq -e '. == []'
    local proof_hash
    proof_hash=$(builder_digest "$RUN_DIR/guest-evidence.json")
    run --separate-stderr automation_build
    [[ $status -eq 0 ]]
    jq -e --arg proof "$proof_hash" '.guest_evidence_sha256 == $proof' "$RUN_DIR/artifact.json"
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    automation_cloud_writes | jq -e '. == ["put-object", "import-snapshot", "create-tags", "register-image"]'
}

# bats test_tags=regression,builder,automation
function test_build_retries_guest_readiness_without_exporting_unready_disk { #@test
    automation_setup
    MOCK_AUTOMATION_SCENARIO=guest-not-ready run --separate-stderr automation_build
    assert_automation_rejection
    [[ $stderr =~ [Ee]vidence|[Rr]eadiness|[Nn][Vv][Mm][Ee]|[Cc]loud-init ]]
    assert_no_automation_export
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    run --separate-stderr automation_build
    [[ $status -eq 0 ]]
    jq -e '.nvme_ready and .cloud_init_ready' "$RUN_DIR/guest-evidence.json"
    builder_calls qemu-system-x86_64 | jq -e 'length == 4 and any(.[3][]; startswith("type=1,serial=isoami-validation-"))'
    automation_cloud_writes | jq -e '. == ["put-object", "import-snapshot", "create-tags", "register-image"]'
}
