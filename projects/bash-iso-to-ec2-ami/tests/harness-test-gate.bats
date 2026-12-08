#!/usr/bin/env bats
# Purpose: Verify the actual builder-cli Bats adapter and strict aggregate gate offline.
# Prerequisites: Bats-core 1.14.0, Python 3.9+ and GNU coreutils.
# Usage examples: bash tests/run-all.sh --tier harness-gate --require-no-skips
# Known limitations: A local executable supplies synthetic TAP and JUnit reports.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    # Bats assigns these values after each run invocation.
    status=255 output='' stderr=''
    GATE_ROOT=$(mktemp -d /tmp/iso-ami-harness-gate-XXXXXX)
    GATE_TOOLS=$GATE_ROOT/bin
    GATE_FIXTURE=$GATE_ROOT/fixture
    GATE_REPORTS="$GATE_ROOT/retained reports"
    GATE_BATS=$GATE_TOOLS/bats
    GATE_OPTIONS=()
    GATE_IDS=(cli_help cli_version cli_guest_catalog cli_host_catalog
              cli_abort_no_apply cli_publish_no_apply cli_smoke_no_apply)
    declare -gA GATE_STATES=()
    mkdir -- "$GATE_TOOLS" "$GATE_FIXTURE"
    local name executable
    for name in bash basename cat cp dirname env mkdir mktemp python3 rm; do
        executable=$(type -P "$name")
        [[ -x $executable ]]
        ln -s -- "$executable" "$GATE_TOOLS/$name"
    done
    cp -- "$BATS_TEST_DIRNAME/lib/harness-mock-bats-gate.sh" "$GATE_BATS"
    chmod +x -- "$GATE_BATS"
}

teardown() {
    if [[ -n ${GATE_ROOT:-} ]]; then
        rm -rf -- "$GATE_ROOT"
    fi
}

# Emit fixture data only. The shipped validator owns TAP and JUnit verdicts.
gate_write_reports() {
    local id state failures=0 errors=0 skipped=0 index=0 verdict annotation
    for id in "${GATE_IDS[@]}"; do
        case ${GATE_STATES[$id]:-pass} in
            failure) failures=$((failures + 1)) ;;
            error) errors=$((errors + 1)) ;;
            skipped) skipped=$((skipped + 1)) ;;
        esac
    done
    printf '1..%d\n' "${#GATE_IDS[@]}" > "$GATE_FIXTURE/report.tap"
    {
        printf '<testsuites><testsuite name="builder-test-cli.bats" tests="%d" failures="%d" errors="%d" skipped="%d">\n' \
            "${#GATE_IDS[@]}" "$failures" "$errors" "$skipped"
        for id in "${GATE_IDS[@]}"; do
            state=${GATE_STATES[$id]:-pass}
            printf '<testcase classname="builder-test-cli.bats" name="%s">' "$id"
            if [[ $state != pass ]]; then
                printf '<%s/>' "$state"
            fi
            printf '</testcase>\n'
            verdict=ok
            annotation=''
            case $state in
                error|failure) verdict='not ok' ;;
                skipped) annotation=' # skip probe' ;;
            esac
            index=$((index + 1))
            printf '%s %d %s%s\n' "$verdict" "$index" "$id" "$annotation" >> "$GATE_FIXTURE/report.tap"
        done
        printf '</testsuite></testsuites>\n'
    } > "$GATE_FIXTURE/report.xml"
}

gate_exec() (
    cd -- "$GATE_ROOT" || exit 1
    timeout 20s env -i PATH="$GATE_TOOLS" HOME="$GATE_ROOT" LC_ALL=C \
        ISO_AMI_TEST_REPORT_DIR="$GATE_REPORTS" GATE_TEST_FIXTURE="$GATE_FIXTURE" \
        "${GATE_OPTIONS[@]}" "$@"
)

gate_expect() {
    local expected_status=$1 counters=$2 diagnostic=${3:-} mode=${4:-strict}
    local -a arguments=("$GATE_TOOLS/bash" "$BATS_TEST_DIRNAME/run-all.sh" --tier builder-cli)
    if [[ $mode == strict ]]; then
        arguments+=(--require-no-skips)
    fi
    run --separate-stderr gate_exec "${arguments[@]}"
    if [[ $status != "$expected_status" || $output != *"## RESULT $counters"* ||
          ( -n $diagnostic && $output$stderr != *"$diagnostic"* ) ]]; then
        printf 'Expected exit %s, counters %s and diagnostic %q\n' "$expected_status" "$counters" "$diagnostic" >&2
        printf 'Actual exit %s\nstdout:\n%s\nstderr:\n%s\n' "$status" "$output" "$stderr" >&2
        return 1
    fi
}

function test_exact_suite_passes_and_retains_fresh_reports { #@test
    gate_write_reports
    GATE_OPTIONS=(BATS_NO_FAIL_FOCUS_RUN=1 BATS_REPORT_FILENAME=../stray.xml TMPDIR=/invalid)
    gate_expect 0 'pass=7 fail=0 skip=0' 'Bats reports:'
    gate_expect 0 'pass=7 fail=0 skip=0' 'Bats reports:'
    shopt -s dotglob nullglob
    local -a runs=("$GATE_REPORTS"/*)
    [[ ${#runs[@]} == 2 ]]
    local report
    for report in "${runs[@]}"; do
        local -a files=("$report"/*)
        [[ ${#files[@]} == 3 ]]
        [[ -f $report/report.xml && -f $report/report.tap && -f $report/stderr.log ]]
    done
}

function test_missing_bats_skips_and_strict_rejects_skip { #@test
    rm -- "$GATE_BATS"
    gate_expect 0 'pass=0 fail=0 skip=1' 'needs Bats-core 1.14.0' exploratory
    gate_expect 1 'pass=0 fail=0 skip=1' 'needs all selected test prerequisites'
}

function test_wrong_bats_version_skips_and_strict_rejects_skip { #@test
    GATE_OPTIONS=('GATE_TEST_VERSION=Bats 1.12.0')
    gate_expect 0 'pass=0 fail=0 skip=1' 'found Bats 1.12.0' exploratory
    gate_expect 1 'pass=0 fail=0 skip=1' 'needs all selected test prerequisites'
}

function test_broken_bats_version_command_fails_even_in_exploratory_mode { #@test
    GATE_OPTIONS=(GATE_TEST_VERSION_RC=2)
    gate_expect 1 'pass=0 fail=1 skip=0' 'could not read the Bats version' exploratory
}

function test_missing_report_cannot_reuse_an_earlier_success { #@test
    gate_write_reports
    gate_expect 0 'pass=7 fail=0 skip=0'
    rm -- "$GATE_FIXTURE/report.xml"
    gate_expect 1 'pass=0 fail=1 skip=0' 'report integrity check failed'
}

function test_malformed_junit_fails { #@test
    gate_write_reports
    printf '%s' '<testsuites>' > "$GATE_FIXTURE/report.xml"
    gate_expect 1 'pass=0 fail=1 skip=0' 'report integrity check failed'
}

function test_junit_counts_cannot_hide_failures { #@test
    GATE_STATES[cli_help]=failure
    gate_write_reports
    sed -i 's/failures="1"/failures="0"/' "$GATE_FIXTURE/report.xml"
    gate_expect 1 'pass=0 fail=1 skip=0' 'totals disagree'
}

function test_duplicate_case_fails { #@test
    GATE_IDS[6]=${GATE_IDS[0]}
    gate_write_reports
    gate_expect 1 'pass=0 fail=1 skip=0' 'Unexpected or duplicate Bats case'
}

function test_unexpected_case_fails { #@test
    GATE_IDS[6]=cli_extra
    gate_write_reports
    gate_expect 1 'pass=0 fail=1 skip=0' 'Unexpected or duplicate Bats case'
}

function test_zero_cases_fail { #@test
    GATE_IDS=()
    gate_write_reports
    gate_expect 1 'pass=0 fail=1 skip=0' 'TAP plan does not contain the complete CLI contract'
}

function test_partial_suite_fails_even_when_bats_returns_success { #@test
    unset 'GATE_IDS[6]'
    gate_write_reports
    gate_expect 1 'pass=0 fail=1 skip=0' 'TAP plan does not contain the complete CLI contract'
}

function test_truncated_tap_fails { #@test
    gate_write_reports
    sed -i '$d' "$GATE_FIXTURE/report.tap"
    gate_expect 1 'pass=0 fail=1 skip=0' 'reports do not contain all expected CLI cases'
}

function test_tap_and_junit_must_agree { #@test
    gate_write_reports
    sed -i 's/^ok 1 /not ok 1 /' "$GATE_FIXTURE/report.tap"
    gate_expect 1 'pass=0 fail=1 skip=0' 'TAP and JUnit disagree'
}

function test_failure_propagates_with_counted_passes { #@test
    GATE_STATES[cli_help]=failure
    gate_write_reports
    GATE_OPTIONS=(GATE_TEST_RC=1)
    gate_expect 1 'pass=6 fail=1 skip=0' 'not ok 1 cli_help'
}

function test_runner_error_with_pass_report_fails { #@test
    gate_write_reports
    GATE_OPTIONS=(GATE_TEST_RC=2)
    gate_expect 1 'pass=0 fail=1 skip=0' 'Bats exit status 2 disagrees'
}

function test_skip_survives_aggregation_and_strict_rejects_it { #@test
    local id
    for id in "${GATE_IDS[@]}"; do
        GATE_STATES[$id]=skipped
    done
    gate_write_reports
    gate_expect 0 'pass=0 fail=0 skip=7' '# skip' exploratory
    gate_expect 1 'pass=0 fail=0 skip=7' 'needs all selected test prerequisites'
}

function test_report_location_inside_checkout_is_rejected_through_symlink { #@test
    local alias_path="$GATE_ROOT/project alias" project
    project=$(dirname -- "$BATS_TEST_DIRNAME")
    ln -s -- "$project" "$alias_path"
    GATE_REPORTS=$alias_path/${GATE_ROOT##*/}
    gate_expect 1 'pass=0 fail=1 skip=0' 'report directory must be outside the checkout'
    [[ ! -e $project/${GATE_ROOT##*/} ]]
}

function test_report_location_other_project_is_rejected_in_git_checkout { #@test
    local checkout=$GATE_ROOT/checkout report
    report=$checkout/projects/sample/tests/harness_tool_bats_report.py
    mkdir -p -- "$checkout/.git" "${report%/*}"
    printf '%s\n' 'ref: refs/heads/main' > "$checkout/.git/HEAD"
    cp -- "$BATS_TEST_DIRNAME/harness_tool_bats_report.py" "$report"
    run --separate-stderr gate_exec "$GATE_TOOLS/python3" "$report" report-root "$checkout/work/reports"
    [[ $status == 1 ]]
    [[ $stderr == *'report directory must be outside the checkout'* ]]
}

function test_regression_inventory_rejects_duplicate_case_ids { #@test
    local validator=$GATE_ROOT/harness_tool_bats_report.py
    cp -- "$BATS_TEST_DIRNAME/harness_tool_bats_report.py" "$validator"
    cat > "$GATE_ROOT/harness-catalog-regressions.json" <<'EOF'
{
  "schema": 2,
  "suites": {"sample-test-fixture.bats": {"tier": "regression", "cases": ["test_sample", "test_sample"]}}
}
EOF
    run --separate-stderr gate_exec "$GATE_TOOLS/python3" "$validator" suites regression
    [[ $status == 1 && -z $output ]]
    [[ $stderr == *'Duplicate Bats case'* ]]
}
