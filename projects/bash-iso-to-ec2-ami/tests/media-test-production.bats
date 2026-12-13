#!/usr/bin/env bats
# Purpose: Check signed ISO staging, Kickstart seed contents, and disk diagnostics.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, GnuPG, Python 3.9+, ssh-keygen, and xorriso.
# Usage examples: bats tests/media-test-production.bats
# Known limitations: Uses checked-in signature fixtures and simulated network/QEMU commands.
# AI generation info: OpenAI Codex, 2026-12-08.

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    PROJECT="$BATS_TEST_DIRNAME/.."
    SIGNED_FIXTURES="$BATS_TEST_DIRNAME/fixtures"
}

teardown() {
    local extracted="$BATS_TEST_TMPDIR/extracted"
    if [[ -d $extracted ]]; then
        # xorriso restores the ISO root's read-only mode on extraction.
        chmod u+w -- "$extracted"
    fi
}

require_media_tools() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null || skip "$* are required"
    done
}

signed_iso_setup() {
    require_media_tools gpg jq
    ISO_TOOLS="$BATS_TEST_TMPDIR/tools"
    ISO_PROFILE="$BATS_TEST_TMPDIR/profiles/fixture-1"
    mkdir -p -- "$ISO_TOOLS" "$ISO_PROFILE"
    cp -p -- "$PROJECT/tools/fetch-iso.sh" "$ISO_TOOLS/"
    cp -- "$SIGNED_FIXTURES/media-fixture-signature-public.asc" "$ISO_PROFILE/key.asc"
    ISO_IMAGE='fixture ISO data for signature, checksum and publication tests'
    ISO_DIGEST=$(printf '%s' "$ISO_IMAGE" | sha256sum)
    ISO_DIGEST=${ISO_DIGEST%% *}
    printf -v ISO_CORRUPTED '%*s' "${#ISO_IMAGE}" ''
    ISO_CORRUPTED=${ISO_CORRUPTED// /X}
    ISO_FINGERPRINT=$(< "$SIGNED_FIXTURES/media-fixture-signature-fingerprint.txt")
    ISO_CHECKSUM="$BATS_TEST_TMPDIR/checksum"
    ISO_SIGNATURE="$BATS_TEST_TMPDIR/signature"
    ISO_OUTPUT="$BATS_TEST_TMPDIR/output.iso"
    jq -n --arg digest "$ISO_DIGEST" --arg fingerprint "$ISO_FINGERPRINT" \
        --argjson size "${#ISO_IMAGE}" '{id:"fixture/1",media:{sha256:$digest,
        source_url:"https://fixture.invalid/installer.iso", verification:{key_file:"key.asc",
        key_fingerprint:$fingerprint,filename:"installer.iso",size_bytes:$size,
        checksum_url:"https://fixture.invalid/checksum",signature_url:"https://fixture.invalid/signature"}}}' \
        > "$ISO_PROFILE/guest.json"
    use_signed_checksum good
}

use_signed_checksum() {
    cp -- "$SIGNED_FIXTURES/media-fixture-signature-$1.bin" "$ISO_CHECKSUM"
    cp -- "$SIGNED_FIXTURES/media-fixture-signature-$1.asc" "$ISO_SIGNATURE"
}

update_iso_profile() {
    jq "$@" "$ISO_PROFILE/guest.json" > "$ISO_PROFILE/guest.next"
    mv -- "$ISO_PROFILE/guest.next" "$ISO_PROFILE/guest.json"
}

run_timed() {
    run --separate-stderr timeout "$@"
    if [[ $status -eq 124 ]]; then
        printf '%s\n' 'Timed out before the command returned a result' >&2
        return 1
    fi
}

fetch_offline() {
    run_timed 20 "$ISO_TOOLS/fetch-iso.sh" --profile fixture/1 \
        "$@" --checksum "$ISO_CHECKSUM" --signature "$ISO_SIGNATURE"
}

fetch_mock_network() {
    run_timed 20 env "PATH=$ISO_TOOLS:$PATH" "FIXTURE=$BATS_TEST_TMPDIR" \
        "$ISO_TOOLS/fetch-iso.sh" --profile fixture/1 "$@"
}

function test_signed_metadata_can_be_checked_without_an_iso { #@test
    signed_iso_setup
    fetch_offline --check-source
    [[ $status -eq 0 ]]
    jq -e --arg fingerprint "$ISO_FINGERPRINT" '.status == "signed-source-verified"
        and .signer_fingerprint == $fingerprint and has("path") and .path == null' <<< "$output" > /dev/null
}

function test_oracle_signed_checksum_selects_the_pinned_full_dvd { #@test
    require_media_tools gpg jq
    run_timed 20 "$PROJECT/tools/fetch-iso.sh" --profile oracle-linux/10 --check-source \
        --checksum "$SIGNED_FIXTURES/media-fixture-oracle-10.3-checksum.asc"
    [[ $status -eq 0 ]]
    jq -e '.status == "signed-source-verified" and .profile_id == "oracle-linux/10"
        and .signer_fingerprint == "3E6D826D3FBAB389C2F38E34BC4D06A08D8B756F"
        and .sha256 == "0f2c871bb0499c1ebd051a1111064c727bda58d1116418c475ecc5b4f8257ab3"
        and .path == null' <<< "$output" > /dev/null
}

function test_oracle_signed_checksum_rejects_tampering_and_a_different_pin { #@test
    require_media_tools gpg jq
    local original="$SIGNED_FIXTURES/media-fixture-oracle-10.3-checksum.asc"
    local tampered="$BATS_TEST_TMPDIR/oracle.checksum"
    sed 's/OracleLinux-R10-U3-x86_64-dvd.iso/OracleLinux-R10-U4-x86_64-dvd.iso/' \
        "$original" > "$tampered"
    run_timed 20 "$PROJECT/tools/fetch-iso.sh" --profile oracle-linux/10 --check-source \
        --checksum "$tampered"
    [[ $status -ne 0 && $stderr == *'signature is invalid'* ]]

    local tools="$BATS_TEST_TMPDIR/tools"
    local profile="$BATS_TEST_TMPDIR/profiles/oracle-linux-10"
    local boot_pin=7913cc16ebbb4d6a51395815180334987942784ab1dd250a54f5cd72836f2ed5
    mkdir -p -- "$tools" "$profile"
    cp -p -- "$PROJECT/tools/fetch-iso.sh" "$tools/"
    cp -- "$PROJECT/profiles/oracle-linux-10/oracle-linux-10-signing-key.asc" "$profile/"
    jq --arg digest "$boot_pin" '.media.sha256 = $digest' \
        "$PROJECT/profiles/oracle-linux-10/guest.json" > "$profile/guest.json"
    run_timed 20 "$tools/fetch-iso.sh" --profile oracle-linux/10 --check-source --checksum "$original"
    [[ $status -ne 0 && $stderr == *'vendor ISO pin changed'* ]]
}

function test_cached_iso_is_reused_only_if_identical { #@test
    signed_iso_setup
    printf '%s' "$ISO_IMAGE" > "$ISO_OUTPUT"
    fetch_offline --output "$ISO_OUTPUT"
    [[ $status -eq 0 ]]
    jq -e '.status == "existing-verified"' <<< "$output" > /dev/null
    printf '%s' "$ISO_CORRUPTED" > "$ISO_OUTPUT"
    fetch_offline --output "$ISO_OUTPUT"
    [[ $status -ne 0 ]]
    [[ $stderr == *'SHA-256 mismatch'* ]]
    printf '%s' "$ISO_CORRUPTED" | cmp -s -- - "$ISO_OUTPUT"
}

function test_rejects_bad_signature_before_accepting_a_cached_iso { #@test
    signed_iso_setup
    printf '%s' "$ISO_IMAGE" > "$ISO_OUTPUT"
    printf '%s\n' 'corrupt replacement' > "$ISO_CHECKSUM"
    fetch_offline --output "$ISO_OUTPUT"
    [[ $status -ne 0 ]]
    [[ $stderr == *'signature is invalid'* ]]
}

function test_rejects_changed_vendor_pin_even_if_signed { #@test
    signed_iso_setup
    use_signed_checksum changed
    fetch_offline --check-source
    [[ $status -ne 0 ]]
    [[ $stderr == *'vendor ISO pin changed'* ]]
}

function test_rejects_duplicate_filename_and_key_mismatch { #@test
    signed_iso_setup
    use_signed_checksum duplicate
    fetch_offline --check-source
    [[ $status -ne 0 ]]
    [[ $stderr == *'one digest'* ]]
    local mismatch
    printf -v mismatch '%40s' ''
    # jq expands its own $fingerprint argument.
    # shellcheck disable=SC2016
    update_iso_profile --arg fingerprint "${mismatch// /A}" '.media.verification.key_fingerprint = $fingerprint'
    fetch_offline --check-source
    [[ $status -ne 0 ]]
    [[ $stderr == *'fingerprint'* ]]
}

function test_rejects_unapproved_protocol_and_an_output_symlink { #@test
    signed_iso_setup
    ln -s -- "$ISO_CHECKSUM" "$ISO_OUTPUT"
    fetch_offline --output "$ISO_OUTPUT"
    [[ $status -ne 0 ]]
    [[ -L $ISO_OUTPUT ]]
    update_iso_profile '.media.source_url = "file:///tmp/installer.iso"'
    fetch_offline --check-source
    [[ $status -ne 0 ]]
    [[ $stderr == *HTTPS* ]]
}

function test_network_flow_verifies_before_atomic_publish { #@test
    signed_iso_setup
    cat > "$ISO_TOOLS/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == -q ]]
shift
protocol_checked=0 redirect_checked=0 tls_checked=0 destination='' url=''
while (($#)); do
    case "$1" in
        --proto) [[ $2 == '=https' ]]; protocol_checked=1; shift ;;
        --proto-redir) [[ $2 == '=https' ]]; redirect_checked=1; shift ;;
        --tlsv1.2) [[ $2 == --connect-timeout ]]; tls_checked=1 ;;
        --output) destination=$2; shift ;;
        --) url=$2; shift ;;
    esac
    shift
done
[[ $protocol_checked == 1 && $redirect_checked == 1 && $tls_checked == 1 ]]
[[ -n $destination && $url == https://fixture.invalid/* ]]
cp -- "$FIXTURE/${url##*/}" "$destination"
printf '%s' "$url"
STUB
    chmod +x -- "$ISO_TOOLS/curl"
    local input_image="$BATS_TEST_TMPDIR/installer.iso"
    printf '%s' "$ISO_CORRUPTED" > "$input_image"
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -ne 0 ]]
    [[ ! -e $ISO_OUTPUT ]]
    shopt -s nullglob
    local -a staged=("$BATS_TEST_TMPDIR"/.isoami-download.*)
    [[ ${#staged[@]} -eq 0 ]]
    printf '%s' "$ISO_IMAGE" > "$input_image"
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -eq 0 ]]
    cmp -s -- "$input_image" "$ISO_OUTPUT"
    jq -e '.status == "downloaded"' <<< "$output" > /dev/null
}

metalink_setup() {
    require_media_tools python3
    signed_iso_setup
    cp -p -- "$PROJECT/tools/iso-metalink.py" "$ISO_TOOLS/"
    ISO_REQUESTS="$BATS_TEST_TMPDIR/requests"
    ISO_DESCRIPTOR="$BATS_TEST_TMPDIR/installer.meta4"
    printf '%s' "$ISO_IMAGE" > "$BATS_TEST_TMPDIR/installer.iso"
    cat > "$ISO_TOOLS/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == -q ]]
destination='' headers='' url='' redirects='' protocol='' redirect_protocol=''
while (($#)); do
    case "$1" in
        --proto) protocol=$2; shift ;;
        --proto-redir) redirect_protocol=$2; shift ;;
        --max-redirs) redirects=$2; shift ;;
        --dump-header) headers=$2; shift ;;
        --output) destination=$2; shift ;;
        --) url=$2; shift ;;
    esac
    shift
done
[[ $protocol == '=https' && $redirect_protocol == '=https' && $url == https://* ]]
if [[ -n $headers ]]; then
    printf 'HEAD %s\n' "$url" >> "$FIXTURE/requests"
    [[ $url == https://fixture.invalid/installer.iso && $redirects == 8 ]]
    [[ -f $FIXTURE/headers ]] || exit 22
    cp -- "$FIXTURE/headers" "$headers"
    printf '%s' 'https://fixture.invalid/installer.iso'
else
    printf 'GET %s\n' "$url" >> "$FIXTURE/requests"
    case "$url" in
        https://fixture.invalid/checksum|https://fixture.invalid/signature|https://fixture.invalid/installer.iso)
            [[ $redirects == 8 ]] ;;
        https://fixture.invalid/installer.meta4|https://approved.invalid/*)
            [[ $redirects == 0 ]] ;;
        *) exit 70 ;;
    esac
    [[ -f $FIXTURE/${url##*/} ]] || exit 22
    cp -- "$FIXTURE/${url##*/}" "$destination"
    printf '%s' "$url"
fi
STUB
    chmod +x -- "$ISO_TOOLS/curl"
}

write_metalink() {
    local filename=$1 digest=$2
    shift 2
    {
        printf '<metalink xmlns="urn:ietf:params:xml:ns:metalink">\n'
        printf '  <file name="%s"><hash type="sha-256">%s</hash><size>%s</size>\n' "$filename" "$digest" "${#ISO_IMAGE}"
        printf '  %s\n' "$@"
        printf '  </file>\n</metalink>\n'
    } > "$ISO_DESCRIPTOR"
}

select_metalink_profile() {
    update_iso_profile '.media.verification += {
        metalink_url: "https://fixture.invalid/installer.meta4", metalink_mirror_hosts: ["approved.invalid"]}'
}

function test_metalink_prefers_ranked_verified_https_mirror { #@test
    metalink_setup
    select_metalink_profile
    write_metalink installer.iso "$ISO_DIGEST" \
        '<url priority="10">https://approved.invalid/second.iso</url>' \
        '<url priority="1">http://approved.invalid/insecure.iso</url>' \
        '<url priority="1">https://unapproved.invalid/other.iso</url>' \
        '<url priority="2">https://approved.invalid/first.iso</url>'
    printf '%s' "$ISO_IMAGE" > "$BATS_TEST_TMPDIR/first.iso"
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -eq 0 ]]
    jq -e '.status == "downloaded" and .download_transport == "metalink"
        and .metalink_source_url == "https://fixture.invalid/installer.meta4"
        and .effective_source_url == "https://approved.invalid/first.iso"' <<< "$output" > /dev/null
    cmp -s -- "$ISO_OUTPUT" "$BATS_TEST_TMPDIR/first.iso"
    printf '%s\n' 'GET https://fixture.invalid/checksum' 'GET https://fixture.invalid/signature' \
        'GET https://fixture.invalid/installer.meta4' 'GET https://approved.invalid/first.iso' |
        cmp -s -- - "$ISO_REQUESTS"
}

function test_metalink_discovers_vendor_link_on_final_response { #@test
    metalink_setup
    update_iso_profile '.media.verification.metalink_mirror_hosts = ["approved.invalid"]'
    printf '%s\r\n' 'HTTP/1.1 302 Found' \
        'Link: <https://ignored.invalid/installer.meta4>; rel=describedby; type="application/metalink4+xml"' '' \
        'HTTP/2 200' \
        'Link: <https://ignored.invalid/old.torrent>; rel=describedby; type="application/x-bittorrent", <installer.meta4>; rel=describedby; type="application/metalink4+xml"' \
        '' > "$BATS_TEST_TMPDIR/headers"
    write_metalink installer.iso "$ISO_DIGEST" '<url>https://approved.invalid/first.iso</url>'
    printf '%s' "$ISO_IMAGE" > "$BATS_TEST_TMPDIR/first.iso"
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -eq 0 ]]
    jq -e '.download_transport == "metalink"' <<< "$output" > /dev/null
    grep -Fx 'HEAD https://fixture.invalid/installer.iso' "$ISO_REQUESTS"
    ! grep -F ignored.invalid "$ISO_REQUESTS"
}

function test_metalink_ignores_untrusted_or_mismatched_descriptors { #@test
    metalink_setup
    select_metalink_profile
    update_iso_profile '.media.verification.metalink_url = "http://fixture.invalid/installer.meta4"'
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -eq 0 && $stderr == *'Metalink unavailable'* ]]
    jq -e '.download_transport == "direct"' <<< "$output" > /dev/null
    ! grep -F 'installer.meta4' "$ISO_REQUESTS"
    rm -- "$ISO_OUTPUT"
    select_metalink_profile
    local wrong_hash
    wrong_hash=$(printf '%064d' 0)
    local variant
    for variant in bad_hash wrong_file dtd oversized; do
        case $variant in
            bad_hash) write_metalink installer.iso "$wrong_hash" '<url>https://approved.invalid/first.iso</url>' ;;
            wrong_file) write_metalink another.iso "$ISO_DIGEST" '<url>https://approved.invalid/first.iso</url>' ;;
            dtd) printf '%s\n' '<!DOCTYPE metalink [<!ENTITY fixture "not a vendor ISO">]>' \
                '<metalink xmlns="urn:ietf:params:xml:ns:metalink">&fixture;</metalink>' > "$ISO_DESCRIPTOR" ;;
            oversized) truncate -s 2097153 -- "$ISO_DESCRIPTOR" ;;
        esac
        fetch_mock_network --output "$ISO_OUTPUT"
        [[ $status -eq 0 && $stderr == *'Metalink unavailable'* ]]
        jq -e '.download_transport == "direct"' <<< "$output" > /dev/null
        cmp -s -- "$ISO_OUTPUT" "$BATS_TEST_TMPDIR/installer.iso"
        rm -- "$ISO_OUTPUT"
    done
    ! grep -F approved.invalid "$ISO_REQUESTS"
}

function test_metalink_falls_back_when_mirror_data_cannot_verify { #@test
    metalink_setup
    select_metalink_profile
    write_metalink installer.iso "$ISO_DIGEST" \
        '<url priority="1">https://approved.invalid/missing.iso</url>' \
        '<url priority="2">https://approved.invalid/corrupt.iso</url>'
    printf '%s' "$ISO_CORRUPTED" > "$BATS_TEST_TMPDIR/corrupt.iso"
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -eq 0 && $stderr == *'ISO SHA-256 mismatch'* && $stderr == *'Metalink unavailable'* ]]
    jq -e '.download_transport == "direct" and .effective_source_url == "https://fixture.invalid/installer.iso"' \
        <<< "$output" > /dev/null
    cmp -s -- "$ISO_OUTPUT" "$BATS_TEST_TMPDIR/installer.iso"
    local requests
    requests=$(tail -n 3 -- "$ISO_REQUESTS")
    [[ $requests == $'GET https://approved.invalid/missing.iso\nGET https://approved.invalid/corrupt.iso\nGET https://fixture.invalid/installer.iso' ]]
}

function test_metalink_supports_legacy_v3_descriptors { #@test
    metalink_setup
    select_metalink_profile
    cat > "$ISO_DESCRIPTOR" <<XML
<metalink xmlns="http://www.metalinker.org/" version="3.0">
  <files>
    <file name="installer.iso">
      <verification><hash type="sha256">$ISO_DIGEST</hash></verification>
      <resources>
        <url preference="10">https://approved.invalid/second.iso</url>
        <url preference="100">https://approved.invalid/first.iso</url>
      </resources>
    </file>
  </files>
</metalink>
XML
    printf '%s' "$ISO_IMAGE" > "$BATS_TEST_TMPDIR/first.iso"
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -eq 0 ]]
    jq -e '.download_transport == "metalink" and .effective_source_url == "https://approved.invalid/first.iso"' \
        <<< "$output" > /dev/null
}

function test_metalink_never_runs_before_a_verified_vendor_checksum { #@test
    metalink_setup
    select_metalink_profile
    use_signed_checksum changed
    write_metalink installer.iso "$ISO_DIGEST" '<url>https://approved.invalid/first.iso</url>'
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -ne 0 && $stderr == *'vendor ISO pin changed'* && ! -e $ISO_OUTPUT ]]
    printf '%s\n' 'GET https://fixture.invalid/checksum' 'GET https://fixture.invalid/signature' |
        cmp -s -- - "$ISO_REQUESTS"
}

publisher_iso_setup() {
    metalink_setup
    ISO_SHA512=$(printf '%s' "$ISO_IMAGE" | sha512sum)
    ISO_SHA512=${ISO_SHA512%% *}
    # shellcheck disable=SC2016 # jq variable
    update_iso_profile --arg sha512 "$ISO_SHA512" '
        .media.variant = "minimal"
        | .media.sha512 = $sha512
        | .media.verification.format = "publisher-sha512"
        | .media.verification |= del(.key_file, .key_fingerprint, .signature_url)
    '
    cat > "$ISO_TOOLS/gpg" <<'STUB'
#!/usr/bin/env bash
printf 'unexpected GPG invocation\n' >> "$FIXTURE/requests"
exit 99
STUB
    chmod +x -- "$ISO_TOOLS/gpg"
}

function test_publisher_sha512_reports_primary_and_explicit_iso_variants { #@test
    publisher_iso_setup
    local full='second fixture image' sha256 sha512
    sha256=$(printf '%s' "$full" | sha256sum)
    sha512=$(printf '%s' "$full" | sha512sum)
    # shellcheck disable=SC2016 # jq variables
    update_iso_profile --arg sha256 "${sha256%% *}" --arg sha512 "${sha512%% *}" --argjson size "${#full}" '
        .media.alternates.full = (.media | .variant = "full"
         | .sha256 = $sha256 | .sha512 = $sha512
         | .source_url = "https://fixture.invalid/full.iso"
         | .verification.filename = "full.iso" | .verification.size_bytes = $size)
    '
    fetch_mock_network --check-source
    [[ $status -eq 0 ]]
    jq -e --arg pin "$ISO_SHA512" '.status == "publisher-checksum-pinned"
        and .media_variant == "minimal" and .sha512 == $pin and .path == null
        and .verification_method == "publisher-checksum-pin"
        and .signer_fingerprint == null and .signature_source == null' <<< "$output" > /dev/null
    [[ ! -e $ISO_REQUESTS ]]
    printf '%s' "$full" > "$ISO_OUTPUT"
    fetch_mock_network --variant full --output "$ISO_OUTPUT"
    [[ $status -eq 0 ]]
    jq -e --arg pin "${sha512%% *}" '.status == "existing-verified"
        and .media_variant == "full" and .sha512 == $pin and .download_transport == null' <<< "$output" > /dev/null
    [[ ! -e $ISO_REQUESTS ]]
}

function test_publisher_sha512_requires_both_pins_and_exact_size { #@test
    publisher_iso_setup
    printf '%s' "$ISO_IMAGE" > "$ISO_OUTPUT"
    update_iso_profile '.media.sha512 = ("f"*128)'
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -ne 0 && $stderr == *'SHA-512 mismatch'* ]]
    # shellcheck disable=SC2016 # jq variable
    update_iso_profile --arg sha512 "$ISO_SHA512" '.media.sha512 = $sha512 | .media.sha256 = ("f"*64)'
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -ne 0 && $stderr == *'SHA-256 mismatch'* ]]
    # shellcheck disable=SC2016 # jq variable
    update_iso_profile --arg sha256 "$ISO_DIGEST" '.media.sha256 = $sha256 | .media.verification.size_bytes += 1'
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -ne 0 && $stderr == *'ISO size mismatch'* ]]
    [[ $(< "$ISO_OUTPUT") == "$ISO_IMAGE" && ! -e $ISO_REQUESTS ]]
}

function test_publisher_sha512_rejects_external_inputs_and_missing_variants { #@test
    publisher_iso_setup
    fetch_mock_network --check-source --checksum "$ISO_CHECKSUM" --signature "$ISO_SIGNATURE"
    [[ $status -ne 0 && $stderr == *'does not take --checksum or --signature'* ]]
    fetch_mock_network --check-source --variant full
    [[ $status -ne 0 && $stderr == *'does not declare the selected ISO variant'* ]]
    update_iso_profile '.media.sha512 = null'
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -ne 0 && ! -e $ISO_OUTPUT && ! -e $ISO_REQUESTS ]]
}

function test_publisher_sha512_metalink_supports_sha512_and_rejects_conflicts { #@test
    publisher_iso_setup
    select_metalink_profile
    local mirror='<url>https://approved.invalid/first.iso</url>'
    printf '%s' "$ISO_IMAGE" > "$BATS_TEST_TMPDIR/first.iso"
    write_metalink installer.iso "$ISO_SHA512" "$mirror"
    sed -i 's/type="sha-256"/type="sha-512"/' "$ISO_DESCRIPTOR"
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -eq 0 ]]
    jq -e '.status == "downloaded" and .download_transport == "metalink"' <<< "$output" > /dev/null
    [[ $(< "$ISO_OUTPUT") == "$ISO_IMAGE" ]]

    local bad_sha512
    printf -v bad_sha512 '%0128d' 0
    rm -- "$ISO_OUTPUT" "$ISO_REQUESTS"
    write_metalink installer.iso "$ISO_DIGEST" "<hash type=\"sha-512\">$bad_sha512</hash>" "$mirror"
    fetch_mock_network --output "$ISO_OUTPUT"
    [[ $status -eq 0 ]]
    jq -e '.status == "downloaded" and .download_transport == "direct"' <<< "$output" > /dev/null
    ! grep -Fq -- 'https://approved.invalid/first.iso' "$ISO_REQUESTS"
}

function test_real_seed_creation_and_no_clobber { #@test
    require_media_tools ssh-keygen xorriso jq
    local private_key="$BATS_TEST_TMPDIR/fixture"
    local seed="$BATS_TEST_TMPDIR/seed with spaces.iso"
    local extracted="$BATS_TEST_TMPDIR/extracted"
    local digest actual kickstart
    local -a command=("$PROJECT/tools/build-azure-kickstart-seed.sh"
        --ssh-public-key "$private_key.pub" --output "$seed")
    ssh-keygen -q -N '' -t ed25519 -C 'ignored "comment"' -f "$private_key"
    run --separate-stderr "${command[@]}"
    [[ $status -eq 0 ]]
    digest=$(sha256sum < "$seed")
    digest=${digest%% *}
    jq -e --arg digest "$digest" '.seed_sha256 == $digest and .operator_launch_required == true' <<< "$output" > /dev/null
    run --separate-stderr xorriso -osirrox on -indev "$seed" -extract / "$extracted"
    [[ $status -eq 0 ]]
    (cd -- "$extracted" && sha256sum --strict --check SHA256SUMS)
    kickstart=$(< "$extracted/azure-linux-4.ks")
    [[ $kickstart == *'user --name=isoami-build --lock'* ]]
    [[ $kickstart == *'sshkey --username=isoami-build'* ]]
    [[ $kickstart == *'/etc/sudoers.d/90-isoami-build'* ]]
    [[ $kickstart != *'ignored "comment"'* ]]
    [[ $kickstart != *'PRIVATE KEY'* ]]
    run --separate-stderr "${command[@]}"
    [[ $status -ne 0 ]]
    actual=$(sha256sum < "$seed")
    [[ ${actual%% *} == "$digest" ]]
}

run_disk() {
    local script=$1
    shift
    # The child Bash receives the fixture's script and source path as arguments.
    # shellcheck disable=SC2016
    run_timed 8 env "$@" bash -euo pipefail -c '
        log() { printf "%s\n" "$*" >&2; }
        die() { log "$*"; exit 1; }
        source "$1"
        eval "$2"
    ' disk-test "$PROJECT/lib/disk.sh" "$script"
}

function test_measured_minimum_rejects_low_space_and_reference_is_advisory { #@test
    local setup_script="df() { printf 'Avail\\n1024\\n'; }
RUN_DIR=/"
    run_disk "$setup_script"$'\n'"disk_check_space 'Install' 2048 ''"
    [[ $status -ne 0 ]]
    [[ $stderr == *'at least 2048 bytes'* ]]
    run_disk "$setup_script"$'\n'"disk_check_space 'Install' 512 2048"
    [[ $status -eq 0 ]]
    [[ $stderr == *'2048-byte reference'* ]]
}

function test_heartbeat_preserves_foreground_failure_and_stops { #@test
    run_disk "disk_with_progress 'Test conversion' bash -c 'sleep 1.2; exit 7'" ISOAMI_HEARTBEAT_SECONDS=1
    [[ $status -eq 7 ]]
    [[ $stderr == *'Test conversion still running'* ]]
}

function test_bootstrap_port_is_local_and_only_attached_to_mutable_boot { #@test
    local launcher challenge=d4c80853-0517-4e2a-a799-12934c7ee48b
    local qemu_mock="$BATS_TEST_TMPDIR/qemu-mock"
    cat > "$qemu_mock" <<'MOCK'
#!/usr/bin/env bash
if [[ $# == 2 && $1 == -netdev && $2 == help ]]; then
    printf '%s\n' user
else
    printf '%s\n' "$@"
fi
MOCK
    chmod 0755 -- "$qemu_mock"
    launcher=$(cat <<'LAUNCHER'
disk_profile_value() {
    case "$1" in
        .target.architecture) echo x86_64 ;;
        '.vm.machine // "q35"') echo q35 ;;
        '.vm.accelerator // "kvm"') echo tcg ;;
        '.vm.cpu // "host"') echo max ;;
        '.vm.vcpus // 2') echo 2 ;;
        '.vm.memory_mib // 4096') echo 4096 ;;
        '.vm.disk_bus // "virtio"') echo virtio ;;
        '.vm.network // "none"') echo none ;;
        '.vm.console // "serial"') echo serial ;;
    esac
}
disk_config_value() { [[ $1 != *bootstrap_ssh_port* ]] || echo "${BOOTSTRAP_PORT:-2222}"; }
disk_check_accelerator() { :; }
disk_bios_rom() { :; }
disk_firmware_mode() { echo bios; }
need() { :; }
disk_launch /a /b '' '' '' "$BOOT_KIND"
LAUNCHER
)
    run_disk "$launcher" "HOST_QEMU_BIN=$qemu_mock" BOOT_KIND=mutable
    [[ $status -eq 0 ]]
    [[ $output == *'restrict=on,hostfwd=tcp:127.0.0.1:2222-:22'* ]]
    run_disk "$launcher" "HOST_QEMU_BIN=$qemu_mock" BOOT_KIND=fresh "ISOAMI_VALIDATION_CHALLENGE=$challenge"
    [[ $status -eq 0 ]]
    [[ $output != *hostfwd* ]]
    [[ $output == *"type=1,serial=isoami-validation-$challenge"* ]]
    run_disk "$launcher" "HOST_QEMU_BIN=$qemu_mock" BOOT_KIND=installer
    [[ $status -eq 0 ]]
    [[ $output != *hostfwd* ]]
    run_disk "$launcher" "HOST_QEMU_BIN=$qemu_mock" BOOT_KIND=mutable BOOTSTRAP_PORT=53
    [[ $status -ne 0 ]]
    [[ $stderr == *'localhost port'* ]]
}

function test_azure_signed_metadata_matches_the_approved_installation_image { #@test
    require_media_tools gpg jq
    local file="$SIGNED_FIXTURES/media-fixture-azure-linux-4.sha256"
    run_timed 20 "$PROJECT/tools/fetch-iso.sh" --profile azure-linux/4.0 --check-source \
        --checksum "$file" --signature "$file.asc"
    [[ $status == 0 ]]
    jq -e '.status=="signed-source-verified" and .profile_id=="azure-linux/4.0"
        and .signer_fingerprint=="2BC94FFF7015A5F28F1537AD0CD9FED33135CE90"
        and .sha256=="e895e7b957b89d5eeb9d467e1521dab329e0ed23a7009de105206ce9719e34d0"
        and .size_bytes==970461184 and .path==null' <<< "$output" >/dev/null
    sed 's/AzureLinux-4-/OtherLinux-4-/' "$file" > "$BATS_TEST_TMPDIR/modified"
    run_timed 20 "$PROJECT/tools/fetch-iso.sh" --profile azure-linux/4.0 --check-source \
        --checksum "$BATS_TEST_TMPDIR/modified" --signature "$file.asc"
    [[ $status != 0 && $stderr == *'signature is invalid'* ]]
}
