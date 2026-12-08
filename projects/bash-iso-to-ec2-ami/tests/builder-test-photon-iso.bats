#!/usr/bin/env bats
# Purpose: Check Photon ISO staging, boot policy, evidence, and private AMI publication.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, xorriso, unshare, and bubblewrap.
# Usage examples: bats tests/builder-test-photon-iso.bats
# Known limitations: Uses synthetic ISO files with real ISO staging and QEMU and AWS command doubles.
# AI generation info: OpenAI Codex, 2026-12-08.

# shellcheck source=lib/builder-lib-fixture.sh
source "$BATS_TEST_DIRNAME/lib/builder-lib-fixture.sh"

setup() {
    bats_require_minimum_version 1.14.0
    set -o pipefail
    status=255 output='' stderr=''
    MOCK_AUTOMATION_XORRISO=$(type -P xorriso) || skip 'xorriso is required for synthetic installer media'
    export MOCK_AUTOMATION_XORRISO
    export MOCK_REPO_BUILD=true MOCK_AUTOMATION_PROFILE=photon-os/5.0
    builder_setup
}

teardown() {
    local tree
    for tree in "$ROOT/fixture-observed-seed" "$ROOT/fixture-observed-kit"; do
        if [[ -d $tree ]]; then
            # xorriso can restore read-only ISO directory permissions.
            find "$tree" -type d -exec chmod u+w -- {} +
        fi
    done
}

photon_fixture_media() {
    local tree=$1 iso_path=$2 variant=$3
    mkdir -p -- "$tree/isolinux" "$tree/RPMS/repodata"
    printf 'mock Photon %s installer kernel\n' "$variant" > "$tree/isolinux/vmlinuz"
    printf 'mock Photon %s installer initramfs\n' "$variant" > "$tree/isolinux/initrd.img"
    printf '<repomd/>\n' > "$tree/RPMS/repodata/repomd.xml"
    "$MOCK_AUTOMATION_XORRISO" -as mkisofs -quiet -R -V PHOTON_20230425 -o "$iso_path" "$tree"
}

photon_fixture() {
    local stage=$ROOT/photon-project sha sha512 full_sha full_sha512 size full_size
    builder_automation_sandbox_setup
    unshare -Urn -- true || skip 'an isolated network namespace is required'
    SANDBOX=(unshare -Urn -- "${SANDBOX[@]}")
    rm -- "$ISO"
    FULL_ISO="$ROOT/photon full.iso"
    photon_fixture_media "$ROOT/minimal-tree" "$ISO" minimal
    photon_fixture_media "$ROOT/full-tree" "$FULL_ISO" full
    sha=$(builder_digest "$ISO")
    sha512=$(sha512sum < "$ISO" | cut -d ' ' -f 1)
    full_sha=$(builder_digest "$FULL_ISO")
    full_sha512=$(sha512sum < "$FULL_ISO" | cut -d ' ' -f 1)
    size=$(stat -c %s -- "$ISO")
    full_size=$(stat -c %s -- "$FULL_ISO")

    mkdir -- "$stage"
    CLI_PATH=$stage/build-iso-to-ec2-ami.sh
    cp -a -- "$CLI" "$PROJECT/config" "$PROJECT/guest" "$PROJECT/lib" "$PROJECT/profiles" "$PROJECT/tools" "$stage/"
    PROFILE_JSON=$stage/profiles/photon-os-5.0/guest.json
    printf 'mock local ENA source input\n' > "$ROOT/ena-source.tar.gz"
    MOCK_ENA_SHA=$(builder_digest "$ROOT/ena-source.tar.gz")
    export MOCK_ENA_SHA
    jq --arg sha "$sha" --arg sha512 "$sha512" --arg alternate "$full_sha" \
        --arg alternate512 "$full_sha512" --arg ena "$MOCK_ENA_SHA" \
        --argjson size "$size" --argjson alternate_size "$full_size" '
        .media.sha256=$sha | .media.sha512=$sha512
        | .media.verification.size_bytes=$size | .media.verification.max_size_bytes=$size
        | .media.alternates.full.sha256=$alternate | .media.alternates.full.sha512=$alternate512
        | .media.alternates.full.verification.size_bytes=$alternate_size
        | .media.alternates.full.verification.max_size_bytes=$alternate_size
        | .guest.source_archive.sha256=$ena
    ' "$PROFILE_JSON" > "$PROFILE_JSON.next"
    mv -- "$PROFILE_JSON.next" "$PROFILE_JSON"
    # jq interprets the passed variable.
    # shellcheck disable=SC2016
    builder_config --arg source "$ROOT/ena-source.tar.gz" '
        .profile="photon-os/5.0" | del(.iso.sha256)
        | .guest={source_archive:$source}
        | .automation={install_timeout_seconds:15,prepare_timeout_seconds:15,verify_timeout_seconds:15}
    '
    rm -- "$ROOT/bin/qemu-system-x86_64" "$ROOT/bin/xorriso"
    ln -s -- "$PROJECT/tests/lib/builder-mock-automation-qemu.sh" "$ROOT/bin/qemu-system-x86_64"
    cat > "$ROOT/bin/xorriso" <<'WRAPPER'
#!/usr/bin/env bash
exec "$MOCK_AUTOMATION_XORRISO" "$@"
WRAPPER
    chmod +x -- "$ROOT/bin/xorriso"
}

# bats test_tags=regression,builder,photon,uefi
function test_photon_minimal_iso_build_seals_disk_after_offline_install_and_nvme_proof { #@test
    photon_fixture
    builder_config 'del(.aws)'
    run --separate-stderr builder_sandbox_cli build --apply --build-only
    [[ $status -eq 0 ]]
    jq -es 'length == 1 and (.[0].profile_id == "photon-os/5.0") and (.[0] | has("ami_id") | not)' <<< "$output"
    jq -e '.profile_id == "photon-os/5.0" and .boot_mode == "uefi" and .ena_ready
        and (.guest_evidence_sha256 | test("^[a-f0-9]{64}$"))' "$RUN_DIR/artifact.json"
    jq -e '.os_id == "photon" and .os_version == "5.0" and .root_on_nvme
        and .repository_install.oci_rpm.profile_id == "photon-os/5.0"
        and .ena_abi.build_method == "kbuild" and .ena_load.loaded == true
        and .ena_load.kernel_release == .kernel_release and .ssm_service.active' "$RUN_DIR/guest-evidence.json"
    local seed=$ROOT/fixture-observed-seed kit=$ROOT/fixture-observed-kit
    [[ -s $seed/ks.cfg && -s $seed/INSTALL_NONCE && -s $seed/INSTALL_LABEL &&
       -s $seed/install-pre.sh && -s $seed/install-post.sh &&
       -s $seed/auto-prepare.sh && -s $seed/auto-prepare.service && -s $seed/SHA256SUMS &&
       -s $kit/oci-rpms.tsv && -s $kit/oci-rpm-policy.json && -s $kit/ena.sh && -s $kit/install-aws-tools.sh ]]
    (cd -- "$seed" && sha256sum --check --strict --quiet SHA256SUMS)
    builder_calls qemu-system-x86_64 | jq -e --arg iso "$ISO" '
        length == 3 and
        (.[0] | index("-kernel") != null and index("-initrd") != null and index("-netdev") == null
            and (any(.[]; contains("ks=/dev/sr1:/ks.cfg") and contains("photon.media=/dev/sr0")
                and contains("console=ttyS0,115200n8") and (contains("console=tty0") | not)))
            and (any(.[]; contains("id=installer,") and endswith("file=" + $iso)))) and
        (.[1] | index("-netdev") != null
            and any(.[]; endswith("/guest-kit.iso"))
            and any(.[]; startswith("type=1,serial=isoami-prepare-"))) and
        (.[2] | index("-netdev") == null and any(.[]; contains("nvme,drive=guestdisk"))
            and (any(.[]; contains("media=cdrom")) | not))'
    builder_calls aws | jq -e 'length == 0'
    [[ ! -e $RUN_DIR/aws-state.json ]]
}

# bats test_tags=regression,builder,photon,uefi
function test_photon_exact_full_iso_can_be_selected_by_pinned_sha256 { #@test
    photon_fixture
    # jq interprets both passed variables.
    # shellcheck disable=SC2016
    builder_config --arg iso "$FULL_ISO" --arg sha "$(builder_digest "$FULL_ISO")" '.iso={path:$iso,sha256:$sha}'
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -eq 0 ]]
    jq -e --arg sha "$(builder_digest "$FULL_ISO")" '
        .profile_id=="photon-os/5.0" and .iso.verified and .iso.sha256==$sha' <<< "$output"
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
    builder_calls aws | jq -e 'length == 0'
}

# bats test_tags=regression,builder,photon,uefi
function test_photon_declared_unpinned_iso_digest_fails_before_side_effects { #@test
    photon_fixture
    builder_config '.iso.sha256=("c"*64)'
    run --separate-stderr builder_sandbox_cli build --apply
    [[ $status -ne 0 && $status -ne 124 && ! -e $RUN_DIR/install.qcow2 ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
    builder_calls aws | jq -e 'length == 0'
}

# bats test_tags=regression,builder,photon,uefi
function test_photon_publisher_sha512_is_required_even_when_sha256_matches { #@test
    photon_fixture
    jq '.media.sha512=("d"*128)' "$PROFILE_JSON" > "$PROFILE_JSON.next"
    mv -- "$PROFILE_JSON.next" "$PROFILE_JSON"
    run --separate-stderr builder_sandbox_cli plan
    [[ $status -ne 0 && $status -ne 124 && $stderr == *SHA-512* ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
    builder_calls aws | jq -e 'length == 0'
}

# bats test_tags=regression,builder,photon,uefi
function test_photon_stop_before_export_when_oci_inventory_evidence_differs { #@test
    photon_fixture
    builder_config 'del(.aws)'
    MOCK_AUTOMATION_SCENARIO=photon-wrong-oci-digest run --separate-stderr builder_sandbox_cli build --apply --build-only
    [[ $status -ne 0 && $status -ne 124 && $stderr == *'OCI RPM'* ]]
    [[ ! -e $RUN_DIR/artifact.json && ! -e $RUN_DIR/image.vmdk && ! -e $RUN_DIR/aws-state.json ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    builder_calls aws | jq -e 'length == 0'
}

# bats test_tags=regression,builder,photon,ena
function test_photon_stop_before_export_when_ena_did_not_load { #@test
    photon_fixture
    builder_config 'del(.aws)'
    MOCK_AUTOMATION_SCENARIO=photon-missing-ena-load run --separate-stderr builder_sandbox_cli build --apply --build-only
    [[ $status -ne 0 && $status -ne 124 && $stderr == *ENA* ]]
    [[ ! -e $RUN_DIR/artifact.json && ! -e $RUN_DIR/image.vmdk && ! -e $RUN_DIR/aws-state.json ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    builder_calls aws | jq -e 'length == 0'
}

# bats test_tags=regression,builder,photon,uefi
function test_photon_publish_registers_private_uefi_ebs_ami_after_guest_proof { #@test
    photon_fixture
    run --separate-stderr builder_sandbox_cli build --apply
    [[ $status -eq 0 ]]
    jq -e '.profile_id == "photon-os/5.0" and .ami_available and .ami_id == "ami-00000000000000001"' <<< "$output"
    jq -e '.Images[0] | .BootMode == "uefi" and .EnaSupport and (.Public | not)' "$RUN_DIR/aws-image.json"
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    builder_calls aws | jq -e '
        any(.[]; index("import-snapshot") != null) and
        any(.[]; index("register-image") != null and index("--ena-support") != null)'
}
