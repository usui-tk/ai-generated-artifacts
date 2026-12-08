#!/usr/bin/env bash
# Purpose: Validate script syntax, interpreter declarations and executable modes.
# Prerequisites: Bash 4.4+, Python 3.9+, sh, find, sort and awk. Git checks the index when present.
# Usage examples: bash tests/run-all.sh --tier static-syntax
# Known limitations: The probe is parsed without running its commands.
# AI generation info: OpenAI Codex, 2026-12-07.

set -uo pipefail

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
readonly TEST_DIR
PROJECT="$(cd -- "$TEST_DIR/.." && pwd -P)" || exit 1
readonly PROJECT
# shellcheck source=lib/harness-lib-assert.sh
source "$TEST_DIR/lib/harness-lib-assert.sh"
# shellcheck source=lib/harness-lib-heredoc.sh
source "$TEST_DIR/lib/harness-lib-heredoc.sh"

main() {
    local index file output probe rc
    index=$(mktemp) || { t_fail 'static-syntax could not allocate a file list'; t_done; return; }
    trap 'rm -f -- "$index"' RETURN
    if ! find "$PROJECT" -type f \( -name '*.sh' -o -name '*.bats' \) -print0 | LC_ALL=C sort -z > "$index"; then
        t_fail 'static-syntax could not enumerate Bash files'
        t_done
        return
    fi
    while IFS= read -r -d '' file; do
        rc=0
        output=$(bash -n -- "$file" 2>&1) || rc=$?
        assert_rc 0 "$rc" "static-syntax bash -n ${file#"$PROJECT"/}"
        if (( rc != 0 )); then printf '%s\n' "$output"; fi
    done < "$index"
    if probe=$(extract_heredoc PROBE "$PROJECT/lib/aws-smoke.sh") && [[ -n $probe ]]; then
        rc=0
        output=$(sh -n <<< "$probe" 2>&1) || rc=$?
        assert_rc 0 "$rc" 'static-syntax sh -n lib/aws-smoke.sh embedded PROBE'
        if (( rc != 0 )); then printf '%s\n' "$output"; fi
    else
        t_fail 'static-syntax could not locate lib/aws-smoke.sh embedded PROBE'
    fi
    rc=0
    output=$(python3 "$TEST_DIR/static_tool_source_modes.py" 2>&1) || rc=$?
    assert_rc 0 "$rc" 'static-syntax source shebangs and executable modes'
    [[ -z $output ]] || printf '%s\n' "$output"
    t_done
}

main "$@"
