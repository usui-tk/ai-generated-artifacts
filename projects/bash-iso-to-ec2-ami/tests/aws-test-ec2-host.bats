#!/usr/bin/env bats
# Purpose: Check live EC2 host identity and previous AMI binding with isolated command doubles.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, util-linux findmnt and GNU coreutils.
# Usage examples: bats tests/aws-test-ec2-host.bats
# Known limitations: Local fixtures do not attest EC2 access or a working nested hypervisor.
# AI generation info: OpenAI Codex, 2026-12-12.

setup() {
    bats_require_minimum_version 1.14.0
    status=0 output='' stderr=''
    PROJECT=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    # shellcheck source=lib/host.sh
    source "$PROJECT/lib/host.sh"
    RUN_DIR=$BATS_TEST_TMPDIR
    CONFIG="$RUN_DIR/config.json"
    REPORT="$RUN_DIR/ec2-host.json"
    AWS_RUN_ACCOUNT=123456789012 AWS_RUN_REGION=ap-northeast-1
    COMMAND=build HOST_AWS_CLI=/test/native
    HOST_PROFILE_ID=oracle-linux/10
    HOST_PROFILE="$PROJECT/profiles/oracle-linux-10/host.json"
    HOST_EVIDENCE_JSON='{"ready":true,"aws_cli":{"install_evidence":"native-rpm-verified","v2":true,"executable":"/test/native"},
        "os":{"matches_profile":true,"id":"ol","version_id":"10.3",
        "kernel_release":"6.12.0-1.2.el10uek.x86_64"},"selinux":{"enabled":true,"mode":"Enforcing","permissive_used":false}}'
    cat > "$CONFIG" <<'JSON'
{"ec2_host":{"preset":"ol10-azure4","parent_ami_id":"ami-1234","parent_run_id":"previous","mode":"Enforcing"}}
JSON
    cat > "$RUN_DIR/api.json" <<'JSON'
{
 "iid":{"accountId":"123456789012","region":"ap-northeast-1","imageId":"ami-1234","instanceId":"i-abcd"},
 "ec2":{"Reservations":[{"OwnerId":"123456789012","Instances":[{
     "InstanceId":"i-0","ImageId":"ami-1234","State":{"Name":"running"},"Architecture":"x86_64",
     "CpuOptions":{"NestedVirtualization":"enabled"},"CurrentInstanceBootMode":"uefi",
     "MetadataOptions":{"HttpEndpoint":"enabled","HttpTokens":"required"}
 }]}]},
 "ami":{"Images":[{"ImageId":"ami-1234","OwnerId":"123456789012","State":"available","Public":false,
     "Architecture":"x86_64","VirtualizationType":"hvm","BootMode":"uefi","EnaSupport":true,
     "RootDeviceName":"/dev/sda1","BlockDeviceMappings":[{"DeviceName":"/dev/sda1","Ebs":{"SnapshotId":"snap-456"}}],
     "Tags":[{"Key":"BuildRunId","Value":"previous"},{"Key":"GuestProfile","Value":"oracle-linux/10"},
             {"Key":"KernelRelease","Value":"6.12.0-1.2.el10uek.x86_64"}]
 }]},
 "access":{"ImageId":"ami-1234","LaunchPermissions":[]}
}
JSON
}

# Bats runs each target in a subprocess. Keep command substitutions and the real jq predicates.
# shellcheck disable=SC2329
ec2_host_fixture() (
    set -euo pipefail
    local scenario=${1:-ok} data
    data=$(jq -c ".ec2.Reservations[0].Instances[0].InstanceId=.iid.instanceId | ${2:-.}" "$RUN_DIR/api.json")
    # shellcheck source=lib/ec2-host.sh
    source "$PROJECT/lib/ec2-host.sh"
    die() { printf '%s\n' "$*" >&2; exit 1; }
    warn() { printf '%s\n' "$*" >&2; }
    state_write() { cat > "$1"; }
    ec2_host_kernel_args() { printf 'ro %s\n' "$scenario"; }
    ec2_host_boot_checks() { [[ $scenario != no-efi ]]; }
    timeout() { [[ $* == '60s cloud-init status --wait' && $scenario != cloud-init ]]; }
    kvm_runtime_report() {
        [[ $# == 1 && $1 == "$HOST_EVIDENCE_JSON" ]] || return 1
        printf '%s\n' "$COMMAND" >> "$RUN_DIR/probes"
        case $scenario in
            no-nvme) echo '{"passed":false,"reason":"nvme"}' ;;
            broken-kvm) echo '{"passed":false}'; return 1 ;;
            invalid) echo '{"passed":"true"}' ;;
            empty) return 0 ;;
            duplicate) printf '%s\n' '{"passed":true}' '{"passed":true}' ;;
            nonzero) echo '{"passed":true}'; return 1 ;;
            *) echo '{"passed":true,"details":{"qmp":true,"nvme":true}}' ;;
        esac
    }
    systemctl() { [[ $scenario != ssm ]]; }
    findmnt() {
        [[ $* == '-nr -o MAJ:MIN --target /' ]] || return 1
        echo 259:1
    }
    lsblk() {
        [[ ${!#} == /dev/block/259:1 ]] || return 1
        if [[ $scenario == sata ]]; then echo 'sda disk'; else echo 'nvme0n1 disk'; fi
    }
    ip() { echo '169.254.169.254 via 10.0.0.1 dev ens5 src 10.0.0.5'; }
    readlink() {
        [[ $1 == /sys/class/net/ens5/device/driver ]] || return 1
        if [[ $scenario == virtio ]]; then echo '../../virtio_net'; else echo '../../ena'; fi
    }
    grubby() {
        case $scenario in
            grub-denied) return 1 ;;
            grub-wrong) echo /boot/vmlinuz-other ;;
            *) echo /boot/vmlinuz-6.12.0-1.2.el10uek.x86_64 ;;
        esac
    }
    curl() {
        printf '%s\n' "$*" >> "$RUN_DIR/curl.args"
        [[ $1 == -q && $* == *'--noproxy *'* ]] || return 1
        case ${!#} in
            http://169.254.169.254/latest/api/token)
                [[ $* == *'--request PUT'* && $scenario != no-token ]] || return 1
                if [[ $scenario == bad-token ]]; then echo 'bad"token'; else echo 'Token+ABC=='; fi ;;
            http://169.254.169.254/latest/dynamic/instance-identity/document)
                [[ $* == *'--config -'* && $(cat) == 'header = "X-aws-ec2-metadata-token: Token+ABC=="' ]] || return 1
                jq -c '.iid' <<< "$data" ;;
            *) return 1 ;;
        esac
    }
    aws_cli_zip_probe() {
        echo 'companion' >> "$RUN_DIR/zip.args"
        [[ $scenario != no-companion ]] || return 1
        jq -cn --arg scenario "$scenario" '
            {ready:($scenario!="untrusted"),v2:true,version_id:"2.43.3",resolved_path:"/test/companion"}'
    }
    aws_api() {
        printf '%s\n' "$*" >> "$RUN_DIR/api.args"
        if [[ $COMMAND == host-check ]]; then
            [[ $AWS_CALL_ATTEMPTS == 1 && $AWS_CALL_TIMEOUT_PROFILE == host-check &&
               $AWS_RUN_REGION == "$(jq -r '.iid.region' <<< "$data")" ]] || return 1
            if [[ $* == 'sts get-caller-identity' ]]; then
                case $scenario in
                    foreign) echo '{"Account":"999999999999"}' ;;
                    sts-denied) echo 'sensitive-credential-text' >&2; return 1 ;;
                    malformed) echo 'sensitive-credential-text' ;;
                    *) echo '{"Account":"123456789012","Arn":"sensitive-credential-text"}' ;;
                esac
                return
            fi
            if [[ $scenario == describe-denied ]]; then echo 'sensitive-credential-text' >&2; return 1; fi
        fi
        if [[ $HOST_AWS_CLI == /test/companion ]]; then
            [[ $1 == ec2 && $2 == describe-instances ]] || return 1
            case $scenario in
                old-cli) jq -c '.ec2.Reservations[0].Instances[0].CpuOptions.NestedVirtualization="enabled" | .ec2' <<< "$data" ;;
                disabled) jq -c '.ec2.Reservations[0].Instances[0].CpuOptions.NestedVirtualization="disabled" | .ec2' <<< "$data" ;;
                wrong-id) jq -c '.ec2.Reservations[0].Instances[0].InstanceId="i-777" | .ec2' <<< "$data" ;;
                *) jq -c '.ec2' <<< "$data" ;;
            esac
            return
        fi
        case "$*" in
            "ec2 describe-instances --instance-ids $(jq -r '.iid.instanceId' <<< "$data")") jq -c '.ec2' <<< "$data" ;;
            "ec2 describe-images --owners self --image-ids ami-1234") jq -c '.ami' <<< "$data" ;;
            "ec2 describe-image-attribute --image-id ami-1234 --attribute launchPermission")
                [[ $scenario != deny-attribute ]] || return 1
                jq -c '.access' <<< "$data" ;;
            *) return 1 ;;
        esac
    }
    if [[ $COMMAND == host-check ]]; then
        # Reproduce the CLI's disabled-errexit conditional and require no prepared configuration.
        unset AWS_RUN_REGION AWS_RUN_ACCOUNT CONFIG
        local result
        if result=$(ec2_host_nested_report); then
            printf '%s\n' "$result"
        else
            return 1
        fi
    else
        ec2_host_verify
    fi
)

ec2_reject() {
    local expected=$1
    shift
    run '!' --separate-stderr ec2_host_fixture "$@"
    [[ $status -ne 0 && $stderr == *"$expected"* && ! -e $REPORT ]]
}

function test_ec2_first_builder_records_origin_without_requiring_host_uefi { #@test
    printf '%s\n' '{"ec2_host":{"preset":"al2023-ol10","mode":"Permissive"}}' > "$CONFIG"
    HOST_PROFILE_ID=amazon-linux/2023
    HOST_EVIDENCE_JSON=$(jq '.selinux.mode="Permissive"|.selinux.permissive_used=true' <<< "$HOST_EVIDENCE_JSON")
    run -0 --separate-stderr ec2_host_fixture ok '.ec2.Reservations[0].Instances[0].CurrentInstanceBootMode="legacy-bios"'
    jq -e '.verified and .parent_verified==false and .parent_run_id==null
        and .boot_mode=="legacy-bios" and .selinux_mode=="Permissive"' "$REPORT"
    [[ $(wc -l < "$RUN_DIR/api.args") -eq 1 ]]
}

function test_ec2_second_builder_verifies_guest_profile_and_observed_instance { #@test
    run -0 --separate-stderr ec2_host_fixture
    [[ -z $output && -z $stderr ]]
    jq -e '.verified and .parent_verified and .image_id=="ami-1234" and .instance_id=="i-abcd"
        and .nested_cli_companion_used==false and .kvm_probe_passed_in_run and .kvm_runtime.passed
        and .kvm_runtime.details.nvme and .kvm_runtime.details.qmp
        and .parent_snapshot_id=="snap-456" and .parent_run_id=="previous" and .account_id=="123456789012"
        and .region=="ap-northeast-1" and .boot_mode=="uefi" and .nested_virtualization=="enabled"
        and .default_kernel_verified and .ena_active and .root_on_nvme and .ssm_agent_active and .cloud_init_complete' "$REPORT"
    [[ $(wc -l < "$RUN_DIR/api.args") -eq 3 ]]
    ! grep -F 'Token+ABC' "$RUN_DIR/curl.args" "$REPORT"
}

function test_ec2_host_refuses_mismatched_selinux_and_kernel_overrides { #@test
    ec2_reject 'SELinux boot override' enforcing=0
    ec2_reject 'SELinux boot override' selinux=0
    ec2_reject 'SELinux boot override' $'quiet\tenforcing=0'
    HOST_EVIDENCE_JSON=$(jq '.selinux.mode="Permissive"' <<< "$HOST_EVIDENCE_JSON")
    ec2_reject 'requested SELinux mode'
    [[ ! -e $RUN_DIR/curl.args ]]
}

function test_ec2_child_requires_distinct_snapshot_and_ami_before_acceptance { #@test
    run -0 --separate-stderr ec2_host_fixture
    # shellcheck source=../lib/aws.sh
    source "$PROJECT/lib/aws.sh"
    die() { echo "$*" >&2; exit 1; }
    declare -F aws_check_parent_resources >/dev/null || die "Missing parent resource check."
    EC2_PRESET=true AWS_SNAPSHOT_ID=snap-456
    run '!' --separate-stderr aws_check_parent_resources
    [[ $stderr == *'conflicts with the verified parent'* ]]
    AWS_SNAPSHOT_ID=snap-457
    run -0 aws_check_parent_resources
    run '!' --separate-stderr aws_check_parent_resources ami-1234
    [[ $stderr == *'conflicts with the verified parent'* ]]
    run -0 aws_check_parent_resources ami-1235
}

function test_ec2_root_device_number_is_unpadded_in_all_three_probes { #@test
    local file spec observed
    for file in guest/collect-evidence.sh lib/ec2-host.sh lib/aws-smoke.sh; do
        spec=$(grep -oE 'findmnt -[a-z]+ -o MAJ:MIN --target /' "$PROJECT/$file")
        [[ $spec == 'findmnt -nr -o MAJ:MIN --target /' ]]
    done
    observed=$(findmnt -nr -o MAJ:MIN --target /)
    [[ $observed =~ ^[0-9]+:[0-9]+$ ]]
}

function test_ec2_no_imdsv1_fallback_or_token_injection { #@test
    ec2_reject IMDSv2 no-token
    ec2_reject IMDSv2 bad-token
    [[ $(wc -l < "$RUN_DIR/curl.args") -eq 2 && ! -e $RUN_DIR/api.args ]]
}

function test_ec2_wrong_account_region_or_parent_rejected_before_api_calls { #@test
    ec2_reject 'account/Region' ok '.iid.accountId="000000000000"'
    ec2_reject 'account/Region' ok '.iid.region="us-east-1"'
    ec2_reject 'specified parent AMI' ok '.iid.imageId="ami-aaaa"'
    [[ ! -e $RUN_DIR/api.args ]]
}

function test_ec2_host_requires_exact_instance_identity_and_active_nested_mode { #@test
    local patch
    for patch in 'InstanceId="i-aaaa"' 'ImageId="ami-aaaa"' 'State.Name="stopped"' \
        'CpuOptions.NestedVirtualization=null' 'CpuOptions.NestedVirtualization="disabled"' 'CurrentInstanceBootMode="legacy-bios"' \
        'MetadataOptions.HttpTokens="optional"'; do
        ec2_reject 'EC2 host identity' ok ".ec2.Reservations[0].Instances[0].$patch"
    done
    [[ ! -e $RUN_DIR/zip.args ]]
}

function test_ec2_old_cli_uses_verified_companion_only_for_missing_cpu_field { #@test
    run -0 --separate-stderr ec2_host_fixture old-cli '.ec2.Reservations[0].Instances[0].CpuOptions={}'
    jq -e '.nested_cli_companion_used and .nested_cli_companion_version=="2.43.3"
        and .nested_virtualization=="enabled" and .parent_verified' "$REPORT"
    [[ $(wc -l < "$RUN_DIR/zip.args") == 1 && $(wc -l < "$RUN_DIR/api.args") == 4 ]]
}

function test_ec2_missing_or_mismatched_companion_cannot_bypass_nested_check { #@test
    local patch='.ec2.Reservations[0].Instances[0].CpuOptions={}'
    ec2_reject 'setup-build-host.sh --require-nested-cli' no-companion "$patch"
    ec2_reject 'Unverified AWS CLI companion' untrusted "$patch"
    ec2_reject 'NestedVirtualization check failed' disabled "$patch"
    ec2_reject 'NestedVirtualization check failed' still-missing "$patch"
    ec2_reject 'EC2 host identity' wrong-id "$patch"
    [[ ! -e $RUN_DIR/probes ]]
}

function test_ec2_preflight_requires_nvme_device_and_successful_kvm_start { #@test
    ec2_reject 'did not report success' no-nvme
    ec2_reject 'runtime probe failed' broken-kvm
    ec2_reject 'runtime probe failed' nonzero
    ec2_reject 'did not report success' invalid
    ec2_reject 'did not report success' duplicate
    ec2_reject 'did not report success' empty
    [[ $(wc -l < "$RUN_DIR/probes") == 6 ]]
}

function test_ec2_publish_rechecks_origin_without_repeating_kvm { #@test
    run -0 --separate-stderr ec2_host_fixture
    local runtime
    runtime=$(jq -c '.kvm_runtime' "$REPORT")
    COMMAND=publish
    run -0 --separate-stderr ec2_host_fixture
    COMMAND=smoke
    run -0 --separate-stderr ec2_host_fixture
    [[ $(wc -l < "$RUN_DIR/probes") == 1 && $(wc -l < "$RUN_DIR/api.args") == 9 ]]
    jq -e --argjson old "$runtime" '.kvm_probe_passed_in_run and .parent_verified and .kvm_runtime==$old' "$REPORT"
}

function test_ec2_parent_rejects_invalid_ami_metadata_or_run_tags { #@test
    local patch
    for patch in 'Public=true' 'State="pending"' 'OwnerId="000000000000"' 'EnaSupport=false' \
        'BootMode="legacy-bios"' 'BlockDeviceMappings=[]' 'Tags[0].Value="other"' \
        'Tags[1].Value="other/10"' 'Tags[2].Value="other"'; do
        ec2_reject 'Parent AMI failed' ok ".ami.Images[0].$patch"
    done
}

function test_ec2_parent_requires_observed_empty_launch_permissions { #@test
    ec2_reject 'launch permission list' ok '.access.LaunchPermissions=[{"UserId":"000000000000"}]'
    ec2_reject 'launch permission list' ok 'del(.access.LaunchPermissions)'
    ec2_reject 'launch permission list' ok '.access.ImageId="ami-aa"'
    ec2_reject 'ec2:DescribeImageAttribute' deny-attribute
}

function test_ec2_parent_requires_compatible_running_os_and_kernel { #@test
    local original=$HOST_EVIDENCE_JSON
    HOST_EVIDENCE_JSON=$(jq '.os.version_id="10.2"' <<< "$original")
    ec2_reject 'guest profile'
    HOST_EVIDENCE_JSON=$(jq '.os.kernel_release="6.12.0-1.2.el10.x86_64"' <<< "$original")
    ec2_reject 'guest profile'
}

function test_ec2_parent_blocks_incorrect_boot_devices_and_services { #@test
    ec2_reject 'boot in UEFI' no-efi
    ec2_reject 'root must use NVMe' sata
    ec2_reject 'must be using ENA' virtio
    ec2_reject 'cloud-init' cloud-init
    ec2_reject 'SSM Agent' ssm
    ec2_reject 'Saved default kernel differs' grub-wrong
}

function test_ec2_parent_records_unreadable_grub_default_as_unverified { #@test
    run -0 --separate-stderr ec2_host_fixture grub-denied
    [[ $stderr == *'verification remains pending'* ]]
    jq -e '.parent_verified and has("default_kernel_verified") and .default_kernel_verified==null' "$REPORT"
}

function test_ec2_retry_rejects_host_or_snapshot_replacement { #@test
    run -0 --separate-stderr ec2_host_fixture
    local previous
    previous=$(cat "$REPORT")
    run -0 --separate-stderr ec2_host_fixture
    run '!' --separate-stderr ec2_host_fixture ok '.iid.instanceId="i-777"|.ec2.Reservations[0].Instances[0].InstanceId="i-777"'
    [[ $stderr == *'Recorded EC2 host identity changed'* && $(cat "$REPORT") == "$previous" ]]
    run '!' --separate-stderr ec2_host_fixture ok '.ami.Images[0].BlockDeviceMappings[0].Ebs.SnapshotId="snap-999"'
    [[ $stderr == *'Recorded EC2 host identity changed'* && $(cat "$REPORT") == "$previous" ]]
}

function test_ec2_read_only_check_discovers_region_and_returns_only_verified_fields { #@test
    COMMAND=host-check
    run -0 --separate-stderr ec2_host_fixture ok '.iid.region="eu-central-1"
        | .ec2.Reservations[0].Instances[0].CurrentInstanceBootMode="legacy-bios"'
    jq -se 'length==1 and .[0]=={verified:true,account_id:"123456789012",region:"eu-central-1",
        instance_id:"i-abcd",image_id:"ami-1234",boot_mode:"legacy-bios",nested_virtualization:"enabled",
        nested_cli_companion_used:false,nested_cli_companion_version:null}' <<< "$output"
    [[ -z $stderr && ! -e $REPORT && ! -e $RUN_DIR/probes ]]
    [[ $(cat "$RUN_DIR/api.args") == $'sts get-caller-identity\nec2 describe-instances --instance-ids i-abcd' ]]
}

function test_ec2_read_only_check_refuses_bad_identity_before_contacting_aws { #@test
    COMMAND=host-check
    ec2_reject 'IMDSv2' bad-token
    ec2_reject 'IMDSv2' ok '.iid.accountId="123"'
    ec2_reject 'IMDSv2' ok '.iid.region="us-east-1\n--bad-flag"'
    ec2_reject 'IMDSv2' ok '.iid.instanceId="x-123"'
    ec2_reject 'IMDSv2' ok '.iid.imageId="bad-image-id"'
    HOST_AWS_CLI=/test/untrusted
    ec2_reject 'verified AWS CLI'
    [[ ! -e $RUN_DIR/api.args ]]
}

function test_ec2_read_only_check_sanitizes_errors_and_matches_sts_account { #@test
    COMMAND=host-check
    local scenario
    for scenario in foreign sts-denied malformed; do
        ec2_reject 'AWS caller' "$scenario"
        [[ -z $output && $stderr != *sensitive-credential-text* ]]
    done
    [[ $(cat "$RUN_DIR/api.args") != *describe-instances* ]]
    ec2_reject 'ec2:DescribeInstances' describe-denied
    [[ -z $output && $stderr != *sensitive-credential-text* ]]
}

function test_ec2_read_only_check_requires_live_owner_and_nested_state { #@test
    COMMAND=host-check
    local patch
    for patch in '.OwnerId="999999999999"' '.Instances[0].ImageId="ami-1111"' '.Instances[0].State.Name="stopped"' \
        '.Instances[0].CurrentInstanceBootMode="unknown"' '.Instances[0].CpuOptions.NestedVirtualization="disabled"' \
        '.Instances[0].CpuOptions.NestedVirtualization=null' '.Instances[0].MetadataOptions.HttpEndpoint="disabled"'; do
        ec2_reject 'EC2 host identity' ok ".ec2.Reservations[0]$patch"
    done
    [[ ! -e $RUN_DIR/zip.args && ! -e $RUN_DIR/probes ]]
}

function test_ec2_read_only_check_uses_only_verified_companion_for_old_rpm { #@test
    COMMAND=host-check
    local patch='.ec2.Reservations[0].Instances[0].CpuOptions={}'
    run -0 --separate-stderr ec2_host_fixture old-cli "$patch"
    jq -e '.verified and .nested_cli_companion_used and .nested_cli_companion_version=="2.43.3"' <<< "$output"
    [[ $(wc -l < "$RUN_DIR/api.args") == 3 && ! -e $REPORT ]]
    ec2_reject 'Unverified AWS CLI companion' untrusted "$patch"
    ec2_reject 'EC2 host identity' wrong-id "$patch"
    ec2_reject 'NestedVirtualization check failed' disabled "$patch"
    HOST_EVIDENCE_JSON=$(jq '.aws_cli.install_evidence="official-zip-verified"' <<< "$HOST_EVIDENCE_JSON")
    ec2_reject 'NestedVirtualization check failed' old-cli "$patch"
    [[ $(wc -l < "$RUN_DIR/zip.args") == 4 ]]
}

function test_ec2_read_only_timeout_profile_does_not_change_regular_aws_calls { #@test
    # shellcheck source=../lib/aws.sh
    source "$PROJECT/lib/aws.sh"
    HOST_AWS_CLI="$BATS_TEST_TMPDIR/mock-aws"
    cat > "$HOST_AWS_CLI" <<'SCRIPT'
#!/bin/bash
printf '%s %s\n' "$AWS_MAX_ATTEMPTS" "$*"
SCRIPT
    chmod 755 "$HOST_AWS_CLI"
    local actual
    actual=$(AWS_CALL_TIMEOUT_PROFILE=host-check AWS_CALL_ATTEMPTS=1 aws_api sts get-caller-identity)
    [[ $actual == '1 '* && $actual == *'--cli-connect-timeout 5 --cli-read-timeout 15 sts get-caller-identity' ]]
    actual=$(aws_api sts get-caller-identity)
    [[ $actual == '3 '* && $actual == *'--cli-connect-timeout 15 --cli-read-timeout 90 sts get-caller-identity' ]]
}
