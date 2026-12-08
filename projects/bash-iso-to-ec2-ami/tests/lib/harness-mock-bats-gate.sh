#!/usr/bin/env bash
# Purpose: Supply deterministic Bats version, report and exit status fixtures.
# Prerequisites: Bash 4.4+, GNU coreutils and a gate test fixture directory.
# Usage examples: Invoke through tests/harness-test-gate.bats in an isolated PATH.
# Known limitations: Supports only the expected builder-cli runner interface.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail

main() {
    if [[ $# == 1 && $1 == --version ]]; then
        printf '%s\n' "${GATE_TEST_VERSION:-Bats 1.14.0}"
        return "${GATE_TEST_VERSION_RC:-0}"
    fi

    if [[ $# != 8 || $1 != --formatter || $2 != tap || $3 != --report-formatter ||
          $4 != junit || $5 != --output || $7 != --print-output-on-failure ||
          ${8##*/} != builder-test-cli.bats ]]; then
        printf 'Unexpected Bats test runner arguments: %q\n' "$@" >&2
        return 99
    fi
    if [[ ${BATS_NO_FAIL_FOCUS_RUN+x} || ${BATS_REPORT_FILENAME+x} || ${TMPDIR-} != /tmp ]]; then
        printf '%s\n' 'Unexpected inherited Bats options or temporary directory.' >&2
        return 99
    fi

    local fixture=$GATE_TEST_FIXTURE output=$6
    if [[ -e $output/report.xml ]]; then
        printf '%s\n' 'Report location is not fresh.' >&2
        return 99
    fi
    if [[ -f $fixture/report.xml ]]; then
        cp -- "$fixture/report.xml" "$output/report.xml"
    fi
    cat -- "$fixture/report.tap"
    return "${GATE_TEST_RC:-0}"
}

main "$@"
