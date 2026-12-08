#!/usr/bin/env bash
# Purpose: Run the migrated Bats regression cases with an outer AWS CLI guard.
# Prerequisites: Bash 4.4+, pinned Bats-core, Python 3.9+, and TESTING.md fixtures.
# Usage examples: bash tests/run-all.sh --tier regression --require-no-skips
# Known limitations: Signed fixture and namespace availability affect some cases.
# AI generation info: OpenAI Codex, 2026-12-07.

set -uo pipefail
export LC_ALL=C

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
readonly TEST_DIR
# shellcheck source=lib/harness-lib-assert.sh
source "$TEST_DIR/lib/harness-lib-assert.sh"
# shellcheck source=lib/harness-lib-mock.sh
source "$TEST_DIR/lib/harness-lib-mock.sh"
# shellcheck source=lib/harness-lib-bats.sh
source "$TEST_DIR/lib/harness-lib-bats.sh"

main() (
    local workspace
    workspace=$(mktemp -d -- /tmp/iso-ami-regression.XXXXXX) || {
        t_fail 'regression could not create an isolated AWS guard directory'
        t_done
        exit
    }
    trap 'rm -rf -- "$workspace"' EXIT
    mock_setup "$workspace"
    mock_cmd aws 'exit 99'
    export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null
    export AWS_EC2_METADATA_DISABLED=true PYTHONDONTWRITEBYTECODE=1
    bats_run_tier regression
)

main "$@"
