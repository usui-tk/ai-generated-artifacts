#!/usr/bin/env bats
# Purpose: Exercise multipart journaling and AMI registration using AWS CLI doubles.
# Prerequisites: Bats-core 1.14.0, Python 3.9+, GNU coreutils, and jq.
# Usage examples: bats tests/aws-test-release.bats
# Known limitations: AWS transport and runtime acceptance are evaluated separately.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    status=0 output='' stderr=''
    PROJECT=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    CONFIG="$BATS_TEST_TMPDIR/config.json"
    PROFILE="$BATS_TEST_TMPDIR/profile.json"
    DISK="$BATS_TEST_TMPDIR/image.vmdk"
    STATE="$BATS_TEST_TMPDIR/aws-state.json"
    CALLS="$BATS_TEST_TMPDIR/calls.jsonl"
    cat > "$CONFIG" <<'JSON'
{"aws":{"bucket":"ami-test-bucket","region":"ap-northeast-1","account_id":"123456789012","multipart_threshold_bytes":1}}
JSON
    cat > "$PROFILE" <<'JSON'
{"id":"test/1","vm":{"firmware":"uefi"},"target":{"architecture":"x86_64","boot_mode":"uefi"}}
JSON
    printf %s 'an artifact selected for a multipart fixture' > "$DISK"
}

update_json() {
    local file=$1 filter=$2
    jq -e "$filter" "$file" > "$file.new" && mv -- "$file.new" "$file"
}

release_response() {
    local action=$1 scenario=${2:-} sha
    sha=$(sha256sum -- "$DISK") || return
    jq -cen --arg path "$DISK" --arg sha "${sha%% *}" --slurpfile profile "$PROFILE" '
        {vmdk_path:$path,sha256:$sha,virtual_size_bytes:1073741824,profile_id:"test/1",
         arch:"x86_64",boot_mode:$profile[0].target.boot_mode,ena_ready:true}
    ' > "$BATS_TEST_TMPDIR/artifact.json" || return
    # Positional parameters and variables in this script belong to the child Bash.
    # shellcheck disable=SC2016
    AWS_RELEASE_DATA_DIR="$BATS_TEST_TMPDIR" AWS_RELEASE_SCENARIO="$scenario" \
        timeout 60 bash -Eeuo pipefail -c '
            source "$2"
            release_fixture=$3
            die() { printf "%s\n" "$*" >&2; exit 1; }
            log() { printf "%s\n" "$*" >&2; }
            need() { [[ $1 == aws ]] || command -v -- "$1" >/dev/null; }
            aws_api() { python3 "$release_fixture" "$@"; }
            RUN_DIR=$AWS_RELEASE_DATA_DIR
            CONFIG=$RUN_DIR/config.json
            PROFILE=$RUN_DIR/profile.json
            MANIFEST=$RUN_DIR/artifact.json
            AWS_STATE=$RUN_DIR/aws-state.json
            RUN_ID=test-run
            case $1 in
                abort) aws_abort_upload ;;
                upload) aws_manifest_read; aws_config_read; aws_state_open; aws_verify_bucket; aws_upload ;;
                register)
                    aws_manifest_read; aws_config_read; aws_state_open
                    AWS_SNAPSHOT_ID=snap-0a1b2c
                    aws_register_image
                    aws_wait_image
                    ;;
                *) exit 2 ;;
            esac
        ' aws-release-test "$action" "$PROJECT/lib/aws.sh" "$BATS_TEST_DIRNAME/aws_mock_release.py"
}

release_calls() {
    local operation=$1
    if [[ -f $CALLS ]]; then
        jq -cs --arg op "$operation" '[.[] | select(.[1] == $op)]' "$CALLS"
    else
        printf '[]\n'
    fi
}

match_cli_error() {
    # These arguments belong to the child Bash.
    # shellcheck disable=SC2016
    bash -euo pipefail -c 'source "$1"; shift; aws_is_error "$@"' aws-error-test "$PROJECT/lib/aws.sh" "$@"
}

function test_pinned_cli_errors_match_only_expected_operation_and_code { #@test
    # Verbatim AWS CLI 2.43.3 stderr from a local, authored empty HTTP 404 response
    # on 2026-12-07, with AWS_MAX_ATTEMPTS=3 and then 1. No AWS service was used.
    # The legacy CLI equivalent and negative examples below are authored cases.
    local ordinary retry legacy
    ordinary=$'\naws: [ERROR]: An error occurred (404) when calling the HeadObject operation: Not Found\n'
    retry=$'\naws: [ERROR]: An error occurred (404) when calling the HeadObject operation (reached max retries: 0): Not Found\n'
    legacy=$'\nAn error occurred (404) when calling the HeadObject operation: Not Found\n'

    run -0 match_cli_error "$ordinary" HeadObject NotFound 404
    run -0 match_cli_error "$retry" HeadObject 404
    run -0 match_cli_error "$legacy" HeadObject 404
    run -1 match_cli_error "$ordinary" PutObject 404
    run -1 match_cli_error "$ordinary" HeadObject 403
    run -1 match_cli_error "An error occurred (AccessDenied) when calling the HeadObject operation: $ordinary" HeadObject 404
    run -1 match_cli_error 'aws: [ERROR]: An error occurred (404) when calling the HeadObject operation (reached max retries: bad): Not Found' HeadObject 404
    run -1 match_cli_error '{"Code":"404","Message":"Not Found"}' HeadObject 404
}

function test_aws_api_controls_error_format_without_changing_arguments { #@test
    local cli="$BATS_TEST_TMPDIR/aws"
    cat > "$cli" <<'CLI'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$AWS_CLI_ERROR_FORMAT" "$AWS_RETRY_MODE" "$AWS_MAX_ATTEMPTS" "$AWS_IGNORE_CONFIGURED_ENDPOINT_URLS" "$@"
CLI
    chmod 0755 "$cli"
    # These arguments belong to the child Bash.
    # shellcheck disable=SC2016
    run -0 --separate-stderr env AWS_CLI_ERROR_FORMAT=json bash -euo pipefail -c '
        source "$1"
        HOST_AWS_CLI=$2
        AWS_RUN_REGION=ap-northeast-1
        AWS_CALL_ATTEMPTS=1 aws_api s3api head-object --bucket ami-test-bucket --key "fixture key"
        [[ $AWS_CLI_ERROR_FORMAT == json ]]
    ' aws-api-test "$PROJECT/lib/aws.sh" "$cli"
    [[ -z $stderr && $output == $'legacy\nstandard\n1\ntrue\n--region\nap-northeast-1\n--output\njson\n--no-cli-pager\n--cli-connect-timeout\n15\n--cli-read-timeout\n90\ns3api\nhead-object\n--bucket\nami-test-bucket\n--key\nfixture key' ]]
}

function test_multipart_two_part_retry_skips_journaled_verified_part { #@test
    truncate -s $((64 * 1024 * 1024 + 17)) -- "$DISK"
    run '!' --separate-stderr release_response upload second-part-fails
    [[ $status -ne 0 ]]
    jq -e '.multipart.parts | keys == ["1"]' "$STATE"
    run -0 --separate-stderr release_response upload
    [[ $status -eq 0 ]]
    jq -e '.upload_verified == true and .multipart.state == "completed"' "$STATE"
    jq -e 'length == 1' <<< "$(release_calls create-multipart-upload)"
    jq -e '[.[] | .[index("--part-number") + 1]] == ["1", "2", "2"]' <<< "$(release_calls upload-part)"
}

function test_lost_completion_reconciles_without_another_upload { #@test
    run '!' --separate-stderr release_response upload lost-complete-response
    [[ $status -ne 0 ]]
    jq -e '.multipart.state == "in_progress"' "$STATE"
    run -0 --separate-stderr release_response upload
    [[ $status -eq 0 ]]
    jq -e '.multipart.state == "reconciled"' "$STATE"
    jq -e 'length == 1' <<< "$(release_calls complete-multipart-upload)"
}

function test_conditional_write_competitor_requires_exact_head_and_releases_our_upload { #@test
    run -0 --separate-stderr release_response upload competing-object
    [[ $status -eq 0 ]]
    jq -e '.upload_verified == true' "$STATE"
    jq -e 'length == 1' <<< "$(release_calls abort-multipart-upload)"
}

function test_consistent_object_handles_old_head_output_without_checksum_type { #@test
    run -0 --separate-stderr release_response upload legacy-head-shape
    [[ $status -eq 0 ]]
    jq -e '.upload_verified == true' "$STATE"
}

function test_default_s3_prefix_rejects_a_journal_with_another_key { #@test
    run -0 --separate-stderr release_response upload
    jq -e '.object_key | startswith("iso-to-ec2-ami/test-run/")' "$STATE"
    update_json "$STATE" '.object_key |= sub("^iso-to-ec2-ami/"; "another-prefix/")'
    : > "$CALLS"
    run -1 --separate-stderr release_response upload
    [[ $stderr == *'AWS state belongs to another run, configuration, or artifact.'* ]]
    jq -e 'length == 0' <<< "$(release_calls head-object)"
}

function test_explicit_custom_s3_prefix_is_preserved { #@test
    update_json "$CONFIG" '.aws.prefix = "images/custom/"'
    run -0 --separate-stderr release_response upload
    jq -e '.object_key | startswith("images/custom/test-run/")' "$STATE"
}

function test_mismatch_in_server_part_checksum_prevents_completion { #@test
    run '!' --separate-stderr release_response upload bad-part-checksum
    [[ $status -ne 0 ]]
    jq -e 'length == 0' <<< "$(release_calls complete-multipart-upload)"
    run -0 --separate-stderr release_response abort
    [[ $status -eq 0 ]]
    jq -e '.multipart.state == "aborted"' "$STATE"
    run '!' --separate-stderr release_response abort
    [[ $status -ne 0 ]]
    jq -e 'length == 1' <<< "$(release_calls abort-multipart-upload)"
}

function test_mismatch_in_complete_object_keeps_import_unverified { #@test
    run '!' --separate-stderr release_response upload bad-composite
    [[ $status -ne 0 && $stderr == *'Import blocked'* ]]
    jq -e '.upload_verified == false' "$STATE"
}

function test_409_releases_journaled_attempt_before_reusing_key { #@test
    run '!' --separate-stderr release_response upload complete-409
    [[ $status -ne 0 ]]
    jq -e '.multipart.state == "aborted"' "$STATE"
    run -0 --separate-stderr release_response upload
    [[ $status -eq 0 ]]
    jq -e 'length == 2' <<< "$(release_calls create-multipart-upload)"
}

function test_ambiguous_initiation_does_not_reissue_or_abort_unowned_ids { #@test
    run '!' --separate-stderr release_response upload initiate-ambiguous
    [[ $status -ne 0 ]]
    run '!' --separate-stderr release_response upload
    [[ $status -ne 0 ]]
    jq -e 'length == 1' <<< "$(release_calls create-multipart-upload)"
    run '!' --separate-stderr release_response abort unknown-id
    [[ $status -ne 0 ]]
    jq -e 'length == 0' <<< "$(release_calls abort-multipart-upload)"
    run -0 --separate-stderr release_response abort
    [[ $status -eq 0 ]]
    jq -e '.multipart.state == "aborted"' "$STATE"
}

function test_register_permission_check_uses_identical_arguments_and_verifies_attributes { #@test
    update_json "$CONFIG" '.aws.image = {imds_support:"v2.0",tpm_support:"v2.0",record_component_versions:true}'
    update_json "$PROFILE" '.guest.identity_version = "1.3"'
    cat > "$BATS_TEST_TMPDIR/guest-evidence.json" <<'JSON'
{"kernel_release":"6.18.64-1.1.azl4.x86_64","ena_abi":{"module_version":"2.18.0g"},"ssm_service":{"active":true,"installed_version":"3.3.5828.0"}}
JSON
    run -0 --separate-stderr release_response register
    [[ $status -eq 0 ]]
    jq -e 'length == 2 and .[0] == (.[1] + ["--dry-run"])' <<< "$(release_calls register-image)"
    jq -e '.ami_available == true and .ami_name == "iso-to-ec2-ami-test-1.3-test-run"
        and ([.image_tags[].Key] | unique) ==
            ["BuildRunId","EnaModuleVersion","GuestProfile","KernelRelease","Name","SsmAgentVersion"]
        and any(.image_tags[]; .Key == "Name" and .Value == "iso-to-ec2-ami-test-1.3-test-run")
        and any(.image_tags[]; .Key == "GuestProfile" and .Value == "test/1")' "$STATE"
    run -0 --separate-stderr release_response register
    [[ $status -eq 0 ]]
    jq -e 'length == 2' <<< "$(release_calls register-image)"
}

function test_register_resume_rejects_saved_name_or_tags_from_another_run { #@test
    local saved calls
    run '!' --separate-stderr release_response register deny-register
    saved=$(< "$STATE")
    calls=$(release_calls register-image | jq 'length')
    update_json "$STATE" '.ami_name = "another-name-test-run"'
    run -1 --separate-stderr release_response register
    [[ $stderr == *'Saved AMI name or tags do not match this run.'* ]]
    printf '%s\n' "$saved" > "$STATE"
    update_json "$STATE" '.image_tags |= map(select(.Key == "BuildRunId"))'
    run -1 --separate-stderr release_response register
    [[ $stderr == *'Saved AMI name or tags do not match this run.'* ]]
    printf '%s\n' "$saved" > "$STATE"
    update_json "$STATE" 'del(.image_tags)'
    run -1 --separate-stderr release_response register
    [[ $stderr == *'Saved AMI name or tags do not match this run.'* ]]
    jq -e --argjson calls "$calls" 'length == $calls' <<< "$(release_calls register-image)"
}

function test_s3_bucket_constraints_reject_invalid_names_before_aws_calls { #@test
    local bucket
    for bucket in 192.168.1.2 invalid..bucket xn--bucket invalid--x-s3; do
        update_json "$CONFIG" ".aws.bucket = \"$bucket\""
        run -1 --separate-stderr release_response upload
        [[ $stderr == *'Invalid .aws'* && ! -e $CALLS ]]
    done
}

function test_register_rejects_manifest_from_different_profile_before_aws_calls { #@test
    update_json "$PROFILE" '.id = "other/1"'
    run -1 --separate-stderr release_response register
    [[ $stderr == *"Artifact does not match the profile ID"* && ! -e $CALLS ]]
}

function test_register_permission_denial_prevents_mutation { #@test
    run '!' --separate-stderr release_response register deny-register
    [[ $status -ne 0 && $stderr == *UnauthorizedOperation* ]]
    jq -e 'length == 1 and (.[0] | index("--dry-run") != null)' <<< "$(release_calls register-image)"
}

function test_register_dry_run_zero_is_not_assumed_to_be_permission_success { #@test
    run '!' --separate-stderr release_response register dry-run-false-success
    [[ $status -ne 0 ]]
    jq -e 'length == 1' <<< "$(release_calls register-image)"
    jq -e 'has("ami_id") and .ami_id == null' "$STATE"
}

function test_register_readback_rejects_missing_requested_metadata { #@test
    update_json "$CONFIG" '.aws.image = {imds_support:"v2.0"}'
    run '!' --separate-stderr release_response register wrong-imds
    [[ $status -ne 0 ]]
    jq -e '.ami_available == false' "$STATE"
}

function test_legacy_bios_tpm_is_rejected_before_aws_calls { #@test
    update_json "$CONFIG" '.aws.image = {tpm_support:"v2.0"}'
    update_json "$PROFILE" '.vm.firmware = "bios" | .target += {boot_mode:"legacy-bios",bios_reason:"fixture"}'
    run '!' --separate-stderr release_response register
    [[ $status -ne 0 && $stderr == *'requires a UEFI artifact'* ]]
    [[ ! -e $CALLS ]]
}
