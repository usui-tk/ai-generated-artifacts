#!/usr/bin/env bats
# Purpose: Verify builder commands, host planning and checks, and guest preparation contracts.
# Prerequisites: Bats-core 1.14.0, Bash 4.4+, jq, Python 3 for product/mock commands, and bubblewrap for host tests.
# Usage examples: bats tests/builder-test-host-guest.bats
# Known limitations: Host tests use an isolated fake host and fake /dev/kvm.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    set -o pipefail
    status=255 output='' stderr=''
    # shellcheck source=lib/builder-lib-fixture.sh
    source "$BATS_TEST_DIRNAME/lib/builder-lib-fixture.sh"
    builder_setup
}

function test_help { #@test
    run --separate-stderr builder_execute bash "$CLI" --help
    [[ $status -eq 0 && $output == *presets* && $output != *al2023-ol10* && $output != *ol10-azure4* ]]
}

function test_unknown_command { #@test
    run --separate-stderr builder_cli this-command-does-not-exist
    [[ $status -ne 0 && $status -ne 124 ]]
    [[ $(builder_calls aws) == '[]' ]]
}

function test_missing_config { #@test
    run --separate-stderr builder_execute bash "$CLI" plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_unprivileged_range_for_bootstrap_ssh_port { #@test
    local port
    for port in 22 65536 '"2222"' 2222.5; do
        # jq expands its own argument.
        # shellcheck disable=SC2016
        builder_config --argjson port "$port" '.qemu.bootstrap_ssh_port=$port'
        run --separate-stderr builder_cli plan
        [[ $status -ne 0 && $status -ne 124 ]]
    done
}

function test_malformed_config { #@test
    printf '{' > "$CONFIG"
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_generic_plan { #@test
    run --separate-stderr builder_cli plan
    [[ $status -eq 0 ]]
    jq -e 'has("build_host")' <<< "$output"
    [[ $(builder_calls aws) == '[]' ]]
    [[ ! -e $RUN_DIR/install.qcow2 && ! -e $RUN_DIR/image.vmdk && ! -e $RUN_DIR/artifact.json ]]
}

function test_unknown_profile { #@test
    builder_config '.profile="missing/1"'
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_host_profile_listing { #@test
    local profile
    run --separate-stderr builder_execute bash "$CLI" host-profiles
    [[ $status -eq 0 ]]
    for profile in "${HOST_PROFILE_IDS[@]}"; do
        [[ $output == *"$profile"* ]]
    done
}

function test_unknown_host_profile { #@test
    builder_config '.host_profile="debian/13"'
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_host_profile_cannot_escape_root { #@test
    run --separate-stderr builder_execute bash "$CLI" host-plan --host-profile ../amazon-linux/2023
    [[ $status -ne 0 && $status -ne 124 && ! -e $RUN_DIR ]]
}

function test_unselected_host_allows_planning_only { #@test
    builder_config 'del(.host_profile)'
    run --separate-stderr builder_cli plan
    [[ $status -eq 0 ]]
    jq -e '.build_host.ready == false' <<< "$output"
    run --separate-stderr builder_cli install
    [[ $status -ne 0 && $status -ne 124 && ! -e $RUN_DIR ]]
    [[ $(builder_calls qemu-system-x86_64) == '[]' ]]
}

function test_host_plans_are_read_only_and_distro_specific { #@test
    local profile state
    for profile in "${HOST_PROFILE_IDS[@]}"; do
        state=candidate
        [[ $profile != */2027 ]] || state=preview
        run --separate-stderr builder_execute bash "$CLI" host-plan --host-profile "$profile"
        [[ $status -eq 0 ]]
        jq -e --arg profile "$profile" --arg state "$state" --arg mock_qemu "$ROOT/bin/qemu-system-x86_64" '
            .profile as $host | .provision as $provision | $provision.rpm_install_argv as $install |
            $provision.aws_cli as $aws |
            $host.id == $profile and $host.status == $state and $host.paths.qemu_system == [$mock_qemu] and
            $install[:4] == ["sudo", $host.package_manager, "install", "--"] and
            (if $aws.strategy == "native-awscli2" then
                ([$install[] | select(. == $aws.package)] | length) == 1
             else
                $aws.strategy == "aws-official-zip" and ($aws.url | startswith("https://awscli.amazonaws.com/")) and
                $aws.signature_url == ($aws.url + ".sig") and ($aws.pgp_fingerprint | test("^[A-F0-9]{40}$"))
             end) and
            (if $aws | has("alternate") then
                $aws.alternate.strategy == "aws-official-zip" and ($aws.alternate.pgp_fingerprint | test("^[A-F0-9]{40}$"))
             else true end)' <<< "$output"
    done
    [[ $(builder_calls dnf) == '[]' && $(builder_calls dnf5) == '[]' && $(builder_calls aws) == '[]' ]]
    [[ ! -e $RUN_DIR ]]
}

function test_profile_cannot_escape_root { #@test
    builder_config '.profile="../generic/1"'
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_run_id_cannot_escape_root { #@test
    builder_config '.run_id="../escape"'
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 && ! -e $ROOT/escape ]]
}

function test_bad_iso_hash { #@test
    builder_config '.iso.sha256="not-a-sha256"'
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_iso_bytes_are_verified_against_config { #@test
    builder_config '.iso.sha256=("0" * 64)'
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_uefi_profile_rejects_bios_config_override { #@test
    builder_config '.qemu.firmware="bios"'
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_bios_profile_requires_justification { #@test
    local profile
    profile=$(builder_profile_override legacy-bios bios)
    builder_stage_profile "$profile"
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_bios_profile_rejects_blank_justification { #@test
    local profile
    profile=$(builder_profile_override legacy-bios bios kvm '  ')
    builder_stage_profile "$profile"
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_bios_profile_requires_agreeing_target_firmware { #@test
    local profile
    profile=$(builder_profile_override uefi bios kvm 'Firmware fixture')
    builder_stage_profile "$profile"
    run --separate-stderr builder_cli plan
    [[ $status -ne 0 && $status -ne 124 ]]
}

function test_valid_explicit_bios_profile_works_without_ovmf { #@test
    local profile
    profile=$(builder_profile_override legacy-bios bios kvm 'Fixture lacks UEFI')
    builder_stage_profile "$profile"
    builder_config '.qemu={}'
    run --separate-stderr builder_cli plan
    [[ $status -eq 0 ]]
    jq -e '.firmware == "bios"' <<< "$output"
    [[ $(builder_calls aws) == '[]' ]]
}

function test_export_requires_fresh_evidence { #@test
    builder_write_install_disk
    run --separate-stderr builder_cli export
    [[ $status -ne 0 && $status -ne 124 && $(builder_calls qemu-img) == '[]' ]]
}

function test_publish_requires_apply { #@test
    run --separate-stderr builder_cli publish
    [[ $status -ne 0 && $status -ne 124 && $(builder_calls aws) == '[]' ]]
}

function test_smoke_requires_apply { #@test
    run --separate-stderr builder_cli smoke
    [[ $status -ne 0 && $status -ne 124 && $(builder_calls aws) == '[]' ]]
}

function test_matching_enforcing_host_passes_check { #@test
    builder_sandbox_setup
    run --separate-stderr builder_check_host
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -eq 0 ]]
    jq -e '.build_host | .ready and .selinux.mode == "Enforcing" and .os.matches_profile' <<< "$output"
}

function test_recognizes_rhel_family_and_explicit_preview { #@test
    builder_sandbox_setup
    local profile id version
    while read -r profile id version; do
        printf 'ID=%s\nVERSION_ID="%s"\n' "$id" "$version" > "$OS_RELEASE"
        run --separate-stderr builder_check_host "$profile"
        [[ $status -eq 0 ]]
    done <<'PROFILES'
rhel/10 rhel 10.1
rocky/10 rocky 10.1
almalinux/10 almalinux 10.1
oracle-linux/10 ol 10.1
amazon-linux/2027 amzn 2027.0.20261204
PROFILES
    [[ $(builder_calls aws) == '[]' && ! -e $RUN_DIR ]]
}

function test_wrong_host_id_is_rejected_before_writing { #@test
    builder_sandbox_setup
    printf 'ID=debian\nVERSION_ID="13"\n' > "$OS_RELEASE"
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -eq 0 ]]
    jq -e '.build_host | .ready == false and .os.matches_profile == false' <<< "$output"
    run --separate-stderr builder_sandbox_cli install
    [[ $status -ne 0 && $status -ne 124 && ! -e $RUN_DIR && $(builder_calls qemu-system-x86_64) == '[]' ]]
}

function test_permissive_selinux_blocks_build_steps { #@test
    builder_sandbox_setup
    export MOCK_SELINUX_MODE=Permissive
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -eq 0 ]]
    jq -e '.build_host.selinux.mode == "Permissive"' <<< "$output"
    local command
    local -a flags
    for command in guest-kit install boot export publish smoke; do
        flags=()
        if [[ $command == publish || $command == smoke ]]; then
            flags=(--apply)
        fi
        run --separate-stderr builder_sandbox_cli "$command" "${flags[@]}"
        [[ $status -ne 0 && $status -ne 124 && ${stderr,,} == *selinux* && ! -e $RUN_DIR ]]
    done
    [[ $(builder_calls aws) == '[]' && $(builder_calls qemu-system-x86_64) == '[]' ]]
}

function test_explicit_permissive_host_probe_reports_warning { #@test
    builder_sandbox_setup
    export MOCK_SELINUX_MODE=Permissive
    run --separate-stderr builder_check_host
    [[ $status -eq 1 && -z $stderr ]]
    jq -e '.ready == false and .warnings == [] and (.blockers | index("selinux-not-enforcing") != null)' <<< "$output"
    local command
    for command in host-plan host-check; do
        run --separate-stderr builder_execute "${SANDBOX[@]}" bash "$CLI" "$command" \
            --host-profile "$HOST_PROFILE_ID" --allow-selinux-permissive
        [[ $status -eq 0 && $stderr == *'SELinux is Permissive'* ]]
        jq -e '(.host // .) | .ready and .blockers == [] and .selinux.permissive_used and
            .selinux.permissive_allowed and .warnings == ["selinux-permissive-allowed"]' <<< "$output"
    done
}

function test_permissive_config_allows_mock_install_and_records_evidence { #@test
    builder_sandbox_setup
    export MOCK_SELINUX_MODE=Permissive
    builder_config '.allow_selinux_permissive=true'
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 0 && $stderr == *'SELinux is Permissive'* && -f $RUN_DIR/install.qcow2 ]]
    jq -e '.ready and .selinux.permissive_allowed and .selinux.permissive_used and
        .warnings == ["selinux-permissive-allowed"]' "$RUN_DIR/host-evidence.json"
    [[ $(builder_calls qemu-system-x86_64) != '[]' && $(builder_calls aws) == '[]' ]]
}

function test_permissive_exception_stays_on_record_for_the_run { #@test
    builder_sandbox_setup
    export MOCK_SELINUX_MODE=Permissive
    builder_config '.allow_selinux_permissive=true'
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 0 && $stderr == *'uses the build-host SELinux Permissive exception'* ]]
    jq -e '.selinux.permissive_used and .selinux.permissive_used_in_run and
        .warnings == ["selinux-permissive-allowed"]' "$RUN_DIR/host-evidence.json"
    grep -lF 'uses the build-host SELinux Permissive exception' "$RUN_DIR"/install.stderr.*.log

    export MOCK_SELINUX_MODE=Enforcing
    builder_config '.allow_selinux_permissive=false'
    run --separate-stderr builder_sandbox_cli install
    [[ $stderr == *'An earlier operation of this run used the build-host SELinux Permissive exception'* ]]
    jq -e '.ready and .selinux.mode == "Enforcing" and (.selinux.permissive_used | not) and
        .selinux.permissive_used_in_run and
        .warnings == ["selinux-permissive-used-earlier-in-run"]' "$RUN_DIR/host-evidence.json"
    run --separate-stderr builder_sandbox_cli status
    [[ $status -eq 0 ]]
    jq -e '.build_host.selinux.permissive_used_in_run and
        (.build_host.warnings | index("selinux-permissive-used-earlier-in-run") != null)' <<< "$output"

    local recorded
    recorded=$(< "$RUN_DIR/host-evidence.json")
    printf '%s\n' '[]' > "$RUN_DIR/host-evidence.json"
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 1 && $stderr == *'Cannot read the recorded host evidence'* ]]
    [[ $(< "$RUN_DIR/host-evidence.json") == '[]' ]]
    printf '%s\n' "$recorded" > "$RUN_DIR/host-evidence.json"
}

function test_enforcing_run_records_no_permissive_exception { #@test
    builder_sandbox_setup
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 0 && $stderr != *'Permissive exception'* ]]
    jq -e '.ready and .selinux.mode == "Enforcing" and (.selinux.permissive_used | not) and
        .selinux.permissive_used_in_run == false and .warnings == []' "$RUN_DIR/host-evidence.json"
}

function test_permissive_opt_in_does_not_override_other_blockers { #@test
    builder_sandbox_setup
    builder_config '.allow_selinux_permissive=true'
    export MOCK_SELINUX_MODE=Permissive MOCK_MISSING_PACKAGE=policycoreutils
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -eq 0 && $stderr == *'SELinux is Permissive'* ]]
    jq -e '.build_host | .ready == false and .selinux.permissive_used and
        (.blockers | index("missing-package:policycoreutils") != null)' <<< "$output"
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 1 && $stderr == *missing-package:policycoreutils* && ! -e $RUN_DIR ]]
    unset MOCK_MISSING_PACKAGE
    local mode
    for mode in Disabled Unknown; do
        export MOCK_SELINUX_MODE=$mode
        run --separate-stderr builder_sandbox_cli install
        [[ $status -eq 1 && $stderr == *selinux-not-enforcing* &&
            $stderr != *'SELinux is Permissive'* && ! -e $RUN_DIR ]]
    done
    export MOCK_SELINUX_MODE=Permissive MOCK_SELINUX_ENABLED_EXIT=1
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 1 && $stderr == *selinux-not-enforcing* &&
        $stderr != *'SELinux is Permissive'* && ! -e $RUN_DIR ]]
}

function test_enforcing_host_does_not_use_permissive_exception { #@test
    builder_sandbox_setup
    builder_config '.allow_selinux_permissive=true'
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -eq 0 && -z $stderr ]]
    jq -e '.build_host | .ready and .selinux.mode == "Enforcing" and .selinux.permissive_allowed and
        (.selinux.permissive_used | not) and .warnings == []' <<< "$output"
}

function test_permissive_config_requires_a_boolean { #@test
    local value
    for value in '"true"' null 1; do
        # jq expands its own argument.
        # shellcheck disable=SC2016
        builder_config --argjson value "$value" '.allow_selinux_permissive=$value'
        run --separate-stderr builder_cli plan
        [[ $status -eq 1 && $stderr == *'Invalid configuration'* && ! -e $RUN_DIR ]]
    done
}

function test_permissive_cli_option_is_scoped_and_unique { #@test
    run --separate-stderr builder_cli plan --allow-selinux-permissive
    [[ $status -eq 1 && $stderr == *'only for host-plan or host-check'* ]]
    run --separate-stderr builder_execute bash "$CLI" host-check --host-profile "$HOST_PROFILE_ID" \
        --allow-selinux-permissive --allow-selinux-permissive
    [[ $status -eq 1 && $stderr == *'once'* && ! -e $RUN_DIR ]]
}

function test_unavailable_selinux_blocks_install { #@test
    builder_sandbox_setup
    export MOCK_SELINUX_ENABLED_EXIT=1
    run --separate-stderr builder_sandbox_cli install
    [[ $status -ne 0 && $status -ne 124 && ${stderr,,} == *selinux* && ! -e $RUN_DIR ]]
}

function test_missing_profile_rpm_blocks_host_check { #@test
    builder_sandbox_setup
    jq -e '.packages | index("policycoreutils") != null' "$PROJECT/profiles/${HOST_PROFILE_ID/\//-}/host.json"
    export MOCK_MISSING_PACKAGE=policycoreutils
    run --separate-stderr builder_check_host
    [[ $status -ne 0 && $status -ne 124 && ! -e $RUN_DIR ]]
}

function test_aws_v1_does_not_meet_host_check { #@test
    builder_sandbox_setup
    export MOCK_AWS_CLI_VERSION=1.42.0
    run --separate-stderr builder_check_host
    [[ $status -ne 0 && $status -ne 124 ]]
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -eq 0 ]]
    jq -e '.build_host.aws_cli.v2 == false' <<< "$output"
    [[ $(builder_calls aws) == '[]' ]]
}

function test_el10_rejects_unmanaged_external_v2 { #@test
    builder_sandbox_setup
    printf 'ID=rhel\nVERSION_ID="10.1"\n' > "$OS_RELEASE"
    export MOCK_MISSING_PACKAGE=awscli2
    run --separate-stderr builder_check_host rhel/10
    [[ $status -ne 0 && $status -ne 124 ]]
    jq -e '.ready == false and any(.packages[]; .name == "awscli2" and .installed == false)' <<< "$output"
}

function test_al2023_requires_native_aws_cli_package_if_no_alternate { #@test
    builder_sandbox_setup
    export MOCK_MISSING_PACKAGE=awscli-2
    run --separate-stderr builder_check_host
    [[ $status -ne 0 && $status -ne 124 ]]
    jq -e '.blockers | index("missing-package:awscli-2") != null and
        index("aws-cli-verified-zip-unavailable") != null' <<< "$output"
}

function test_stream_optimized_not_available_is_reported_and_blocks_export { #@test
    builder_sandbox_setup
    export MOCK_VMDK_SUPPORT=no
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -eq 0 ]]
    jq -e '.build_host | .qemu_img.stream_optimized_vmdk == false and
        (.blockers | index("qemu-img-stream-optimized-vmdk-unavailable") != null)' <<< "$output"
    run --separate-stderr builder_sandbox_cli export
    [[ $status -ne 0 && $status -ne 124 && $(builder_calls qemu-img) == '[]' ]]
}

function test_guest_reports_selinux_observations { #@test
    local mode
    for mode in Enforcing Permissive Disabled; do
        export MOCK_SELINUX_MODE=$mode
        run --separate-stderr builder_execute bash "$PROJECT/guest/collect-evidence.sh" \
            --challenge example-probe --profile generic/1
        [[ $status -eq 0 ]]
        jq -e --arg mode "$mode" '.selinux_mode == $mode and (.selinux_autorelabel_pending | type) == "boolean"' <<< "$output"
    done
}

guest_kit_setup() {
    builder_sandbox_setup
    local staged=$ROOT/azure-kit-project name
    mkdir -- "$staged"
    CLI_PATH=$staged/build-iso-to-ec2-ami.sh
    cp -p -- "$CLI" "$CLI_PATH"
    for name in lib guest profiles tools config; do
        cp -a -- "$PROJECT/$name" "$staged/$name"
    done
    AZURE_PROFILE=$staged/profiles/azure-linux-4.0/guest.json
    SSM_INPUTS=$ROOT/ssm-inputs
    mkdir -- "$SSM_INPUTS"
    for name in amazon-ssm-agent.rpm amazon-ssm-agent.rpm.sig amazon-ssm-agent.asc; do
        printf 'guest-kit staging fixture %s\n' "$name" > "$SSM_INPUTS/$name"
    done
    jq --arg iso "$(jq -r '.iso.sha256' "$CONFIG")" \
        --arg rpm "$(builder_digest "$SSM_INPUTS/amazon-ssm-agent.rpm")" \
        --arg signature "$(builder_digest "$SSM_INPUTS/amazon-ssm-agent.rpm.sig")" '
        .media.sha256=$iso | .guest.ssm_agent.rpm_sha256=$rpm | .guest.ssm_agent.signature_sha256=$signature
        | del(.guest.repository_updates,.guest.repository_ids,.guest.ena_provider,
              .guest.repository_package_manager,.guest.oci_inventory_stage)' \
        "$AZURE_PROFILE" > "$AZURE_PROFILE.next"
    mv -- "$AZURE_PROFILE.next" "$AZURE_PROFILE"
    builder_config '.profile="azure-linux/4.0"'
}

enable_ssm() {
    # jq expands its own argument.
    # shellcheck disable=SC2016
    builder_config --arg ssm "$SSM_INPUTS" '.guest={ssm_agent_dir:$ssm}'
}

function test_kit_includes_shared_ena_helper_with_profile_pin { #@test
    guest_kit_setup
    run --separate-stderr builder_sandbox_cli guest-kit
    [[ $status -eq 0 ]]
    local pin_hash
    pin_hash=$(jq -r '.guest.source_archive | [.version,.filename,.sha256] | @tsv' "$AZURE_PROFILE" | sha256sum | cut -d ' ' -f 1)
    jq -e --arg hash "$pin_hash" 'has("ena.sh") and has("ena-source.pin") and has("nitro-preflight.py") and
        has("kernel-transition.py") and has("prepare-guest.sh") and has("profile.json") and
        (has("install-ssm-agent.sh") | not) and .["ena-source.pin"] == $hash' "$ROOT/kit-inputs.json"
}

function test_enabled_ssm_kit_stages_all_inputs_and_script { #@test
    guest_kit_setup
    enable_ssm
    run --separate-stderr builder_sandbox_cli guest-kit
    [[ $status -eq 0 ]]
    jq -e --arg hash "$(jq -r '.guest.ssm_agent.rpm_sha256' "$AZURE_PROFILE")" '
        has("install-ssm-agent.sh") and has("ssm/ssm-agent.pin") and has("ssm/amazon-ssm-agent.rpm.sig") and
         has("ssm/amazon-ssm-agent.asc") and .["ssm/amazon-ssm-agent.rpm"] == $hash' "$ROOT/kit-inputs.json"
}

function test_kit_rejects_modified_ssm_signature_before_xorriso { #@test
    guest_kit_setup
    enable_ssm
    printf 'modified signature\n' > "$SSM_INPUTS/amazon-ssm-agent.rpm.sig"
    run --separate-stderr builder_sandbox_cli guest-kit
    [[ $status -ne 0 && $status -ne 124 && $stderr == *'SHA-256 mismatch'* && ! -e $RUN_DIR/guest-kit.iso ]]
}

function test_enabled_ssm_requires_fresh_enabled_and_active_service { #@test
    guest_kit_setup
    enable_ssm
    run --separate-stderr builder_sandbox_cli install
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli boot --fresh --nvme
    [[ $status -eq 0 ]]
    run --separate-stderr builder_sandbox_cli challenge
    [[ $status -eq 0 ]]
    local evidence=$ROOT/azure-guest.json proof=$ROOT/azure-guest-proof.json state
    builder_accepted_evidence "$output" | jq --arg sha "$(jq -r '.guest.source_archive.sha256' "$AZURE_PROFILE")" '
        .profile_id="azure-linux/4.0" | .os_id="azurelinux" | .os_version="4.0" |
        .ena_abi={schema:1,kernel_release:.kernel_release,source_sha256:$sha,module_sha256:("a"*64),matched_symbol_crcs:213} |
        .nitro_preflight={schema:1,kernel_release:.kernel_release,ready:true,checks:{boot:{running_cmdline_checked:true}}} |
        .seed_access_clean=true | .dkms_default_key_clean=true' > "$proof"
    for state in '{}' '{"enabled":true,"active":false}' '{"enabled":false,"active":true}' \
        '{"enabled":true,"active":true,"installed_version":"3.3.0.0"}'; do
        jq --argjson state "$state" '.ssm_service=$state' "$proof" > "$evidence"
        run --separate-stderr builder_sandbox_cli accept-guest --evidence "$evidence"
        [[ $status -ne 0 && $status -ne 124 ]]
    done
    jq --arg version "$(jq -r '.guest.ssm_agent.version' "$AZURE_PROFILE")" \
        '.ssm_service={enabled:true,active:true,installed_version:$version}' "$proof" > "$proof.next"
    mv -- "$proof.next" "$proof"
    local broken
    for broken in '.nitro_preflight=null' '.nitro_preflight={schema:1,kernel_release:"old-kernel",ready:true}' \
        '.nitro_preflight={schema:1,kernel_release:.kernel_release,ready:false}' '.seed_access_clean=false' '.dkms_default_key_clean=false'; do
        jq "$broken" "$proof" > "$evidence"
        run --separate-stderr builder_sandbox_cli accept-guest --evidence "$evidence"
        [[ $status -ne 0 && $status -ne 124 ]]
    done
    cp -- "$proof" "$evidence"
    run --separate-stderr builder_sandbox_cli accept-guest --evidence "$evidence"
    [[ $status -eq 0 ]]
}

function test_rpm_inputs_are_bound_to_run { #@test
    guest_kit_setup
    local inputs=$ROOT/guest-rpms
    mkdir -- "$inputs"
    printf 'test package revision one' > "$inputs/example.rpm"
    # jq expands its own argument.
    # shellcheck disable=SC2016
    builder_config --arg dir "$inputs" '.guest={rpm_dir:$dir}'
    run --separate-stderr builder_sandbox_cli guest-kit
    [[ $status -eq 0 ]]
    printf 'test package revision two' > "$inputs/example.rpm"
    run --separate-stderr builder_sandbox_cli guest-kit
    [[ $status -ne 0 && $status -ne 124 && $stderr == *'Run inputs or profile changed'* ]]
}

function test_kit_stages_opt_in_cli_zip_with_bundled_key { #@test
    guest_kit_setup
    local inputs=$ROOT/cli-inputs lock=$ROOT/azure-kit-project/config/aws-cli-zip.lock.json asset filename
    mkdir -- "$inputs"
    for asset in archive signature; do
        filename=$(jq -r --arg asset "$asset" '.[$asset].filename' "$lock")
        printf 'fixture %s\n' "$asset" > "$inputs/$filename"
        jq --arg asset "$asset" --arg hash "$(builder_digest "$inputs/$filename")" \
            '.[$asset].sha256=$hash' "$lock" > "$lock.next"
        mv -- "$lock.next" "$lock"
    done
    # jq expands its own argument.
    # shellcheck disable=SC2016
    builder_config --arg dir "$inputs" '.guest={aws_cli_dir:$dir}'
    run --separate-stderr builder_sandbox_cli guest-kit
    [[ $status -eq 0 ]]
    jq -e --arg name "aws-cli/$(jq -r '.archive.filename' "$lock")" --arg hash "$(jq -r '.archive.sha256' "$lock")" '
        has("aws-cli-signing-key.asc") and (has("aws-cli/aws-cli-signing-key.asc") | not) and .[$name] == $hash' "$ROOT/kit-inputs.json"
}

function test_host_check_reports_actual_repository_network_support { #@test
    builder_sandbox_setup
    MOCK_QEMU_NETWORK=user run --separate-stderr builder_check_host
    [[ $status == 0 ]]
    jq -e '.network | .required == "repository" and .inspected and .qemu_slirp and .repository_backend == "slirp"' <<< "$output"

    MOCK_QEMU_NETWORK=tap run --separate-stderr builder_check_host
    [[ $status != 0 && $status != 124 ]]
    jq -e '.ready == false and (.blockers | index("qemu-repository-network-unavailable")) and
        (.network | .inspected and (.qemu_slirp | not) and .repository_backend == null)' <<< "$output"
}

function test_host_check_rejects_kernel_overrides_even_with_permissive_exception { #@test
    builder_sandbox_setup
    export MOCK_SELINUX_MODE=Permissive
    local boot
    for boot in 'quiet selinux=0' $'enforcing=0\tquiet' 'quiet noselinux=0 enforcing=01'; do
        printf '%s\n' "$boot" > "$ROOT/cmdline"
        run --separate-stderr builder_execute "${SANDBOX[@]}" bash "$CLI" host-check \
            --host-profile "$HOST_PROFILE_ID" --allow-selinux-permissive
        if [[ $boot == *noselinux* ]]; then
            [[ $status == 0 ]]
            jq -e '.ready and .selinux.permissive_used' <<< "$output"
        else
            [[ $status == 1 ]]
            jq -e '.ready==false and .selinux.permissive_used==false
                and (.blockers | index("selinux-boot-override")!=null)' <<< "$output"
        fi
    done
    [[ $(builder_calls aws) == '[]' && $(builder_calls qemu-system-x86_64) == '[]' ]]
}

# Only coreutils queries differ from the shared mock. Keep AWS provenance checks.
mock_single_provider() {
    mkdir "$ROOT/saved"
    mv -- "$ROOT/bin/rpm" "$ROOT/saved/rpm"
    cat > "$ROOT/bin/rpm" <<'RPM'
#!/usr/bin/env bash
if [[ $1 == -qf && ${!#} != */aws ]]; then
    printf '%s\n' "${MOCK_CORE_OWNER:-coreutils-single}"
    exit 0
fi
if [[ $1 == -q && ${!#} == coreutils ]]; then exit 1; fi
exec "$MOCK_TEST_DIR/saved/rpm" "$@"
RPM
    chmod +x "$ROOT/bin/rpm"
}

function test_host_check_verifies_alternate_and_plan_avoids_conflict { #@test
    builder_sandbox_setup
    mock_single_provider
    run --separate-stderr builder_check_host
    [[ $status -eq 0 ]]
    jq -e '.ready and .coreutils_provider=="coreutils-single" and
        any(.packages[]; .name=="coreutils-single" and .installed and (.nevra|startswith("coreutils-single-")))' <<< "$output"
    run --separate-stderr builder_execute "${SANDBOX[@]}" bash "$CLI" host-plan --host-profile "$HOST_PROFILE_ID"
    [[ $status -eq 0 ]]
    jq -e '.provision.rpm_install_argv | length>4 and index("coreutils")==null and index("coreutils-single")==null' <<< "$output"
    [[ $(builder_calls dnf) == '[]' ]]
}

function test_host_check_rejects_broken_or_missing_alternate { #@test
    builder_sandbox_setup
    mock_single_provider
    export MOCK_CORE_OWNER=unexpected
    run --separate-stderr builder_check_host
    [[ $status -ne 0 ]]
    jq -e '.ready==false and (.blockers|index("coreutils-alternate-unusable")!=null)' <<< "$output"
    unset MOCK_CORE_OWNER
    export MOCK_MISSING_PACKAGE=coreutils-single
    run --separate-stderr builder_check_host
    [[ $status -ne 0 ]]
    jq -e '.ready==false and (.blockers|index("missing-package:coreutils")!=null)' <<< "$output"
}
