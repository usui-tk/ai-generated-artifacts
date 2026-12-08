#!/usr/bin/env bash
# Purpose: Record the native RPM comparison contract in hermetic package tests.
# Prerequisites: Bash.
# Usage examples: Install as rpm in a private OCI RPM fixture.
# Known limitations: Checks equal test EVRs and the explicit older/newer sentinel versions.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
[[ $# == 2 && $1 == --eval && $2 == *'rpm.vercmp'* ]] || exit 2
while IFS=$'\t' read -r identity source_epoch source_version source_release current_epoch current_version current_release remainder; do
    [[ -n $identity && -n $current_release && -z $remainder ]] || exit 2
    if [[ $current_epoch == "$source_epoch" && $current_version == "$source_version" &&
          $current_release == "$source_release" ]] || [[ $current_version == 999 ]]; then
        continue
    fi
    printf 'candidate downgrades %s\n' "$identity" >&2
    exit 1
done
printf 'verified\n'
