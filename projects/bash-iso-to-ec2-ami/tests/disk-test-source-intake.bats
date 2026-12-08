#!/usr/bin/env bats
# Purpose: Check how the approved vendor archive becomes a diagnostic disk and receipt.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, Python 3.9+, and GNU coreutils.
# Usage examples: bats tests/disk-test-source-intake.bats
# Known limitations: Synthetic archive fixtures and a qemu-img test double.
# AI generation info: OpenAI Codex, 2026-12-08.

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    local project="$BATS_TEST_DIRNAME/.."
    if ! command -v jq >/dev/null || ! command -v python3 >/dev/null; then
        skip 'jq and Python 3 are required'
    fi
    fixture_project="$BATS_TEST_TMPDIR/project"
    archive="$BATS_TEST_TMPDIR/source.tar.gz"
    out="$BATS_TEST_TMPDIR/run"
    lock="$fixture_project/profiles/fixture-1/disk.json"
    QEMU_LOG="$BATS_TEST_TMPDIR/qemu.log"
    export QEMU_LOG
    mkdir -p -- "$fixture_project/tools" "$fixture_project/profiles/fixture-1" "$BATS_TEST_TMPDIR/bin"
    cp -p -- "$project/tools/prepare-disk-input.sh" "$project/tools/disk_input_unpack.py" "$fixture_project/tools/"
    cat > "$BATS_TEST_TMPDIR/bin/qemu-img" <<'BASH'
#!/usr/bin/env bash
set -euo pipefail
[[ -n ${QEMU_LOG:-} ]]
printf '%s\n' "$1" >> "$QEMU_LOG"
case "$1" in
    convert)
        [[ $2 == -f && $3 == raw && $4 == -O && $5 == qcow2 && $6 == -S && $7 == 4k ]]
        cp -- "$8" "$9"
        ;;
    info)
        [[ $2 == -f && $3 == qcow2 && $4 == --output=json ]]
        size=$(stat -c %s -- "$5")
        jq -n --argjson size "$size" --arg backing "${MOCK_BACKING:-}" '
            {format:"qcow2","virtual-size":$size} +
            (if $backing == "" then {} else {"backing-filename":$backing} end)'
        ;;
    check)
        [[ $2 == -q && $3 == -f && $4 == qcow2 && -f $5 ]]
        ;;
    compare)
        [[ $2 == -q && $3 == -f && $4 == raw && $5 == -F && $6 == qcow2 ]]
        [[ ${MOCK_COMPARE_FAILURE:-0} == 0 ]]
        cmp -s -- "$7" "$8"
        ;;
    --version)
        printf '%s\n' 'qemu-img version 10.0.13 (test double)'
        ;;
    *) exit 64 ;;
esac
BASH
    chmod +x -- "$BATS_TEST_TMPDIR/bin/qemu-img"
    PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    export PATH
}

make_archive() {
    local mode=${1:-valid} digest bytes
    python3 - "$archive" "$mode" <<'PY'
import io
import sys
import tarfile

archive, mode = sys.argv[1:]
data = b"synthetic disk fixture" + bytes(1048576 - len(b"synthetic disk fixture"))
with tarfile.open(archive, "w:gz", format=tarfile.USTAR_FORMAT) as output:
    member = tarfile.TarInfo("expected.raw" if mode != "traversal" else "../expected.raw")
    if mode == "link":
        member.type = tarfile.SYMTYPE
        member.linkname = "hidden.raw"
        output.addfile(member)
    else:
        member.size = len(data)
        output.addfile(member, io.BytesIO(data))
    if mode == "extra":
        output.addfile(tarfile.TarInfo("extra.raw"))
PY
    digest=$(sha512sum < "$archive")
    bytes=$(stat -c %s -- "$archive")
    jq -n --arg sha "${digest%% *}" --argjson bytes "$bytes" '
        {schema:1,id:"fixture/1",architecture:"x86_64",
         source:{role:"installed-system",format:"tar.gz",url:"https://example.invalid/image.tar.gz",
                 checksum_url:"https://example.invalid/checksums",size_bytes:$bytes,sha512:$sha,
                 member:{name:"expected.raw",format:"raw",size_bytes:1048576}}}
    ' > "$lock"
}

intake() {
    run --separate-stderr timeout 20 "$fixture_project/tools/prepare-disk-input.sh" \
        --profile fixture/1 --source "$archive" --out "$out"
}

function test_verified_raw_intake_records_diagnostic_receipt_only { #@test
    make_archive
    intake
    [[ $status -eq 0 ]]
    local source_digest disk_digest
    source_digest=$(sha512sum < "$archive")
    disk_digest=$(sha256sum < "$out/disk.qcow2")
    jq -e --arg archive_sha "${source_digest%% *}" --arg disk_sha "${disk_digest%% *}" '
        .status == "normalized-for-diagnostics" and .ami_publication_authorized == false and
        .source.sha512 == $archive_sha and .member.name == "expected.raw" and
        .member.virtual_size_bytes == 1048576 and .member.sha256 == $disk_sha and
        .disk.sha256 == $disk_sha and .disk.raw_content_compare == "equal"
    ' <<< "$output"
    [[ $(stat -c %a -- "$out/disk.qcow2") == 400 ]]
    [[ ! -e $out/artifact.json && ! -e $out/source.raw && ! -e $out/verified.tar.gz ]]
    [[ $(< "$QEMU_LOG") == $'convert\ninfo\ncheck\ncompare\n--version' ]]
}

function test_mismatched_archive_hash_stops_before_parsing_or_qemu { #@test
    make_archive
    python3 - "$archive" <<'PY'
import sys
with open(sys.argv[1], "r+b") as archive:
    archive.write(b"x")
PY
    intake
    [[ $status -eq 1 && $stderr == *'SHA-512 differs from the publisher pin'* ]]
    [[ ! -e $out && ! -e $QEMU_LOG ]]
}

function test_unpinned_archive_size_stops_before_qemu { #@test
    make_archive
    printf 'x' >> "$archive"
    intake
    [[ $status -eq 1 && $stderr == *'regular file of the pinned size'* ]]
    [[ ! -e $out && ! -e $QEMU_LOG ]]
}

function test_symlink_source_is_rejected { #@test
    make_archive
    mv -- "$archive" "$archive.real"
    ln -s -- "$archive.real" "$archive"
    intake
    [[ $status -eq 1 ]]
    [[ ! -e $out && ! -e $QEMU_LOG ]]
}

function test_unsafe_member_path_is_rejected_even_with_matching_archive_hash { #@test
    make_archive traversal
    intake
    [[ $status -eq 1 && $stderr == *'exact regular RAW member'* ]]
    [[ ! -e $out && ! -e $QEMU_LOG && ! -e $BATS_TEST_TMPDIR/expected.raw ]]
}

function test_non_regular_member_is_rejected { #@test
    make_archive link
    intake
    [[ $status -eq 1 && $stderr == *'exact regular RAW member'* ]]
    [[ ! -e $out && ! -e $QEMU_LOG ]]
}

function test_extra_archive_member_is_rejected { #@test
    make_archive extra
    intake
    [[ $status -eq 1 && $stderr == *'only the pinned RAW member'* ]]
    [[ ! -e $out && ! -e $QEMU_LOG ]]
}

function test_existing_output_is_never_replaced { #@test
    make_archive
    mkdir -- "$out"
    printf 'retained' > "$out/existing"
    intake
    [[ $status -eq 1 && $stderr == *'output directory already exists'* ]]
    [[ $(< "$out/existing") == retained && ! -e $QEMU_LOG ]]
}

function test_qcow2_with_backing_file_cannot_publish_diagnostic_receipt { #@test
    make_archive
    export MOCK_BACKING=unexpected.raw
    intake
    [[ $status -eq 1 && $stderr == *'not a standalone QCOW2'* ]]
    [[ ! -e $out && $(< "$QEMU_LOG") == $'convert\ninfo' ]]
}

function test_raw_comparison_failure_preserves_no_partial_output { #@test
    make_archive
    export MOCK_COMPARE_FAILURE=1
    intake
    [[ $status -eq 1 && $stderr == *'does not match the RAW bytes'* ]]
    [[ ! -e $out && $(< "$QEMU_LOG") == $'convert\ninfo\ncheck\ncompare' ]]
    ! compgen -G "$BATS_TEST_TMPDIR/.disk-intake.*"
}
