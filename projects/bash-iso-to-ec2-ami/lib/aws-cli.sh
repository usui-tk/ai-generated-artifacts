#!/usr/bin/env bash

# Purpose: Check or install the host profile AWS CLI v2.
# Prerequisites: The host library, immutable package metadata and signing inputs for the selected strategy.
# Usage examples: Used by host-check through lib/host.sh.
# Known limitations: Local CLI verification does not contact the AWS account.
# AI generation info: OpenAI Codex, 2026-12-07.

# shellcheck shell=bash

aws_cli_rpm_identity() {
    LC_ALL=C rpm "$1" --qf '%{NAME}\n%{EPOCHNUM}\n%{VERSION}\n%{RELEASE}\n%{ARCH}\n' -- "$2" 2>/dev/null
}

# Emit local evidence only. A rejected PATH entry is never executed.
aws_cli_native_probe() {
    local package=$1 observed='' resolved='' package_record owner_record version='' reported='' blocker=''
    local package_nevra='' terminal_owner='' package_version='' v2=false available=false
    local -a fields=()

    observed=$(type -P aws || :)
    if [[ -n $observed ]]; then
        available=true
        resolved=$(realpath -e -- "$observed" 2>/dev/null || :)
    fi
    if ! package_record=$(aws_cli_rpm_identity -q "$package"); then
        blocker=aws-cli-native-rpm-unavailable
    else
        mapfile -t fields <<< "$package_record"
        if (( ${#fields[@]} != 5 )) || [[ ${fields[0]} != "$package" ||
                ! ${fields[1]} =~ ^[0-9]+$ || ! ${fields[2]} =~ ^2\.[0-9]+\.[0-9]+$ ||
                ! ${fields[3]} =~ ^[A-Za-z0-9._+]+$ ||
                ( ${fields[4]} != x86_64 && ${fields[4]} != noarch ) ]]; then
            blocker=aws-cli-native-rpm-identity-invalid
        else
            package_version=${fields[2]}
            package_nevra="${fields[0]}-${fields[1]}:${fields[2]}-${fields[3]}.${fields[4]}"
        fi
    fi
    if [[ -z $blocker ]]; then
        if [[ -z $resolved || ! -f $resolved || ! -x $resolved ]]; then
            blocker=aws-cli-native-executable-unavailable
        elif ! owner_record=$(aws_cli_rpm_identity -qf "$resolved"); then
            blocker=aws-cli-native-executable-unowned
        else
            terminal_owner=${owner_record%%$'\n'*}
            if [[ $owner_record != "$package_record" ]]; then
                blocker=aws-cli-native-executable-rpm-mismatch
            elif ! LC_ALL=C rpm -V --noscripts -- "$package" >/dev/null 2>&1; then
                blocker=aws-cli-native-rpm-verification-failed
            elif ! version=$(AWS_PAGER='' "$resolved" --version 2>&1) ||
                 [[ ! $version =~ ^aws-cli/(2\.[0-9]+\.[0-9]+)([[:space:]]|$) ]]; then
                blocker=aws-cli-v2-unavailable
            else
                reported=${BASH_REMATCH[1]}
                v2=true
                if [[ $reported != "$package_version" ]]; then
                    blocker=aws-cli-native-version-mismatch
                fi
            fi
        fi
    fi

    jq -n --arg package "$package" --arg observed "$observed" --arg resolved "$resolved" \
        --arg nevra "$package_nevra" --arg owner "$terminal_owner" --arg package_version "$package_version" \
        --arg version "$version" --arg blocker "$blocker" --argjson v2 "$v2" --argjson available "$available" '
        {ready:($blocker == ""), blockers:([$blocker] | map(select(length > 0))),
         available:$available, v2:$v2, version:$version, observed_path:$observed, resolved_path:$resolved,
         package:$package, package_nevra:$nevra, terminal_owner:$owner, package_version:$package_version}'
}

aws_cli_zip_probe() {
    local installer
    installer=$(dirname -- "${BASH_SOURCE[0]}")/../tools/install-awscli-zip.sh
    [[ -f $installer ]] || return 1
    bash "$installer" --check
}
