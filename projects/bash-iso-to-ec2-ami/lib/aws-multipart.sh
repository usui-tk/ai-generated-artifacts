#!/usr/bin/env bash

# Purpose: Upload and reconcile the run-owned multipart S3 object.
# Prerequisites: The AWS library, verified bucket ownership, and the run lock.
# Usage examples: Sourced by lib/aws.sh during publish or abort-upload.
# Known limitations: Only operations for the journaled upload are resumed.
# AI generation info: OpenAI Codex, 2026-12-07.

# shellcheck shell=bash
# Called with the run lock held, following account and bucket verification.

aws_multipart_prepare() {
    [[ -z $AWS_MPU_WORK ]] || return 0
    need python3
    need dd
    AWS_MPU_WORK=$(mktemp -d -- "$RUN_DIR/.aws-mpu.XXXXXX") || die "Cannot stage multipart upload."
    AWS_MPU_PLAN="$AWS_MPU_WORK/plan.json"
    python3 "$AWS_LIB_DIRECTORY/s3_part_checksums.py" "$AWS_DISK_PATH" "$AWS_DISK_HASH" "$AWS_DISK_BYTES" \
        > "$AWS_MPU_PLAN" || die "Cannot authenticate VMDK multipart boundaries."
    AWS_MPU_COMPOSITE=$(jq -er '.composite_sha256' "$AWS_MPU_PLAN") || die "Cannot read multipart checksum."
    AWS_MPU_PART_SIZE=$(jq -er '.part_bytes' "$AWS_MPU_PLAN") || die "Cannot read multipart part size."
}

aws_multipart_owned_id() {
    jq -er '.multipart | select(.state == "in_progress") | .id |
        select(type == "string" and length >= 1 and length <= 2048 and test("^[!-~]+$"))' "$AWS_STATE"
}

aws_multipart_discard() {
    local upload result
    upload=$(aws_multipart_owned_id) || die "Cannot read the multipart upload ID for this run."
    if ! result=$(aws_api s3api abort-multipart-upload "$@" --upload-id="$upload" 2>&1); then
        aws_is_error "$result" AbortMultipartUpload NoSuchUpload || die "Cannot release multipart upload: $result"
    fi
}

aws_multipart_reconcile_opening() {
    local listing candidates
    # An upload discovered by key alone is not owned by the local journal. Never
    # abort such IDs automatically. Clear the opening intent only if none remain.
    listing=$(aws_api s3api list-multipart-uploads --bucket "$AWS_RUN_BUCKET" \
        --expected-bucket-owner "$AWS_RUN_ACCOUNT" --prefix "$AWS_OBJECT_KEY" --no-paginate --max-uploads 1000) ||
        die "Cannot reconcile unresolved multipart initiation."
    candidates=$(jq -ce --arg key "$AWS_OBJECT_KEY" '
        select(.IsTruncated == false and ((.Uploads // []) | type == "array")) |
        {candidates:[.Uploads[]? | select(.Key == $key) | {Key,UploadId,Initiated}]}
    ' <<< "$listing") || die "Multipart upload inventory is incomplete. The opening journal was preserved."
    aws_output_write "$RUN_DIR/aws-multipart-opening.json" "$candidates"
    jq -e '.candidates | length == 0' <<< "$candidates" >/dev/null ||
        die "Unjournaled multipart IDs exist for the exact key. See aws-multipart-opening.json before restarting."
}

aws_multipart_start() {
    local upload response state
    state=$(jq -er '.multipart.state // "new"' "$AWS_STATE") || die "Cannot read the multipart journal."
    case $state in
        in_progress)
            AWS_MPU_UPLOAD_ID=$(aws_multipart_owned_id) || die "Saved multipart upload ID is invalid."
            jq -e --arg sha "$AWS_MPU_COMPOSITE" --argjson chunk "$AWS_MPU_PART_SIZE" '
                .multipart | .composite_sha256 == $sha and .part_bytes == $chunk and (.parts | type == "object")
            ' "$AWS_STATE" >/dev/null || die "Saved multipart boundaries do not match the sealed disk."
            ;;
        new|aborted|expired)
            # S3 offers no idempotency token for initiation. Issue the request
            # once and leave an intent record across an ambiguous response.
            aws_json_set '.multipart = {state:"opening"}'
            if ! response=$(AWS_CALL_ATTEMPTS=1 aws_api s3api create-multipart-upload "$@" --checksum-algorithm SHA256 \
                --checksum-type COMPOSITE --metadata "sha256=$AWS_DISK_HASH" 2>&1); then
                if aws_is_error "$response" CreateMultipartUpload AccessDenied InvalidRequest InvalidArgument \
                    NoSuchBucket AuthorizationHeaderMalformed; then
                    aws_json_set '.multipart.state = "aborted"'
                    die "S3 rejected multipart initiation: $response"
                fi
                die "Multipart initiation is uncertain for $AWS_OBJECT_KEY. Reconcile the opening journal before retrying: $response"
            fi
            upload=$(jq -er --arg bucket "$AWS_RUN_BUCKET" --arg key "$AWS_OBJECT_KEY" '
                select(.Bucket == $bucket and .Key == $key) | .UploadId |
                select(type == "string" and length >= 1 and length <= 2048 and test("^[!-~]+$"))
            ' <<< "$response") || die "Multipart upload response has no valid ID or destination."
            # aws_json_set passes this jq filter and its arguments verbatim.
            # shellcheck disable=SC2016
            aws_json_set --arg id "$upload" --arg sha "$AWS_MPU_COMPOSITE" --argjson chunk "$AWS_MPU_PART_SIZE" \
                '.multipart = {id:$id,state:"in_progress",composite_sha256:$sha,part_bytes:$chunk,parts:{}}'
            AWS_MPU_UPLOAD_ID=$upload
            ;;
        opening) die "Multipart initiation is unresolved for $AWS_OBJECT_KEY. Reconcile it before retrying." ;;
        *) die "The saved multipart upload is in unexpected state: $state" ;;
    esac
}

aws_multipart_send_part() {
    local number=$1 offset=$2 size=$3 expected=$4
    shift 4
    local part="$AWS_MPU_WORK/part" saved checksum response record
    saved=$(jq -c --arg part "$number" '.multipart.parts[$part]' "$AWS_STATE") || die "Cannot read the saved part record."
    if [[ $saved != null ]]; then
        jq -e --arg sha "$expected" --argjson n "$number" '
            .PartNumber == $n and .ChecksumSHA256 == $sha and (.ETag | type == "string" and length > 0)
        ' <<< "$saved" > /dev/null || die "Saved multipart evidence for part $number differs from the sealed disk."
        return 0
    fi

    dd if="$AWS_DISK_PATH" of="$part" bs=4M iflag=skip_bytes,count_bytes \
        skip="$offset" count="$size" status=none || die "Cannot extract multipart bytes for part $number."
    [[ $(stat --printf='%s' -- "$part") == "$size" ]] || die "Extracted multipart part has an unexpected size."
    checksum=$(sha256sum < "$part") || die "Cannot hash multipart part $number."
    checksum=$(aws_sha256_base64 "${checksum%% *}") || die "Cannot encode multipart checksum for part $number."
    [[ $checksum == "$expected" ]] || die "VMDK bytes differ from the sealed plan for part $number."
    if ! response=$(aws_api s3api upload-part "$@" --upload-id="$AWS_MPU_UPLOAD_ID" \
        --part-number "$number" --body "$part" --checksum-algorithm SHA256 --checksum-sha256 "$expected" 2>&1); then
        if aws_is_error "$response" UploadPart NoSuchUpload; then
            aws_json_set '.multipart.state = "expired"'
        fi
        die "Multipart part $number failed. Re-run publish to reconcile and resume: $response"
    fi
    record=$(jq -ce --arg sha "$expected" --argjson n "$number" '
        select(.ChecksumSHA256 == $sha and (.ETag | type == "string" and length > 0)) |
        {PartNumber:$n,ETag,ChecksumSHA256}
    ' <<< "$response") || die "S3 returned an invalid multipart part checksum or ETag for part $number."
    # aws_json_set passes this jq filter and its arguments verbatim.
    # shellcheck disable=SC2016
    aws_json_set --arg part "$number" --argjson response "$record" '.multipart.parts[$part] = $response'
}

aws_multipart_upload() {
    local number offset size expected response
    local parts="$AWS_MPU_WORK/parts.tsv" complete="$AWS_MPU_WORK/complete.json"
    aws_multipart_start "$@"
    jq -er '.parts[] | [.number,.offset,.size,.checksum_sha256] | @tsv' "$AWS_MPU_PLAN" > "$parts" ||
        die "Cannot enumerate sealed multipart boundaries."
    while IFS=$'\t' read -r number offset size expected; do
        aws_multipart_send_part "$number" "$offset" "$size" "$expected" "$@"
    done < "$parts"
    jq -ce --slurpfile plan "$AWS_MPU_PLAN" '
        {Parts: [ $plan[0].parts[] as $p | .multipart.parts[$p.number | tostring] as $r |
            if $r.PartNumber == $p.number and $r.ChecksumSHA256 == $p.checksum_sha256
               and ($r.ETag | type == "string" and length > 0) then $r
            else error("multipart part evidence is incomplete") end ]}
    ' "$AWS_STATE" > "$complete" || die "Cannot compose the multipart completion request."
    if ! response=$(aws_api s3api complete-multipart-upload "$@" --upload-id="$AWS_MPU_UPLOAD_ID" \
        --multipart-upload "file://$complete" --if-none-match '*' --checksum-type COMPOSITE \
        --checksum-sha256 "$AWS_MPU_COMPOSITE" --mpu-object-size "$AWS_DISK_BYTES" 2>&1); then
        if aws_is_error "$response" CompleteMultipartUpload ConditionalRequestConflict 409; then
            aws_multipart_discard "$@"
            aws_json_set '.multipart.state = "aborted"'
            die "S3 reported a conditional-write conflict. Retry publish to re-check the key before opening another upload."
        fi
        if aws_is_error "$response" CompleteMultipartUpload NoSuchUpload; then
            aws_json_set '.multipart.state = "expired"'
        elif ! aws_is_error "$response" CompleteMultipartUpload PreconditionFailed 412; then
            die "Cannot confirm multipart completion. Retry publish to reconcile the object: $response"
        fi
        # Publish will still require independent HeadObject evidence for the winning object.
        return 0
    fi
    aws_json_set '.multipart.state = "completed"'
}
