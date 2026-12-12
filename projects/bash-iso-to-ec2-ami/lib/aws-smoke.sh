#!/usr/bin/env bash

# Purpose: Launch and verify disposable EC2 smoke instances.
# Prerequisites: The AWS library, the run lock and smoke settings for the registered image.
# Usage examples: Used by the main smoke --apply action.
# Known limitations: Guest checks require the configured SSM path.
# AI generation info: OpenAI Codex, 2026-12-07.

# Sourced by aws.sh with the build-run lock already held.

# The build path calls this after aws_config_read --preflight. No disk, sealed
# guest evidence, or EC2 resources are required at that point.
aws_smoke_preflight() {
    jq -e '
        .aws.smoke | type == "object"
        and ((keys - ["subnet_id","security_group_id","instance_type","key_name","launch_count","ssm"]) | length == 0)
        and (.subnet_id | type == "string" and test("\\Asubnet-[0-9a-f]+\\z"))
        and (.security_group_id | type == "string" and test("\\Asg-[0-9a-f]+\\z"))
        and (.instance_type | type == "string" and test("\\A[a-z][a-z0-9-]*[.][a-z0-9]+\\z"))
        and (.key_name == null or (.key_name | type == "string" and test("\\A[A-Za-z0-9._-]{0,255}\\z")
             and (startswith("REPLACE") | not)))
        and (.launch_count == null or .launch_count == 1 or .launch_count == 2)
        and (.ssm == null or (.ssm | type == "object" and ((keys - ["allowed_updated_agent_version","instance_profile_arn"]) | length == 0)
             and (.allowed_updated_agent_version == null or (.allowed_updated_agent_version | type == "string"
                  and test("\\A(0|[1-9][0-9]{0,7})(\\.(0|[1-9][0-9]{0,7})){3}\\z")))
             and (.instance_profile_arn | type == "string"
                and length <= 2048 and test("\\Aarn:aws(-cn|-us-gov)?:iam::[0-9]{12}:instance-profile/([A-Za-z0-9+=,.@_-]+/)*[A-Za-z0-9+=,.@_-]+\\z")
                and (contains("/REPLACE") | not))))
    ' "$CONFIG" > /dev/null || die "Configure a valid AWS smoke subnet, security group, instance type and optional SSM profile."
    AWS_SMOKE_SUBNET=$(jq -r '.aws.smoke.subnet_id' "$CONFIG")
    AWS_SMOKE_SECURITY_GROUP=$(jq -r '.aws.smoke.security_group_id' "$CONFIG")
    AWS_SMOKE_TYPE=$(jq -r '.aws.smoke.instance_type' "$CONFIG")
    AWS_SMOKE_KEY=$(jq -r '.aws.smoke.key_name // ""' "$CONFIG")
    AWS_SMOKE_PROFILE=$(jq -r '.aws.smoke.ssm.instance_profile_arn // ""' "$CONFIG")
    AWS_SMOKE_COUNT=$(jq -r '.aws.smoke | .launch_count // (if .ssm == null then 1 else 2 end)' "$CONFIG")
    AWS_SMOKE_VERSION=''
    AWS_SMOKE_ALLOWED_UPDATE=$(jq -r '.aws.smoke.ssm.allowed_updated_agent_version // ""' "$CONFIG")
    if [[ -z $AWS_SMOKE_PROFILE ]]; then
        [[ -z ${GUEST_SSM_DIR:-} && ${REPOSITORY_UPDATES:-false} != true ]] || die "A guest prepared with SSM requires aws.smoke.ssm.instance_profile_arn."
        [[ ${1:-} == --standalone ]] || die "An automated smoke run requires aws.smoke.ssm.instance_profile_arn."
        return 0
    fi

    local partition=aws
    case "$AWS_RUN_REGION" in cn-*) partition=aws-cn ;; us-gov-*) partition=aws-us-gov ;; esac
    [[ $AWS_SMOKE_PROFILE == "arn:$partition:iam::$AWS_RUN_ACCOUNT:instance-profile/"* ]] ||
        die "The smoke instance profile must belong to the configured AWS partition and account."
    AWS_SMOKE_VERSION=$(jq -er '.guest.ssm_agent.version | select(type == "string" and test("\\A(0|[1-9][0-9]{0,7})(\\.(0|[1-9][0-9]{0,7})){3}\\z"))' "$PROFILE") ||
        die "SSM smoke requires a guest profile with a pinned SSM Agent version."
    if [[ -n $AWS_SMOKE_ALLOWED_UPDATE ]]; then
        jq -en --arg pin "$AWS_SMOKE_VERSION" --arg update "$AWS_SMOKE_ALLOWED_UPDATE" '
            def parts: split(".") | map(tonumber);
            ($update | parts) > ($pin | parts)
        ' >/dev/null || die "The approved updated SSM Agent version must be newer than the sealed version."
    fi
}

aws_smoke_config() {
    local facts
    aws_smoke_preflight --standalone
    [[ -n $AWS_SMOKE_PROFILE ]] || return 0
    facts=$(jq -er --arg version "$AWS_SMOKE_VERSION" --slurpfile profile "$PROFILE" '
        $profile[0].guest as $guest |
        select(.ssm_service.enabled == true and .ssm_service.active == true and .ssm_service.installed_version == $version)
        | select(.kernel_release | type == "string" and test("\\A[A-Za-z0-9._+-]{1,128}\\z"))
        | select([.os_id,.os_version] | all(type == "string" and test("\\A[A-Za-z0-9._-]+\\z")))
        | select(($guest.identity_id == null or .os_id == $guest.identity_id)
            and ($guest.identity_version == null or .os_version == $guest.identity_version))
        | select(.cloud_init_ready == true and (.aws_cli_version | type == "string" and test("\\A2[.][0-9]+[.][0-9]+\\z")))
        | [.kernel_release,.os_id,.os_version,.aws_cli_version] | @tsv
    ' "${GUEST_EVIDENCE:-$RUN_DIR/guest-evidence.json}") ||
        die "SSM smoke requires accepted guest evidence for the pinned agent, OS, kernel, cloud-init and AWS CLI v2."
    IFS=$'\t' read -r AWS_SMOKE_KERNEL AWS_SMOKE_OS AWS_SMOKE_OS_VERSION AWS_SMOKE_CLI_VERSION <<< "$facts"
}

aws_smoke_slot_set() {
    local field=$1 value=$2
    # aws_json_set passes this jq filter and its arguments verbatim.
    # shellcheck disable=SC2016
    aws_json_set --arg slot "$AWS_SMOKE_SLOT" --arg field "$field" --arg val "$value" '
        .smoke_runs[$slot][$field] = $val
        | if $slot == "1" and $field == "instance_id" then .smoke_instance_id = $val else . end
    '
}

aws_smoke_slot_read() {
    jq -r --arg slot "$AWS_SMOKE_SLOT" --arg field "$1" '.smoke_runs[$slot][$field] // ""' "$AWS_STATE"
}

aws_smoke_launch() {
    AWS_SMOKE_ID=$(aws_smoke_slot_read instance_id)
    if [[ -z $AWS_SMOKE_ID && $AWS_SMOKE_SLOT == 1 ]]; then
        AWS_SMOKE_ID=$(jq -r '.smoke_instance_id // ""' "$AWS_STATE")
    fi
    [[ -z $AWS_SMOKE_ID || $AWS_SMOKE_ID =~ ^i-[a-f0-9]+$ ]] || die "Invalid saved smoke instance ID."
    if [[ -z $AWS_SMOKE_ID ]]; then
        local network token submitted
        local -a args=()
        [[ -z $AWS_SMOKE_KEY ]] || args+=(--key-name "$AWS_SMOKE_KEY")
        if [[ -n $AWS_SMOKE_PROFILE ]]; then
            args+=(--iam-instance-profile "Arn=$AWS_SMOKE_PROFILE")
        fi
        network=$(jq -nc --arg subnet "$AWS_SMOKE_SUBNET" --arg sg "$AWS_SMOKE_SECURITY_GROUP" '
            [{DeviceIndex:0,SubnetId:$subnet,Groups:[$sg],AssociatePublicIpAddress:false,DeleteOnTermination:true}]
        ')
        if [[ $AWS_SMOKE_SLOT == 1 ]]; then
            token=$(printf '%s\n' "$RUN_ID" "$AWS_RUN_CONFIG_HASH" "$AWS_AMI_ID" smoke | sha256sum)
        else
            token=$(printf '%s\n' "$RUN_ID" "$AWS_RUN_CONFIG_HASH" "$AWS_AMI_ID" smoke "$AWS_SMOKE_SLOT" | sha256sum)
        fi
        token=${token%% *}
        if [[ -n $AWS_SMOKE_PROFILE || $AWS_SMOKE_COUNT != 1 ]]; then
            args+=(--tag-specifications "ResourceType=instance,Tags=[{Key=BuildRunId,Value=$RUN_ID},{Key=Purpose,Value=iso-ami-smoke},{Key=SmokeSlot,Value=$AWS_SMOKE_SLOT}]"
                "ResourceType=volume,Tags=[{Key=BuildRunId,Value=$RUN_ID},{Key=Purpose,Value=iso-ami-smoke},{Key=SmokeSlot,Value=$AWS_SMOKE_SLOT}]")
        else
            args+=(--tag-specifications "ResourceType=instance,Tags=[{Key=BuildRunId,Value=$RUN_ID},{Key=Purpose,Value=iso-ami-smoke}]"
                "ResourceType=volume,Tags=[{Key=BuildRunId,Value=$RUN_ID},{Key=Purpose,Value=iso-ami-smoke}]")
        fi
        submitted=$(aws_api ec2 run-instances --image-id "$AWS_AMI_ID" --instance-type "$AWS_SMOKE_TYPE" \
            --count 1 --network-interfaces "$network" --client-token "$token" \
            --metadata-options HttpEndpoint=enabled,HttpTokens=required,HttpPutResponseHopLimit=1 "${args[@]}") ||
            die "Smoke instance launch failed. Retry with the same run ID."
        AWS_SMOKE_ID=$(jq -er '.Instances | select(length == 1) | .[0].InstanceId |
            select(test("\\Ai-[a-f0-9]+\\z"))' <<< "$submitted") || die "RunInstances did not return a valid instance ID."
        aws_json_set '.smoke_status = "launched"'
    fi
    jq -e --arg id "$AWS_SMOKE_ID" --arg slot "$AWS_SMOKE_SLOT" '
        all((.smoke_runs // {}) | to_entries[] | select(.key != $slot); .value.instance_id != $id)
    ' "$AWS_STATE" > /dev/null || die "The same instance ID was returned for independent launch slots."
    aws_smoke_slot_set instance_id "$AWS_SMOKE_ID"
}

aws_smoke_wait() {
    local started=$SECONDS details infrastructure health console
    while true; do
        if ! details=$(aws_api ec2 describe-instances --instance-ids "$AWS_SMOKE_ID" 2>&1); then
            aws_is_error "$details" DescribeInstances InvalidInstanceID.NotFound ||
                die "Cannot read smoke instance: $details"
            health=pending
        else
            aws_output_write "$RUN_DIR/aws-smoke-instance$AWS_SMOKE_SUFFIX.json" "$details"
            health=$(jq -er --arg instance "$AWS_SMOKE_ID" --arg image "$AWS_AMI_ID" \
                --arg owner "$AWS_RUN_ACCOUNT" --arg run "$RUN_ID" --arg subnet "$AWS_SMOKE_SUBNET" \
                --arg slot "$AWS_SMOKE_SLOT" --arg profile "$AWS_SMOKE_PROFILE" --arg sg "$AWS_SMOKE_SECURITY_GROUP" \
                --arg instance_type "$AWS_SMOKE_TYPE" --arg boot "$AWS_DISK_BOOT" '
                [.Reservations[] | select(.OwnerId == $owner) | .Instances[] |
                select(.InstanceId == $instance and .ImageId == $image and .SubnetId == $subnet
                   and (.State.Name != "running" or .CurrentInstanceBootMode == $boot)
                   and .MetadataOptions.HttpTokens == "required" and (.PublicIpAddress == null)
                   and any(.Tags[]?; .Key == "BuildRunId" and .Value == $run)
                   and ($profile == "" or (.IamInstanceProfile.Arn == $profile and .InstanceType == $instance_type
                      and .MetadataOptions.HttpEndpoint == "enabled" and .MetadataOptions.HttpPutResponseHopLimit == 1
                      and ([.SecurityGroups[]?.GroupId] == [$sg])
                      and any(.Tags[]?; .Key == "Purpose" and .Value == "iso-ami-smoke")
                      and any(.Tags[]?; .Key == "SmokeSlot" and .Value == $slot))))]
                | select(length == 1) | .[0].State.Name
            ' <<< "$details") || die "Smoke instance failed ownership or launch attribute verification."
            case $health in
                pending|running) ;;
                *) die "Smoke instance $AWS_SMOKE_ID is in state $health. See the saved instance evidence." ;;
            esac
            if [[ $health == running ]]; then
                infrastructure=$(aws_api ec2 describe-instance-status --instance-ids "$AWS_SMOKE_ID") ||
                    die "Unable to read infrastructure checks. Re-run smoke to resume."
                aws_output_write "$RUN_DIR/aws-smoke-checks$AWS_SMOKE_SUFFIX.json" "$infrastructure"
                if jq -e --arg id "$AWS_SMOKE_ID" '
                    any(.InstanceStatuses[]?; .InstanceId == $id and .SystemStatus.Status == "ok"
                        and .InstanceStatus.Status == "ok" and (.AttachedEbsStatus.Status // "ok") == "ok")
                ' <<< "$infrastructure" > /dev/null; then
                    if console=$(aws_api ec2 get-console-output --instance-id "$AWS_SMOKE_ID" --latest); then
                        aws_output_write "$RUN_DIR/aws-smoke-console$AWS_SMOKE_SUFFIX.json" "$console"
                    else
                        log "Console output is unavailable."
                    fi
                    aws_smoke_slot_set current_boot_mode "$AWS_DISK_BOOT"
                    if [[ $(aws_smoke_slot_read status) != guest-probe-ok ]]; then
                        aws_smoke_slot_set status control-plane-ok-guest-unverified
                    fi
                    log "Smoke instance $AWS_SMOKE_ID passed EC2 infrastructure checks."
                    return 0
                fi
            fi
        fi
        (( SECONDS - started < AWS_RUN_TIMEOUT )) || die "Smoke instance checks are pending. Re-run smoke to resume."
        sleep 10
    done
}

aws_smoke_wait_online() {
    local started=$SECONDS response node status
    while true; do
        response=$(aws_api ssm describe-instance-information --filters "Key=InstanceIds,Values=$AWS_SMOKE_ID") ||
            die "Cannot read SSM managed-node status. Re-run smoke to resume."
        aws_output_write "$RUN_DIR/aws-smoke-ssm-node$AWS_SMOKE_SUFFIX.json" "$response"
        node=$(jq -c --arg id "$AWS_SMOKE_ID" '
            if (.InstanceInformationList | type) != "array" then error("invalid managed node list") else . end
            | [.InstanceInformationList[] | select(.InstanceId == $id)]
            | if length == 0 then null elif length == 1 then .[0] else error("duplicate managed node") end
        ' <<< "$response") || die "Invalid SSM managed-node result."
        status=$(jq -r '.PingStatus // ""' <<< "$node")
        if [[ $status == Online ]]; then
            AWS_SMOKE_ONLINE_VERSION=$(jq -er --arg version "$AWS_SMOKE_VERSION" --arg update "$AWS_SMOKE_ALLOWED_UPDATE" '
                select(.ResourceType == "EC2Instance" and .PlatformType == "Linux")
                | .AgentVersion | select(. == $version or ($update != "" and . == $update))
            ' <<< "$node") || die "Managed node does not report the expected pinned SSM Agent or approved update, platform and resource type."
            return
        fi
        (( SECONDS - started < AWS_RUN_TIMEOUT )) || die "SSM Agent has not reached Online for $AWS_SMOKE_ID. Re-run smoke to resume."
        sleep 10
    done
}

aws_smoke_probe_parameters() {
    # The AWS document invokes a POSIX shell. The check uses sysfs and local
    # read-only commands, with no user-provided shell configuration.
    local script
    script=$(cat <<'PROBE'
set -eu
export LC_ALL=C PATH=/usr/local/bin:/usr/bin:/usr/sbin:/bin:/sbin
cloud-init status --wait >/dev/null
cloud=$(cloud-init status)
[ "$cloud" = "status: done" ]
release=/etc/os-release
[ -r "$release" ] || release=/usr/lib/os-release
os_value() {
    awk -F= -v key="$1" '
      $1==key && NF==2 {
        value=$2
        if (value ~ /^".*"$/ || value ~ /^\047.*\047$/) value=substr(value,2,length(value)-2)
        count++
      }
      END { if (count!=1 || value !~ /^[A-Za-z0-9._-]+$/) exit 1; print value }
    ' "$release"
}
os_id=$(os_value ID)
os_version=$(os_value VERSION_ID)
cli=$(AWS_EC2_METADATA_DISABLED=true AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null aws --version 2>&1)
case "$cli" in aws-cli/2.*) cli=${cli%% *}; cli=${cli#aws-cli/} ;; *) exit 1 ;; esac
unit=amazon-ssm-agent.service
[ "$(systemctl is-enabled "$unit")" = enabled ]
[ "$(systemctl is-active "$unit")" = active ]
agent=$(/usr/bin/amazon-ssm-agent -version)
case "$agent" in 'SSM Agent version: '*) agent=${agent#SSM Agent version: } ;; *) exit 1 ;; esac
boot=legacy-bios
[ ! -d /sys/firmware/efi ] || boot=uefi
root_id=$(findmnt -nr -o MAJ:MIN --target /)
printf '%s\n' "$root_id" | grep -Eq '^[0-9]+:[0-9]+$'
root_disks=$(lsblk -nrso KNAME,TYPE "/dev/block/$root_id")
printf '%s\n' "$root_disks" | awk '$2=="disk" {found=1; if ($1 !~ /^nvme[0-9]+n[0-9]+$/) bad=1} END {exit !(found && !bad)}'
ethernet=$(ip -o route get 169.254.169.254)
interface=$(printf '%s\n' "$ethernet" | awk '{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}')
case "$interface" in ''|*[!A-Za-z0-9_.:-]*) exit 1 ;; esac
link=$(readlink "/sys/class/net/$interface/device/driver") || link=unknown
driver=${link##*/}
metadata_token=$(curl -q -fsS --proto '=http' --noproxy '*' --connect-timeout 2 --max-time 5 \
    --request PUT --header 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token)
case "$metadata_token" in ''|*[!A-Za-z0-9+/=_-]*) exit 1 ;; esac
instance=$(printf 'header = "X-aws-ec2-metadata-token: %s"\n' "$metadata_token" |
    curl -q -fsS --proto '=http' --noproxy '*' --connect-timeout 2 --max-time 5 \
        --config - http://169.254.169.254/latest/meta-data/instance-id)
unset metadata_token
boot_id=$(cat /proc/sys/kernel/random/boot_id)
printf 'ISOAMI_PROBE_V2 %s %s %s %s %s %s %s %s %s %s done\n' \
    "$probe_nonce" "$boot" "$driver" "$(uname -r)" "$agent" "$boot_id" "$instance" "$os_id" "$os_version" "$cli"
PROBE
)
    jq -nc --arg script "probe_nonce=$1"$'\n'"$script" '{commands:[$script],executionTimeout:["120"]}'
}

aws_smoke_submit_probe() {
    AWS_SMOKE_COMMAND=$(aws_smoke_slot_read ssm_command_id)
    if [[ -z $AWS_SMOKE_COMMAND ]]; then
        local intent response parameters
        intent=$(aws_smoke_slot_read ssm_intent)
        if [[ -n $intent ]]; then
            [[ $intent == "$AWS_SMOKE_COMMENT" ]] || die "Saved SSM probe must match this run and instance."
            response=$(aws_api ssm list-commands --instance-id "$AWS_SMOKE_ID" \
                --filters key=DocumentName,value=AWS-RunShellScript) || die "Cannot recover an SSM probe in flight."
            AWS_SMOKE_COMMAND=$(jq -er --arg marker "$intent" --arg id "$AWS_SMOKE_ID" '
                [.Commands[]? | select(.Comment == $marker and .DocumentName == "AWS-RunShellScript" and .InstanceIds == [$id])]
                | select(length == 1) | .[0].CommandId
            ' <<< "$response") || die "The previous SSM probe submission is unresolved. Re-run to reconcile it after AWS propagation."
        else
            parameters=$(aws_smoke_probe_parameters "$AWS_SMOKE_NONCE")
            # SendCommand has no idempotency token. Persist its intent before
            # sending, disable SDK retries, and reconcile an ambiguous response.
            # shellcheck disable=SC2016
            aws_json_set --arg slot "$AWS_SMOKE_SLOT" --arg intent "$AWS_SMOKE_COMMENT" '
                .smoke_runs[$slot] += {ssm_intent:$intent, probe_version:2}
            '
            response=$(AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=1 AWS_IGNORE_CONFIGURED_ENDPOINT_URLS=true \
                command "${HOST_AWS_CLI:-aws}" --region "$AWS_RUN_REGION" --output json --no-cli-pager \
                --cli-connect-timeout 15 --cli-read-timeout 90 ssm send-command \
                --instance-ids "$AWS_SMOKE_ID" --document-name AWS-RunShellScript --comment "$AWS_SMOKE_COMMENT" \
                --timeout-seconds 120 --parameters "$parameters") ||
                die "SSM probe response was not confirmed. Re-run to reconcile the original submission."
            AWS_SMOKE_COMMAND=$(jq -er --arg marker "$AWS_SMOKE_COMMENT" --arg id "$AWS_SMOKE_ID" '
                .Command | select(.Comment == $marker and .InstanceIds == [$id] and .DocumentName == "AWS-RunShellScript") | .CommandId
            ' <<< "$response") || die "SSM probe submission returned unexpected command information."
        fi
        [[ $AWS_SMOKE_COMMAND =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || die "Invalid SSM probe command ID."
        aws_smoke_slot_set ssm_command_id "$AWS_SMOKE_COMMAND"
    fi
    [[ $AWS_SMOKE_COMMAND =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || die "Invalid saved SSM probe command ID."
}

aws_smoke_wait_probe() {
    local started=$SECONDS response result stdout magic nonce boot driver kernel version boot_id instance extra
    local os_id os_version cli_version cloud_status
    while true; do
        if response=$(aws_api ssm get-command-invocation --instance-id "$AWS_SMOKE_ID" --command-id "$AWS_SMOKE_COMMAND" 2>&1); then
            result=$(jq -er --arg id "$AWS_SMOKE_ID" --arg command "$AWS_SMOKE_COMMAND" --arg marker "$AWS_SMOKE_COMMENT" '
                select(.InstanceId == $id and .CommandId == $command and .Comment == $marker and .DocumentName == "AWS-RunShellScript") | .Status
            ' <<< "$response") || die "SSM command result does not belong to this instance and probe."
            aws_output_write "$RUN_DIR/aws-smoke-ssm-command$AWS_SMOKE_SUFFIX.json" "$response"
            case "$result" in
                Success) break ;;
                Pending|InProgress|Delayed) ;;
                *) die "SSM probe ended with status $result. See the saved command evidence." ;;
            esac
        else
            aws_is_error "$response" GetCommandInvocation InvocationDoesNotExist ||
                die "Cannot read the SSM probe result: $response"
        fi
        (( SECONDS - started < AWS_RUN_TIMEOUT )) || die "SSM probe is still pending. Re-run smoke to resume."
        sleep 10
    done
    stdout=$(jq -er 'select(.ResponseCode == 0) | .StandardOutputContent | select(type == "string")' <<< "$response") ||
        die "SSM probe did not return a successful invocation."
    [[ $stdout != *$'\n'* ]] || die "SSM probe returned an unexpected number of output records."
    read -r magic nonce boot driver kernel version boot_id instance os_id os_version cli_version cloud_status extra <<< "$stdout"
    [[ $magic == ISOAMI_PROBE_V2 && $nonce == "$AWS_SMOKE_NONCE" && $boot == "$AWS_DISK_BOOT"
        && $os_id == "$AWS_SMOKE_OS" && $os_version == "$AWS_SMOKE_OS_VERSION"
        && $cli_version == "$AWS_SMOKE_CLI_VERSION" && $cloud_status == "done"
        && $kernel == "$AWS_SMOKE_KERNEL" && $version == "$AWS_SMOKE_ONLINE_VERSION"
        && -z $extra && $instance == "$AWS_SMOKE_ID"
        && $boot_id =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$
        && ( $AWS_DISK_ENA == false || $driver == ena ) ]] || die "SSM probe did not verify the expected guest, boot mode, OS, kernel, cloud-init, CLI, agent or ENA driver."
    jq -e --arg boot "$boot_id" --arg slot "$AWS_SMOKE_SLOT" '
        all((.smoke_runs // {}) | to_entries[] | select(.key != $slot); .value.boot_id != $boot)
    ' "$AWS_STATE" >/dev/null || die "Independent smoke instances returned the same guest boot ID."
    # aws_json_set passes this jq filter and its arguments verbatim.
    # shellcheck disable=SC2016
    aws_json_set --arg slot "$AWS_SMOKE_SLOT" --arg boot "$boot_id" \
        --arg os "$os_id" --arg release "$os_version" --arg cli "$cli_version" \
        --arg mode "$boot" --arg nic "$driver" --arg kernel "$kernel" \
        --arg sealed "$AWS_SMOKE_VERSION" --arg observed "$version" '
        .smoke_runs[$slot] += {
            boot_id:$boot, status:"guest-probe-ok",
            guest:{os_id:$os,os_version:$release,aws_cli_version:$cli,cloud_init:"done",
                   boot_mode:$mode,network_driver:$nic,kernel_release:$kernel,root_on_nvme:true},
            ssm_agent:{sealed_version:$sealed, observed_version:$observed,
                       update_observed:($sealed != $observed)}
        }
    '
}

aws_smoke() {
    [[ -f $AWS_STATE ]] || die "No registered AMI in this run. Publish first."
    aws_manifest_read
    aws_config_read --with-image-tags
    aws_smoke_config
    aws_state_open
    jq -e '.ami_available == true' "$AWS_STATE" >/dev/null || die "AMI publication is not complete."
    # The image verification in aws.sh compares its block-device snapshot with this ID.
    # shellcheck disable=SC2034
    AWS_SNAPSHOT_ID=$(jq -er '.snapshot_id | select(test("\\Asnap-[a-f0-9]+\\z"))' "$AWS_STATE") ||
        die "No verified snapshot ID in the saved AWS state."
    AWS_AMI_ID=$(jq -er '.ami_id | select(test("\\Aami-[a-f0-9]+\\z"))' "$AWS_STATE") || die "No verified AMI ID in the saved AWS state."
    # Preserve old commands and evidence. Never infer a V2 pass from a V1
    # success, nor submit a second command to recover an ambiguous V1 intent.
    if [[ -n $AWS_SMOKE_PROFILE ]]; then
        jq -e --arg os "$AWS_SMOKE_OS" --arg release "$AWS_SMOKE_OS_VERSION" --arg cli "$AWS_SMOKE_CLI_VERSION" \
            --arg kernel "$AWS_SMOKE_KERNEL" --arg mode "$AWS_DISK_BOOT" '
            all((.smoke_runs // {})[];
                if .status == "guest-probe-ok" then
                    .probe_version == 2 and .guest.os_id == $os and .guest.os_version == $release
                    and .guest.aws_cli_version == $cli and .guest.cloud_init == "done"
                    and .guest.boot_mode == $mode and .guest.kernel_release == $kernel
                    and .guest.root_on_nvme == true
                elif .ssm_intent != null or .ssm_command_id != null then .probe_version == 2
                else true end)
        ' "$AWS_STATE" >/dev/null ||
            die "Legacy or inconsistent SSM probe evidence. Preserve this run, reconcile outstanding commands and use a new run ID for V2 verification."
    fi
    aws_json_set '.smoke_status = "checking"'
    aws_wait_image
    local slot
    for ((slot=1; slot<=AWS_SMOKE_COUNT; slot++)); do
        AWS_SMOKE_SLOT=$slot
        AWS_SMOKE_SUFFIX=''
        if [[ $slot != 1 ]]; then AWS_SMOKE_SUFFIX="-$slot"; fi
        aws_smoke_launch
        aws_smoke_wait
        if [[ -n $AWS_SMOKE_PROFILE && $(aws_smoke_slot_read status) != guest-probe-ok ]]; then
            aws_smoke_wait_online
            AWS_SMOKE_NONCE=$(printf '%s\n' ISOAMI_PROBE_V2 "$RUN_ID" "$AWS_RUN_CONFIG_HASH" "$AWS_AMI_ID" "$AWS_SMOKE_ID" "$slot" | sha256sum)
            AWS_SMOKE_NONCE=${AWS_SMOKE_NONCE%% *}
            AWS_SMOKE_COMMENT="iso-ami-smoke-$AWS_SMOKE_NONCE"
            aws_smoke_submit_probe
            aws_smoke_wait_probe
        fi
    done
    if [[ -n $AWS_SMOKE_PROFILE ]]; then
        aws_json_set '.smoke_status = "guest-probe-ok"'
        log "All $AWS_SMOKE_COUNT smoke instances passed their SSM guest probes."
    else
        aws_json_set '.smoke_status = "control-plane-ok-guest-unverified"'
        log "All $AWS_SMOKE_COUNT smoke instances passed EC2 checks. Guest validation is pending."
    fi
}
