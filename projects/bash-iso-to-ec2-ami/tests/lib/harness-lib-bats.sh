#!/usr/bin/env bash
# shellcheck shell=bash
# Purpose: Execute complete Bats suites through the canonical test harness.
# Prerequisites: Bash 4.4+, Python 3.9+, Bats-core 1.14.0, and the assertion library.
# Usage examples: bats_run_tier builder-cli builder-test-cli.bats
# Known limitations: Relative report paths resolve from the caller's working directory.
# AI generation info: OpenAI Codex, 2026-12-07.

bats_run_suite() {
    local tier=$1 bats_path=$2 suite=$3 output=$4
    local summary rc=0 passes failures skips
    # Prevent inherited options from altering focus handling or the report name.
    env -u BATS_NO_FAIL_FOCUS_RUN -u BATS_REPORT_FILENAME TMPDIR=/tmp \
        "$bats_path" --formatter tap --report-formatter junit --output "$output" \
        --print-output-on-failure "$TEST_DIR/$suite" \
        > "$output/report.tap" 2> "$output/stderr.log" || rc=$?
    if ! cat -- "$output/report.tap" "$output/stderr.log"; then
        t_fail "$tier could not read the captured Bats output"
    fi
    if summary=$(python3 "$TEST_DIR/harness_tool_bats_report.py" validate "$output" "$rc" --suite "$suite"); then
        read -r passes failures skips <<< "$summary"
        T_PASS=$((T_PASS + passes))
        T_FAIL=$((T_FAIL + failures))
        T_SKIP=$((T_SKIP + skips))
    else
        t_fail "$tier Bats execution and report integrity check failed"
    fi
}

bats_run_tier() (
    local tier=$1 bats_path version report_root workspace suite_list suite output
    local -a suites=()
    shift
    if ! bats_path=$(type -P bats); then
        t_skip "$tier needs Bats-core 1.14.0 on PATH"
    elif ! version=$("$bats_path" --version 2>&1); then
        t_fail "$tier could not read the Bats version: $version"
    elif [[ $version != 'Bats 1.14.0' ]]; then
        t_skip "$tier needs Bats-core 1.14.0 (found $version)"
    elif ! command -v python3 >/dev/null; then
        t_fail "$tier needs Python 3 to validate Bats results"
    elif ! report_root=$(python3 "$TEST_DIR/harness_tool_bats_report.py" report-root -- "${ISO_AMI_TEST_REPORT_DIR:-/tmp}"); then
        t_fail "$tier could not resolve the report directory"
    elif ! mkdir -p -- "$report_root" || ! workspace=$(mktemp -d -- "$report_root/iso-ami-bats.XXXXXX"); then
        t_fail "$tier could not create an isolated report directory"
    else
        if [[ -n ${ISO_AMI_TEST_REPORT_DIR:-} ]]; then
            printf 'Bats reports: %s\n' "$workspace"
        else
            trap 'rm -rf -- "$workspace"' EXIT
        fi
        if (( $# )); then
            suites=("$@")
        elif suite_list=$(python3 "$TEST_DIR/harness_tool_bats_report.py" suites "$tier"); then
            mapfile -t suites <<< "$suite_list"
        else
            t_fail "$tier could not read its Bats case inventory"
        fi
        for suite in "${suites[@]}"; do
            output=$workspace
            if (( ${#suites[@]} > 1 )); then
                output="$workspace/${suite%.bats}"
                if ! mkdir -- "$output"; then
                    t_fail "$tier could not create the report directory for $suite"
                    continue
                fi
                printf 'Bats suite: %s\n' "$suite"
            fi
            bats_run_suite "$tier" "$bats_path" "$suite" "$output"
        done
    fi
    if [[ $tier == regression && -s ${MOCK_LOG:-/dev/null} ]]; then
        t_fail 'regression a test reached the outer AWS guard instead of its own mock'
    fi
    t_done
)
