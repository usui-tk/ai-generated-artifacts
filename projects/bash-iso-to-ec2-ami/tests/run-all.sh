#!/usr/bin/env bash
# Purpose: Run the project's L0-L2 test tiers and aggregate their results.
# Prerequisites: Bash 4.4+ and the dependencies documented in TESTING.md.
# Usage examples: bash tests/run-all.sh --require-no-skips
# Known limitations: Container and EC2 qualification are separate invocations.
# AI generation info: OpenAI Codex, 2026-12-07.

# The harness keeps going after failed tiers to report the whole suite.
set -uo pipefail
export LC_ALL=C

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
readonly TEST_DIR

# Each record pairs a scope with its launcher.
readonly -a TIER_REGISTRY=(
    'static-syntax:static-run-syntax.sh'
    'static-shellcheck:static-run-shellcheck.sh'
    'builder-cli:builder-run-cli.sh'
    'harness-gate:harness-run-gate.sh'
    'regression:regression-run-all.sh'
)

usage() {
    local record
    printf '%s\n' 'Usage: bash tests/run-all.sh [--tier ID]... [--require-no-skips]' \
        '       bash tests/run-all.sh --list' \
        'Tier IDs:'
    for record in "${TIER_REGISTRY[@]}"; do
        printf '  %s\n' "${record%%:*}"
    done
    printf '%s\n' 'Exit status: 0 successful, 1 failed, 2 invalid arguments.'
}

main() {
    local strict=false list=false record id launcher path out rc res
    local passes=0 failures=0 skips=0 tiers=0 tier_failures=0
    local -a listed=()
    local -A registered=() requested=()
    for record in "${TIER_REGISTRY[@]}"; do
        registered["${record%%:*}"]=1
    done
    while (( $# )); do
        case "$1" in
            --tier)
                if (( $# < 2 )) || [[ ! $2 =~ ^[a-z][a-z0-9-]*$ ]]; then
                    printf '%s\n' 'ERROR: --tier requires a scope ID. Run --help for valid IDs.' >&2
                    return 2
                fi
                if [[ -z ${registered[$2]:-} ]]; then
                    printf 'ERROR: Unknown tier %s. Run --help for valid IDs.\n' "$2" >&2
                    return 2
                fi
                requested["$2"]=1
                shift
                ;;
            --require-no-skips) strict=true ;;
            --list) list=true ;;
            -h|--help) usage; return 0 ;;
            *) printf 'ERROR: Unknown option: %s\n' "$1" >&2; return 2 ;;
        esac
        shift
    done

    if [[ $list == true ]]; then
        if (( ${#requested[@]} != 0 )) || [[ $strict == true ]]; then
            printf '%s\n' 'ERROR: Use --list by itself.' >&2
            return 2
        fi
    else
        printf '== bash-iso-to-ec2-ami test suite (Bash %s) ==\n' "$BASH_VERSION"
    fi

    for record in "${TIER_REGISTRY[@]}"; do
        IFS=: read -r id launcher <<< "$record"
        if (( ${#requested[@]} != 0 )) && [[ -z ${requested[$id]:-} ]]; then
            continue
        fi
        path=$TEST_DIR/$launcher
        if [[ ! -f $path || ! -r $path ]]; then
            printf 'ERROR: Launcher for tier %s is missing or unreadable (%s).\n' "$id" "$launcher" >&2
            if [[ $list == true ]]; then return 1; fi
            tiers=$((tiers + 1))
            tier_failures=$((tier_failures + 1))
            continue
        fi
        if [[ $list == true ]]; then
            listed+=("$launcher")
            continue
        fi

        tiers=$((tiers + 1))
        printf '\n---- %s ----\n' "$launcher"
        rc=0
        out=$(bash "$path" 2>&1) || rc=$?
        printf '%s\n' "$out"
        # Canonical assertion libraries emit their counters as the final line.
        res=${out##*$'\n'}
        if [[ $res =~ ^\#\#\ RESULT\ pass=([0-9]+)\ fail=([0-9]+)\ skip=([0-9]+)$ ]] &&
            (( 10#${BASH_REMATCH[1]} + 10#${BASH_REMATCH[2]} + 10#${BASH_REMATCH[3]} > 0 )); then
            passes=$((passes + 10#${BASH_REMATCH[1]}))
            failures=$((failures + 10#${BASH_REMATCH[2]}))
            skips=$((skips + 10#${BASH_REMATCH[3]}))
            if (( rc != 0 || 10#${BASH_REMATCH[2]} != 0 )); then
                tier_failures=$((tier_failures + 1))
            fi
        else
            tier_failures=$((tier_failures + 1))
            printf 'ERROR: %s did not return valid nonempty RESULT counters (rc=%d).\n' "$id" "$rc" >&2
        fi
    done
    if [[ $list == true ]]; then
        printf '%s\n' "${listed[@]}"
        return 0
    fi

    printf '\nSUITE: %d passed, %d skipped, %d failed (%d tiers, %d tier failures)\n' \
        "$passes" "$skips" "$failures" "$tiers" "$tier_failures"
    if [[ $strict == true ]] && (( skips != 0 )); then
        printf '%s\n' 'ERROR: --require-no-skips needs all selected test prerequisites.' >&2
        return 1
    fi
    (( tiers > 0 && failures == 0 && tier_failures == 0 ))
}

main "$@"
