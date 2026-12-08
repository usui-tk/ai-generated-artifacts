#!/usr/bin/env bash
# Purpose: Exercise Bats runner result and prerequisite failure modes offline.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, Python 3.9+, and GNU coreutils.
# Usage examples: bash tests/run-all.sh --tier harness-gate --require-no-skips
# Known limitations: The gate scenarios run against generated reports and a local Bats stub.
# AI generation info: OpenAI Codex, 2026-12-07.

set -uo pipefail

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
readonly TEST_DIR
# shellcheck source=lib/harness-lib-assert.sh
source "$TEST_DIR/lib/harness-lib-assert.sh"

# shellcheck source=lib/harness-lib-bats.sh
source "$TEST_DIR/lib/harness-lib-bats.sh"

bats_run_tier harness-gate harness-test-gate.bats
