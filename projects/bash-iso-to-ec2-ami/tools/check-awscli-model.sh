#!/usr/bin/env bash

# Purpose: Check AWS CLI v2 command model capabilities using offline skeletons.
# Prerequisites: Bash, jq, and a locally installed AWS CLI v2 executable.
# Usage examples: tools/check-awscli-model.sh /absolute/path/to/aws
# Known limitations: The report reflects the local CLI command model.
# AI generation info: OpenAI Codex, 2026-12-07.

set -Eeuo pipefail
umask 077
export LC_ALL=C

usage() { printf 'Usage: check-awscli-model.sh [--s3-only] [/absolute/path/to/aws]\n'; }
if [[ ${1:-} == --help ]]; then usage; exit; fi
s3_only=false
if [[ ${1:-} == --s3-only ]]; then s3_only=true; shift; fi
(( $# <= 1 )) || { usage >&2; exit 2; }
cli=${1:-$(type -P aws || :)}
[[ $cli == /* && -x $cli && -f $cli ]] || { printf 'An executable AWS CLI path is required.\n' >&2; exit 2; }
cli=$(realpath -e -- "$cli")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
offline=(env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C "HOME=$work"
    AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true
    AWS_PAGER= AWS_CLI_AUTO_PROMPT=off "$cli")
version=$("${offline[@]}" --version)
[[ $version =~ ^aws-cli/2\.[0-9]+\.[0-9]+[[:space:]] ]] || { printf 'AWS CLI v2 is required.\n' >&2; exit 1; }

# The CLI builds the input skeleton locally. No request or credential provider is used.
while read -r service operation fields; do
    if [[ $s3_only == true && $service != s3api ]]; then continue; fi
    executable=false
    missing='[]'
    if model=$("${offline[@]}" --no-cli-pager --no-sign-request --region us-east-1 "$service" "$operation" \
        --generate-cli-skeleton input 2>"$work/error") && jq -se 'length==1 and (.[0]|type=="object")' <<< "$model" >/dev/null; then
        executable=true
        missing=$(jq -cn --arg fields "$fields" --argjson model "$model" '
          [$fields | split(" ")[] | select(length>0) | . as $field |
           ($field | split(".") | map(tonumber? // .)) as $path |
           ($model | getpath($path[0:-1])) as $parent |
           select(($parent | if type == "object" then has($path[-1]) else false end) | not) | $field]')
    fi
    jq -cn --arg service "$service" --arg operation "$operation" --arg fields "$fields" \
        --argjson present "$executable" --argjson missing "$missing" '
        {service:$service, operation:$operation, modeled:$present, fields:($fields | split(" ") | map(select(length>0))),
         missing_fields:$missing, ready:($present and ($missing | length) == 0)}' >> "$work/results.jsonl"
done <<'MODELS'
sts get-caller-identity
s3api get-bucket-location Bucket ExpectedBucketOwner
s3api get-public-access-block Bucket ExpectedBucketOwner
s3api get-bucket-policy-status Bucket ExpectedBucketOwner
s3api put-object Bucket Key ExpectedBucketOwner Body IfNoneMatch ChecksumAlgorithm ChecksumSHA256 Metadata
s3api head-object Bucket Key ExpectedBucketOwner ChecksumMode
s3api create-multipart-upload Bucket Key ExpectedBucketOwner ChecksumAlgorithm ChecksumType Metadata
s3api upload-part Bucket Key ExpectedBucketOwner UploadId PartNumber Body ChecksumAlgorithm ChecksumSHA256
s3api complete-multipart-upload Bucket Key ExpectedBucketOwner UploadId MultipartUpload.Parts.0.ETag MultipartUpload.Parts.0.PartNumber MultipartUpload.Parts.0.ChecksumSHA256 IfNoneMatch ChecksumSHA256 ChecksumType MpuObjectSize
s3api abort-multipart-upload Bucket Key ExpectedBucketOwner UploadId
s3api list-multipart-uploads Bucket ExpectedBucketOwner Prefix MaxUploads
ec2 import-snapshot Description DiskContainer RoleName ClientToken TagSpecifications.0.Tags.0.Key Encrypted KmsKeyId
ec2 describe-import-snapshot-tasks ImportTaskIds
ec2 describe-snapshots OwnerIds SnapshotIds
ec2 create-tags Resources Tags.0.Key Tags.0.Value
ec2 register-image Name Description Architecture VirtualizationType BootMode RootDeviceName BlockDeviceMappings TagSpecifications EnaSupport ImdsSupport TpmSupport DryRun
ec2 describe-images Owners Filters ImageIds
ec2 run-instances ImageId InstanceType IamInstanceProfile.Arn ClientToken MetadataOptions.HttpTokens TagSpecifications NetworkInterfaces
ec2 describe-instances InstanceIds
ec2 describe-instance-status InstanceIds
ec2 get-console-output InstanceId Latest
ssm describe-instance-information Filters.0.Key Filters.0.Values
ssm send-command InstanceIds DocumentName Comment TimeoutSeconds Parameters
ssm list-commands InstanceId Filters
ssm get-command-invocation InstanceId CommandId
MODELS
jq -s --arg version "$version" --arg executable "$cli" '
    {schema:1, executable:$executable, version:$version, requests_sent:false,
     checked:length, ready:all(.[]; .ready), operations:.}' "$work/results.jsonl"
jq -es 'all(.[]; .ready)' "$work/results.jsonl" >/dev/null
