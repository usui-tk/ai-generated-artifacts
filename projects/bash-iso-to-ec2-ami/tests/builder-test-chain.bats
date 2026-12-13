#!/usr/bin/env bats
# Purpose: Exercise the two EC2 build presets through the public CLI, including parent binding.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, Python 3, jq, coreutils, xorriso, unshare and bubblewrap.
# Usage examples: bats tests/builder-test-chain.bats
# Known limitations: Synthetic ISO trees, EC2 metadata and command doubles. No VM or cloud is used.
# AI generation info: OpenAI Codex, 2026-12-12.

# shellcheck source=lib/builder-lib-fixture.sh
source "$BATS_TEST_DIRNAME/lib/builder-lib-fixture.sh"

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    set -o pipefail
    MOCK_AUTOMATION_XORRISO=$(type -P xorriso) || skip 'xorriso is required for synthetic media'
    export MOCK_AUTOMATION_XORRISO MOCK_REPO_BUILD=true
    unset SMOKE_FIXTURE_STATE SMOKE_FIXTURE_SCENARIO
    builder_setup
    builder_automation_sandbox_setup
    SANDBOX=(unshare -Urn -- "${SANDBOX[@]}")
    builder_execute "${SANDBOX[@]}" true || skip 'requires an isolated network namespace'
    STAGE="$ROOT/product"
    CLI_PATH="$STAGE/build-iso-to-ec2-ami.sh"
    # Neither the synthetic inputs nor the generated work tree belong to the checkout.
    mkdir "$STAGE" "$ROOT/spy"
    cp -a -- "$CLI" "$PROJECT"/{config,guest,lib,profiles,tools} "$STAGE/"
    mv "$ROOT/bin/aws" "$ROOT/spy/aws"
    cp -p "$BATS_TEST_DIRNAME/aws_mock_smoke.py" "$ROOT/spy/smoke"
    ln -sf -- "$PROJECT/tests/lib/builder-mock-automation-qemu.sh" "$ROOT/bin/qemu-system-x86_64"
    cp -p "$BATS_TEST_DIRNAME/builder_mock_kvm.py" "$ROOT/bin/probe-peer"
    printf 'fixture firmware' > "$ROOT/bin/code.fd"
    printf 'fixture vars' > "$ROOT/bin/vars.fd"
    printf 'normal\n' > "$ROOT/bin/scenario"
    find "$FIRMWARE_SHARE" -type f -iname '*code*' -exec cp "$ROOT/bin/code.fd" '{}' \;
    find "$FIRMWARE_SHARE" -type f -iname '*vars*' -exec cp "$ROOT/bin/vars.fd" '{}' \;
    ln -sf -- "$MOCK_AUTOMATION_XORRISO" "$ROOT/bin/xorriso"
    export MOCK_ENA_SHA
    printf 'synthetic archive\n' > "$ROOT/ena"
    MOCK_ENA_SHA=$(builder_digest "$ROOT/ena")
    jq --arg sha "$MOCK_ENA_SHA" '.sha256=$sha' "$PROJECT/config/ena-source.lock.json" > "$STAGE/config/ena-source.lock.json"
    chain_doubles
}

# Leave the actual EC2 lineage, disk, profile hooks and registration code in place.
# Substitute only the host's local state, artifact transport and remote responses.
chain_doubles() {
    cat >> "$STAGE/lib/kvm-runtime.sh" <<'SESSION'

kvm_session_uid() { echo 1001; }
kvm_session_extension() { echo vmx; }
SESSION
    cat >> "$STAGE/lib/ec2-host.sh" <<'LOCAL'

ec2_host_kernel_args() { echo 'console=ttyS0'; }
ec2_host_validate_runtime() {
    echo '{"default_kernel_verified":true,"root_on_nvme":true,"ena_active":true,"cloud_init_complete":true,"ssm_agent_active":true,"ssm_agent_enabled":true}'
}
LOCAL
    cat > "$ROOT/bin/uname" <<'UNAME'
#!/usr/bin/env bash
if [[ $1 == -r && $MOCK_AUTOMATION_PROFILE == azure-linux/4.0 ]]; then
    echo '6.12.0-209.119.7.el10uek.x86_64'
else
    exec /usr/bin/uname "$@"
fi
UNAME
    cat > "$ROOT/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -eu
case "${!#}" in
    http://169.254.169.254/latest/api/token) echo test-token ;;
    http://169.254.169.254/latest/dynamic/instance-identity/document)
        grep -Fq test-token
        jq -cn --arg instance "$MOCK_INSTANCE" --arg image "$MOCK_IMAGE" \
            '{accountId:"123456789012",region:"ap-northeast-1",instanceId:$instance,imageId:$image}' ;;
    https://codeload.github.com/amzn/amzn-drivers/*)
        while [[ $1 != --output ]]; do shift; done
        cp "$MOCK_TEST_DIR/ena" "$2" ;;
    *) exit 91 ;;
esac
CURL
    cat > "$ROOT/bin/aws" <<'AWS'
#!/usr/bin/env bash
set -eu
case " $* " in
    *" ec2 describe-instances --instance-ids $MOCK_INSTANCE "*)
        jq -cn --arg host "$MOCK_INSTANCE" --arg image "$MOCK_IMAGE" '
            {Reservations:[{OwnerId:"123456789012",Instances:[{InstanceId:$host,ImageId:$image,
            State:{Name:"running"},Architecture:"x86_64",CurrentInstanceBootMode:"uefi",
            CpuOptions:{NestedVirtualization:"enabled"},MetadataOptions:{HttpEndpoint:"enabled",HttpTokens:"required"}}]}]}' ;;
    *" ec2 describe-images --owners self --image-ids $MOCK_IMAGE "*)
        cat "$MOCK_TEST_DIR/runs/ol10-case/aws-image.json" ;;
    *" ec2 describe-image-attribute --image-id $MOCK_IMAGE "*)
        jq -cn --arg image "$MOCK_IMAGE" '{ImageId:$image,LaunchPermissions:[]}' ;;
    *" ec2 run-instances "*|*" ec2 describe-instances "*|*" ec2 describe-instance-status "*|*" ec2 get-console-output "*|*" ssm "*)
        [[ -n ${SMOKE_FIXTURE_STATE:-} ]] || exit 92
        exec "$MOCK_TEST_DIR/spy/smoke" "$@" ;;
    *) exec "$MOCK_TEST_DIR/spy/aws" "$@" ;;
esac
AWS
    cat > "$STAGE/tools/fetch-iso.sh" <<'FETCH'
#!/usr/bin/env bash
set -eu
[[ $1 == --profile && $2 == "$MOCK_AUTOMATION_PROFILE" && $3 == --output ]]
echo "$2" >> "$MOCK_TEST_DIR/requests"
if [[ -e $4 ]]; then result=existing-verified; else cp "$MOCK_TEST_DIR/disc.iso" "$4"; result=downloaded; fi
sha=$(sha256sum < "$4")
jq -nc --arg sha "${sha%% *}" --arg id "$2" --arg path "$4" --arg status "$result" \
   '{schema_version:1,profile_id:$id,path:$path,sha256:$sha,status:$status}'
FETCH
    chmod 755 "$ROOT"/bin/{uname,aws,curl} "$STAGE/tools/fetch-iso.sh"
}

chain_host() {
    local guest tree="$ROOT/tree" volume
    if [[ $1 == al2023-ol10 ]]; then
        export MOCK_AUTOMATION_PROFILE=oracle-linux/10 MOCK_SELINUX_MODE=Permissive
        export MOCK_INSTANCE=i-11111111111111111 MOCK_IMAGE=ami-aaaaaaaaaaaaaaaaa
        export MOCK_AMI_ID=ami-00000000000000001 MOCK_SNAPSHOT_ID=snap-00000000000000001
        volume=OL-10-3-BaseOS-x86_64
        mkdir -p "$tree/images/pxeboot" "$tree"/{BaseOS,AppStream}/repodata
        echo fake > "$tree/images/pxeboot/vmlinuz"
        echo fake > "$tree/images/pxeboot/initrd.img"
        echo '[tree]' > "$tree/.treeinfo"
        echo '<repomd/>' > "$tree/BaseOS/repodata/repomd.xml"
        echo '<repomd/>' > "$tree/AppStream/repodata/repomd.xml"
    else
        export MOCK_AUTOMATION_PROFILE=azure-linux/4.0 MOCK_SELINUX_MODE=Enforcing
        export MOCK_INSTANCE=i-22222222222222222 MOCK_IMAGE="$2"
        export MOCK_AMI_ID=ami-00000000000000002 MOCK_SNAPSHOT_ID=snap-00000000000000002
        printf 'ID=ol\nVERSION_ID="10.3"\n' > "$OS_RELEASE"
        volume=CDROM
        tree="$ROOT/azure"
        mkdir -p "$tree/boot/x86_64/loader"
        echo fake > "$tree/boot/x86_64/loader/linux"
        echo fake > "$tree/boot/x86_64/loader/initrd"
    fi
    "$MOCK_AUTOMATION_XORRISO" -as mkisofs -quiet -R -V "$volume" -o "$ROOT/disc.iso" "$tree"
    guest="profiles/${MOCK_AUTOMATION_PROFILE/\//-}/guest.json"
    jq --arg sha "$(builder_digest "$ROOT/disc.iso")" --arg ena "$MOCK_ENA_SHA" \
        --argjson size "$(stat -c %s "$ROOT/disc.iso")" '
        .media.sha256=$sha | .media.verification.size_bytes=$size | .guest.source_archive.sha256=$ena
    ' "$PROJECT/$guest" > "$STAGE/$guest"
}

chain_build() {
    builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" build --work-root "$ROOT" \
        --account-id "$ACCOUNT_ID" --region ap-northeast-1 --bucket iso-ami-test-fixture --apply "$@"
}

# bats test_tags=regression,builder,automation,aws
function test_chain_build_publishes_both_images_from_preset_switches_and_rechecks_sharing { #@test
    chain_host al2023-ol10
    run --separate-stderr chain_build --preset al2023-ol10 --run-id ol10-case --allow-selinux-permissive
    if [[ $status != 0 ]]; then printf '%s\n' "$stderr"; return 1; fi
    local parent run_id
    parent=$(jq -er '.ami_id' <<< "$output")
    run_id=$(jq -er '.run_id' <<< "$output")
    [[ $parent == "$MOCK_AMI_ID" && $run_id == ol10-case ]]
    jq -se --arg cfg "$ROOT/ol10-case.json" '
        length==1 and (.[0] | .ami_available and .profile_id=="oracle-linux/10"
        and .config_path==$cfg and .ec2_host.verified and .ec2_host.kvm_probe_passed_in_run
        and .ec2_host.selinux_mode=="Permissive" and .ec2_host.kvm_runtime.nvme_read_bytes==4096
        and .ec2_host.parent_verified==false and .smoke_status==null)' <<< "$output"
    jq -e '.selinux.permissive_used_in_run==true' "$ROOT/runs/ol10-case/host-evidence.json"
    jq -e '.ena_provider=="kbuild" and .selinux_mode=="Enforcing"' "$ROOT/runs/ol10-case/guest-evidence.json"

    # The next EC2 host has its own upload and launch state. Keep A1's real registration
    # readback for H2's parent lookup and feed both output identifiers into its CLI.
    mv "$ROOT/aws.json" "$ROOT/aws-ol10.json"
    mv "$ROOT/fixture-observed-seed" "$ROOT/oracle-seed"
    mv "$ROOT/disc.iso" "$ROOT/oracle.iso"
    chain_host ol10-azure4 "$parent"
    local -a h2=(--preset ol10-azure4 --run-id az4-case --parent-ami-id "$parent" --parent-run-id "$run_id")
    run --separate-stderr chain_build "${h2[@]}"
    if [[ $status != 0 ]]; then printf '%s\n' "$stderr"; return 1; fi
    jq -se --arg parent "$parent" --arg ami "$MOCK_AMI_ID" '
        length==1 and (.[0] | .ami_available and .ami_id==$ami and .ami_id!=$parent
        and .profile_id=="azure-linux/4.0" and .run_id=="az4-case" and .smoke_status==null
        and .ec2_host.parent_verified and .ec2_host.image_id==$parent and .ec2_host.kvm_probe_passed_in_run
        and .ec2_host.kvm_runtime.kvm_enabled and .ec2_host.kvm_runtime.vcpus==2
        and .ec2_host.parent_run_id=="ol10-case" and .ec2_host.selinux_mode=="Enforcing")' <<< "$output"
    jq -e '.selinux.permissive_used_in_run==false' "$ROOT/runs/az4-case/host-evidence.json"
    jq -e '.ena_provider=="dkms" and .nitro_preflight.ready' "$ROOT/runs/az4-case/guest-evidence.json"
    [[ $(cat "$ROOT/requests") == $'oracle-linux/10\nazure-linux/4.0' ]]
    run --separate-stderr builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" status --config "$ROOT/az4-case.json"
    [[ $status == 0 ]]
    jq -e --arg ami "$MOCK_AMI_ID" '
        .basis=="local-journal" and .aws.ami_id==$ami and .aws.ami_available
        and .last_result.success and .ec2_host.parent_verified and .media.status=="downloaded"
        and .host_at_build.selinux.permissive_used_in_run==false' <<< "$output"

    MOCK_SCENARIO=shared-ami run --separate-stderr chain_build "${h2[@]}"
    [[ $status -ne 0 && $status -ne 124 && -z $output ]]
    [[ $stderr == *'launch permission'* || $stderr == *'shared'* ]]
    jq -e '.success==false and .phase=="publish" and .exit_code!=0' "$ROOT/runs/az4-case/result.json"
    builder_calls aws | jq -e '
        all(.[]; .[2]!="run-instances")
        and ([.[] | select(.[2]=="register-image" and (index("--dry-run")|not))] | length==2)
        and ([.[] | select(.[2]=="put-object")] | length==2)'
    builder_calls qemu-system-x86_64 | jq -e '[.[] | select(index("-accel"))] | length==6'
}

# bats test_tags=regression,builder,automation,aws
function test_chain_build_smoke_verifies_two_guest_probes_and_reports_both_instances { #@test
    chain_host ol10-azure4 ami-00000000000000001
    mkdir -p "$ROOT/runs/ol10-case"
    # This independent smoke case uses synthetic parent metadata. The first case
    # above covers the real hand-off between the two generated result documents.
    cat > "$ROOT/runs/ol10-case/aws-image.json" <<'JSON'
{"Images":[{"OwnerId":"123456789012","ImageId":"ami-00000000000000001","State":"available","Public":false,
  "Architecture":"x86_64","VirtualizationType":"hvm","EnaSupport":true,"BootMode":"uefi","RootDeviceName":"/dev/sda1",
  "Tags":[{"Key":"BuildRunId","Value":"ol10-case"},{"Key":"GuestProfile","Value":"oracle-linux/10"},
          {"Key":"KernelRelease","Value":"6.12.0-209.119.7.el10uek.x86_64"}],
  "BlockDeviceMappings":[{"DeviceName":"/dev/sda1","Ebs":{"SnapshotId":"snap-00000000000000001"}}]}]}
JSON
    export MOCK_AMI_ID=ami-01234567890abcdef SMOKE_FIXTURE_STATE="$ROOT/smoke.json"
    run --separate-stderr chain_build --preset ol10-azure4 --run-id testrun \
        --parent-ami-id "$MOCK_IMAGE" --parent-run-id ol10-case --smoke \
        --smoke-subnet-id subnet-01234567890abcdef --smoke-security-group-id sg-01234567890abcdef \
        --smoke-instance-type m8i.large \
        --smoke-instance-profile-arn arn:aws:iam::123456789012:instance-profile/builds/ReadOnlyProbe
    if [[ $status != 0 ]]; then printf '%s\n' "$stderr"; return 1; fi
    jq -se --arg ami "$MOCK_AMI_ID" '
        length==1 and (.[0] | .success and .ami_id==$ami and .launch_permissions_verified
        and .smoke_requested and .smoke_status=="guest-probe-ok"
        and .aws_resources.smoke_instance_ids==["i-00000000000000001","i-00000000000000002"])' <<< "$output"
    jq -e '(.instances|length)==2 and (.commands|length)==2' "$SMOKE_FIXTURE_STATE"
}

# bats test_tags=regression,builder,automation,aws
function test_chain_build_blocks_wrong_host_lineage_before_download_or_publish { #@test
    chain_host ol10-azure4 ami-00000000000000001
    run --separate-stderr chain_build --preset ol10-azure4 --run-id az4-case \
        --parent-ami-id ami-fffffffffffffffff --parent-run-id ol10-case
    [[ $status -ne 0 && $status -ne 124 && $stderr == *'parent AMI'* ]]
    [[ ! -e $ROOT/requests && ! -e $ROOT/runs/az4-case/aws-state.json ]]
    builder_calls aws | jq -e 'all(.[]; .[1]=="sts" or (.[1]=="s3api" and (.[2]|startswith("get-"))))'
    builder_calls qemu-system-x86_64 | jq -e 'length==0'
}

# bats test_tags=regression,builder,automation,aws
function test_chain_build_never_grants_parent_permissive_opt_in_to_second_host { #@test
    chain_host ol10-azure4 ami-00000000000000001
    MOCK_SELINUX_MODE=Permissive run --separate-stderr chain_build --preset ol10-azure4 --run-id az4-case \
        --parent-ami-id "$MOCK_IMAGE" --parent-run-id ol10-case
    [[ $status -ne 0 && $status -ne 124 && $stderr == *'selinux-not-enforcing'* ]]
    [[ ! -e $ROOT/requests && ! -e $ROOT/runs/az4-case/aws-state.json ]]
    builder_calls aws | jq -e 'length==0'
    builder_calls qemu-system-x86_64 | jq -e 'length==0'
}

chain_host_check() {
    builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" host-check --verify-nested-kvm --host-profile "$@"
}

chain_no_publication() {
    # The STS spy persists an empty state even on a read-only lookup.
    [[ ! -e $ROOT/requests ]] || return 1
    jq -e '.=={}' "$ROOT/aws.json" || return 1
    builder_calls aws | jq -e 'length>0 and all(.[]; .[2]|test("^(get-|describe-|list-|head-)"))'
}

# bats test_tags=regression,builder,aws
function test_chain_host_check_assesses_both_builders_before_media_and_distinguishes_support { #@test
    chain_host al2023-ol10
    run --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
    if [[ $status != 0 ]]; then printf '%s\n%s\n' "$stderr" "$output"; return 1; fi
    jq -e '.ready and .selinux.permissive_used and .nested_kvm.passed and .nested_kvm.uid==1001
        and .nested_kvm.ec2.verified and .nested_kvm.runtime.nvme_read_bytes==4096
        and .nested_kvm.vendor_support=="not-assessed" and .warnings==["selinux-permissive-allowed"]' <<< "$output"
    chain_host ol10-azure4 ami-00000000000000001
    run -0 --separate-stderr chain_host_check oracle-linux/10
    jq -e '.ready and .nested_kvm.passed and .nested_kvm.ec2.nested_virtualization=="enabled"
        and .nested_kvm.vendor_support=="nested-kvm-not-supported-by-oracle"
        and .warnings==[.nested_kvm.vendor_support]
        and .nested_kvm.runtime.kvm_enabled and .nested_kvm.cpu_extension=="vmx"
        and .selinux.permissive_used==false' <<< "$output"
    [[ $stderr == *'nested-kvm-not-supported-by-oracle'* ]]
    chain_no_publication
}

# bats test_tags=regression,builder,aws
function test_chain_kvm_vendor_advisory_uses_profile_policy { #@test
    local profile="$STAGE/profiles/rhel-10/host.json"
    chain_host ol10-azure4 ami-00000000000000001
    printf 'ID=rhel\nVERSION_ID="10.1"\n' > "$OS_RELEASE"
    run -0 --separate-stderr chain_host_check rhel/10
    jq -e '.ready and .nested_kvm.passed and .nested_kvm.vendor_support=="aws-l0-not-tested-by-red-hat"
        and .warnings==[.nested_kvm.vendor_support]' <<< "$output"
    [[ $stderr == *'aws-l0-not-tested-by-red-hat'* ]]

    jq '.nested_vendor_warning=false' "$profile" > "$profile.tmp"
    mv "$profile.tmp" "$profile"
    run -0 --separate-stderr chain_host_check rhel/10
    jq -e '.ready and .nested_kvm.vendor_support=="aws-l0-not-tested-by-red-hat"
        and .warnings==[]' <<< "$output"
    [[ $stderr != *'aws-l0-not-tested-by-red-hat'* ]]
    chain_no_publication
}

# bats test_tags=regression,builder,aws
function test_chain_kvm_rejects_forced_selinux_boot_arguments { #@test
    local override
    chain_host al2023-ol10
    for override in selinux=0 enforcing=0; do
        printf 'ec2_host_kernel_args() { echo "ro %s console=ttyS0"; }\n' "$override" >> "$STAGE/lib/ec2-host.sh"
        run '!' --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
        jq -e '.ready==false and .nested_kvm.passed==false and .nested_kvm.runtime==null
            and .nested_kvm.ec2==null and (.blockers|index("kvm-selinux-boot-override")!=null)' <<< "$output"
        [[ ! -f $ROOT/bin/process.json && ! -e $ROOT/aws.json && ! -e $ROOT/requests ]]
    done
}

# bats test_tags=regression,builder,aws
function test_chain_kvm_disabled_stops_host_check_and_build_before_media { #@test
    chain_host al2023-ol10
    echo disabled > "$ROOT/bin/scenario"
    run '!' --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
    jq -e '.ready==false and .nested_kvm.ec2.verified and .nested_kvm.runtime.passed==false
        and (.blockers | index("kvm-not-enabled")!=null)' <<< "$output"
    run '!' --separate-stderr chain_build --preset al2023-ol10 --run-id failed-kvm --allow-selinux-permissive
    [[ $stderr == *'kvm-not-enabled'* ]]

    # The wrapper must not accept a malformed worker diagnostic as a valid blocker.
    cat > "$STAGE/lib/kvm_probe.py" <<'BAD_WORKER'
import json
print(json.dumps({"passed": False, "blocker": "kvm-not-enabled\n"}))
raise SystemExit(1)
BAD_WORKER
    run '!' --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
    jq -e '.ready==false and .nested_kvm.runtime.blocker=="kvm-worker-failed"
        and (.blockers|index("kvm-worker-failed")!=null)' <<< "$output"
    chain_no_publication
}

# bats test_tags=regression,builder,aws
function test_chain_host_check_rejects_wrong_aws_identity_even_when_local_kvm_passes { #@test
    chain_host al2023-ol10
    MOCK_SCENARIO=wrong-account run '!' --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
    jq -e '.ready==false and .nested_kvm.passed==false and .nested_kvm.runtime.passed
        and .nested_kvm.ec2==null and (.blockers|index("kvm-ec2-check-failed")!=null)' <<< "$output"
    chain_no_publication
}

# bats test_tags=regression,builder,aws
function test_chain_static_host_check_stays_offline_and_nested_checks_fail_closed { #@test
    chain_host al2023-ol10
    run -0 --separate-stderr builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" host-check \
        --host-profile amazon-linux/2023 --allow-selinux-permissive
    jq -e '.ready and .nested_kvm==null' <<< "$output"
    run '!' --separate-stderr chain_host_check amazon-linux/2023 --verify-nested-kvm
    [[ $stderr == *'once'* ]]
    run '!' --separate-stderr bash "$CLI_PATH" host-plan --host-profile amazon-linux/2023 --verify-nested-kvm
    [[ $stderr == *'only for host-check'* ]]
    run '!' --separate-stderr chain_host_check amazon-linux/2023
    jq -e '.ready==false and .nested_kvm.runtime==null and (.blockers|index("selinux-not-enforcing")!=null)' <<< "$output"
    echo 'kvm_session_extension() { echo unavailable; }' >> "$STAGE/lib/kvm-runtime.sh"
    run '!' --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
    jq -e '.ready==false and (.blockers|index("kvm-cpu-extension-unavailable")!=null)' <<< "$output"
    echo 'kvm_session_uid() { echo 0; }' >> "$STAGE/lib/kvm-runtime.sh"
    run '!' --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
    jq -e '.ready==false and (.blockers|index("kvm-nonroot-user-required")!=null)' <<< "$output"
    [[ ! -f $ROOT/bin/process.json && ! -e $ROOT/aws.json && ! -e $ROOT/requests ]]
}

# bats test_tags=regression,builder,automation,aws
function test_chain_first_host_permission_never_requires_permissive { #@test
    chain_host al2023-ol10
    run '!' --separate-stderr chain_build --preset al2023-ol10 --run-id no-opt-in
    [[ $status != 0 && $stderr == *selinux-not-enforcing* && ! -s $ROOT/requests ]]
    export MOCK_SELINUX_MODE=Enforcing
    run -0 --separate-stderr chain_build --preset al2023-ol10 --run-id default-mode
    jq -e '.ec2_host.selinux_mode=="Enforcing" and .selinux.mode=="Enforcing"
        and .selinux.permissive_used==false and .selinux.permissive_used_in_run==false
        and .selinux.permissive_allowed==false' <<< "$output"
}

# bats test_tags=regression,builder,automation,aws
function test_chain_first_host_records_enforcing_even_when_permissive_allowed { #@test
    chain_host al2023-ol10
    export MOCK_SELINUX_MODE=Enforcing
    run -0 --separate-stderr chain_build --preset al2023-ol10 --run-id optional-mode --allow-selinux-permissive
    jq -e '.ec2_host.selinux_mode=="Enforcing" and .selinux.mode=="Enforcing"
        and .selinux.permissive_used==false and .selinux.permissive_used_in_run==false
        and .selinux.permissive_allowed==true' <<< "$output"
    export MOCK_SELINUX_MODE=Permissive
    run '!' --separate-stderr chain_build --preset al2023-ol10 --run-id optional-mode --allow-selinux-permissive
    [[ $stderr == *'Recorded EC2 host identity changed'* ]]
}

# bats test_tags=regression,builder,aws
function test_chain_nvme_namespace_alone_cannot_qualify_a_host { #@test
    chain_host al2023-ol10
    export MOCK_DEVICE_LIST=limited
    run '!' --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
    jq -e '.ready==false and .qemu_nvme_model==false and .nested_kvm.runtime==null
        and (.blockers|index("qemu-nvme-model-unavailable")!=null)' <<< "$output"
    run '!' --separate-stderr chain_build --preset al2023-ol10 --run-id failed-model --allow-selinux-permissive
    [[ $stderr == *'qemu-nvme-model-unavailable'* ]]
    [[ ! -e $ROOT/bin/process.json && ! -e $ROOT/requests ]]
    [[ ! -e $ROOT/aws.json ]]
}

# bats test_tags=regression,builder,aws
function test_chain_unknown_device_listing_still_requires_real_probe { #@test
    chain_host al2023-ol10
    export MOCK_DEVICE_LIST=unknown
    echo disabled > "$ROOT/bin/scenario"
    run '!' --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
    jq -e '.ready==false and .qemu_nvme_model==null and .nested_kvm.runtime.passed==false
        and (.blockers|index("kvm-not-enabled")!=null)' <<< "$output"
    chain_no_publication
}

# bats test_tags=regression,builder,aws
function test_chain_uses_only_a_profile_approved_alternate_nvme_binary { #@test
    local profile="$STAGE/profiles/oracle-linux-10/host.json" limited="$ROOT/bin/reduced-qemu"
    chain_host ol10-azure4 ami-00000000000000001
    cat > "$limited" <<'LIMITED'
#!/usr/bin/env bash
[[ $* == '-device help' ]] || exit 99
printf '%s\n' 'name "virtio-blk-pci", bus PCI'
LIMITED
    chmod 755 "$limited"
    jq --arg reduced "$limited" '.paths.qemu_system=[$reduced]+.paths.qemu_system' "$profile" > "$profile.next"
    mv "$profile.next" "$profile"
    run -0 --separate-stderr chain_host_check oracle-linux/10
    jq -e --arg exe "$ROOT/bin/qemu-system-x86_64" '.ready and .qemu_nvme_model and .qemu_system==$exe
        and .nested_kvm.runtime.passed and .nested_kvm.runtime.nvme_read_bytes>0' <<< "$output"
    chain_no_publication
}

# bats test_tags=regression,builder,aws
function test_chain_host_check_ignores_inherited_firmware_and_network_overrides { #@test
    chain_host al2023-ol10
    export OVMF_CODE="$ROOT/foreign-code.fd" OVMF_VARS="$ROOT/foreign-vars.fd" REPOSITORY_UPDATES=false
    printf 'foreign firmware' > "$OVMF_CODE"
    printf 'foreign variables' > "$OVMF_VARS"
    run -0 --separate-stderr chain_host_check amazon-linux/2023 --allow-selinux-permissive
    jq -e '.ready and .nested_kvm.runtime.passed and .network.required=="repository"
        and (.firmware.ovmf_code|startswith("/usr/share/"))
        and (.firmware.ovmf_vars|startswith("/usr/share/"))' <<< "$output"
    [[ $(< "$OVMF_VARS") == 'foreign variables' ]]
    chain_no_publication
}
