#!/usr/bin/env bats
# Purpose: Verify ENA ABI evidence and reject invalid module provenance.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, and GNU coreutils.
# Usage examples: bats tests/ena-test-guest.bats
# Known limitations: Uses synthetic module files and kmod command shims.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    status=255 stderr=''
    ENA_SCRIPT="$BATS_TEST_DIRNAME/../guest/ena.sh"
    RELEASE=6.18.64-1.1.azl4.x86_64
    VERSION=2.18.0
    DIGEST=9e2c2f8debfcaca5076568d7bf0dcc9945a921339a9686b3a28e16e579e36571
    VERMAGIC="$RELEASE SMP mod_unload modversions "
    TARGET_ROOT="$BATS_TEST_TMPDIR/root"
    REPORT="$BATS_TEST_TMPDIR/ena.json"
    local module_root="$TARGET_ROOT/lib/modules/$RELEASE"
    local build_tree="$TARGET_ROOT/usr/src/kernels/$RELEASE"
    MODULE="$module_root/updates/dkms/ena.ko"
    SYMVERS="$build_tree/Module.symvers"
    RELEASE_FILE="$build_tree/include/config/kernel.release"
    local artifact="$TARGET_ROOT/var/lib/dkms/ena/$VERSION/$RELEASE/x86_64/module/ena.ko"
    local source="$TARGET_ROOT/usr/src/ena-$VERSION"
    local tools="$BATS_TEST_TMPDIR/tools"
    mkdir -p -- "${MODULE%/*}" "$module_root/kernel" "${artifact%/*}" \
        "${RELEASE_FILE%/*}" "$source" "$tools"
    printf '%s' 'module bytes' > "$MODULE"
    printf '%s' 'stock module bytes' > "$module_root/kernel/stock.ko.xz"
    printf '%s' 'module bytes' > "$artifact"
    printf '%s\n' '0xdeadbeef symbol1 vmlinux EXPORT_SYMBOL' \
        '0x01020304 symbol2 vmlinux EXPORT_SYMBOL_GPL' > "$SYMVERS"
    printf '%s\n' "$RELEASE" > "$RELEASE_FILE"
    printf '%s\n' "$DIGEST" > "$source/.iso-ami-source-sha256"
    ln -s -- "/usr/src/kernels/$RELEASE" "$module_root/build"
    cat > "$tools/modinfo" <<'MOCK'
#!/usr/bin/env bash
set -eu
if [[ ${0##*/} == modprobe ]]; then
    [[ $1 == --show-modversions && $# == 2 ]]
    printf '%s\n' "${TEST_CRC_ENTRIES}"
else
    case "$*" in
        *'-F filename '*) printf '%s\n' "${TEST_EFFECTIVE_MODULE}" ;;
        *'-F version '*) printf '%s\n' "${TEST_VERSION}" ;;
        *'-F vermagic '*'/updates/'*) printf '%s\n' "${TEST_MODULE_VERMAGIC}" ;;
        *'-F vermagic '*'/kernel/'*) printf '%s\n' "${TEST_STOCK_VERMAGIC}" ;;
        *'-F alias '*) printf 'pci:v00001D0Fd00000EC2sv*sd*bc*sc*i*\n' ;;
        *'-F signer '*) printf 'Test signing certificate\n' ;;
        *) exit 2 ;;
    esac
fi
MOCK
    chmod +x -- "$tools/modinfo"
    ln -s -- modinfo "$tools/modprobe"
    export PATH="$tools:$PATH"
    export TEST_EFFECTIVE_MODULE="$MODULE" TEST_VERSION="${VERSION}g"
    export TEST_MODULE_VERMAGIC="$VERMAGIC" TEST_STOCK_VERMAGIC="$VERMAGIC"
    export TEST_CRC_ENTRIES=$'0xdeadbeef symbol1\n0x01020304 symbol2'
}

verify_ena() {
    run --separate-stderr env "$@" bash "$ENA_SCRIPT" --verify --root "$TARGET_ROOT" \
        --kernel-release "$RELEASE" --version "$VERSION" --sha256 "$DIGEST" --evidence "$REPORT"
}

assert_ena_rejected() {
    local message=$1
    shift
    verify_ena "$@"
    [[ $status -ne 0 ]]
    [[ $stderr == *"$message"* ]]
    [[ ! -e $REPORT ]]
}

function test_full_abi_and_provenance_emit_evidence { #@test
    verify_ena
    [[ $status -eq 0 ]]
    jq -e --arg release "$RELEASE" --arg version "${VERSION}g" --arg module "$MODULE" \
        --arg digest "$DIGEST" --arg magic "$VERMAGIC" \
        '.kernel_release == $release and .module_version == $version and .module_path == $module
        and .source_sha256 == $digest and .vermagic == $magic and .matched_symbol_crcs == 2
        and .signer == "Test signing certificate"' "$REPORT" > /dev/null
}

function test_wrong_exact_target_headers_rejected { #@test
    printf '%s\n' '6.18.62-1.1.azl4.x86_64' > "$RELEASE_FILE"
    assert_ena_rejected 'development tree release mismatch'
}

function test_missing_kernel_symbol_evidence_rejected { #@test
    rm -- "$SYMVERS"
    assert_ena_rejected 'development tree is incomplete'
}

function test_module_with_same_release_and_different_vermagic_flags_rejected { #@test
    assert_ena_rejected 'vermagic differs' "TEST_MODULE_VERMAGIC=$RELEASE SMP mod_unload "
}

function test_wrong_ena_version_rejected { #@test
    assert_ena_rejected 'wrong effective ENA version' TEST_VERSION=2.18.01g
}

function test_effective_module_from_outside_target_updates_rejected { #@test
    local outside="$BATS_TEST_TMPDIR/shared/ena.ko"
    mkdir -- "${outside%/*}"
    printf '%s' 'module bytes' > "$outside"
    rm -- "$MODULE"
    ln -s -- "$outside" "$MODULE"
    assert_ena_rejected 'unexpected effective ENA module path'
}

function test_tampered_effective_module_rejected { #@test
    printf '%s' 'mutated module bytes' > "$MODULE"
    assert_ena_rejected 'does not match the DKMS artifact'
}

function test_required_symbol_crc_mismatch_rejected { #@test
    assert_ena_rejected 'different kernel CRC for symbol1' 'TEST_CRC_ENTRIES=0x00000000 symbol1'
}

function test_required_symbol_absent_rejected { #@test
    assert_ena_rejected 'missing or different kernel CRC for absent' 'TEST_CRC_ENTRIES=0x00000000 absent'
}

function test_empty_or_malformed_crc_dump_rejected { #@test
    assert_ena_rejected 'no required module CRC entries' TEST_CRC_ENTRIES=
    assert_ena_rejected 'invalid required module CRC entry' TEST_CRC_ENTRIES=malformed
}

enable_native_build_fixture() {
    local module_root="$TARGET_ROOT/lib/modules/$RELEASE" tools="$BATS_TEST_TMPDIR/tools"
    NATIVE_RECORD="$TARGET_ROOT/var/lib/iso-ami/ena-build/$RELEASE/$VERSION"
    NATIVE_ENA="$module_root/updates/iso-ami/ena.ko"
    mkdir -p -- "${NATIVE_ENA%/*}" "$NATIVE_RECORD" "$TARGET_ROOT/boot"
    cp -- "$MODULE" "$NATIVE_ENA"
    cp -- "$MODULE" "$NATIVE_RECORD/ena.ko"
    printf '%s\n' "$DIGEST" > "$NATIVE_RECORD/source.sha256"
    printf '%s\n' 'synthetic initrd image' > "$TARGET_ROOT/boot/initramfs-$RELEASE.img"
    export TEST_EFFECTIVE_MODULE="$NATIVE_ENA" TEST_MODULE_RELEASE="$RELEASE"
    cat > "$tools/lsinitrd" <<'MOCK'
#!/usr/bin/env bash
set -eu
entry="usr/lib/modules/$TEST_MODULE_RELEASE/updates/iso-ami/ena.ko"
case $# in
    1)
        [[ -f $1 ]]
        printf '  mounted archive entry %s\n' "$entry"
        if [[ ${TEST_INITRD_DUPLICATE:-} == yes ]]; then
            printf '  mounted archive entry usr/lib/modules/%s/kernel/ena.ko.xz\n' "$TEST_MODULE_RELEASE"
        fi ;;
    3)
        [[ $1 == -f && $2 == "$entry" && -f $3 ]]
        printf '%s' "${TEST_INITRD_MODULE:-module bytes}" ;;
    *) exit 99 ;;
esac
MOCK
    chmod +x -- "$tools/lsinitrd"
}

verify_native_ena() {
    run --separate-stderr env "$@" bash "$ENA_SCRIPT" --verify --build-method kbuild --check-initramfs \
        --root "$TARGET_ROOT" --kernel-release "$RELEASE" --version "$VERSION" --sha256 "$DIGEST" --evidence "$REPORT"
}

function test_native_ena_requires_proven_build_and_exact_initramfs_bytes { #@test
    enable_native_build_fixture
    verify_native_ena
    [[ $status -eq 0 ]]
    jq -e --arg release "$RELEASE" --arg module "$NATIVE_ENA" --arg digest "$DIGEST" '
        .kernel_release == $release and .build_method == "kbuild" and .module_path == $module
        and .source_sha256 == $digest and .matched_symbol_crcs == 2
        and (.initramfs_sha256 | type == "string" and length == 64)
        and .initramfs_module_sha256 == .module_sha256
    ' "$REPORT" >/dev/null
}

function test_native_ena_rejects_stock_or_dkms_fallback { #@test
    enable_native_build_fixture
    verify_native_ena "TEST_EFFECTIVE_MODULE=$MODULE"
    [[ $status -ne 0 && $stderr == *"outside the Kbuild directory"* && ! -e $REPORT ]]
}

function test_native_ena_rejects_wrong_source_provenance { #@test
    enable_native_build_fixture
    printf 'different source pin\n' > "$NATIVE_RECORD/source.sha256"
    verify_native_ena
    [[ $status -ne 0 && $stderr == *"Kbuild source digest"* && ! -e $REPORT ]]
}

function test_native_ena_rejects_initramfs_driver_mismatch_or_duplicate { #@test
    enable_native_build_fixture
    verify_native_ena 'TEST_INITRD_MODULE=old module'
    [[ $status -ne 0 && $stderr == *"ENA bytes differ from the effective module"* && ! -e $REPORT ]]
    verify_native_ena TEST_INITRD_DUPLICATE=yes
    [[ $status -ne 0 && $stderr == *"exactly one ENA module"* && ! -e $REPORT ]]
}
