# AWS caller permissions and resource cleanup

The builder uses the operator's AWS CLI credential chain in the configured account and Region. The VM Import/Export role is a service role. The smoke instance profile supplies the guest's Systems Manager identity. Configure these identities for their respective operations. `--build-only` requires no AWS caller permissions. [VM Import/Export permissions](https://docs.aws.amazon.com/vm-import/latest/userguide/required-permissions.html)

## EC2 preset permissions

During host preparation, `--kvm-user` runs the check under the designated local account with explicit file-based credentials disabled. Attach an instance profile permitting `ec2:DescribeInstances` and ensure IMDSv2, STS and the EC2 endpoint are reachable. The live host-only assessment reads identity and instance metadata only. It does not use the S3 bucket or require `RunInstances`, VM Import, SSM Run Command or image mutation permissions. The later build requires its full caller policy. `--require-nested-cli` alone checks only the local model.

Each preset runs on an already provisioned EC2 builder. The read-only EC2 statement below already includes `ec2:DescribeInstances`, `ec2:DescribeImageAttribute` and `ec2:DescribeImages`. Retain all three in the deployment Region. The first two actions are optional for an ordinary configuration that only publishes. For preset runs, a private image must have an empty `launchPermission` list. The second builder also reads the first image's attributes. Grant access to both images where resource-level scoping applies. [EC2 DescribeImageAttribute](https://docs.aws.amazon.com/cli/latest/reference/ec2/describe-image-attribute.html)

Launching the second builder is an infrastructure operation. The provisioning principal must be able to pass its build role to EC2. The SSM smoke role should have managed-node permissions only. The second builder needs its own publishing authority. No builder credentials are embedded in the image. Track the manually provisioned builder and its volumes separately from the recorded smoke instances. Keep the first AMI and its snapshot through the second build and any retries.

## Publish and abort-upload

Replace `PARTITION`, `REGION`, `ACCOUNT`, `BUCKET`, `PREFIX`, `RUN`, and `IMPORT_ROLE` in the example. Use the configured S3 prefix without a trailing slash. The default prefix is `iso-to-ec2-ami`. The example restricts object writes to one run in a dedicated input bucket. Scope `RUN` separately for each host, for example `ol10-uat-01` on the first and `az4-uat-01` on the second. Bucket-level `ListBucket` is needed for the first `HeadObject` to distinguish a missing object from access denial. `GetCallerIdentity` has no IAM allow requirement. [S3 HeadObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html) [STS GetCallerIdentity](https://docs.aws.amazon.com/STS/latest/APIReference/API_GetCallerIdentity.html)

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:GetBucketLocation", "s3:GetBucketPublicAccessBlock", "s3:GetBucketPolicyStatus",
                 "s3:ListBucket", "s3:ListBucketMultipartUploads"],
      "Resource": "arn:PARTITION:s3:::BUCKET"
    },
    {
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload"],
      "Resource": "arn:PARTITION:s3:::BUCKET/PREFIX/RUN/*"
    },
    {
      "Effect": "Allow",
      "Action": ["ec2:DescribeImportSnapshotTasks", "ec2:DescribeSnapshots", "ec2:DescribeImages",
                 "ec2:DescribeInstances", "ec2:DescribeImageAttribute"],
      "Resource": "*",
      "Condition": {"StringEquals": {"aws:RequestedRegion": "REGION"}}
    },
    {
      "Effect": "Allow",
      "Action": "ec2:ImportSnapshot",
      "Resource": ["arn:PARTITION:ec2:REGION:ACCOUNT:import-snapshot-task/*",
                   "arn:PARTITION:ec2:REGION::snapshot/*"]
    },
    {
      "Effect": "Allow",
      "Action": "ec2:RegisterImage",
      "Resource": ["arn:PARTITION:ec2:REGION::image/*", "arn:PARTITION:ec2:REGION::snapshot/*"]
    },
    {
      "Effect": "Allow",
      "Action": "ec2:CreateTags",
      "Resource": ["arn:PARTITION:ec2:REGION:ACCOUNT:import-snapshot-task/*",
                   "arn:PARTITION:ec2:REGION::image/*", "arn:PARTITION:ec2:REGION::snapshot/*"],
      "Condition": {
        "StringEquals": {"aws:RequestTag/BuildRunId": "RUN"},
        "ForAllValues:StringEquals": {"aws:TagKeys": ["BuildRunId", "Name", "GuestProfile",
                                                      "KernelRelease", "EnaModuleVersion", "SsmAgentVersion"]}
      }
    },
    {
      "Effect": "Allow",
      "Action": "iam:PassRole",
      "Resource": "arn:PARTITION:iam::ACCOUNT:role/IMPORT_ROLE",
      "Condition": {"StringEquals": {"iam:PassedToService": "vmie.amazonaws.com"}}
    }
  ]
}
```

Use the existing [VM Import prerequisites](vm-import-prerequisites.yaml) for a private bucket and service role or supply equivalent managed resources. If a role has an IAM path, use its full ARN. The template's `KmsKeyArn` adds key-scoped permissions to the VM Import role. Grant that role access in the key policy as well. Configure the same key under `aws.kms_key_id` when the run requests explicit EBS encryption. Review EBS default encryption and allow the appropriate EC2 principals to use the key for the requested operation. Keep the S3 SSE-KMS policy separate if the bucket uses a different key. The caller needs `kms:GenerateDataKey` and `kms:Decrypt` for S3 checksum readback with SSE-KMS, and the import role needs permission to read the encrypted object. Scope these permissions to the relevant keys. [VM Import/Export encryption permissions](https://docs.aws.amazon.com/vm-import/latest/userguide/required-permissions.html) [EBS and KMS](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-encryption-requirements.html)

The policy is a starting scope for the CLI operations and resource types used here. Validate the final identity policies, key policies, and account controls in the target account. The builder checks caller identity and bucket ownership, and runs `RegisterImage --dry-run` before registration. A successful preflight does not establish authorization for later calls. [EC2 service authorization](https://docs.aws.amazon.com/service-authorization/latest/reference/list_ec2.html)

## Smoke testing

Grant smoke permissions only on the validation identity. Limit `ec2:RunInstances` to the approved AMI, subnet, security group, optional key pair, and newly allocated instance, volume and network-interface ARNs in the account and Region. Allow `ec2:CreateTags` on the new instance and volumes during `RunInstances`, restricted to the expected `BuildRunId`, `Purpose=iso-ami-smoke`, and `SmokeSlot` when using SSM or two smoke slots. The smoke check reads `ec2:DescribeInstances`, `ec2:DescribeInstanceStatus`, and `ec2:GetConsoleOutput`. Restrict the read permissions by Region and instance ARN where supported.

When SSM smoke is configured, permit `iam:PassRole` on the role in the instance profile with `iam:PassedToService=ec2.amazonaws.com`. Give the instance role managed-node permissions, for example through `AmazonSSMManagedInstanceCore`. The caller needs `ssm:DescribeInstanceInformation`, `ssm:ListCommands`, `ssm:GetCommandInvocation`, and `ssm:SendCommand` for the expected run-tagged instance and AWS-owned `AWS-RunShellScript` document. The Run Command permission can be scoped in separate statements for the document and run-tagged instance. [EC2 actions and resources](https://docs.aws.amazon.com/service-authorization/latest/reference/list_ec2.html) [Run Command permissions](https://docs.aws.amazon.com/systems-manager/latest/userguide/run-command-setting-up.html)

## Review and remove resources from a completed or failed run

Run `./build-iso-to-ec2-ami.sh status --config FILE` and inspect `aws_resources`. It lists the account, Region, exact bucket and key, observed object version, pending upload, import task, snapshot, AMI, and all recorded smoke instance IDs. The inventory reflects the local journal. Read the current AWS state before acting, especially after an interrupted request. Keep the evidence directory and perform cleanup only after the run is complete or intentionally abandoned.

1. Set `region` and `account` from the run. Compare `aws sts get-caller-identity --region "$region"` with the journal. Use the recorded IDs and `BuildRunId` tag to verify ownership in live readbacks. Compare the AMI's snapshot mapping and the completed import's returned snapshot ID. When a submission was interrupted before it recorded an ID, locate the original run's resources through its exact tags, key and timestamps. Require a unique match for each resource.
2. Review the EC2 instances in all smoke slots. Confirm each instance's account, AMI, run tag, and attached volumes before terminating it. Use `aws ec2 terminate-instances --region "$region" --instance-ids "$instance_id"` for each confirmed instance and wait for termination. Check recorded volume IDs for resources left after deletion on termination. Retain any volumes the operator still needs.
3. For an in-progress multipart upload owned by the run, use `./build-iso-to-ec2-ami.sh abort-upload --config FILE --apply`. For a still-running verified import, use `aws ec2 cancel-import-task --region "$region" --import-task-id "$import_task_id"`, then read the terminal task state. Complete the import or confirm cancellation before removing its input.
4. If the AMI can be retired, use `aws ec2 deregister-image --region "$region" --image-id "$ami_id"`. Verify deregistration. Verify the snapshot is no longer referenced by any AMI the account needs before issuing `aws ec2 delete-snapshot --region "$region" --snapshot-id "$snapshot_id"`. Inspect live ownership and ancestry for a snapshot that does not carry the run tags.
5. Verify the S3 bucket owner, exact object key, own object version and checksum. If versioning applies, delete the exact confirmed version with `aws s3api delete-object --region "$region" --bucket "$bucket" --key "$key" --expected-bucket-owner "$account" --version-id "$version_id"`. For an unversioned object, use the same command with `--if-match "$etag"` in place of the version argument. Prefer the values from a current verified `head-object` response. Record any retained versions, delete markers, or resources subject to retention controls.

Separate teardown permissions from publish. Scope `ec2:TerminateInstances`, `ec2:CancelImportTask`, `ec2:DeregisterImage`, and `ec2:DeleteSnapshot` to the verified resource ARNs and applicable run tags. Use `ec2:DeleteVolume` only when intentionally removing a verified retained volume. Use `s3:DeleteObject` or `s3:DeleteObjectVersion` only for the exact run's object resources as needed. Record the outcome for each resource. [Deregister AMI](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/deregister-ami.html) [Delete EBS snapshot](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-deleting-snapshot.html) [S3 DeleteObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_DeleteObject.html)
