#!/usr/bin/env bats
# Purpose: Exercise Oracle Linux 10 UEFI automation and the local-only build exit.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, xorriso and bubblewrap.
# Usage examples: bats tests/builder-test-oracle-uefi.bats
# Known limitations: Uses a synthetic ISO with real media assembly and VM and AWS command doubles.
# AI generation info: OpenAI Codex, 2026-12-07.

# shellcheck source=lib/builder-lib-fixture.sh
source "$BATS_TEST_DIRNAME/lib/builder-lib-fixture.sh"
# shellcheck source=lib/oci-lib-rpm-fixture.sh
source "$BATS_TEST_DIRNAME/lib/oci-lib-rpm-fixture.sh"

setup() {
    bats_require_minimum_version 1.14.0
    set -o pipefail
    status=255 output='' stderr=''
    MOCK_AUTOMATION_XORRISO=$(type -P xorriso) || :
    export MOCK_AUTOMATION_XORRISO MOCK_AUTOMATION_PROFILE=oracle-linux/10
    builder_setup
}

oracle_fixture_iso() {
    local tree=$ROOT/oracle-disc
    mkdir -p -- "$tree/images/pxeboot" "$tree"/{BaseOS,AppStream}/repodata
    printf 'synthetic OL installer kernel\n' > "$tree/images/pxeboot/vmlinuz"
    printf 'synthetic OL installer initrd\n' > "$tree/images/pxeboot/initrd.img"
    printf '<repomd/>' > "$tree/BaseOS/repodata/repomd.xml"
    if [[ ${1:-} != incomplete ]]; then
        printf '<repomd/>' > "$tree/AppStream/repodata/repomd.xml"
    fi
    cat > "$tree/.treeinfo" <<'TREEINFO'
[general]
arch = x86_64
family = Oracle Linux
variant = BaseOS
version = 10.3

[release]
name = Oracle Linux
short = OL
version = 10.3

[tree]
arch = x86_64
variants = BaseOS,AppStream

[variant-BaseOS]
id = BaseOS
repository = BaseOS

[variant-AppStream]
id = AppStream
repository = AppStream
TREEINFO
    "$MOCK_AUTOMATION_XORRISO" -as mkisofs -quiet -R -V OL-10-3-BaseOS-x86_64 -o "$ISO" "$tree"
}

oracle_fixture() {
    local stage=$ROOT/oracle-automated-project profile digest
    export MOCK_REPO_BUILD=false
    [[ -n $MOCK_AUTOMATION_XORRISO ]] || skip 'xorriso is needed to generate and read the ISO fixtures'
    builder_automation_sandbox_setup
    oracle_fixture_iso "${1:-}"
    mkdir -- "$stage"
    CLI_PATH=$stage/build-iso-to-ec2-ami.sh
    cp -a -- "$CLI" "$PROJECT/config" "$PROJECT/guest" "$PROJECT/lib" "$PROJECT/profiles" "$PROJECT/tools" "$stage/"
    profile=$stage/profiles/oracle-linux-10/guest.json
    digest=$(builder_digest "$ISO")
    if [[ ${1:-} == official ]]; then
        export MOCK_REPO_BUILD=true MOCK_ENA_SHA
        printf 'offline trusted ENA source fixture\n' > "$ROOT/ena-source.tar.gz"
        MOCK_ENA_SHA=$(builder_digest "$ROOT/ena-source.tar.gz")
        jq --arg sha "$digest" --arg ena "$MOCK_ENA_SHA" '
            .media.sha256=$sha | .guest.source_archive.sha256=$ena
        ' "$profile" > "$profile.next"
    else
        # Retain the v0.10 stock-ENA case mappings in an isolated legacy profile.
        jq --arg sha "$digest" '
            .media.sha256=$sha
            | del(.guest.repository_updates,.guest.repository_ids,.guest.kernel_family,
                  .guest.repository_package_manager,.guest.oci_inventory_stage,.guest.kernel_release_pattern,
                  .guest.kernel_update_package,
                  .guest.ena_script,.guest.source_archive,.guest.ssm_agent)
            | .guest.ena_provider="kernel"
            | .guest.ena_kernel_packages=["kernel-core","kernel-modules-core","kernel-modules","kernel-modules-extra"]
        ' "$profile" > "$profile.next"
    fi
    mv -- "$profile.next" "$profile"
    # jq expands the digest argument when loading the fixture configuration.
    # shellcheck disable=SC2016
    builder_config --arg sha "$digest" '
        .profile="oracle-linux/10" | .iso.sha256=$sha | del(.guest) |
        .automation={install_timeout_seconds:15,prepare_timeout_seconds:15,verify_timeout_seconds:15}
    '
    if [[ $MOCK_REPO_BUILD == true ]]; then
        # shellcheck disable=SC2016
        builder_config --arg source "$ROOT/ena-source.tar.gz" '.guest={source_archive:$source}'
    fi
    rm -- "$ROOT/bin/qemu-system-x86_64" "$ROOT/bin/xorriso"
    ln -s -- "$PROJECT/tests/lib/builder-mock-automation-qemu.sh" "$ROOT/bin/qemu-system-x86_64"
    cat > "$ROOT/bin/xorriso" <<'WRAPPER'
#!/usr/bin/env bash
exec "$MOCK_AUTOMATION_XORRISO" "$@"
WRAPPER
    chmod +x -- "$ROOT/bin/xorriso"
}

oracle_remove_aws() {
    jq .aws "$CONFIG" > "$ROOT/aws-settings.json"
    builder_config 'del(.aws)'
    mv -- "$ROOT/bin/aws" "$ROOT/aws-mock"
    cat > "$ROOT/bin/aws" <<'GUARD'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_TEST_DIR/forbidden-aws-calls"
exit 99
GUARD
    chmod +x -- "$ROOT/bin/aws"
}

oracle_restore_aws() {
    mv -- "$ROOT/aws-mock" "$ROOT/bin/aws"
    # jq expands the staged settings argument.
    # shellcheck disable=SC2016
    builder_config --slurpfile settings "$ROOT/aws-settings.json" '.aws=$settings[0]'
}

oracle_assert_export_blocked() {
    [[ $status -ne 0 && $status -ne 124 && ! -e $RUN_DIR/artifact.json &&
        ! -e $RUN_DIR/image.vmdk && ! -e $RUN_DIR/aws-state.json && ! -e $ROOT/forbidden-aws-calls ]]
}

oracle_assert_local_export() {
    local guest_digest disk_digest image_digest
    guest_digest=$(builder_digest "$RUN_DIR/guest-evidence.json")
    disk_digest=$(builder_digest "$RUN_DIR/install.qcow2")
    image_digest=$(builder_digest "$RUN_DIR/image.vmdk")
    jq -es --arg run "$RUN_DIR" --arg sha "$image_digest" '
        length == 1 and (.[0] |
        .run_id == "test-run" and .profile_id == "oracle-linux/10" and .run_dir == $run and
        .artifact_path == ($run + "/image.vmdk") and .artifact_sha256 == $sha and
        .manifest_path == ($run + "/artifact.json") and .guest_evidence_path == ($run + "/guest-evidence.json") and
        (has("ami_id") | not) and (has("aws") | not))
    ' <<< "$output"
    jq -e --arg disk "$disk_digest" '
        .profile_id == "oracle-linux/10" and .os_id == "ol" and .os_version == "10.3" and
        .disk_sha256 == $disk and .boot_mode == "uefi" and .esp_fallback and .root_on_nvme and
        .cloud_init_ready and .selinux_mode == "Enforcing" and .ena_provider == "kernel" and
        .ena_abi == null and .ena_kernel.module_owner == "kernel-modules-core"
    ' "$RUN_DIR/guest-evidence.json"
    jq -e --arg proof "$guest_digest" --arg sha "$image_digest" '
        .boot_mode == "uefi" and .ena_ready and .sha256 == $sha and .guest_evidence_sha256 == $proof
    ' "$RUN_DIR/artifact.json"
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_build_only_exports_verified_uefi_nvme_image_without_aws { #@test
    oracle_fixture
    oracle_remove_aws
    MOCK_MISSING_PACKAGE=awscli-2 run --separate-stderr builder_sandbox_cli build --apply --build-only
    [[ $status -eq 0 ]]
    oracle_assert_local_export
    [[ ! -e $RUN_DIR/aws-state.json && ! -e $ROOT/forbidden-aws-calls ]]
    jq -e '.purpose == "build-only" and .ready and .aws_cli.install_evidence == "not-required"' "$RUN_DIR/host-evidence.json"
    builder_calls aws | jq -e 'length == 0'
    builder_calls rpm | jq -e 'all(.[]; index("awscli-2") == null)'
    builder_calls qemu-system-x86_64 | jq -e --arg iso "$ISO" --arg firmware "$OVMF_CODE" '
        length == 3 and
        all(.[]; any(.[]; startswith("if=pflash,unit=0,") and endswith("file=" + $firmware))) and
        any(.[0][]; contains("id=installer,") and contains("readonly=on,") and endswith("file=" + $iso)) and
        any(.[0][]; contains("id=seed,") and contains("readonly=on,") and endswith("/install-seed.iso")) and
        (.[0] | index("-kernel") != null and index("-initrd") != null) and
        any(.[0][]; contains("inst.ks=hd:LABEL=ISOAMI_KS:/ks.cfg") and contains("inst.cmdline") and
            contains("inst.repo=cdrom") and contains("inst.stage2=hd:LABEL=OL-10-3-BaseOS-x86_64")) and
        any(.[1][]; endswith("/guest-kit.iso")) and
        any(.[1][]; startswith("type=1,serial=isoami-prepare-")) and
        (any(.[2][]; contains("media=cdrom")) | not) and
        any(.[2][]; contains("nvme,drive=guestdisk")) and any(.[2][]; endswith("/boot.qcow2")) and
        any(.[2][]; startswith("type=1,serial=isoami-validation-"))
    '
    local seed=$ROOT/fixture-observed-seed kit=$ROOT/fixture-observed-kit
    [[ -s $seed/ks.cfg && -s $seed/auto-prepare.sh && -s $seed/auto-prepare.service && -s $seed/SHA256SUMS ]]
    [[ -s $kit/prepare-guest.sh && -s $kit/console-evidence.sh && -s $kit/iso-ami-console-evidence.service &&
        ! -e $kit/ena.sh && ! -e $kit/ena-source.pin && ! -e $kit/nitro-preflight.py && ! -e $kit/rpms ]]
    jq -e '.id == "oracle-linux/10" and .guest.ena_provider == "kernel"' "$kit/profile.json"
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_publish_reuses_sealed_build_only_artifact { #@test
    oracle_fixture
    oracle_remove_aws
    run --separate-stderr builder_sandbox_cli build --apply --build-only
    [[ $status -eq 0 && ! -e $ROOT/forbidden-aws-calls ]]
    local sha proof
    sha=$(builder_digest "$RUN_DIR/image.vmdk")
    proof=$(builder_digest "$RUN_DIR/guest-evidence.json")
    oracle_restore_aws
    run --separate-stderr builder_sandbox_cli publish --apply
    [[ $status -eq 0 ]]
    jq -e '.ami_available and .ami_id == "ami-00000000000000001"' "$RUN_DIR/aws-state.json"
    jq -e '.Images[0] | .BootMode == "uefi" and .EnaSupport and (.Public | not)' "$RUN_DIR/aws-image.json"
    [[ $(builder_digest "$RUN_DIR/image.vmdk") == "$sha" && $(builder_digest "$RUN_DIR/guest-evidence.json") == "$proof" ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    builder_calls qemu-img | jq -e 'map(select(.[1]=="convert")) | length == 1'
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_build_registers_private_uefi_ami { #@test
    oracle_fixture
    run --separate-stderr builder_sandbox_cli build --apply
    [[ $status -eq 0 ]]
    jq -es 'length == 1 and (.[0] |
        .profile_id == "oracle-linux/10" and .ami_available and .ami_id == "ami-00000000000000001")
    ' <<< "$output"
    jq -e '.Images[0] | .BootMode == "uefi" and .EnaSupport and (.Public | not)' "$RUN_DIR/aws-image.json"
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_build_resumes_local_checkpoint_and_publishes { #@test
    oracle_fixture
    oracle_remove_aws
    run --separate-stderr builder_sandbox_cli build --apply --build-only
    [[ $status -eq 0 && ! -e $ROOT/forbidden-aws-calls ]]
    local sha checkpoint
    sha=$(builder_digest "$RUN_DIR/image.vmdk")
    checkpoint=$(builder_digest "$RUN_DIR/automation-run.json")
    oracle_restore_aws
    run --separate-stderr builder_sandbox_cli build --apply
    [[ $status -eq 0 ]]
    jq -es 'length == 1 and (.[0] |
        .profile_id == "oracle-linux/10" and .ami_available and .ami_id == "ami-00000000000000001")
    ' <<< "$output"
    [[ $(builder_digest "$RUN_DIR/image.vmdk") == "$sha" &&
        $(builder_digest "$RUN_DIR/automation-run.json") == "$checkpoint" ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    builder_calls qemu-img | jq -e 'map(select(.[1]=="convert")) | length == 1'
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_local_retry_rejects_changed_sealed_vmdk { #@test
    oracle_fixture
    oracle_remove_aws
    run --separate-stderr builder_sandbox_cli build --apply --build-only
    [[ $status -eq 0 && ! -e $ROOT/forbidden-aws-calls ]]
    printf 'changed bytes after sealing\n' >> "$RUN_DIR/image.vmdk"
    run --separate-stderr builder_sandbox_cli build --apply --build-only
    [[ $status -ne 0 && $status -ne 124 && -z $output && $stderr == *'SHA-256 mismatch'* ]]
    [[ ! -e $RUN_DIR/aws-state.json && ! -e $ROOT/forbidden-aws-calls ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
    builder_calls qemu-img | jq -e 'map(select(.[1]=="convert")) | length == 1'
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_build_only_requires_kvm_access { #@test
    oracle_fixture
    oracle_remove_aws
    local i
    for i in "${!SANDBOX[@]}"; do
        if [[ ${SANDBOX[i]} == --dev-bind && ${SANDBOX[i+2]} == /dev/kvm ]]; then
            SANDBOX=("${SANDBOX[@]:0:i}" "${SANDBOX[@]:i+3}")
            break
        fi
    done
    run --separate-stderr builder_sandbox_cli build --apply --build-only
    oracle_assert_export_blocked
    [[ $stderr == *'kvm-device-unavailable'* && ! -e $RUN_DIR/install.qcow2 ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_installer_rejects_incomplete_offline_iso { #@test
    oracle_fixture incomplete
    oracle_remove_aws
    run --separate-stderr builder_sandbox_cli build --apply --build-only
    oracle_assert_export_blocked
    [[ $stderr =~ [Aa]pp[Ss]tream|[Rr]epomd|[Oo]ffline|[Dd][Vv][Dd] ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_build_rejects_changed_installation_iso { #@test
    oracle_fixture
    oracle_remove_aws
    printf 'changed bytes after hashing\n' >> "$ISO"
    run --separate-stderr builder_sandbox_cli build --apply --build-only
    oracle_assert_export_blocked
    [[ $stderr == *'SHA-256 mismatch'* ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 0'
}

oracle_invalid_guest_proof() {
    oracle_fixture
    oracle_remove_aws
    MOCK_AUTOMATION_SCENARIO=$1 run --separate-stderr builder_sandbox_cli build --apply --build-only
    oracle_assert_export_blocked
    [[ $stderr =~ [Ee]vidence && ! -e $RUN_DIR/guest-evidence.json ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 3'
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_build_rejects_wrong_guest_release { #@test
    oracle_invalid_guest_proof oracle-wrong-release
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_build_requires_packaged_ena_proof { #@test
    oracle_invalid_guest_proof oracle-missing-packaged-ena
    MOCK_AUTOMATION_SCENARIO=oracle-unowned-ena run --separate-stderr builder_sandbox_cli build --apply --build-only
    oracle_assert_export_blocked
    [[ $stderr =~ [Ee]vidence && ! -e $RUN_DIR/guest-evidence.json ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 4'
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_build_requires_nvme_root_and_selinux_enforcing { #@test
    oracle_invalid_guest_proof oracle-nvme-root-missing
    MOCK_AUTOMATION_SCENARIO=oracle-permissive-selinux run --separate-stderr builder_sandbox_cli build --apply --build-only
    oracle_assert_export_blocked
    [[ $stderr =~ [Ee]vidence && ! -e $RUN_DIR/guest-evidence.json ]]
    builder_calls qemu-system-x86_64 | jq -e 'length == 4'
}

oracle_collector_fixture() {
    builder_automation_sandbox_setup
    local module_path native_lib=$ROOT/native-usr-lib fixture_lib=$ROOT/fixture-usr-lib entry
    COLLECTOR=$ROOT/collector/collect-evidence.sh
    export COLLECTOR_RELEASE=6.12.0-1.test.el10.x86_64
    export COLLECTOR_MODULE="/usr/lib/modules/$COLLECTOR_RELEASE/kernel/drivers/net/ethernet/amazon/ena/ena.ko.zst"
    export COLLECTOR_RPM_MODULE=${COLLECTOR_MODULE#/usr}
    export COLLECTOR_SHADOW="/usr/lib/modules/$COLLECTOR_RELEASE/updates/dkms/ena.ko.zst"
    module_path=$fixture_lib/${COLLECTOR_MODULE#/usr/lib/}
    mkdir -p -- "$native_lib" "${module_path%/*}" "$fixture_lib/modules/$COLLECTOR_RELEASE/updates/dkms" "${COLLECTOR%/*}"
    # Mirror the host's runtime libraries and supply a private module tree.
    # This also works on build hosts where /usr/lib/modules is absent.
    for entry in /usr/lib/*; do
        [[ ${entry##*/} != modules ]] || continue
        ln -s -- "$native_lib/${entry##*/}" "$fixture_lib/${entry##*/}"
    done
    SANDBOX+=(--ro-bind /usr/lib "$native_lib" --ro-bind "$fixture_lib" /usr/lib)
    printf 'ID=ol\nVERSION_ID="10.3"\n' > "$OS_RELEASE"
    printf 'synthetic in-tree ENA module bytes\n' > "$module_path"
    cp -- "$module_path" "$fixture_lib/${COLLECTOR_SHADOW#/usr/lib/}"
    COLLECTOR_DIGEST=$(builder_digest "$module_path")
    export COLLECTOR_DIGEST
    cp -- "$PROJECT/guest/collect-evidence.sh" "$COLLECTOR"
    jq '.guest.ena_provider="kernel" | .guest.ena_kernel_packages=["kernel-modules-core"]' \
        "$PROJECT/profiles/oracle-linux-10/guest.json" > "${COLLECTOR%/*}/profile.json"
    cat > "$ROOT/bin/modinfo" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ $1 == -k && $2 == "$COLLECTOR_RELEASE" && $3 == -F && $5 == -- && $6 == ena ]]
case $4 in
    filename) printf '%s\n' "${COLLECTOR_EFFECTIVE_MODULE:-$COLLECTOR_MODULE}" ;;
    vermagic) printf '%s SMP mod_unload modversions\n' "$COLLECTOR_RELEASE" ;;
    alias) printf 'pci:v00001d0fd0000ec20sv*sd*bc*sc*i*\n' ;;
    *) exit 1 ;;
esac
MOCK
    cat > "$ROOT/bin/uname" <<'MOCK'
#!/usr/bin/env bash
case $1 in
    -r) printf '%s\n' "$COLLECTOR_RELEASE" ;;
    -m) printf 'x86_64\n' ;;
    *) exit 1 ;;
esac
MOCK
    rm -- "$ROOT/bin/rpm"
    cat > "$ROOT/bin/rpm" <<'MOCK'
#!/usr/bin/env bash
set -eu
if [[ $1 == -qa ]]; then
    [[ $* == *'%{EPOCHNUM}'* && -n ${COLLECTOR_LIVE_RPM_DB:-} ]]
    exec cat -- "$COLLECTOR_LIVE_RPM_DB"
fi
[[ $1 == -qf && $2 == --qf && $4 == -- && -f $5 ]]
[[ $5 == "${COLLECTOR_DB_MODULE:-$COLLECTOR_RPM_MODULE}" ]]
case $3 in
    '%{NAME}\t%{VERSION}-%{RELEASE}.%{ARCH}\n')
        printf '%s\t%s\n' "${COLLECTOR_OWNER:-kernel-modules-core}" "${COLLECTOR_PACKAGED_RELEASE:-$COLLECTOR_RELEASE}"
        ;;
    '[%{FILENAMES}\t%{FILEDIGESTS}\n]')
        printf '%s\t%s\n' "$5" "${COLLECTOR_RPM_DIGEST:-$COLLECTOR_DIGEST}"
        ;;
    *) exit 1 ;;
esac
MOCK
    chmod +x -- "$ROOT/bin/modinfo" "$ROOT/bin/uname" "$ROOT/bin/rpm"
}

oracle_collect() {
    builder_execute "${SANDBOX[@]}" bash "$COLLECTOR" --profile oracle-linux/10 --challenge oracle-test
}

oracle_assert_collector_verifies_ena() {
    [[ $status -eq 0 ]]
    jq -e --arg sha "$COLLECTOR_DIGEST" --arg release "$COLLECTOR_RELEASE" '
        .ena_ready and .ena_provider == "kernel" and .ena_abi == null and
        .ena_kernel == {schema:1,kind:"module",kernel_release:$release,module_owner:"kernel-modules-core",
                        packaged_release:$release,module_sha256:$sha}
    ' <<< "$output"
}

# bats test_tags=regression,builder,oracle-linux,ena
function test_oracle_collector_verifies_stock_ena_rpm_digest { #@test
    oracle_collector_fixture
    run --separate-stderr oracle_collect
    oracle_assert_collector_verifies_ena
    COLLECTOR_EFFECTIVE_MODULE=$COLLECTOR_RPM_MODULE run --separate-stderr oracle_collect
    oracle_assert_collector_verifies_ena
    COLLECTOR_DB_MODULE=$COLLECTOR_MODULE run --separate-stderr oracle_collect
    oracle_assert_collector_verifies_ena
}

oracle_assert_collector_rejects_ena() {
    [[ $status -eq 0 ]]
    jq -e '.ena_provider == "kernel" and .ena_ready == false and .ena_kernel == null' <<< "$output"
}

# bats test_tags=regression,builder,oracle-linux,ena
function test_oracle_collector_rejects_unverified_ena_modules { #@test
    oracle_collector_fixture
    COLLECTOR_RPM_DIGEST=$(printf '%064d' 0) run --separate-stderr oracle_collect
    oracle_assert_collector_rejects_ena
    COLLECTOR_OWNER=unapproved-kernel run --separate-stderr oracle_collect
    oracle_assert_collector_rejects_ena
    COLLECTOR_PACKAGED_RELEASE=6.12.0-2.test.el10.x86_64 run --separate-stderr oracle_collect
    oracle_assert_collector_rejects_ena
    COLLECTOR_EFFECTIVE_MODULE=$COLLECTOR_SHADOW run --separate-stderr oracle_collect
    oracle_assert_collector_rejects_ena
}

# bats test_tags=regression,builder,oracle-linux,oci
function test_oracle_collector_rejects_changed_live_oci_rpm_inventory { #@test
    oracle_collector_fixture
    local state="$ROOT/oci-state" data="$ROOT/oci-data" comparator="$ROOT/oci-comparator" digest
    local policy="$PROJECT/guest/oci-rpm-policy.sh"
    mkdir -- "$state" "$comparator"
    ln -s -- "$BATS_TEST_DIRNAME/lib/oci-mock-rpm-version.sh" "$comparator/rpm"
    oci_fixture_rpm_data "$PROJECT" oracle-linux/10 "$data" isoami-ol10-baseos
    PATH="$comparator:$PATH" bash "$policy" resolve "$data/oci-plan.json" "$data/oci-candidates.tsv" > "$state/oci-rpm-resolved.json"
    bash "$policy" verify "$state/oci-rpm-resolved.json" "$data/oci-installed.tsv" > "$state/oci-rpm-install.json"
    cp -- "$policy" "$state/"
    awk -F '\t' '{print $1 "-" $2 ":" $3 "-" $4 "." $5}' "$data/oci-installed.tsv" > "$state/repository-install.rpms"
    digest=$(builder_digest "$state/repository-install.rpms")
    jq -n --arg sha "$digest" --arg release "$COLLECTOR_RELEASE" --slurpfile oci "$state/oci-rpm-install.json" '
        {schema:1,kernel_release:$release,repos:$oci[0].repositories,rpm_manifest_sha256:$sha,
         kernel_update_policy:{default_kernel_package:"kernel-uek-core",update_default:true},
         oci_rpm:($oci[0] | {schema,profile_id,image,inventory_sha256,policy_sha256,resolved_sha256,counts})}
    ' > "$state/repository-install.json"
    local guest_etc="$ROOT/collector-etc"
    mkdir -p -- "$guest_etc/sysconfig"
    cp -- "$OS_RELEASE" "$guest_etc/os-release"
    printf '%s\n' 'DEFAULTKERNEL=kernel-uek-core' 'UPDATEDEFAULT=yes' > "$guest_etc/sysconfig/kernel"
    SANDBOX+=(--tmpfs /run --tmpfs /var --ro-bind "$state" /var/lib/iso-ami --ro-bind "$guest_etc" /etc)
    COLLECTOR_LIVE_RPM_DB="$data/oci-installed.tsv" run --separate-stderr oracle_collect
    [[ $status -eq 0 ]]
    jq -e '.repository_install.oci_rpm.counts.installed == 165' <<< "$output"

    sed '/^bash\t/d' "$data/oci-installed.tsv" > "$data/oci-missing.tsv"
    COLLECTOR_LIVE_RPM_DB="$data/oci-missing.tsv" run --separate-stderr oracle_collect
    [[ $status -eq 0 && $stderr == *bash* ]]
    jq -e '.repository_install == null' <<< "$output"

    printf '%s\n' 'DEFAULTKERNEL=kernel-core' 'UPDATEDEFAULT=yes' > "$guest_etc/sysconfig/kernel"
    COLLECTOR_LIVE_RPM_DB="$data/oci-installed.tsv" run --separate-stderr oracle_collect
    [[ $status -eq 0 ]]
    jq -e '.repository_install == null' <<< "$output"
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_online_build_accepts_uek_with_official_tools_and_offline_verification { #@test
    oracle_fixture official
    oracle_remove_aws
    run --separate-stderr builder_sandbox_cli build --apply --build-only
    [[ $status -eq 0 ]]
    jq -e '.ena_provider == "kbuild" and .ena_abi.build_method == "kbuild"
           and (.kernel_release | contains("el10uek")) and .serial_console_ready
           and .ssm_service.active and .aws_cli_provider == "rpm"
           and .repository_install.kernel_update_policy == {default_kernel_package:"kernel-uek-core",update_default:true}
           and .repository_install.oci_rpm.counts == {inventory:167,include:165,map:0,exclude:2,installed:165}
           and .repository_install.oci_rpm.profile_id == "oracle-linux/10"' "$RUN_DIR/guest-evidence.json"
    builder_calls qemu-system-x86_64 | jq -e '
        length == 3 and (.[0] | index("user,id=guestnet,ipv6=off") != null)
        and (.[1] | index("user,id=guestnet,ipv6=off") != null)
        and (.[2] | index("-netdev") == null and index("-nic") != null)
    '
    [[ ! -e $RUN_DIR/aws-state.json && -f $ROOT/fixture-observed-kit/ena.sh &&
        -f $ROOT/fixture-observed-kit/install-aws-tools.sh && -f $ROOT/fixture-observed-kit/aws-cli-proof.sh &&
        -f $ROOT/fixture-observed-seed/oci-rpm-policy.json && -f $ROOT/fixture-observed-seed/oci-rpms.tsv &&
        -f $ROOT/fixture-observed-seed/oci-rpm-policy.sh && -f $ROOT/fixture-observed-seed/oci-rpm-install.sh ]]
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_online_build_rejects_wrong_kernel_repo_or_ssm_proof { #@test
    oracle_fixture official
    oracle_remove_aws
    local scenario
    for scenario in oracle-rhck oracle-repo-mismatch oracle-missing-ssm oracle-missing-oci \
        oracle-wrong-oci-digest oracle-wrong-oci-count; do
        MOCK_AUTOMATION_SCENARIO=$scenario run --separate-stderr builder_sandbox_cli build --apply --build-only
        oracle_assert_export_blocked
        [[ $stderr =~ [Ee]vidence && ! -e $RUN_DIR/guest-evidence.json ]]
    done
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_repository_network_negotiates_passt_slirp_or_blocked { #@test
    local mock="$PROJECT/tests/lib/builder-mock-automation-qemu.sh"
    printf '%s\n' '#!/usr/bin/env bash' '[[ $* == --help ]] || exit 99' \
        'printf "%s\n" "--ipv4-only --no-map-gw --socket --one-off --foreground"' > "$ROOT/bin/passt"
    chmod 0755 "$ROOT/bin/passt"
    # The child Bash receives these positional arguments.
    # shellcheck disable=SC2016
    local probe='source "$1"; die() { printf "%s\n" "$*" >&2; exit 1; }; HOST_QEMU_BIN="$2" disk_repository_backend'
    MOCK_AUTOMATION_BACKEND=stream PATH="$ROOT/bin:$PATH" run --separate-stderr bash -c "$probe" _ "$PROJECT/lib/disk.sh" "$mock"
    [[ $status -eq 0 && $output == passt ]]
    MOCK_AUTOMATION_BACKEND=user PATH="$ROOT/bin:$PATH" run --separate-stderr bash -c "$probe" _ "$PROJECT/lib/disk.sh" "$mock"
    [[ $status -eq 0 && $output == slirp ]]
    MOCK_AUTOMATION_BACKEND=tap PATH="$ROOT/bin:$PATH" run --separate-stderr bash -c "$probe" _ "$PROJECT/lib/disk.sh" "$mock"
    [[ $status -eq 1 && $stderr == *'SLIRP user backend'* ]]
}
