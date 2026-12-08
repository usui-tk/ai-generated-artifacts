#!/usr/bin/env bash
# Purpose: Create PATH shims and record external-command arguments.
# Prerequisites: Bash 4.4+ and a writable test-owned working directory.
# Usage examples: source tests/lib/harness-lib-mock.sh
# Known limitations: Source and call the mock helpers in an isolated test process.
# AI generation info: Anthropic Claude, adapted by OpenAI Codex, 2026-12-07.
# shellcheck shell=bash

# Adapted on 2026-12-07 from projects/bash-rhel-container-testsuite/tests/lib/mock.sh.
# That source credits projects/bash-ol-aws-ami-builder/tests/lib/mock.sh.
# Added the Bash shebang and quoted the spy log path in generated command shims.

# mock_setup WORKDIR - create the shadow bin under WORKDIR, prepend to PATH, and
# start an empty call log at WORKDIR/calls. WORKDIR is owned/cleaned by caller.
mock_setup() {
  MOCK_BIN="$1/bin"
  MOCK_LOG="$1/calls"
  mkdir -p "${MOCK_BIN}"
  : > "${MOCK_LOG}"
  PATH="${MOCK_BIN}:${PATH}"
  export PATH MOCK_BIN MOCK_LOG
}

# mock_cmd NAME [BEHAVIOUR] - install a fake `NAME` on the shadow PATH. The fake
# records "NAME arg1 arg2 ..." to the call log, then runs BEHAVIOUR (bash that
# sees the real "$@"; default: exit 0). Example arg-dependent behaviour:
#   mock_cmd id 'case "$1" in qemu) exit 0;; *) exit 1;; esac'
mock_cmd() {
  local name="$1" behaviour="${2:-exit 0}" log_path
  printf -v log_path '%q' "$MOCK_LOG"
  cat > "${MOCK_BIN}/${name}" <<MOCK_EOF
#!/usr/bin/env bash
# Record the whole invocation as ONE atomic append: build the line first, then a
# single printf. Multiple appends from concurrent mocks in a pipeline (curl | tar)
# would otherwise interleave and corrupt a line (flaky spy counts).
__rec='${name}'; for __a in "\$@"; do __rec="\${__rec} \${__a}"; done; printf '%s\n' "\${__rec}" >> ${log_path}
${behaviour}
MOCK_EOF
  chmod +x "${MOCK_BIN}/${name}"
}

# mock_calls NAME - print the recorded invocation lines for NAME (for spying).
mock_calls() {
  grep -- "^$1 " "${MOCK_LOG}" 2>/dev/null || true
}
