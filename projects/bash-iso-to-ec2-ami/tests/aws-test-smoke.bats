#!/usr/bin/env bats
# Purpose: Exercise two-launch SSM smoke proofs against the local AWS fixture.
# Prerequisites: Bats-core 1.14.0, Python 3.9+, GNU coreutils, and jq.
# Usage examples: bats tests/aws-test-smoke.bats
# Known limitations: AWS responses are synthetic and do not qualify EC2 or SSM.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    status=0 stderr='' output=''
    PROJECT=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    CONFIG="$BATS_TEST_TMPDIR/config.json"
    STATE="$BATS_TEST_TMPDIR/state.json"
    API="$BATS_TEST_TMPDIR/api.json"
    cat > "$CONFIG" <<'JSON'
{"aws":{"smoke":{"subnet_id":"subnet-01234567890abcdef","security_group_id":"sg-01234567890abcdef","instance_type":"m8i.large","ssm":{"instance_profile_arn":"arn:aws:iam::123456789012:instance-profile/builds/ReadOnlyProbe"}}}}
JSON
    cat > "$BATS_TEST_TMPDIR/profile.json" <<'JSON'
{"guest":{"identity_id":"azurelinux","identity_version":"4.0","ssm_agent":{"version":"3.3.5828.0"}}}
JSON
    cat > "$BATS_TEST_TMPDIR/guest-evidence.json" <<'JSON'
{"os_id":"azurelinux","os_version":"4.0","aws_cli_version":"2.33.0","cloud_init_ready":true,
 "kernel_release":"6.18.64-1.1.azl4.x86_64","ssm_service":{"active":true,"enabled":true,"installed_version":"3.3.5828.0"}}
JSON
    cat > "$STATE" <<'JSON'
{"ami_available":true,"ami_id":"ami-01234567890abcdef","snapshot_id":"snap-01234567890abcdef"}
JSON
}

update_smoke_config() {
    jq -e "$1" "$CONFIG" > "$CONFIG.new" && mv -- "$CONFIG.new" "$CONFIG"
}

smoke_response() {
    # Positional parameters and variables in this script belong to the child Bash.
    # shellcheck disable=SC2016
    SMOKE_FIXTURE_STATE="$API" SMOKE_FIXTURE_SCENARIO="${1:-normal}" \
        timeout 20 bash -euo pipefail -c '
            RUN_DIR=$1 ROOT_DIR=$2
            AWS_STATE=$RUN_DIR/state.json CONFIG=$RUN_DIR/config.json PROFILE=$RUN_DIR/profile.json
            RUN_ID=testrun GUEST_SSM_DIR=/expected/kit/ssm
            HOST_AWS_CLI=$ROOT_DIR/tests/aws_mock_smoke.py
            source "$ROOT_DIR/lib/aws.sh"
            aws_manifest_read() { AWS_DISK_BOOT=uefi AWS_DISK_ENA=true; }
            aws_config_read() { AWS_RUN_REGION=ap-northeast-1 AWS_RUN_ACCOUNT=123456789012 AWS_RUN_CONFIG_HASH=test-config AWS_RUN_TIMEOUT=8; }
            aws_wait_image() { :; }
            aws_state_open() { :; }
            die() { printf "%s\n" "$*" >&2; exit 1; }
            log() { printf "%s\n" "$*" >&2; }
            sleep() { :; }
            aws_smoke
        ' _ "$BATS_TEST_TMPDIR" "$PROJECT"
}

smoke_calls() {
    if [[ -f $API ]]; then
        jq -ce '.calls' "$API"
    else
        printf '[]\n'
    fi
}

smoke_preflight() {
    # shellcheck disable=SC2016
    bash -euo pipefail -c '
        CONFIG=$1 PROFILE=$2 AWS_RUN_REGION=ap-northeast-1 AWS_RUN_ACCOUNT=123456789012
        source "$3/lib/aws-smoke.sh"
        die() { printf "%s\n" "$*" >&2; exit 1; }
        aws_smoke_preflight
    ' _ "$CONFIG" "$BATS_TEST_TMPDIR/profile.json" "$PROJECT"
}

function test_two_distinct_launches_and_resume_without_resending { #@test
    run -0 --separate-stderr smoke_response
    [[ $status -eq 0 ]]
    jq -e '.smoke_status == "guest-probe-ok" and
        all(.smoke_runs[]; .current_boot_mode=="uefi" and .probe_version==2
            and .guest.os_id=="azurelinux" and .guest.os_version=="4.0"
            and .guest.aws_cli_version=="2.33.0" and .guest.cloud_init=="done"
            and .guest.root_on_nvme and .guest.network_driver=="ena") and
        (.smoke_runs | .["1"].instance_id != .["2"].instance_id and .["1"].boot_id != .["2"].boot_id)' "$STATE"
    run -0 --separate-stderr smoke_response
    [[ $status -eq 0 ]]
    jq -e 'map(select(. == "run-instances")) | length == 2' <<< "$(smoke_calls)"
    jq -e 'map(select(. == "send-command")) | length == 2' <<< "$(smoke_calls)"
}

function test_ambiguous_send_persists_intent_and_reconciles_exact_command { #@test
    update_smoke_config '.aws.smoke.launch_count = 1'
    run '!' --separate-stderr smoke_response lost-response
    [[ $status -ne 0 && $stderr == *'response was not confirmed'* ]]
    jq -e '.smoke_runs["1"] | has("ssm_intent")' "$STATE"
    run -0 --separate-stderr smoke_response
    [[ $status -eq 0 ]]
    jq -e 'map(select(. == "send-command")) | length == 1' <<< "$(smoke_calls)"
    jq -e 'map(select(. == "list-commands")) | length == 1' <<< "$(smoke_calls)"
}

function test_managed_node_and_command_eventual_consistency { #@test
    update_smoke_config '.aws.smoke.launch_count = 1'
    run -0 --separate-stderr smoke_response delayed-readback
    [[ $status -eq 0 ]]
    jq -e 'map(select(. == "describe-instance-information")) | length == 2' <<< "$(smoke_calls)"
    jq -e 'map(select(. == "get-command-invocation")) | length == 2' <<< "$(smoke_calls)"
}

function test_foreign_profile_is_refused_before_launch { #@test
    update_smoke_config '.aws.smoke.ssm.instance_profile_arn = "arn:aws:iam::000000000000:instance-profile/Foreign"'
    run '!' --separate-stderr smoke_response
    [[ $status -ne 0 && $stderr == *'partition and account'* ]]
    jq -e 'length == 0' <<< "$(smoke_calls)"
}

function test_ssm_prepared_guest_cannot_skip_cloud_checks { #@test
    update_smoke_config 'del(.aws.smoke.ssm)'
    run '!' --separate-stderr smoke_response
    [[ $status -ne 0 && $stderr == *'prepared with SSM'* ]]
    jq -e 'length == 0' <<< "$(smoke_calls)"
}

function test_unexpected_attached_profile_blocks_run_command { #@test
    run '!' --separate-stderr smoke_response wrong-profile
    [[ $status -ne 0 && $stderr == *'launch attribute verification'* ]]
    jq -e 'index("send-command") == null' <<< "$(smoke_calls)"
}

function test_wrong_managed_node_version_blocks_run_command { #@test
    run '!' --separate-stderr smoke_response wrong-version
    [[ $status -ne 0 && $stderr == *'expected pinned SSM Agent'* ]]
    jq -e 'index("send-command") == null' <<< "$(smoke_calls)"
}

function test_bad_driver_is_not_a_successful_guest_probe { #@test
    run '!' --separate-stderr smoke_response bad-ena
    [[ $status -ne 0 && $stderr == *'did not verify'* ]]
    jq -e '.smoke_status != "guest-probe-ok"' "$STATE"
}

function test_response_with_wrong_nonce_cannot_release { #@test
    run '!' --separate-stderr smoke_response wrong-nonce
    [[ $status -ne 0 && $stderr == *'did not verify'* ]]
}

function test_guest_metadata_id_must_match_the_launched_instance { #@test
    run '!' --separate-stderr smoke_response wrong-imds-instance
    [[ $status -ne 0 && $stderr == *'expected guest'* ]]
}

function test_duplicate_instance_blocks_second_slot { #@test
    run '!' --separate-stderr smoke_response duplicate-instance
    [[ $status -ne 0 && $stderr == *'same instance ID'* ]]
}

function test_duplicate_boot_id_blocks_second_slot { #@test
    run '!' --separate-stderr smoke_response duplicate-boot
    [[ $status -ne 0 && $stderr == *'same guest boot ID'* ]]
}

function test_approved_newer_agent_matches_online_and_probe_and_records_sealed_version { #@test
    update_smoke_config '.aws.smoke.launch_count = 1 | .aws.smoke.ssm.allowed_updated_agent_version = "3.3.5900.0"'
    run -0 --separate-stderr smoke_response approved-update
    jq -e '.smoke_runs["1"].ssm_agent == {
        sealed_version:"3.3.5828.0", observed_version:"3.3.5900.0", update_observed:true
    } and .smoke_status == "guest-probe-ok"' "$STATE"
}

function test_unapproved_newer_agent_blocks_before_run_command { #@test
    run '!' --separate-stderr smoke_response approved-update
    [[ $stderr == *'expected pinned SSM Agent or approved update'* ]]
    jq -e 'index("send-command") == null' <<< "$(smoke_calls)"
}

function test_approved_update_must_be_newer_than_the_sealed_version { #@test
    update_smoke_config '.aws.smoke.ssm.allowed_updated_agent_version = "3.3.999.0"'
    run '!' --separate-stderr smoke_response
    [[ $stderr == *'must be newer than the sealed version'* ]]
    jq -e 'length == 0' <<< "$(smoke_calls)"
}

function test_online_and_guest_agent_versions_must_agree { #@test
    update_smoke_config '.aws.smoke.launch_count = 1 | .aws.smoke.ssm.allowed_updated_agent_version = "3.3.5900.0"'
    run '!' --separate-stderr smoke_response mismatched-live-version
    [[ $stderr == *'did not verify the expected guest'* ]]
    jq -e '.smoke_status != "guest-probe-ok" and (.smoke_runs["1"] | has("ssm_agent") | not)' "$STATE"
}

function test_smoke_preflight_needs_no_disk_or_aws_and_rejects_missing_ssm { #@test
    rm -- "$BATS_TEST_TMPDIR/guest-evidence.json"
    run -0 --separate-stderr smoke_preflight
    update_smoke_config '.aws.smoke.launch_cout = 2'
    run '!' --separate-stderr smoke_preflight
    update_smoke_config 'del(.aws.smoke.launch_cout,.aws.smoke.ssm)'
    run '!' --separate-stderr smoke_preflight
    [[ $stderr == *'automated smoke run requires'* ]]
    jq -e 'length == 0' <<< "$(smoke_calls)"
}

function test_smoke_rejects_profile_guest_identity_mismatch_before_launch { #@test
    sed -i 's/azurelinux/ol/' "$BATS_TEST_TMPDIR/profile.json"
    run '!' --separate-stderr smoke_response
    [[ $stderr == *'accepted guest evidence'* ]]
    jq -e 'length == 0' <<< "$(smoke_calls)"
}

function test_running_instance_must_report_the_expected_boot_mode { #@test
    local scenario
    for scenario in wrong-boot missing-boot; do
        run '!' --separate-stderr smoke_response "$scenario"
        [[ $stderr == *'launch attribute verification'* ]]
    done
    jq -e 'index("send-command") == null and (map(select(.=="run-instances"))|length)==1' <<< "$(smoke_calls)"
}

function test_ssm_v2_checks_live_os_release_cloud_init_and_cli { #@test
    local scenario
    update_smoke_config '.aws.smoke.launch_count = 1'
    for scenario in wrong-os wrong-release wrong-cli wrong-cloud legacy-probe; do
        run '!' --separate-stderr smoke_response "$scenario"
        [[ $stderr == *'did not verify the expected guest'* ]]
        jq -e '.smoke_status != "guest-probe-ok" and (.smoke_runs["1"] | has("guest") | not)' "$STATE"
    done
    jq -e 'map(select(.=="send-command"))|length==1' <<< "$(smoke_calls)"
}

function test_legacy_probe_state_cannot_be_promoted_or_resent { #@test
    local fixture
    for fixture in '{"status":"guest-probe-ok"}' '{"ssm_intent":"old-probe"}' '{"ssm_command_id":"old-id"}'; do
        jq --argjson fixture "$fixture" '.smoke_runs["1"]=$fixture' "$STATE" > "$STATE.new"
        mv "$STATE.new" "$STATE"
        cp "$STATE" "$STATE.legacy"
        run '!' --separate-stderr smoke_response
        [[ $stderr == *'Legacy or inconsistent SSM probe evidence'* ]]
        cmp "$STATE" "$STATE.legacy"
    done
    jq -e 'length == 0' <<< "$(smoke_calls)"
}

function test_ssm_posix_probe_reads_quoted_os_and_real_cli_output_format { #@test
    local dir="$BATS_TEST_TMPDIR/guest"
    mkdir "$dir"
    ln -s "$(type -P awk)" "$dir/awk"
    printf '%s\n' '#!/bin/sh' 'echo "status: done"' > "$dir/cloud-init"
    # shellcheck disable=SC2016
    printf '%s\n' '#!/bin/sh' 'test "$1" = --version || exit 1' 'echo "aws-cli/2.33.0 Python/3.12 Linux"' > "$dir/aws"
    chmod +x "$dir/aws" "$dir/cloud-init"
    printf '%s\n' 'ID="azurelinux"' "VERSION_ID='4.0'" > "$dir/os-release"
    # Exercise only the OS, cloud-init and CLI section. Isolate its PATH from real commands.
    # shellcheck disable=SC2016
    bash -eu -c 'source "$1"; aws_smoke_probe_parameters abc' _ "$PROJECT/lib/aws-smoke.sh" |
        jq -er '.commands[0]' > "$dir/probe"
    sh -n "$dir/probe"
    # shellcheck disable=SC2016
    sed -e '/^unit=/,$d' -e 's|PATH=/usr/local/bin:.*|PATH="$1"|' \
        -e 's|^release=/etc/os-release|release="$1/os-release"|' "$dir/probe" > "$dir/check"
    # shellcheck disable=SC2016
    printf '%s\n' 'printf "%s %s %s\n" "$os_id" "$os_version" "$cli"' >> "$dir/check"
    run -0 sh "$dir/check" "$dir"
    [[ $output == 'azurelinux 4.0 2.33.0' ]]
    sed -i 's/status: done/status: disabled/' "$dir/cloud-init"
    run '!' sh "$dir/check" "$dir"
}
