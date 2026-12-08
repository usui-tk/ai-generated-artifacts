#!/usr/bin/env bats
# Purpose: Exercise the entry point, public profile IDs, and AWS approval guards.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, and the shipped project files.
# Usage examples: bash tests/run-all.sh --tier builder-cli --require-no-skips
# Known limitations: Command shims exercise the CLI without AWS or QEMU.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    # Bats assigns these variables when run captures the two streams.
    status=255 output='' stderr=''
    BUILDER="$BATS_TEST_DIRNAME/../build-iso-to-ec2-ami.sh"
    # shellcheck source=lib/harness-lib-mock.sh
    source "$BATS_TEST_DIRNAME/lib/harness-lib-mock.sh"
    mock_setup "$BATS_TEST_TMPDIR"
    mock_cmd aws 'exit 99'
    mock_cmd qemu-system-x86_64 'exit 99'
    unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE
    unset AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI
    export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null
    export AWS_EC2_METADATA_DISABLED=true
}

teardown() {
    if [[ ! -f ${MOCK_LOG:-} ]]; then
        printf '%s\n' 'Missing command spy log.' >&2
        return 1
    fi
    if [[ -s $MOCK_LOG ]]; then
        printf '%s\n' 'Unexpected external command invocation:' >&2
        cat -- "$MOCK_LOG" >&2
        return 1
    fi
}

# bats test_tags=cli,CLI-HELP
function cli_help { #@test
    run --separate-stderr bash "$BUILDER" --help
    [[ $status -eq 0 ]]
    [[ $output =~ Usage:[[:space:]].*build-iso-to-ec2-ami[.]sh ]]
    [[ -z $stderr ]]
}

# bats test_tags=cli,CLI-VERSION
function cli_version { #@test
    run --separate-stderr bash "$BUILDER" --version
    [[ $status -eq 0 ]]
    [[ $output =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]]
    [[ -z $stderr ]]
}

# bats test_tags=cli,CLI-GUEST-CATALOG
function cli_guest_catalog { #@test
    run --separate-stderr bash "$BUILDER" profiles
    [[ $status -eq 0 ]]
    [[ $'\n'$output$'\n' == *$'\nazure-linux/4.0\n'* ]]
    [[ $'\n'$output$'\n' == *$'\noracle-linux/10\n'* ]]
    [[ $'\n'$output$'\n' == *$'\nphoton-os/5.0\n'* ]]
    [[ -z $stderr ]]
}

# bats test_tags=cli,CLI-HOST-CATALOG
function cli_host_catalog { #@test
    run --separate-stderr bash "$BUILDER" host-profiles
    [[ $status -eq 0 ]]
    [[ $'\n'$output$'\n' == *$'\namazon-linux/2023\n'* ]]
    [[ $'\n'$output$'\n' == *$'\namazon-linux/2027\n'* ]]
    [[ -z $stderr ]]
}

assert_apply_rejected() {
    local action=$1
    run --separate-stderr bash "$BUILDER" "$action"
    [[ $status -eq 1 ]]
    [[ -z $output ]]
    [[ $stderr == *"$action requires --apply"* ]]
}

# bats test_tags=cli,CLI-ABORT-NO-APPLY
function cli_abort_no_apply { #@test
    assert_apply_rejected abort-upload
}

# bats test_tags=cli,CLI-PUBLISH-NO-APPLY
function cli_publish_no_apply { #@test
    assert_apply_rejected publish
}

# bats test_tags=cli,CLI-SMOKE-NO-APPLY
function cli_smoke_no_apply { #@test
    assert_apply_rejected smoke
}
