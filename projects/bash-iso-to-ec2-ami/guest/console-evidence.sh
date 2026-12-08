#!/usr/bin/env bash

# Purpose: Send challenged guest evidence to the validation VM serial console.
# Prerequisites: The installed guest evidence collector, jq, and an accessible serial console.
# Usage examples: systemctl start iso-ami-console-evidence.service
# Known limitations: Requires a disposable validation boot with the expected DMI serial format.
# AI generation info: OpenAI Codex, 2026-12-07.

set -Eeuo pipefail
export LC_ALL=C

serial=/sys/class/dmi/id/product_serial
[[ -r $serial ]] || exit 0
identity=$(< "$serial")
[[ $identity =~ ^isoami-validation-([0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})$ ]] || exit 0
challenge=${BASH_REMATCH[1]}
helper_dir=/usr/local/libexec/iso-ami
profile=$(jq -er '.id | select(type == "string")' "$helper_dir/profile.json")

# The DMI value is populated solely for a disposable disk-only verification boot.
# Keep the line compact so a serial transcript can recover the exact JSON.
evidence=$(bash "$helper_dir/collect-evidence.sh" --challenge "$challenge" --profile "$profile" | jq -ce .)
printf '\nISO_AMI_GUEST_EVIDENCE %s\n' "$evidence"
systemctl --no-block poweroff
