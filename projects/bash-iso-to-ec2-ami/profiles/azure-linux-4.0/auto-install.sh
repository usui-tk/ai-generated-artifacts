#!/usr/bin/env bash

# Purpose: Start the unattended Kickstart from the verified installer seed.
# Prerequisites: The stock Azure Linux ISO live system and read-only ISOAMI_KS.
# Usage examples: /bin/bash /run/isoami-ks/auto-install.sh
# Known limitations: Runs only as the automation service inside the disposable VM.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail
export LC_ALL=C
umask 077

seed=/run/isoami-ks
exec > /dev/ttyS0 2>&1
nonce=$(< "$seed/INSTALL_NONCE")
[[ $nonce =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || exit 1
# The generated command can start before the stock multi-user boot's D-Bus
# service. Anaconda starts its own installer modules through the system bus.
if systemctl start dbus.socket && busctl --system list >/dev/null &&
   /bin/bash "$seed/run-kickstart.sh" --apply --target /dev/vda --unattended < /dev/null; then
    exit 0
fi
printf '\nISO_AMI_INSTALL_FAILED %s\n' "$nonce"
for name in anaconda.log packaging.log storage.log isoami-kickstart-pre.log; do
    if [[ -f /tmp/$name ]]; then
        printf '\n--- %s ---\n' "$name"
        tail -n 30 -- "/tmp/$name"
    fi
done
exit 1
