#!/usr/bin/env bash
# shellcheck shell=bash
# Purpose: Report QEMU network backends and compatible passt support.
# Prerequisites: The resolved QEMU binary, GNU timeout, grep, and jq.
# Usage examples: Sourced by host preflight and the disk backend.
# Known limitations: Reports local command capability. Guest repository access is verified during the build.
# AI generation info: OpenAI Codex, 2026-12-08.

qemu_network_capabilities() {
    local qemu=$1 backends passt_bin passt_help
    local inspected=false stream=false user=false passt=false backend=''
    if backends=$(timeout -k 1s 5s "$qemu" -netdev help 2>&1); then
        inspected=true
        if grep -Eq '^[[:space:]]*stream([[:space:]]|$)' <<< "$backends"; then stream=true; fi
        if grep -Eq '^[[:space:]]*user([[:space:]]|$)' <<< "$backends"; then user=true; fi
        if [[ $stream == true ]] && passt_bin=$(type -P passt) &&
            passt_help=$(timeout -k 1s 5s "$passt_bin" --help 2>&1) &&
            [[ $passt_help == *--no-map-gw* && $passt_help == *--socket* && $passt_help == *--one-off* &&
               $passt_help == *--ipv4-only* && $passt_help == *--foreground* ]]; then
            passt=true
            backend=passt
        elif [[ $user == true ]]; then
            backend=slirp
        fi
    fi
    jq -cn --argjson inspected "$inspected" --argjson stream "$stream" --argjson user "$user" \
        --argjson passt "$passt" --arg backend "$backend" '
        {inspected:$inspected, qemu_stream:$stream, qemu_slirp:$user, passt_compatible:$passt,
         repository_backend:(if $backend == "" then null else $backend end)}
    '
}
