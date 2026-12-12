#!/usr/bin/env bash

# Purpose: Publish the sealed VMDK and track the private AMI.
# Prerequisites: The main builder, AWS CLI v2 and a configured target account and bucket.
# Usage examples: Used by publish --apply and full build.
# Known limitations: Mutating operations hold the run lock.
# AI generation info: OpenAI Codex, 2026-12-07.

# Sourced by the builder. Mutating callers hold the run lock.

AWS_LIB_DIRECTORY=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/aws-multipart.sh
source "$AWS_LIB_DIRECTORY/aws-multipart.sh"

aws_api() {
    local connect_timeout=15 read_timeout=90
    if [[ ${AWS_CALL_TIMEOUT_PROFILE:-} == host-check ]]; then
        connect_timeout=5
        read_timeout=15
    fi
    # Older CLI versions already emit legacy text and ignore this variable.
    AWS_CLI_ERROR_FORMAT=legacy AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=${AWS_CALL_ATTEMPTS:-3} \
        AWS_IGNORE_CONFIGURED_ENDPOINT_URLS=true \
        command "${HOST_AWS_CLI:-aws}" --region "$AWS_RUN_REGION" --output json --no-cli-pager \
        --cli-connect-timeout "$connect_timeout" --cli-read-timeout "$read_timeout" "$@"
}

aws_is_error() {
    local output=$1 operation=$2 line code header suffix
    local retry_suffix='^ \(reached max retries: [0-9]+\):'
    shift 2

    # Match only the leading error header. Newer CLI releases retain a prefix even
    # in legacy mode. Constituent service messages and JSON are never searched.
    while IFS= read -r line; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:blank:]]*$ ]] || break
    done <<< "$output"
    line=${line#'aws: [ERROR]: '}
    for code; do
        header="An error occurred ($code) when calling the $operation operation"
        [[ $line == "$header"* ]] || continue
        suffix=${line#"$header"}
        if [[ $suffix == ':'* || $suffix =~ $retry_suffix ]]; then
            return 0
        fi
    done
    return 1
}

aws_sha256_base64() {
    local hex=$1 escaped='' offset
    [[ $hex =~ ^[0-9a-f]{64}$ ]] || return 1
    for ((offset = 0; offset < 64; offset += 2)); do
        escaped+="\\x${hex:offset:2}"
    done
    printf '%b' "$escaped" | base64 -w 0
}

aws_json_set() {
    local temp
    temp=$(mktemp "$RUN_DIR/.aws-state.XXXXXX") || die "Cannot stage AWS state."
    if ! jq -e "$@" "$AWS_STATE" > "$temp"; then
        rm -f -- "$temp"
        die "Cannot update AWS state."
    fi
    mv -f -- "$temp" "$AWS_STATE"
}

aws_output_write() {
    local output=$1 body=$2 temp
    temp=$(mktemp "$RUN_DIR/.aws-result.XXXXXX") || die "Cannot stage AWS response."
    if ! printf '%s\n' "$body" | jq -e . > "$temp"; then
        rm -f -- "$temp"
        die "Unexpected AWS response."
    fi
    mv -f -- "$temp" "$output"
}

aws_config_read() {
    need "${HOST_AWS_CLI:-aws}"
    need jq
    need sha256sum
    need base64
    jq -e '
        .aws | type == "object"
        and (.account_id | type == "string" and test("^[0-9]{12}$"))
        and (.region | type == "string" and test("^[a-z]{2}(-[a-z0-9]+)+-[0-9]+$"))
        and (.bucket | type == "string" and test("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$")
             and (contains("..") | not) and (test("^[0-9]+([.][0-9]+){3}$") | not)
             and (test("^(xn--|sthree-|amzn-s3-demo-)|(-s3alias|--ol-s3|[.]mrap|--x-s3|--table-s3)$") | not))
        and (.prefix | . == null or (type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._/-]{0,150}$")))
        and ((.role_name // "vmimport") | type == "string" and test("^[A-Za-z0-9+=,.@_-]{1,64}$"))
        and ((.kms_key_id // "") | type == "string" and test("^[A-Za-z0-9:/_-]{0,2048}$"))
        and ((.timeout_seconds // 1800) | type == "number" and floor == . and . >= 30 and . <= 14400)
        and (.multipart_threshold_bytes | . == null or
            (type == "number" and floor == . and . >= 1 and . <= 5000000000))
        and (.image | . == null or
            (type == "object" and (keys - ["imds_support", "tpm_support", "record_component_versions"] | length == 0)
             and (.imds_support | . == null or . == "v2.0")
             and (.tpm_support | . == null or . == "v2.0")
             and (.record_component_versions | . == null or type == "boolean")))
    ' "$CONFIG" > /dev/null || die "Invalid .aws in the run configuration."
    AWS_RUN_REGION=$(jq -r '.aws.region' "$CONFIG")
    AWS_RUN_ACCOUNT=$(jq -r '.aws.account_id' "$CONFIG")
    AWS_RUN_BUCKET=$(jq -r '.aws.bucket' "$CONFIG")
    AWS_RUN_PREFIX=$(jq -r '.aws.prefix // empty' "$CONFIG")
    [[ -n $AWS_RUN_PREFIX ]] || AWS_RUN_PREFIX=iso-to-ec2-ami
    AWS_RUN_PREFIX=${AWS_RUN_PREFIX%/}
    AWS_RUN_ROLE=$(jq -r '.aws.role_name // "vmimport"' "$CONFIG")
    AWS_RUN_KMS=$(jq -r '.aws.kms_key_id // ""' "$CONFIG")
    AWS_RUN_TIMEOUT=$(jq -r '.aws.timeout_seconds // 1800' "$CONFIG")
    AWS_MULTIPART_THRESHOLD=$(jq -r '.aws.multipart_threshold_bytes // 134217728' "$CONFIG")
    AWS_IMAGE_IMDS=$(jq -r '.aws.image.imds_support // ""' "$CONFIG")
    AWS_IMAGE_TPM=$(jq -r '.aws.image.tpm_support // ""' "$CONFIG")
    [[ -z $AWS_IMAGE_TPM || $AWS_DISK_BOOT == uefi ]] || die "NitroTPM requires a UEFI artifact."
    if [[ ${1:-} != --preflight ]]; then aws_image_tags_read; fi
    AWS_RUN_CONFIG_HASH=$(jq -cS '.aws' "$CONFIG" | sha256sum)
    AWS_RUN_CONFIG_HASH=${AWS_RUN_CONFIG_HASH%% *}
    local identity
    identity=$(aws_api sts get-caller-identity) || die "Unable to identify the AWS caller."
    jq -e --arg account "$AWS_RUN_ACCOUNT" '.Account == $account' <<< "$identity" > /dev/null ||
        die "AWS caller does not match the configured account."
}

aws_manifest_read() {
    need jq
    need sha256sum
    need base64
    [[ -f $MANIFEST ]] || die "The verified VMDK artifact manifest is missing. Run export first."
    jq -e '
        (.vmdk_path | type == "string" and startswith("/"))
        and (.sha256 | type == "string" and test("^[0-9a-f]{64}$"))
        and (.virtual_size_bytes | type == "number" and floor == . and . > 0)
        and (.profile_id | type == "string" and test("^[a-z0-9][a-z0-9-]*/[0-9][a-z0-9.-]*$"))
        and (.arch == "x86_64")
        and (.boot_mode | . == null or IN("uefi","legacy-bios"))
        and (.ena_ready | type == "boolean")
    ' "$MANIFEST" > /dev/null || die "Invalid or unsupported VMDK artifact manifest."
    jq -e --slurpfile profile "$PROFILE" '
        .profile_id == $profile[0].id and .arch == $profile[0].target.architecture
        and ($profile[0].target.boot_mode | . == null or IN("uefi","legacy-bios"))
        and ($profile[0].vm.firmware | . == null or IN("uefi","bios"))
        and ((.boot_mode // "uefi") == ($profile[0].target.boot_mode // "uefi"))
        and (if (.boot_mode // "uefi") == "legacy-bios" then
                $profile[0].vm.firmware == "bios"
                and ($profile[0].target.bios_reason | type == "string" and test("\\S"))
             else ($profile[0].vm.firmware // "uefi") == "uefi"
             end)
        and (($profile[0].target.ena_required != true) or .ena_ready)
    ' "$MANIFEST" > /dev/null || die "Artifact does not match the profile ID, architecture, firmware, boot mode, or ENA prerequisites."
    AWS_DISK_PATH=$(jq -r '.vmdk_path' "$MANIFEST")
    AWS_DISK_HASH=$(jq -r '.sha256' "$MANIFEST")
    AWS_DISK_ARCH=$(jq -r '.arch' "$MANIFEST")
    AWS_DISK_BOOT=$(jq -r '.boot_mode // "uefi"' "$MANIFEST")
    AWS_DISK_ENA=$(jq -r '.ena_ready' "$MANIFEST")
    AWS_DISK_VIRTUAL_BYTES=$(jq -r '.virtual_size_bytes' "$MANIFEST")
    [[ -f $AWS_DISK_PATH && ! -L $AWS_DISK_PATH ]] || die "Verified VMDK is missing or is a symlink."
    local actual size
    actual=$(sha256sum -- "$AWS_DISK_PATH")
    [[ ${actual%% *} == "$AWS_DISK_HASH" ]] || die "VMDK SHA-256 mismatch. AWS write blocked."
    size=$(stat --printf='%s' -- "$AWS_DISK_PATH")
    (( size > 0 && size <= 2199023255552 )) || die "VMDK exceeds the 2 TiB transfer limit."
    AWS_DISK_BYTES=$size
    AWS_DISK_BASE64=$(aws_sha256_base64 "$AWS_DISK_HASH") || die "Invalid artifact SHA-256."
    [[ $RUN_ID =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]] || die "Unsafe run ID for AWS names."
    AWS_IMAGE_PROFILE=$(jq -r '.profile_id' "$MANIFEST")
    local guest_version
    guest_version=$(jq -er --arg version "${AWS_IMAGE_PROFILE#*/}" '.guest.identity_version // $version |
        select(type == "string" and test("^[0-9][a-z0-9.-]*$"))
    ' "$PROFILE") || die "Unsafe guest version for the AWS image name."
    AWS_IMAGE_NAME="iso-to-ec2-ami-${AWS_IMAGE_PROFILE%/*}-$guest_version-$RUN_ID"
    (( ${#AWS_IMAGE_NAME} <= 128 )) || die "Guest profile and run ID exceed the EC2 AMI name limit."
    AWS_IMAGE_DESCRIPTION="ISO-to-EC2 AMI Builder: ${AWS_IMAGE_PROFILE%/*} $guest_version, run $RUN_ID"
}

aws_state_open() {
    AWS_OBJECT_KEY="$AWS_RUN_PREFIX/$RUN_ID/$AWS_DISK_HASH/image.vmdk"
    if [[ -e $AWS_STATE ]]; then
        jq -e --arg id "$RUN_ID" --arg cfg "$AWS_RUN_CONFIG_HASH" --arg sha "$AWS_DISK_HASH" \
            --arg key "$AWS_OBJECT_KEY" --arg account "$AWS_RUN_ACCOUNT" \
            --arg region "$AWS_RUN_REGION" --arg bucket "$AWS_RUN_BUCKET" '
            .schema_version == 1 and .run_id == $id and .config_sha256 == $cfg
            and .disk_sha256 == $sha and .object_key == $key
            and .account_id == $account and .region == $region and .bucket == $bucket
        ' "$AWS_STATE" > /dev/null || die "AWS state belongs to another run, configuration, or artifact."
        jq -e --arg name "$AWS_IMAGE_NAME" --argjson tags "$AWS_IMAGE_TAGS" '
            .ami_name == $name and .image_tags == $tags
        ' "$AWS_STATE" >/dev/null || die "Saved AMI name or tags do not match this run."
        return
    fi
    local initial
    initial=$(jq -nc --arg run "$RUN_ID" --arg cfg "$AWS_RUN_CONFIG_HASH" --arg sha "$AWS_DISK_HASH" \
        --arg account "$AWS_RUN_ACCOUNT" --arg region "$AWS_RUN_REGION" --arg bucket "$AWS_RUN_BUCKET" \
        --arg key "$AWS_OBJECT_KEY" --arg name "$AWS_IMAGE_NAME" --argjson tags "$AWS_IMAGE_TAGS" '
        {schema_version:1,run_id:$run,config_sha256:$cfg,disk_sha256:$sha,
         account_id:$account,region:$region,bucket:$bucket,object_key:$key,ami_name:$name,image_tags:$tags,
         upload_verified:false,import_task_id:null,snapshot_id:null,ami_id:null,
         ami_available:false,smoke_instance_id:null,smoke_status:null}
    ') || die "Cannot create run state."
    aws_output_write "$AWS_STATE" "$initial"
}

aws_verify_bucket() {
    local location block policy policy_present=true result
    local -a bucket=(--bucket "$AWS_RUN_BUCKET" --expected-bucket-owner "$AWS_RUN_ACCOUNT")
    location=$(aws_api s3api get-bucket-location "${bucket[@]}") ||
        die "Cannot verify AWS bucket ownership and region."
    jq -e --arg region "$AWS_RUN_REGION" '
        (if .LocationConstraint == null then "us-east-1"
         elif .LocationConstraint == "EU" then "eu-west-1" else .LocationConstraint end) == $region
    ' <<< "$location" > /dev/null || die "S3 bucket is outside the configured AWS region."

    block=$(aws_api s3api get-public-access-block "${bucket[@]}") ||
        die "Cannot verify the S3 bucket-level Block Public Access settings."
    jq -e '.PublicAccessBlockConfiguration |
        .BlockPublicAcls == true and .IgnorePublicAcls == true
        and .BlockPublicPolicy == true and .RestrictPublicBuckets == true
    ' <<< "$block" >/dev/null || die "All four S3 bucket-level Block Public Access settings must be enabled."

    if policy=$(aws_api s3api get-bucket-policy-status "${bucket[@]}" 2>&1); then
        jq -e '.PolicyStatus.IsPublic == false' <<< "$policy" > /dev/null ||
            die "S3 bucket policy is public or its status is unavailable."
    elif aws_is_error "$policy" GetBucketPolicyStatus NoSuchBucketPolicy; then
        policy_present=false
    else
        die "Cannot verify the S3 bucket policy status: $policy"
    fi
    result=$(jq -nc --arg bucket "$AWS_RUN_BUCKET" --arg owner "$AWS_RUN_ACCOUNT" \
        --arg region "$AWS_RUN_REGION" --argjson block "$block" --argjson policy_present "$policy_present" '
        {bucket:$bucket,expected_owner:$owner,region:$region,bucket_public_access_block:$block.PublicAccessBlockConfiguration,
         bucket_policy_present:$policy_present,bucket_policy_public:false}
    ') || die "Cannot assemble S3 bucket access evidence."
    aws_output_write "$RUN_DIR/aws-s3-access.json" "$result"
}

aws_upload() (
    local head upload_error='' checksum checksum_type
    local -a s3_location=(--bucket "$AWS_RUN_BUCKET" --key "$AWS_OBJECT_KEY"
        --expected-bucket-owner "$AWS_RUN_ACCOUNT")
    AWS_MPU_WORK=''
    trap 'if [[ -n $AWS_MPU_WORK ]]; then rm -rf -- "$AWS_MPU_WORK"; fi' EXIT
    if ! head=$(aws_api s3api head-object "${s3_location[@]}" --checksum-mode ENABLED 2>&1); then
        aws_is_error "$head" HeadObject 404 NotFound NoSuchKey ||
            die "S3 object lookup failed: $head"
        if jq -e '.upload_verified or .import_task_id != null' "$AWS_STATE" >/dev/null; then
            die "The previously verified S3 object is missing. Restore it manually before retry."
        fi
        if (( AWS_DISK_BYTES > AWS_MULTIPART_THRESHOLD )); then
            aws_multipart_prepare
            aws_multipart_upload "${s3_location[@]}"
        elif ! upload_error=$(aws_api s3api put-object "${s3_location[@]}" --if-none-match '*' \
            --body "$AWS_DISK_PATH" --checksum-algorithm SHA256 --checksum-sha256 "$AWS_DISK_BASE64" \
            --metadata "sha256=$AWS_DISK_HASH" 2>&1); then
            aws_is_error "$upload_error" PutObject PreconditionFailed 412 ||
                die "S3 conditional upload failed: $upload_error"
        fi
        head=$(aws_api s3api head-object "${s3_location[@]}" --checksum-mode ENABLED) ||
            die "Cannot verify uploaded S3 object."
    fi
    checksum_type=$(jq -er '.ChecksumType //
        (if (.ChecksumSHA256 // "" | test("-[1-9][0-9]*$")) then "COMPOSITE" else "FULL_OBJECT" end)' \
        <<< "$head") || die "Invalid S3 checksum type."
    case $checksum_type in
        FULL_OBJECT) checksum=$AWS_DISK_BASE64 ;;
        COMPOSITE)
            aws_multipart_prepare
            checksum=$(jq -er '.head_checksum_sha256' "$AWS_MPU_PLAN") || die "Cannot read multipart checksum."
            ;;
        *) die "Unsupported S3 checksum type: $checksum_type" ;;
    esac
    jq -e --arg checksum "$checksum" --arg sha "$AWS_DISK_HASH" --argjson bytes "$AWS_DISK_BYTES" '
        .ChecksumSHA256 == $checksum and .ContentLength == $bytes and .Metadata.sha256 == $sha
    ' <<< "$head" >/dev/null || die "S3 content checksum, size, or metadata mismatch. Import blocked."
    if jq -e '.multipart.state == "in_progress"' "$AWS_STATE" >/dev/null; then
        # A completed upload has no live UploadId. A conditional-write competitor may
        # also have finished the exact object, in which case this releases our parts.
        aws_multipart_discard "${s3_location[@]}"
    fi
    aws_output_write "$RUN_DIR/aws-s3-head.json" "$head"
    aws_json_set '.upload_verified = true | if .multipart.state == "in_progress" then .multipart.state = "reconciled" else . end'
)

aws_abort_upload() {
    [[ -f $AWS_STATE ]] || die "No saved AWS transfer."
    aws_manifest_read
    aws_config_read --with-image-tags
    aws_state_open
    local upload_state
    upload_state=$(jq -er 'select(.upload_verified == false and .import_task_id == null) | .multipart.state' "$AWS_STATE") ||
        die "No unverified multipart upload is owned by this run."
    [[ $upload_state == in_progress || $upload_state == opening ]] || die "No in-progress multipart upload is owned by this run."
    aws_verify_bucket
    if [[ $upload_state == opening ]]; then
        aws_multipart_reconcile_opening
    else
        aws_multipart_discard --bucket "$AWS_RUN_BUCKET" --key "$AWS_OBJECT_KEY" --expected-bucket-owner "$AWS_RUN_ACCOUNT"
    fi
    aws_json_set '.multipart.state = "aborted"'
    log "Multipart upload released for run $RUN_ID."
}

aws_start_import() {
    AWS_IMPORT_TASK=$(jq -r '.import_task_id // ""' "$AWS_STATE")
    [[ -z $AWS_IMPORT_TASK || $AWS_IMPORT_TASK =~ ^import-snap-[a-f0-9]+$ ]] ||
        die "Invalid saved import task ID."
    [[ -z $AWS_IMPORT_TASK ]] || return 0
    local disk token submitted tags
    disk=$(jq -nc --arg bucket "$AWS_RUN_BUCKET" --arg key "$AWS_OBJECT_KEY" '
        {Format:"VMDK",UserBucket:{S3Bucket:$bucket,S3Key:$key}}
    ')
    token=$(printf '%s\n' "$RUN_ID" "$AWS_RUN_CONFIG_HASH" "$AWS_DISK_HASH" import-snapshot | sha256sum)
    token=${token%% *}
    tags="ResourceType=import-snapshot-task,Tags=[{Key=BuildRunId,Value=$RUN_ID}]"
    local -a encryption=()
    [[ -z $AWS_RUN_KMS ]] || encryption=(--encrypted --kms-key-id "$AWS_RUN_KMS")
    submitted=$(aws_api ec2 import-snapshot --description "ISO to AMI run $RUN_ID" \
        --role-name "$AWS_RUN_ROLE" --client-token "$token" --disk-container "$disk" \
        --tag-specifications "$tags" "${encryption[@]}") ||
        die "ImportSnapshot submission failed. Retry with the same run ID."
    AWS_IMPORT_TASK=$(jq -er '.ImportTaskId | select(test("^import-snap-[a-f0-9]+$"))' <<< "$submitted") ||
        die "ImportSnapshot did not return a valid import task ID."
    # aws_json_set passes this jq filter and its arguments verbatim.
    # shellcheck disable=SC2016
    aws_json_set --arg task "$AWS_IMPORT_TASK" '.import_task_id = $task'
}

aws_wait_snapshot() {
    local started=$SECONDS result status saved_snapshot import_confirmed=false
    [[ $AWS_IMPORT_TASK =~ ^import-snap-[a-f0-9]+$ ]] || die "Invalid saved import task ID."
    saved_snapshot=$(jq -r '.snapshot_id // ""' "$AWS_STATE")
    AWS_SNAPSHOT_ID=$saved_snapshot
    while [[ -z $AWS_SNAPSHOT_ID ]]; do
        result=$(aws_api ec2 describe-import-snapshot-tasks --import-task-ids "$AWS_IMPORT_TASK") ||
            die "Unable to poll the snapshot import. Re-run publish to resume."
        aws_output_write "$RUN_DIR/aws-import-task.json" "$result"
        status=$(jq -er --arg id "$AWS_IMPORT_TASK" '.ImportSnapshotTasks[] |
            select(.ImportTaskId == $id) | .SnapshotTaskDetail.Status' <<< "$result") ||
            die "Snapshot import task is missing from its readback."
        case $status in
            completed)
                AWS_SNAPSHOT_ID=$(jq -er --arg id "$AWS_IMPORT_TASK" '.ImportSnapshotTasks[] |
                    select(.ImportTaskId == $id) | .SnapshotTaskDetail.SnapshotId |
                    select(test("^snap-[a-f0-9]+$"))' <<< "$result") ||
                    die "Completed import has no valid snapshot ID."
                import_confirmed=true
                # aws_json_set passes this jq filter and its arguments verbatim.
                # shellcheck disable=SC2016
                aws_json_set --arg snapshot "$AWS_SNAPSHOT_ID" '.snapshot_id = $snapshot'
                ;;
            active|pending|validating|validated|updating|converting)
                (( SECONDS - started < AWS_RUN_TIMEOUT )) ||
                    die "Snapshot import still running. Re-run publish to resume."
                sleep 10
                ;;
            *) die "Snapshot import status is $status. See aws-import-task.json." ;;
        esac
    done
    [[ $AWS_SNAPSHOT_ID =~ ^snap-[a-f0-9]+$ ]] || die "Invalid saved snapshot ID."
    while true; do
        result=$(aws_api ec2 describe-snapshots --owner-ids "$AWS_RUN_ACCOUNT" --snapshot-ids "$AWS_SNAPSHOT_ID") ||
            die "Unable to read the imported snapshot. Re-run publish to resume."
        aws_output_write "$RUN_DIR/aws-snapshot.json" "$result"
        status=$(jq -er --arg id "$AWS_SNAPSHOT_ID" --arg owner "$AWS_RUN_ACCOUNT" '
            .Snapshots | select(length == 1) | .[0] |
            select(.SnapshotId == $id and .OwnerId == $owner) | .State
        ' <<< "$result") ||
            die "Snapshot owner or ID mismatch."
        case $status in
            completed)
                jq -e --argjson min "$AWS_DISK_VIRTUAL_BYTES" '
                    .Snapshots[0].VolumeSize * 1073741824 >= $min
                ' <<< "$result" >/dev/null || die "Snapshot is smaller than the virtual disk."
                if [[ -n $AWS_RUN_KMS ]]; then
                    jq -e '.Snapshots[0].Encrypted == true' <<< "$result" > /dev/null ||
                        die "KMS encryption was requested but the snapshot is not encrypted."
                fi
                aws_snapshot_tag "$result" "$import_confirmed"
                return 0
                ;;
            pending)
                (( SECONDS - started < AWS_RUN_TIMEOUT )) ||
                    die "Snapshot is still pending. Re-run publish to resume."
                sleep 10
                ;;
            *) die "Imported snapshot is in state $status. See aws-snapshot.json." ;;
        esac
    done
}

aws_snapshot_tag() {
    local snapshot=$1 import_confirmed=$2 tags task result delay
    tags=$(jq -cn --arg name "$AWS_IMAGE_NAME-root" --arg run "$RUN_ID" --arg profile "$AWS_IMAGE_PROFILE" '
        [{Key:"Name",Value:$name},{Key:"BuildRunId",Value:$run},{Key:"GuestProfile",Value:$profile}]
    ') || die "Cannot assemble imported snapshot tags."
    if aws_snapshot_tags_match "$snapshot" "$tags"; then
        return 0
    fi
    jq -e --argjson tags "$tags" '
        .Snapshots[0].Tags // [] | . as $actual |
        all($tags[]; . as $tag | all($actual[]; .Key != $tag.Key or .Value == $tag.Value))
    ' <<< "$snapshot" >/dev/null || die "Imported snapshot has conflicting run tags."
    if [[ $import_confirmed == false ]]; then
        task=$(aws_api ec2 describe-import-snapshot-tasks --import-task-ids "$AWS_IMPORT_TASK") ||
            die "Cannot verify the snapshot's completed import task before tagging."
        jq -e --arg task "$AWS_IMPORT_TASK" --arg snapshot "$AWS_SNAPSHOT_ID" '
            .ImportSnapshotTasks | length == 1 and .[0].ImportTaskId == $task
            and .[0].SnapshotTaskDetail.Status == "completed"
            and .[0].SnapshotTaskDetail.SnapshotId == $snapshot
        ' <<< "$task" >/dev/null || die "Saved snapshot is not the result of this run's import task."
    fi
    aws_api ec2 create-tags --resources "$AWS_SNAPSHOT_ID" --tags "$tags" >/dev/null ||
        die "Cannot tag the verified imported snapshot. Re-run publish to resume."
    for delay in 0 1 2 4; do
        sleep "$delay"
        result=$(aws_api ec2 describe-snapshots --owner-ids "$AWS_RUN_ACCOUNT" --snapshot-ids "$AWS_SNAPSHOT_ID") ||
            die "Cannot verify imported snapshot tags. Re-run publish to resume."
        if aws_snapshot_tags_match "$result" "$tags"; then
            aws_output_write "$RUN_DIR/aws-snapshot.json" "$result"
            return 0
        fi
    done
    die "Imported snapshot tags are not visible yet. Re-run publish to resume."
}

aws_snapshot_tags_match() {
    jq -e --argjson tags "$2" --arg id "$AWS_SNAPSHOT_ID" --arg owner "$AWS_RUN_ACCOUNT" '
        .Snapshots | length == 1 and .[0] as $snapshot |
        $snapshot.SnapshotId == $id and $snapshot.OwnerId == $owner and $snapshot.State == "completed"
        and all($tags[]; . as $tag |
                any($snapshot.Tags[]?; .Key == $tag.Key and .Value == $tag.Value))
    ' <<< "$1" >/dev/null
}

aws_image_tags_read() {
    AWS_IMAGE_TAGS=$(jq -nc --arg run "$RUN_ID" --arg name "$AWS_IMAGE_NAME" --arg profile "$AWS_IMAGE_PROFILE" '
        [{Key:"BuildRunId",Value:$run},{Key:"Name",Value:$name},{Key:"GuestProfile",Value:$profile}]
    ') || die "Cannot generate AMI tags."
    if [[ $(jq -r '.aws.image.record_component_versions // false' "$CONFIG") != true ]]; then
        return
    fi
    local evidence=${GUEST_EVIDENCE:-$RUN_DIR/guest-evidence.json}
    local extra
    extra=$(jq -ce '
        def observed: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9.()+_~-]{0,254}$");
        if (.kernel_release | observed) then [{Key:"KernelRelease",Value:.kernel_release}]
        else error("missing observed kernel release") end
        + (if (.ena_abi.module_version | observed) then [{Key:"EnaModuleVersion",Value:.ena_abi.module_version}] else [] end)
        + (if .ssm_service.active == true and (.ssm_service.installed_version | observed)
           then [{Key:"SsmAgentVersion",Value:.ssm_service.installed_version}] else [] end)
    ' "$evidence") || die "Cannot read component version evidence for AMI tags."
    AWS_IMAGE_TAGS=$(jq -cn --argjson base "$AWS_IMAGE_TAGS" --argjson extra "$extra" '$base + $extra') ||
        die "Cannot assemble AMI version tags."
}

aws_validate_image() {
    local result=$1
    jq -e --arg account "$AWS_RUN_ACCOUNT" --arg id "$AWS_AMI_ID" --argjson tags "$AWS_IMAGE_TAGS" \
        --arg name "$AWS_IMAGE_NAME" --arg snapshot "$AWS_SNAPSHOT_ID" --arg arch "$AWS_DISK_ARCH" \
        --arg boot "$AWS_DISK_BOOT" --argjson ena "$AWS_DISK_ENA" \
        --arg imds "$AWS_IMAGE_IMDS" --arg tpm "$AWS_IMAGE_TPM" '
        .Images | length == 1 and .[0] as $i |
        $i.ImageId == $id and $i.Name == $name and $i.OwnerId == $account
        and $i.Public == false and $i.Architecture == $arch and $i.VirtualizationType == "hvm"
        and $i.BootMode == $boot and ($i.EnaSupport // false) == $ena
        and $i.RootDeviceName == "/dev/sda1"
        and ($imds == "" or $i.ImdsSupport == $imds)
        and ($tpm == "" or $i.TpmSupport == $tpm)
        and all($tags[]; . as $tag | any($i.Tags[]?; .Key == $tag.Key and .Value == $tag.Value))
        and any($i.BlockDeviceMappings[]?; .DeviceName == $i.RootDeviceName and .Ebs.SnapshotId == $snapshot)
    ' <<< "$result" >/dev/null || die "AMI ownership, privacy, tag, boot attributes, or root snapshot failed verification."
}

aws_register_image() {
    AWS_AMI_ID=$(jq -r '.ami_id // ""' "$AWS_STATE")
    [[ -z $AWS_AMI_ID || $AWS_AMI_ID =~ ^ami-[a-f0-9]+$ ]] || die "Invalid saved AMI ID."
    [[ -z $AWS_AMI_ID ]] || return 0
    local existing count mapping submitted preflight tag_spec
    existing=$(aws_api ec2 describe-images --owners self --filters "Name=name,Values=$AWS_IMAGE_NAME") ||
        die "Cannot reconcile prior AMI registrations."
    count=$(jq -er '.Images | length' <<< "$existing") || die "Unexpected DescribeImages response."
    if (( count > 0 )); then
        [[ $count == 1 ]] || die "Multiple AMIs with the run name. Reconcile manually."
        AWS_AMI_ID=$(jq -er '.Images[0].ImageId | select(test("^ami-[a-f0-9]+$"))' <<< "$existing") ||
            die "Unexpected existing AMI ID."
        aws_validate_image "$existing"
    else
        mapping=$(jq -nc --arg snapshot "$AWS_SNAPSHOT_ID" '
            [{DeviceName:"/dev/sda1",Ebs:{SnapshotId:$snapshot,VolumeType:"gp3",DeleteOnTermination:true}}]
        ')
        tag_spec=$(jq -cn --argjson tags "$AWS_IMAGE_TAGS" '[{ResourceType:"image",Tags:$tags}]') ||
            die "Cannot assemble AMI tag specification."
        local -a request=(--name "$AWS_IMAGE_NAME" --description "$AWS_IMAGE_DESCRIPTION"
            --architecture "$AWS_DISK_ARCH" --virtualization-type hvm --boot-mode "$AWS_DISK_BOOT"
            --root-device-name /dev/sda1 --block-device-mappings "$mapping" --tag-specifications "$tag_spec")
        [[ $AWS_DISK_ENA == false ]] || request+=(--ena-support)
        [[ -z $AWS_IMAGE_IMDS ]] || request+=(--imds-support "$AWS_IMAGE_IMDS")
        [[ -z $AWS_IMAGE_TPM ]] || request+=(--tpm-support "$AWS_IMAGE_TPM")
        if preflight=$(aws_api ec2 register-image "${request[@]}" --dry-run 2>&1); then
            die "RegisterImage dry run unexpectedly returned success. Inspect the target account before retrying."
        fi
        aws_is_error "$preflight" RegisterImage DryRunOperation || die "RegisterImage dry run failed: $preflight"
        aws_output_write "$RUN_DIR/aws-register-preflight.json" '{"operation":"RegisterImage","result":"DryRunOperation"}'
        submitted=$(aws_api ec2 register-image "${request[@]}") ||
            die "RegisterImage failed. Re-run publish to look up the existing run name before any retry."
        AWS_AMI_ID=$(jq -er '.ImageId | select(test("^ami-[a-f0-9]+$"))' <<< "$submitted") ||
            die "RegisterImage did not return a valid AMI ID."
    fi
    # aws_json_set passes this jq filter and its arguments verbatim.
    # shellcheck disable=SC2016
    aws_json_set --arg id "$AWS_AMI_ID" '.ami_id = $id'
}

# Check the snapshot before registration, and both identities on publication and smoke.
aws_check_parent_resources() {
    [[ ${EC2_PRESET:-false} == true ]] || return 0
    jq -se --arg snap "$AWS_SNAPSHOT_ID" --arg ami "${1:-}" '
        length==1 and (.[0] | .verified==true and
            (.parent_verified==false or (.parent_verified==true and
                (.parent_snapshot_id|type=="string") and .parent_snapshot_id!=$snap
                and (.image_id|type=="string") and .image_id!=$ami)))' \
        "$RUN_DIR/ec2-host.json" >/dev/null || die "Child image or snapshot conflicts with the verified parent."
}

aws_wait_image() {
    local started=$SECONDS result status
    aws_check_parent_resources "$AWS_AMI_ID"
    while true; do
        if ! result=$(aws_api ec2 describe-images --owners self --image-ids "$AWS_AMI_ID" 2>&1); then
            aws_is_error "$result" DescribeImages InvalidAMIID.NotFound ||
                die "Cannot read registered AMI: $result"
            status=pending
        elif [[ $(jq -er '.Images | length' <<< "$result") == 0 ]]; then
            status=pending
        else
            aws_output_write "$RUN_DIR/aws-image.json" "$result"
            aws_validate_image "$result"
            status=$(jq -er '.Images[0].State' <<< "$result") || die "AMI state is unavailable."
        fi
        case $status in
            available)
                if [[ ${EC2_PRESET:-false} == true ]]; then
                    local permission
                    permission=$(aws_api ec2 describe-image-attribute --image-id "$AWS_AMI_ID" --attribute launchPermission) ||
                        die "Cannot verify AMI launch permissions. Check ec2:DescribeImageAttribute."
                    jq -se --arg id "$AWS_AMI_ID" 'length==1 and .[0].ImageId==$id and .[0].LaunchPermissions==[]' \
                        <<< "$permission" >/dev/null || die "The preset requires an unshared AMI. Inspect launch permissions."
                    aws_output_write "$RUN_DIR/aws-image-permissions.json" "$permission"
                fi
                aws_json_set '.ami_available = true'
                return 0 ;;
            pending)
                (( SECONDS - started < AWS_RUN_TIMEOUT )) ||
                    die "AMI is still pending. Re-run publish to resume."
                sleep 10
                ;;
            *) die "AMI is in state $status. See aws-image.json." ;;
        esac
    done
}

aws_publish() {
    aws_manifest_read
    aws_config_read --with-image-tags
    aws_state_open
    if ! jq -e '.snapshot_id != null' "$AWS_STATE" > /dev/null; then
        aws_verify_bucket
        aws_upload
        aws_start_import
    else
        AWS_IMPORT_TASK=$(jq -r '.import_task_id // ""' "$AWS_STATE")
    fi
    aws_wait_snapshot
    aws_check_parent_resources
    aws_register_image
    aws_wait_image
    log "Private AMI is available: $AWS_AMI_ID ($AWS_DISK_BOOT)"
}

aws_resource_inventory() {
    local aws_state aws_head
    aws_state=$(read_state "$AWS_STATE") || return
    aws_head=$(read_state "$RUN_DIR/aws-s3-head.json") || return
    jq -cn --argjson state "$aws_state" --argjson head "$aws_head" '
        if $state == null then null else $state | {
            basis:"local-journal",run_id,account_id,region,
            object:{bucket,key:.object_key,verified:.upload_verified,version_id:$head.VersionId},
            multipart:(.multipart | {state,id}),
            import_task_id,snapshot_id,ami_id,ami_name,ami_available,
            smoke_instance_ids:([.smoke_instance_id, (.smoke_runs // {} | .[] | .instance_id)]
                | map(select(. != null)) | unique)
        } end
    '
}

# shellcheck source=lib/aws-smoke.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/aws-smoke.sh"
