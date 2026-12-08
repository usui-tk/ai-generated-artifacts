#!/usr/bin/env bash
# Purpose: Run ShellCheck's default and explicit style gates on Bash and Bats sources.
# Prerequisites: Bash 4.4+, find, sort and ShellCheck.
# Usage examples: bash tests/run-all.sh --tier static-shellcheck --require-no-skips
# Known limitations: Exploratory runs report a skip when ShellCheck is absent.
# AI generation info: OpenAI Codex, 2026-12-07.

set -uo pipefail

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
readonly TEST_DIR
PROJECT="$(cd -- "$TEST_DIR/.." && pwd -P)" || exit 1
readonly PROJECT
# shellcheck source=lib/harness-lib-assert.sh
source "$TEST_DIR/lib/harness-lib-assert.sh"

main() {
    if ! command -v shellcheck >/dev/null; then
        t_skip 'static-shellcheck ShellCheck unavailable. Install it before the commit gate.'
        t_done
        return
    fi
    local mode index output rc
    local -a files=() flags=()
    index=$(mktemp) || { t_fail 'static-shellcheck could not allocate a file list'; t_done; return; }
    trap 'rm -f -- "$index"' RETURN
    if ! find "$PROJECT" -type f \( -name '*.sh' -o -name '*.bats' \) -print0 | LC_ALL=C sort -z > "$index"; then
        t_fail 'static-shellcheck could not enumerate Bash files'
        t_done
        return
    fi
    mapfile -d '' -t files < "$index"
    if (( ${#files[@]} == 0 )); then
        t_fail 'static-shellcheck found no Bash files'
        t_done
        return
    fi
    shellcheck --version
    for mode in default style; do
        flags=()
        if [[ $mode == style ]]; then flags=(-S style); fi
        rc=0
        output=$(cd -- "$PROJECT" && env -u SHELLCHECK_OPTS shellcheck -x -P "$PROJECT" "${flags[@]}" -- "${files[@]}" 2>&1) || rc=$?
        assert_rc 0 "$rc" "static-shellcheck ShellCheck $mode (${#files[@]} files)"
        if [[ -n $output ]]; then printf '%s\n' "$output"; fi
    done
    t_done
}

main "$@"
