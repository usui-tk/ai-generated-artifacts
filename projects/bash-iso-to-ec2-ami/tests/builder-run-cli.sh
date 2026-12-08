#!/usr/bin/env bash
# Purpose: Run complete Bats CLI coverage and validate its TAP and JUnit results.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, Python 3.9+, and GNU coreutils.
# Usage examples: bash tests/run-all.sh --tier builder-cli --require-no-skips
# Known limitations: Retained reports require a directory outside the checkout.
# AI generation info: OpenAI Codex, 2026-12-07.

set -uo pipefail
export LC_ALL=C

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
readonly TEST_DIR
# shellcheck source=lib/harness-lib-assert.sh
source "$TEST_DIR/lib/harness-lib-assert.sh"

# shellcheck source=lib/harness-lib-bats.sh
source "$TEST_DIR/lib/harness-lib-bats.sh"

bats_run_tier builder-cli builder-test-cli.bats
