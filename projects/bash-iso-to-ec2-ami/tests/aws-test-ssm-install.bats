#!/usr/bin/env bats
# Purpose: Verify the offline AWS SSM Agent package admission checks.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, GnuPG, and GNU coreutils.
# Usage examples: bats tests/aws-test-ssm-install.bats
# Known limitations: The authentic package case needs verified external fixture files.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    command -v gpg >/dev/null || skip 'public-key verification requires GnuPG'
    SSM_SCRIPT="$BATS_TEST_DIRNAME/../guest/install-ssm-agent.sh"
    VERSION=3.3.5828.0
    DIGEST=83832f4ca851ff59117063436edbc647f81eeda4b501db83f11814a9cb07d736
}

verify_ssm() {
    run --separate-stderr timeout 30 bash "$SSM_SCRIPT" --verify-only "$1" "$2" "$3" "$VERSION" "$4"
    if [[ $status -eq 124 ]]; then
        printf '%s\n' 'Timed out before the verifier returned a result' >&2
        return 1
    fi
}

function test_digest_mismatch_prevents_key_processing { #@test
    local untrusted="$BATS_TEST_TMPDIR/untrusted-input" zeros
    printf '%s' 'test content' > "$untrusted"
    printf -v zeros '%064d' 0
    verify_ssm "$untrusted" "$untrusted" "$untrusted" "$zeros"
    [[ $status -ne 0 ]]
    [[ $stderr == *'RPM SHA-256 mismatch'* ]]
}

function test_malformed_key_is_rejected { #@test
    local untrusted="$BATS_TEST_TMPDIR/untrusted-input" checksum
    printf '%s' 'test content' > "$untrusted"
    checksum=$(sha256sum < "$untrusted")
    verify_ssm "$untrusted" "$untrusted" "$untrusted" "${checksum%% *}"
    [[ $status -ne 0 ]]
    [[ $stderr == *'cannot inspect the AWS public key'* ]]
}

function test_authentic_package_and_tampered_payload { #@test
    [[ -n ${ISO_AMI_SSM_TEST_FIXTURE:-} ]] || skip 'set ISO_AMI_SSM_TEST_FIXTURE to the verified AWS package inputs'
    local rpm="$ISO_AMI_SSM_TEST_FIXTURE/amazon-ssm-agent.rpm"
    local signature="$rpm.sig" key="$ISO_AMI_SSM_TEST_FIXTURE/amazon-ssm-agent.asc"
    local modified="$BATS_TEST_TMPDIR/amazon-ssm-agent.rpm" checksum
    verify_ssm "$rpm" "$signature" "$key" "$DIGEST"
    [[ $status -eq 0 ]]
    [[ $output == *'AWS detached signature and RPM SHA-256 verified'* ]]

    cat -- "$rpm" > "$modified"
    printf '%s' 'untrusted addition' >> "$modified"
    checksum=$(sha256sum < "$modified")
    verify_ssm "$modified" "$signature" "$key" "${checksum%% *}"
    [[ $status -ne 0 ]]
    [[ $stderr == *'AWS detached signature check failed'* ]]
}

function test_oracle_linux10_mode_rejects_modified_signature_before_rpm_transaction { #@test
    [[ -n ${ISO_AMI_SSM_TEST_FIXTURE:-} ]] || skip 'set ISO_AMI_SSM_TEST_FIXTURE to the verified AWS package inputs'
    if ! command -v bwrap >/dev/null || ! command -v unshare >/dev/null; then skip 'requires an isolated user namespace'; fi
    local fixture="$BATS_TEST_TMPDIR/oracle-ssm" rpm="$ISO_AMI_SSM_TEST_FIXTURE/amazon-ssm-agent.rpm"
    local key="$ISO_AMI_SSM_TEST_FIXTURE/amazon-ssm-agent.asc" tool
    mkdir -p -- "$fixture/bin"
    printf 'ID="ol"\nVERSION_ID="10.3"\n' > "$fixture/os-release"
    printf 'invalid detached signature\n' > "$fixture/amazon-ssm-agent.rpm.sig"
    export TEST_RPM_INVOCATIONS="$fixture/rpm-invocations"
    for tool in rpm rpmkeys systemctl; do
        cat > "$fixture/bin/$tool" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "${0##*/}" >> "$TEST_RPM_INVOCATIONS"
exit 48
MOCK
        chmod 755 "$fixture/bin/$tool"
    done
    local -a scope=(unshare -Urn -- bwrap --die-with-parent --ro-bind / / --dev /dev --proc /proc
        --tmpfs /tmp --bind "$fixture" "$fixture"
        --ro-bind "$fixture/os-release" "$(realpath -e -- /etc/os-release)"
        --setenv PATH "$fixture/bin:$PATH")
    if ! "${scope[@]}" id -u >/dev/null 2>&1; then skip 'Bubblewrap user namespaces unavailable'; fi
    run --separate-stderr "${scope[@]}" timeout 30 bash "$SSM_SCRIPT" --oracle-linux10 \
        "$rpm" "$fixture/amazon-ssm-agent.rpm.sig" "$key" "$VERSION" "$DIGEST"
    [[ $status -ne 0 && $status -ne 124 && $stderr == *'AWS detached signature check failed'* ]]
    [[ ! -e $TEST_RPM_INVOCATIONS ]]
}
