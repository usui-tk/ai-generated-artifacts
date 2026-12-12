#!/usr/bin/env bash
# Purpose: Verify the current EC2 builder and its optional parent AMI.
# Prerequisites: Host and AWS helpers, an independently verified AWS CLI and IMDSv2.
# Usage examples: Call ec2_host_nested_report during host-check or ec2_host_verify under the build lock.
# Known limitations: GRUB's saved default may require root. No privilege escalation is attempted.
# AI generation info: OpenAI Codex, 2026-12-12.

# Keep the IMDSv2 token out of command lines, trace output, proxies and persistent evidence.
ec2_host_identity() (
    set +x
    local token
    local -a http=(-q -fsS --proto '=http' --noproxy '*' --connect-timeout 2 --max-time 5)
    token=$(curl "${http[@]}" --request PUT --header 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
        http://169.254.169.254/latest/api/token) || return 1
    [[ $token =~ ^[A-Za-z0-9+/=_-]+$ ]] || return 1
    printf 'header = "X-aws-ec2-metadata-token: %s"\n' "$token" |
        curl "${http[@]}" --config - http://169.254.169.254/latest/dynamic/instance-identity/document
)

ec2_host_kernel_args() { cat /proc/cmdline; }

ec2_host_boot_checks() {
    [[ -d /sys/firmware/efi && ! -e /.autorelabel && ! -L /.autorelabel ]]
}

# Validate the complete response before considering an older CLI's missing CPU field.
ec2_host_describe() {
    local instance=$1 image=$2 parent=$3 details
    details=$(aws_api ec2 describe-instances --instance-ids "$instance" 2>/dev/null) ||
        die "Cannot read the EC2 host. Check ec2:DescribeInstances."
    jq -ces --arg ac "$AWS_RUN_ACCOUNT" --arg id "$instance" --arg img "$image" --arg parent "$parent" '
        select(length==1) | .[0].Reservations | select(length==1) | .[0] | select(.OwnerId==$ac)
        | .Instances | select(length==1) | .[0]
        | select(.InstanceId==$id and .ImageId==$img and .State.Name=="running" and .Architecture=="x86_64"
            and (.CpuOptions|type=="object") and .MetadataOptions.HttpEndpoint=="enabled"
            and (.CurrentInstanceBootMode|IN("uefi","legacy-bios"))
            and ($parent=="" or (.CurrentInstanceBootMode=="uefi" and .MetadataOptions.HttpTokens=="required")))
        | {boot:.CurrentInstanceBootMode,cpu:.CpuOptions}
    ' <<< "$details" 2>/dev/null || die "EC2 host identity, boot mode or IMDS check failed."
}

# Keep only the fields needed for binding. Validate the Region before using it as an AWS CLI argument.
ec2_host_read_identity() {
    local identity
    identity=$(ec2_host_identity 2>/dev/null) || die "Cannot read EC2 host identity using IMDSv2."
    jq -ces '
        select(length==1) | .[0]
        | select((.accountId|test("\\A[0-9]{12}\\z"))
            and (.region|test("\\A[a-z]{2}(-[a-z0-9]+)+-[0-9]+\\z"))
            and (.instanceId|test("\\Ai-[a-f0-9]+\\z")) and (.imageId|test("\\Aami-[a-f0-9]+\\z")))
        | {accountId,region,instanceId,imageId}
    ' <<< "$identity" 2>/dev/null || die "Invalid IMDSv2 EC2 identity, account or Region."
}

# The caller has already matched the AWS principal to the expected account through STS.
ec2_host_control_plane() {
    local identity=$1 expected=$2 instance image details boot companion companion_cli companion_version=null
    jq -e --arg account "$AWS_RUN_ACCOUNT" --arg region "$AWS_RUN_REGION" '
        .accountId==$account and .region==$region
    ' <<< "$identity" >/dev/null || die "Invalid EC2 identity or host account/Region mismatch."
    instance=$(jq -er '.instanceId' <<< "$identity") || return 1
    image=$(jq -er '.imageId' <<< "$identity") || return 1
    [[ -z $expected || $image == "$expected" ]] || die "This instance was not launched from the specified parent AMI."
    details=$(ec2_host_describe "$instance" "$image" "$expected") || return 1
    boot=$(jq -er .boot <<< "$details") || return 1
    if jq -e '.cpu | has("NestedVirtualization") | not' <<< "$details" >/dev/null &&
        jq -e '.aws_cli.install_evidence=="native-rpm-verified"' <<< "$HOST_EVIDENCE_JSON" >/dev/null; then
        # Only this read may use the signed companion. Keep the verified OS CLI for all other calls.
        companion=$(aws_cli_zip_probe 2>/dev/null) ||
            die "RPM lacks NestedVirtualization. Update the RPM or rerun setup-build-host.sh --require-nested-cli."
        companion_cli=$(jq -ers 'select(length==1) | .[0] | select(.ready==true and .v2==true)
            | .resolved_path | select(startswith("/"))' <<< "$companion" 2>/dev/null) ||
            die "Unverified AWS CLI companion. Rerun setup-build-host.sh --require-nested-cli."
        companion_version=$(jq -ce '.version_id | select(test("\\A2[.][0-9]+[.][0-9]+\\z"))' <<< "$companion" 2>/dev/null) ||
            die "AWS CLI companion did not report a valid version."
        details=$(HOST_AWS_CLI="$companion_cli" ec2_host_describe "$instance" "$image" "$expected") || return 1
    fi
    jq -e --arg boot "$boot" '.boot==$boot and .cpu.NestedVirtualization=="enabled"' <<< "$details" >/dev/null ||
        die "EC2 host identity or NestedVirtualization check failed. Verify EC2 settings and setup-build-host.sh --require-nested-cli."
    jq -cn --arg ac "$AWS_RUN_ACCOUNT" --arg reg "$AWS_RUN_REGION" --arg id "$instance" \
        --arg img "$image" --arg boot "$boot" --argjson companion "$companion_version" '
        {verified:true,account_id:$ac,region:$reg,instance_id:$id,image_id:$img,boot_mode:$boot,
         nested_virtualization:"enabled",nested_cli_companion_used:($companion!=null),nested_cli_companion_version:$companion}'
}

# A standalone host check has no build configuration and does not write a run journal.
# Its restricted timeout and retry settings apply only to these read-only AWS calls.
ec2_host_nested_report() (
    set +x
    local identity caller account region
    jq -se --arg cli "${HOST_AWS_CLI:-}" '
        length==1 and ($cli|startswith("/")) and (.[0].aws_cli |
          .executable==$cli and .v2==true and (.install_evidence|IN("native-rpm-verified","official-zip-verified")))
    ' <<< "${HOST_EVIDENCE_JSON:-}" >/dev/null 2>&1 || die "EC2 host check requires a verified AWS CLI v2."
    identity=$(ec2_host_read_identity) || exit 1
    account=$(jq -er '.accountId' <<< "$identity") || exit 1
    region=$(jq -er '.region' <<< "$identity") || exit 1
    caller=$(AWS_CALL_TIMEOUT_PROFILE=host-check AWS_CALL_ATTEMPTS=1 AWS_RUN_REGION="$region" \
        aws_api sts get-caller-identity 2>/dev/null) ||
        die "Cannot identify the AWS caller. Check the build user's AWS credentials and STS connectivity."
    jq -se --arg ac "$account" 'length==1 and .[0].Account==$ac' <<< "$caller" >/dev/null 2>&1 ||
        die "AWS caller account and EC2 instance identity do not match."
    AWS_CALL_TIMEOUT_PROFILE=host-check AWS_CALL_ATTEMPTS=1 AWS_RUN_ACCOUNT=$account AWS_RUN_REGION=$region \
        ec2_host_control_plane "$identity" "" || exit 1
)

ec2_host_validate_runtime() {
    local kernel=$1 root_id disks route nic driver default_kernel default_verified=null
    ec2_host_boot_checks || die "Parent host must boot in UEFI with no pending SELinux relabel."
    timeout 60s cloud-init status --wait >/dev/null || die "Parent host cloud-init has not completed cleanly."
    if ! systemctl is-enabled --quiet amazon-ssm-agent.service || ! systemctl is-active --quiet amazon-ssm-agent.service; then
        die "Parent host SSM Agent must be enabled and active."
    fi

    root_id=$(findmnt -nr -o MAJ:MIN --target /) || die "Cannot inspect the host root filesystem."
    [[ $root_id =~ ^[0-9]+:[0-9]+$ ]] || die "Invalid host root device number."
    disks=$(lsblk -nrso KNAME,TYPE "/dev/block/$root_id") || die "Cannot inspect the host root device."
    awk '$2=="disk" {found=1; if ($1 !~ /^nvme[0-9]+n[0-9]+$/) bad=1} END {exit !(found && !bad)}' \
        <<< "$disks" || die "Parent host root must use NVMe."
    route=$(ip -o route get 169.254.169.254) || die "Cannot inspect the EC2 host interface."
    nic=$(awk '{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}' <<< "$route")
    [[ $nic =~ ^[A-Za-z0-9_.:-]+$ ]] || die "Invalid EC2 host interface."
    driver=$(readlink "/sys/class/net/$nic/device/driver") || die "Cannot identify the host NIC driver."
    [[ ${driver##*/} == ena ]] || die "Parent host must be using ENA."

    if default_kernel=$(grubby --default-kernel 2>/dev/null); then
        [[ $default_kernel == "/boot/vmlinuz-$kernel" ]] || die "Saved default kernel differs from the parent AMI's running kernel."
        default_verified=true
    else
        warn "Cannot read grubby's saved default as the build user. Default kernel verification remains pending."
    fi
    jq -cn --argjson verified "$default_verified" '
      {default_kernel_verified:$verified,root_on_nvme:true,ena_active:true,
       cloud_init_complete:true,ssm_agent_active:true,ssm_agent_enabled:true}'
}

ec2_host_parent() {
    local image=$1 parent_run=$2 kernel=$3 guest=${HOST_PROFILE%/*}/guest.json
    local details snapshot permissions runtime
    [[ -f $guest && ! -L $guest ]] || die "Missing guest profile for this parent host."
    jq -se --argjson host "$HOST_EVIDENCE_JSON" --arg profile "$HOST_PROFILE_ID" '
        length==1 and (.[0] | .id==$profile and .guest.identity_id==$host.os.id
            and .guest.identity_version==$host.os.version_id
            and (.guest.kernel_release_pattern as $pattern | $host.os.kernel_release | test($pattern)))
    ' "$guest" >/dev/null || die "Parent OS or running kernel does not match the original guest profile."
    details=$(aws_api ec2 describe-images --owners self --image-ids "$image") ||
        die "Cannot read parent AMI $image."
    snapshot=$(jq -ers --arg account "$AWS_RUN_ACCOUNT" --arg image "$image" --arg run "$parent_run" \
        --arg profile "$HOST_PROFILE_ID" --arg kernel "$kernel" '
        def tagged($key;$value): [.Tags[]? | select(.Key==$key) | .Value]==[$value];
        select(length==1) | .[0].Images | select(length==1) | .[0]
        | select(.ImageId==$image and .OwnerId==$account and .State=="available" and .Public==false
            and .BootMode=="uefi" and .Architecture=="x86_64" and .VirtualizationType=="hvm"
            and .EnaSupport==true and .RootDeviceName=="/dev/sda1"
            and tagged("BuildRunId";$run) and tagged("GuestProfile";$profile) and tagged("KernelRelease";$kernel))
        | [.BlockDeviceMappings[] | select(.DeviceName=="/dev/sda1") | .Ebs.SnapshotId]
        | select(length==1) | .[0] | select(test("\\Asnap-[a-f0-9]+\\z"))
    ' <<< "$details") || die "Parent AMI failed identity, boot, root snapshot, run, profile or kernel checks."
    permissions=$(aws_api ec2 describe-image-attribute --image-id "$image" --attribute launchPermission) ||
        die "Cannot verify parent AMI launch permissions. Check ec2:DescribeImageAttribute."
    jq -se --arg image "$image" 'length==1 and .[0].ImageId==$image and .[0].LaunchPermissions==[]' \
        <<< "$permissions" >/dev/null || die "Parent AMI must have an empty launch permission list."
    runtime=$(ec2_host_validate_runtime "$kernel") || exit 1
    jq -cn --argjson runtime "$runtime" --arg snapshot "$snapshot" --arg parent "$parent_run" '
        $runtime + {parent_verified:true,parent_run_id:$parent,parent_snapshot_id:$snapshot}'
}

ec2_host_verify() {
    local path="$RUN_DIR/ec2-host.json" identity control mode policy args kernel parent expected report
    local probed=null runtime=null
    local extra='{"parent_verified":false,"parent_run_id":null,"parent_snapshot_id":null}'
    policy=$(jq -er '.ec2_host.mode' "$CONFIG")
    expected=$(jq -r '.ec2_host.parent_ami_id // empty' "$CONFIG")
    parent=$(jq -r '.ec2_host.parent_run_id // empty' "$CONFIG")
    # The preset permits an exception. Record the observed mode for this run.
    mode=$(jq -er --arg policy "$policy" '
        select(.ready==true and .os.matches_profile==true and .selinux.enabled==true)
        | .selinux | select(($policy | IN("Enforcing","Permissive")) and
            ((.mode=="Enforcing" and .permissive_used==false)
             or ($policy=="Permissive" and .mode=="Permissive" and .permissive_used==true)))
        | .mode' <<< "$HOST_EVIDENCE_JSON") ||
        die "EC2 host does not satisfy the requested SELinux mode ($policy)."
    args=$(ec2_host_kernel_args) || die "Cannot inspect the host kernel arguments."
    if host_selinux_boot_override "$args"; then
        die "Host SELinux boot override is not allowed."
    fi
    kernel=$(jq -er '.os.kernel_release | select(length>0)' <<< "$HOST_EVIDENCE_JSON")
    identity=$(ec2_host_read_identity) || exit 1
    control=$(ec2_host_control_plane "$identity" "$expected") || exit 1
    if [[ -n $expected ]]; then
        extra=$(ec2_host_parent "$expected" "$parent" "$kernel") || exit 1
    fi
    [[ ! -L $path && ( ! -e $path || -f $path ) ]] || die "Unsafe EC2 host evidence path."
    if [[ $COMMAND == build ]]; then
        runtime=$(kvm_runtime_report "$HOST_EVIDENCE_JSON") ||
            die "Nested KVM runtime probe failed as the build user."
        jq -se 'length==1 and .[0].passed==true' <<< "$runtime" >/dev/null ||
            die "Nested KVM runtime probe did not report success."
        probed=true
    elif [[ -e $path ]] && jq -e '.kvm_probe_passed_in_run==true' "$path" >/dev/null; then
        runtime=$(jq -ce '.kvm_runtime | select(.passed==true)' "$path") ||
            die "Missing or invalid recorded KVM runtime evidence."
        probed=true
    fi
    report=$(jq -cn --argjson control "$control" --arg mode "$mode" --arg kernel "$kernel" \
        --argjson extra "$extra" --argjson runtime "$runtime" --argjson probed "$probed" '
        $control + {schema:1,kvm_probe_passed_in_run:$probed,kvm_runtime:$runtime,
         selinux_mode:$mode,kernel_release:$kernel} + $extra') || die "Cannot assemble EC2 host evidence."
    if [[ -e $path ]]; then
        jq -se --argjson current "$report" '
            def identity: {schema,verified,account_id,region,instance_id,image_id,boot_mode,
                           parent_verified,parent_run_id,parent_snapshot_id,selinux_mode,kernel_release};
            length==1 and (.[0]|identity)==($current|identity)
        ' "$path" >/dev/null || die "Recorded EC2 host identity changed. Choose a new run ID."
    fi
    state_write "$path" <<< "$report"
}
