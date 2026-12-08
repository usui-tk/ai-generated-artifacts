#!/usr/bin/env bats
# Purpose: Verify the native and locked AWS CLI v2 paths without contacting AWS.
# Prerequisites: Bats-core 1.14.0 and the AWS CLI fixtures described in TESTING.md.
# Usage examples: bats tests/aws-test-cli.bats
# Known limitations: Native package tests use local package-manager and RPM fixtures.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    status=0 output='' stderr=''
    PROJECT=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    INSTALLER="$PROJECT/tools/install-awscli-zip.sh"
    MODEL_CHECK="$PROJECT/tools/check-awscli-model.sh"
    LOCK="$PROJECT/config/aws-cli-zip.lock.json"
}

prepare_native_cli() {
    FIXTURE_BIN="$BATS_TEST_TMPDIR/bin"
    mkdir -p -- "$FIXTURE_BIN"
    export CLI_TEST_PROGRAM="$BATS_TEST_TMPDIR/vendor-cli"
    export CLI_TEST_CALLS="$BATS_TEST_TMPDIR/calls"
    export CLI_TEST_OWNER=awscli-2 CLI_TEST_FILE_VERIFY=0 CLI_TEST_REPORT=2.38.0 CLI_TEST_ARCH=noarch
    export PATH="$FIXTURE_BIN:$PATH"
    cat > "$CLI_TEST_PROGRAM" <<'STUB'
#!/bin/bash
printf '%s\n' "$0" >> "$CLI_TEST_CALLS"
printf 'aws-cli/%s Python/3.9.25\n' "$CLI_TEST_REPORT"
STUB
    ln -s -- "$CLI_TEST_PROGRAM" "$FIXTURE_BIN/aws"
    cat > "$FIXTURE_BIN/rpm" <<'STUB'
#!/bin/bash
case "$1" in
    -q) name=awscli-2 ;;
    -qf)
        [[ ${@: -1} == "$CLI_TEST_PROGRAM" ]] || exit 56
        name=$CLI_TEST_OWNER
        ;;
    -V) exit "$CLI_TEST_FILE_VERIFY" ;;
    *) exit 57 ;;
esac
printf '%s\n0\n2.38.0\n1.amzn2023.0.1\n%s\n' "$name" "$CLI_TEST_ARCH"
STUB
    chmod +x -- "$CLI_TEST_PROGRAM" "$FIXTURE_BIN/rpm"
}

probe_native_cli() {
    # The child Bash expands its own $1 to source the library.
    # shellcheck disable=SC2016
    run -0 --separate-stderr bash -euc 'source "$1"; aws_cli_native_probe awscli-2' \
        _ "$PROJECT/lib/aws-cli.sh"
    [[ $status -eq 0 ]]
}

function test_runs_canonical_package_path { #@test
    prepare_native_cli
    probe_native_cli
    jq -e --arg observed "$FIXTURE_BIN/aws" --arg resolved "$CLI_TEST_PROGRAM" '
        .ready == true and .observed_path == $observed and .resolved_path == $resolved
        and .package_nevra == "awscli-2-0:2.38.0-1.amzn2023.0.1.noarch"
    ' <<< "$output"
    [[ $(cat -- "$CLI_TEST_CALLS") == "$CLI_TEST_PROGRAM" ]]
}

function test_package_identity_mismatch_prevents_execution { #@test
    prepare_native_cli
    export CLI_TEST_OWNER=foreign-aws-cli
    probe_native_cli
    jq -e '.ready == false and .blockers == ["aws-cli-native-executable-rpm-mismatch"]
        and .terminal_owner == "foreign-aws-cli"' <<< "$output"
    [[ ! -e $CLI_TEST_CALLS ]]
}

function test_package_integrity_mismatch_prevents_execution { #@test
    prepare_native_cli
    export CLI_TEST_FILE_VERIFY=1
    probe_native_cli
    jq -e '.ready == false and .blockers == ["aws-cli-native-rpm-verification-failed"]' <<< "$output"
    [[ ! -e $CLI_TEST_CALLS ]]
}

function test_version_output_must_match_package_version { #@test
    prepare_native_cli
    export CLI_TEST_REPORT=2.43.3
    probe_native_cli
    jq -e '.ready == false and .v2 == true and .blockers == ["aws-cli-native-version-mismatch"]' <<< "$output"
}

function test_foreign_rpm_architecture_prevents_execution { #@test
    prepare_native_cli
    export CLI_TEST_ARCH=aarch64
    probe_native_cli
    jq -e '.ready == false and .blockers == ["aws-cli-native-rpm-identity-invalid"]' <<< "$output"
    [[ ! -e $CLI_TEST_CALLS ]]
}

function test_verify_only_rejects_changed_input { #@test
    local file
    while IFS= read -r file; do
        printf 'not an official artifact\n' > "$BATS_TEST_TMPDIR/$file"
    done < <(jq -r '.archive.filename, .signature.filename' "$LOCK")
    run '!' --separate-stderr bash "$INSTALLER" --fixtures "$BATS_TEST_TMPDIR" --verify-only
    [[ $status -ne 0 && $stderr == *'does not match the release lock'* ]]
}

function test_verify_actual_aws_detached_signature_when_fixtures_are_provided { #@test
    local version
    [[ -n ${ISO_AMI_AWSCLI_ZIP_FIXTURES:-} ]] || skip 'set ISO_AMI_AWSCLI_ZIP_FIXTURES to the signed AWS ZIP fixture directory'
    version=$(jq -er '.version' "$LOCK")
    run -0 --separate-stderr bash "$INSTALLER" --fixtures "$ISO_AMI_AWSCLI_ZIP_FIXTURES" --verify-only
    [[ $status -eq 0 && $output == *"Verified AWS CLI v$version"* ]]
}

function test_missing_model_fields_block_readiness_and_leave_no_credentials { #@test
    local executable="$BATS_TEST_TMPDIR/aws-mock"
    cat > "$executable" <<'STUB'
#!/bin/bash
set -eu
[[ ! -v AWS_ACCESS_KEY_ID && ! -v AWS_SESSION_TOKEN ]]
[[ $AWS_EC2_METADATA_DISABLED == true && $AWS_SHARED_CREDENTIALS_FILE == /dev/null ]]
if [[ $1 == --version ]]; then
    printf 'aws-cli/2.43.3 Python/3.14.10\n'
    exit 0
fi
[[ ${@: -2:1} == --generate-cli-skeleton && ${@: -1} == input ]]
printf '{"Body":null}\n'
STUB
    chmod +x -- "$executable"
    run '!' --separate-stderr env AWS_ACCESS_KEY_ID=test-only AWS_SESSION_TOKEN=test-only \
        bash "$MODEL_CHECK" "$executable"
    [[ $status -ne 0 ]]
    jq -e '.ready == false and .requests_sent == false and all(.operations[]; .modeled == true)
        and (first(.operations[] | select(.operation == "complete-multipart-upload")).missing_fields
            | index("IfNoneMatch") != null and index("MultipartUpload.Parts.0.ChecksumSHA256") != null)
        and (first(.operations[] | select(.operation == "put-object")).missing_fields | index("Body") == null)' \
        <<< "$output"
}
