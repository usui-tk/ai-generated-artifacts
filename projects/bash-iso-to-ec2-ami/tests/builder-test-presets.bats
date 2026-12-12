#!/usr/bin/env bats
# Purpose: Exercise the parameter-only build presets and the pinned media acquisition path.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq and GNU coreutils.
# Usage examples: bats tests/builder-test-presets.bats
# Known limitations: No EC2 calls, package installations or live downloads.
# AI generation info: OpenAI Codex, 2026-12-12.

# shellcheck source=lib/harness-lib-mock.sh
source "$BATS_TEST_DIRNAME/lib/harness-lib-mock.sh"

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    PROJECT=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    ROOT=$BATS_TEST_TMPDIR
    WORK="$ROOT/work space"
    COMMON=(--work-root "$WORK" --run-id test-run --account-id 123456789012
        --region ap-northeast-1 --bucket private-iso-fixture)
    FIRST=(--preset al2023-ol10 --allow-selinux-permissive)
    SECOND=(--preset ol10-azure4 --parent-run-id oracle-test --parent-ami-id ami-0123456789abcdef0)
    SMOKE=(--smoke-subnet-id subnet-111 --smoke-security-group-id sg-222 --smoke-instance-type m8i.large
        --smoke-instance-profile-arn arn:aws:iam::123456789012:instance-profile/ssm-test)
    mock_setup "$ROOT"
    mock_cmd aws 'exit 99'
    mock_cmd curl 'exit 99'
    mock_cmd qemu-system-x86_64 'exit 99'
}

teardown() {
    [[ ! -s $MOCK_LOG ]]
}

# Exercise the parser independently of the current OS, installed RPMs or availability of KVM.
preset() {
    # The child shell evaluates the script and positional arguments.
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        umask 077
        TOOL_ROOT=$1; shift
        source "$TOOL_ROOT/lib/build-presets.sh"
        die() { printf "%s\n" "$*" >&2; exit 1; }
        log() { printf "%s\n" "$*" >&2; }
        single_json() { jq -se "length==1" "$1" >/dev/null; }
        sha256_file() { sha256sum < "$1" | cut -d " " -f1; }
        build_preset_config "$@"
        printf "%s\n" "$CONFIG_ARG" "$APPLY" "$FETCH_ISO" "$WITH_SMOKE"
    ' test-preset "$PROJECT" "${COMMON[@]}" "$@"
}

# bats test_tags=regression,builder,preset
function test_preset_first_records_opt_in_and_exact_uefi_profile { #@test
    preset "${FIRST[@]}" --apply
    [[ $status == 0 && $output == "$WORK/test-run.json"$'\ntrue\ntrue\nfalse' ]]
    [[ $(stat -c %a -- "$WORK/test-run.json") == 600 ]]
    jq -e --arg root "$WORK" '
        .host_profile=="amazon-linux/2023" and .profile=="oracle-linux/10"
        and .allow_selinux_permissive==true and .qemu.firmware=="uefi"
        and .ec2_host=={preset:"al2023-ol10",mode:"Permissive",parent_ami_id:null,parent_run_id:null}
        and .work_root==($root+"/runs") and .run_id=="test-run"
        and .iso.path==($root+"/media/OracleLinux-R10-U3-x86_64-dvd.iso")
        and .aws.bucket=="private-iso-fixture" and .aws.role_name=="vmimport"
        and .aws.account_id=="123456789012" and .aws.region=="ap-northeast-1"
        and .aws.image.record_component_versions==true and (.aws|has("smoke")|not)
    ' "$WORK/test-run.json"
    run --separate-stderr bash "$PROJECT/build-iso-to-ec2-ami.sh" status --config "$WORK/test-run.json"
    [[ $status == 0 ]]
    jq -e --arg path "$WORK/runs/test-run" '.run_dir==$path and .aws==null' <<< "$output"
    [[ ! -e $WORK/runs && ! -e $WORK/media ]]
}

# bats test_tags=regression,builder,preset
function test_preset_second_binds_parent_and_smoke_parameters { #@test
    preset --apply "${SECOND[@]}" --prefix test/path --role-name lab-import --kms-key-id alias/private \
        --smoke "${SMOKE[@]}" --smoke-key-name lab-key --smoke-allowed-agent-version 99.0.0.1
    [[ $status == 0 && $output == "$WORK/test-run.json"$'\ntrue\ntrue\ntrue' ]]
    jq -e --arg root "$WORK" '
        .host_profile=="oracle-linux/10" and .profile=="azure-linux/4.0"
        and .allow_selinux_permissive==false and .qemu.firmware=="uefi"
        and .ec2_host=={preset:"ol10-azure4",mode:"Enforcing",
                        parent_ami_id:"ami-0123456789abcdef0",parent_run_id:"oracle-test"}
        and .iso.path==($root+"/media/AzureLinux-4-x86_64.iso")
        and .aws.prefix=="test/path" and .aws.role_name=="lab-import" and .aws.kms_key_id=="alias/private"
        and .aws.smoke=={subnet_id:"subnet-111",security_group_id:"sg-222",instance_type:"m8i.large",
            key_name:"lab-key",launch_count:2,ssm:{allowed_updated_agent_version:"99.0.0.1",
              instance_profile_arn:"arn:aws:iam::123456789012:instance-profile/ssm-test"}}
    ' "$WORK/test-run.json"
}

# bats test_tags=regression,builder,preset
function test_preset_rejects_incomplete_ambiguous_or_wrong_stage_options { #@test
    preset "${FIRST[@]}"
    [[ $status != 0 && $stderr == *'requires --apply'* ]]
    preset --apply --preset ol10-azure4 --parent-ami-id ami-abc
    [[ $status != 0 && $stderr == *'--parent-run-id'* ]]
    preset --apply "${SECOND[@]}" --allow-selinux-permissive
    [[ $status != 0 && $stderr == *'requires Enforcing'* ]]
    preset --apply --preset ol10-azure4 --parent-ami-id ami-abc --parent-run-id test-run
    [[ $status != 0 && $stderr == *'distinct'* ]]
    preset --apply "${FIRST[@]}" --parent-ami-id ami-abc
    [[ $status != 0 && $stderr == *'takes no'* ]]
    preset --apply "${FIRST[@]}" --region eu-west-1
    [[ $status != 0 && $stderr == *'once'* ]]
    preset --apply "${FIRST[@]}" --config ignored
    [[ $status != 0 && $stderr == *'--config'* ]]
    preset --apply "${FIRST[@]}" --build-only
    [[ $status != 0 && $stderr == *'--build-only'* ]]
    preset --apply --preset missing
    [[ $status != 0 && $stderr == *'Unknown'* ]]
    [[ ! -e $WORK ]]
}

# bats test_tags=regression,builder,preset
function test_preset_rejects_invalid_aws_and_smoke_inputs_before_writes { #@test
    preset --apply "${SECOND[@]}" "${SMOKE[@]}"
    [[ $status != 0 && $stderr == *'requires --smoke'* ]]
    preset --apply "${SECOND[@]}" --smoke
    [[ $status != 0 && $stderr == *'--smoke-subnet-id'* ]]
    preset --apply "${SECOND[@]}" --smoke "${SMOKE[@]}" --smoke-launch-count 3
    [[ $status != 0 ]]
    local version
    for version in 1.0.0.0 999.1.0 99.0.1.02; do
        preset --apply "${SECOND[@]}" --smoke "${SMOKE[@]}" --smoke-allowed-agent-version "$version"
        [[ $status != 0 && $stderr == *'newer four-part version'* ]]
    done
    SMOKE[7]=arn:aws:iam::999999999999:instance-profile/foreign
    preset --apply "${SECOND[@]}" --smoke "${SMOKE[@]}"
    [[ $status != 0 && $stderr == *'foreign'* ]]
    COMMON[9]=bad..bucket
    preset --apply "${FIRST[@]}"
    [[ $status != 0 && $stderr == *'AWS parameters'* && ! -e $WORK ]]
}

# bats test_tags=regression,builder,preset
function test_preset_retries_identical_settings_and_rejects_changed_config { #@test
    preset --apply "${SECOND[@]}" --smoke "${SMOKE[@]}" --smoke-launch-count 1
    [[ $status == 0 ]]
    local config="$WORK/test-run.json" inode
    inode=$(stat -c %i -- "$config")
    jq -e '.aws.smoke.launch_count==1 and (.aws.smoke|has("key_name")|not)' "$config"
    preset --apply "${SECOND[@]}" --smoke "${SMOKE[@]}" --smoke-launch-count 1
    [[ $status == 0 && $(stat -c %i -- "$config") == "$inode" ]]
    preset --apply "${SECOND[@]}"
    [[ $status != 0 && $stderr == *'differs'* ]]
    jq -e '.aws.smoke.launch_count==1' "$config"
    [[ $(stat -c %i -- "$config") == "$inode" ]]
}

# bats test_tags=regression,builder,preset
function test_preset_refuses_unsafe_destinations_and_traversal { #@test
    mkdir "$WORK"
    ln -s -- "$ROOT/foreign" "$WORK/test-run.json"
    preset --apply "${FIRST[@]}"
    [[ $status != 0 && -L $WORK/test-run.json && ! -e $ROOT/foreign ]]
    COMMON[3]=../escape
    preset --apply "${FIRST[@]}"
    [[ $status != 0 && $stderr == *'Invalid --run-id'* && ! -e $ROOT/escape.json ]]
    COMMON[3]=clean
    ln -s -- "$ROOT/foreign" "$WORK/media"
    preset --apply "${FIRST[@]}"
    [[ $status != 0 && ! -e $WORK/clean.json && ! -e $ROOT/foreign ]]
    COMMON[1]=relative
    preset --apply "${FIRST[@]}"
    [[ $status != 0 && $stderr == *'absolute'* ]]
}

prepare_preset_media() {
    mkdir -p -- "$WORK/tools" "$WORK/runs" "$WORK/media"
    cp -- "$PROJECT/tools/fetch-iso.sh" "$WORK/tools/"
    mkdir -p -- "$WORK/profiles/photon-os-5.0"
    printf 'small synthetic alternate medium\n' > "$WORK/media/full.iso"
    jq --arg sha "$(sha256sum < "$WORK/media/full.iso" | cut -d ' ' -f1)" \
        --arg alt "$(sha512sum < "$WORK/media/full.iso" | cut -d ' ' -f1)" \
        --argjson size "$(stat -c %s -- "$WORK/media/full.iso")" '
        .media.alternates.full |= (.sha256=$sha | .sha512=$alt | .verification.size_bytes=$size)
    ' "$PROJECT/profiles/photon-os-5.0/guest.json" > "$WORK/profiles/photon-os-5.0/guest.json"
    jq -n '{iso:{path:"media/full.iso"}}' > "$WORK/input.json"
}

fetch_preset_media() {
    # The child shell evaluates the script and positional arguments.
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        TOOL_ROOT=$1 RUN_DIR=$1/runs CONFIG=$1/input.json CONFIG_DIR=$1
        PROFILE_ID=photon-os/5.0 PROFILE=$1/profiles/photon-os-5.0/guest.json
        ISO=$(realpath -m -- "$1/media/full.iso")
        ISO_SHA=$(jq -er .media.alternates.full.sha256 "$PROFILE")
        ISO_SHA512=$(jq -er .media.alternates.full.sha512 "$PROFILE")
        die() { printf "%s\n" "$*" >&2; exit 1; }
        state_write() { cat > "$1"; }
        source "$2/lib/build-presets.sh"
        build_fetch_iso
    ' test-fetch "$WORK" "$PROJECT"
}

# bats test_tags=regression,builder,preset
function test_preset_fetch_selects_pinned_alternate_and_preserves_receipt { #@test
    prepare_preset_media
    fetch_preset_media
    [[ $status == 0 && -z $output ]]
    local receipt="$WORK/runs/media-evidence.json"
    jq -e --arg path "$WORK/media/full.iso" '
        .path==$path and .profile_id=="photon-os/5.0" and .media_variant=="full"
        and .status=="existing-verified" and .verification_method=="publisher-checksum-pin"
    ' "$receipt"
    jq '.status="downloaded"' "$receipt" > "$receipt.next"
    mv -- "$receipt.next" "$receipt"
    fetch_preset_media
    [[ $status == 0 && -z $output ]]
    jq -e '.status=="downloaded"' "$receipt"
    printf 'tampered\n' >> "$WORK/media/full.iso"
    fetch_preset_media
    [[ $status != 0 && $stderr == *'ISO acquisition failed'* ]]
    jq -e '.status=="downloaded"' "$receipt"
}

# bats test_tags=regression,builder,preset
function test_preset_fetch_rejects_redirected_paths_or_wrong_receipt { #@test
    prepare_preset_media
    mv -- "$WORK/media/full.iso" "$WORK/other.iso"
    ln -s -- "$WORK/other.iso" "$WORK/media/full.iso"
    fetch_preset_media
    [[ $status != 0 && $stderr == *'symbolic link'* ]]
    rm -- "$WORK/media/full.iso"
    mv -- "$WORK/other.iso" "$WORK/media/full.iso"
    cat > "$WORK/tools/fetch-iso.sh" <<'SCRIPT'
#!/usr/bin/env bash
echo '{"schema_version":1,"profile_id":"unrelated/1","status":"downloaded"}'
SCRIPT
    fetch_preset_media
    [[ $status != 0 && $stderr == *'receipt does not match'* && ! -e $WORK/runs/media-evidence.json ]]
}

# Use a disposable checkout so even a broken path guard cannot write into the source tree.
preset_checkout() {
    local copy="$ROOT/checkout/projects/builder"
    mkdir -p -- "$ROOT/checkout/.git" "$copy"
    cp -a -- "$PROJECT"/{build-iso-to-ec2-ami.sh,config,guest,lib,profiles,tools} "$copy/"
    PROJECT=$(cd -- "$copy" && pwd -P)
}

# bats test_tags=regression,builder,preset
function test_preset_rejects_checkout_work_root { #@test
    preset_checkout
    preset --apply "${FIRST[@]}"
    [[ $status == 0 && -f $WORK/test-run.json ]]
    local checkout=${PROJECT%/projects/builder} target
    for target in "$checkout" "$checkout/sibling" "$PROJECT/output"; do
        COMMON[1]=$target
        preset --apply "${FIRST[@]}"
        [[ $status != 0 && $stderr == *'--work-root outside the project'* ]]
        [[ ! -e $target/test-run.json ]]
    done
    [[ ! -e $checkout/sibling && ! -e $PROJECT/output ]]
}

# bats test_tags=regression,builder,preset
function test_preset_rejects_readable_existing_config { #@test
    preset --apply "${FIRST[@]}"
    [[ $status == 0 ]]
    local config="$WORK/test-run.json" inode
    inode=$(stat -c %i -- "$config")
    cp -- "$config" "$ROOT/original"
    chmod 0644 -- "$config"
    preset --apply "${FIRST[@]}"
    [[ $status != 0 && $stderr == *'Unsafe existing preset configuration'* ]]
    [[ $(stat -c %i:%a -- "$config") == "$inode:644" ]]
    cmp -- "$ROOT/original" "$config"
    [[ $(find "$WORK" -mindepth 1 -printf '%f\n') == test-run.json ]]
    chmod 0600 -- "$config"
    preset --apply "${FIRST[@]}"
    [[ $status == 0 && $(stat -c %i -- "$config") == "$inode" ]]
}

preset_resume_conflicts() {
    preset --apply "${FIRST[@]}"
    [[ $status == 0 ]]
    local config="$WORK/test-run.json" edit
    run --separate-stderr bash "$PROJECT/build-iso-to-ec2-ami.sh" status --config "$config"
    [[ $status == 0 ]]
    cp -- "$config" "$ROOT/original"
    for edit in "$@"; do
        jq "$edit" "$ROOT/original" > "$config"
        run --separate-stderr bash "$PROJECT/build-iso-to-ec2-ami.sh" status --config "$config"
        [[ $status != 0 && $stderr == *'conflicts with the selected preset'* ]]
        [[ ! -e $WORK/runs && ! -e $WORK/media ]]
    done
}

# bats test_tags=regression,builder,preset
function test_preset_resume_rejects_selinux_mismatch { #@test
    preset_resume_conflicts '.allow_selinux_permissive=false' 'del(.allow_selinux_permissive)'
}

# bats test_tags=regression,builder,preset
function test_preset_resume_rejects_profile_mismatch { #@test
    preset_resume_conflicts '.profile="azure-linux/4.0"' '.host_profile="oracle-linux/10"'
}

# bats test_tags=regression,builder,preset
function test_preset_resume_rejects_build_only { #@test
    preset_checkout
    # Never enter the real build, even when mutation testing removes this rejection.
    printf '%s\n' 'build_run() { echo entered-build; }' > "$PROJECT/lib/build.sh"
    preset --apply "${FIRST[@]}"
    [[ $status == 0 ]]
    local cli="$PROJECT/build-iso-to-ec2-ami.sh" config="$WORK/test-run.json"
    run --separate-stderr bash "$cli" build --config "$config" --apply
    [[ $status == 0 && $output == entered-build ]]
    run --separate-stderr bash "$cli" build --config "$config" --apply --build-only
    [[ $status != 0 && $stderr == *'EC2 presets require publication'* && -z $output ]]
    [[ ! -e $WORK/runs && ! -e $WORK/media ]]
}

preset_publish_result() {
    # Only the child shell evaluates these variables. The writer refuses empty input.
    # shellcheck disable=SC2016
    run --separate-stderr bash -euo pipefail -c '
        source "$1/lib/build-result.sh"
        RUN_DIR=$2 RUN_ID=test-run PROFILE_ID=oracle-linux/10 CONFIG_PATH=$2/config.json
        COMMAND=build EC2_PRESET=true WITH_SMOKE=false
        MANIFEST=$2/artifact.json HOST_EVIDENCE=$2/host.json AWS_STATE=$2/aws-state.json
        die() { printf "%s\n" "$*" >&2; exit 1; }
        aws_resource_inventory() { echo "[]"; }
        state_write() {
            local json
            json=$(cat)
            [[ -n $json ]] || return 1
            printf "%s\n" "$json" > "$1"
        }
        published_result
    ' test-result "$PROJECT" "$ROOT"
}

# bats test_tags=regression,builder,preset
function test_preset_result_requires_verified_upload { #@test
    printf '%s\n' '{"verified":true}' > "$ROOT/ec2-host.json"
    printf '%s\n' '{"profile_id":"amazon-linux/2023"}' > "$ROOT/host.json"
    printf '%s\n' '{"sha256":"abc","boot_mode":"uefi"}' > "$ROOT/artifact.json"
    local edit
    printf '%s\n' '{"run_id":"test-run","ami_available":true,"upload_verified":true,
        "ami_id":"ami-123","snapshot_id":"snap-123","disk_sha256":"abc"}' > "$ROOT/verified.json"
    cp -- "$ROOT/verified.json" "$ROOT/aws-state.json"
    preset_publish_result
    [[ $status == 0 && $output == "$(cat "$ROOT/result.json")" ]]
    jq -e '.success==true and .ami_id=="ami-123" and .snapshot_id=="snap-123"' <<< "$output"
    rm -- "$ROOT/result.json"
    for edit in '.upload_verified=false' 'del(.upload_verified)' '.upload_verified="true"' \
            '.ami_id+="\n"' '.snapshot_id+="\n"'; do
        jq "$edit" "$ROOT/verified.json" > "$ROOT/aws-state.json"
        preset_publish_result
        [[ $status != 0 && $stderr == *'Missing or inconsistent private AMI result'* ]]
        [[ -z $output && ! -e $ROOT/result.json ]]
    done
}

# bats test_tags=regression,builder,preset
function test_preset_policy_defaults_to_enforcing_and_rejects_second_host_override { #@test
    preset --apply --preset al2023-ol10
    [[ $status == 0 ]]
    jq -e '.ec2_host.mode=="Enforcing" and .allow_selinux_permissive==false' "$WORK/test-run.json"
    preset --apply "${FIRST[@]}"
    [[ $status != 0 && $stderr == *'Preset configuration differs'* ]]
    rm -- "$WORK/test-run.json"
    preset --apply "${SECOND[@]}"
    [[ $status == 0 ]]
    jq '.ec2_host.mode="Permissive" | .allow_selinux_permissive=true' "$WORK/test-run.json" > "$WORK/tampered.json"
    run --separate-stderr bash "$PROJECT/build-iso-to-ec2-ami.sh" status --config "$WORK/tampered.json"
    [[ $status != 0 && $stderr == *'conflicts with the selected preset'* ]]
}
