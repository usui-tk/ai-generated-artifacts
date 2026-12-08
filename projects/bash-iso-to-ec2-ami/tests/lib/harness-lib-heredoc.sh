#!/usr/bin/env bash
# Purpose: Extract a literal heredoc for the static syntax gate.
# Prerequisites: Bash 4.4+ and awk.
# Usage examples: source tests/lib/harness-lib-heredoc.sh
# Known limitations: Supports single-quoted markers whose closing delimiter starts in column one.
# AI generation info: Anthropic Claude, adapted by OpenAI Codex, 2026-12-07.
# shellcheck shell=bash

# Adapted on 2026-12-07 from projects/bash-rhel-container-testsuite/tests/lib/heredoc.sh.
# That source credits projects/bash-ol-aws-ami-builder/tests/lib/heredoc.sh.
# Added the Bash shebang and updated documentation. Extraction logic is unchanged.

# extract_heredoc MARKER FILE -> prints the heredoc body on stdout (exclusive of
# the opener and the closing delimiter line). Empty output => marker not found.
extract_heredoc() {
  local marker="$1" file="$2"
  awk -v m="${marker}" '
    !inb && index($0, "<<\x27" m "\x27") { inb = 1; next }
    inb && $0 == m { inb = 0; exit }
    inb { print }
  ' "${file}"
}
