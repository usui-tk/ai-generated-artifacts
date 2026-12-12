#!/usr/bin/env python3
"""Small, deliberately strict test doubles. These never contact AWS or KVM."""

import base64
import hashlib
import json
import os
import pathlib
import sys

args = sys.argv[1:]
tool = pathlib.Path(sys.argv[0]).name
if tool == "aws" and args == ["--version"]:
    print(f"aws-cli/{os.environ.get('MOCK_AWS_CLI_VERSION', '2.32.0')} Python/3.12.0 Linux/6.1.0 exe/x86_64")
    raise SystemExit(0)
if tool == "qemu-img" and args in (["--version"], ["-V"]):
    print("qemu-img version 9.2.0 (test double)")
    raise SystemExit(0)
if tool.startswith("qemu-system-") and args in (["--version"], ["-version"], ["-help"]):
    print("QEMU emulator version 9.2.0 (test double)")
    raise SystemExit(0)
if tool.startswith("qemu-system-") and args == ["-netdev", "help"]:
    print("Available netdev backend types:")
    print(os.environ.get("MOCK_QEMU_NETWORK", "user"))
    raise SystemExit(0)
if tool == "qemu-img" and args == ["create", "-f", "vmdk", "-o", "help"]:
    subformats = "monolithicSparse/streamOptimized" if os.environ.get("MOCK_VMDK_SUPPORT", "yes") == "yes" else "monolithicSparse"
    print(f"subformat=<str>    Select the VMDK subformat ({subformats})")
    raise SystemExit(0)
if tool == "aws":
    # The backend uses AWS CLI v2 global flags before the service and operation.
    services = ("sts", "s3api", "ec2")
    pos = next((index for index, value in enumerate(args) if value in services), len(args))
    args = args[pos:]
scenario = os.environ.get("MOCK_SCENARIO", "")
test_dir = pathlib.Path(os.environ["MOCK_TEST_DIR"])


def option(name, default=None):
    if name in args:
        return args[args.index(name) + 1]
    return default


def output(value):
    if option("--output") == "text" and not isinstance(value, (dict, list)):
        print(value)
    else:
        print(json.dumps(value))


def json_argument(name):
    value = option(name)
    if value is None:
        return {}
    if value.startswith("file://"):
        return json.loads(pathlib.Path(value[7:]).read_text())
    return json.loads(value)


def failure(message, code=1):
    print(message, file=sys.stderr)
    raise SystemExit(code)


def aws_rpm_identity(package=None):
    host = dict(line.split("=", 1) for line in pathlib.Path("/etc/os-release").read_text().splitlines() if "=" in line)
    major = host.get("VERSION_ID", "").strip('"').split(".")[0]
    amazon = host.get("ID", "").strip('"') == "amzn"
    name = package or ("awscli-2" if amazon else "awscli2")
    release = f"1.amzn{major}" if amazon else "1.el10"
    return f"{name}\n0\n2.32.0\n{release}\nx86_64"


with (test_dir / "calls.jsonl").open("a", encoding="utf-8") as log:
    log.write(json.dumps([tool, *args]) + "\n")

if tool == "getenforce":
    print(os.environ.get("MOCK_SELINUX_MODE", "Enforcing"))
elif tool == "selinuxenabled":
    raise SystemExit(int(os.environ.get("MOCK_SELINUX_ENABLED_EXIT", "0")))
elif tool == "rpm" and args[0] == "-q":
    package = args[-1]
    if package == os.environ.get("MOCK_MISSING_PACKAGE"):
        failure(f"package {package} is not installed")
    if "%{EPOCHNUM}" in option("--qf", "") and package in ("awscli-2", "awscli2"):
        print(aws_rpm_identity(package))
    else:
        print(f"{package}-1.0-1.x86_64")
elif tool == "rpm" and args[0] == "-qf" and pathlib.Path(args[-1]).name == "aws":
    print(aws_rpm_identity())
elif tool == "rpm" and args[0] == "-V" and args[-1] in ("awscli-2", "awscli2"):
    raise SystemExit(0)
elif tool in ("dnf", "dnf5"):
    failure("The prototype did not request a host package transaction")
elif tool == "xorriso":
    if args == ["-version"] or args == ["--version"]:
        print("xorriso version 1.5.6 (test double)")
    elif args[:2] == ["-as", "mkisofs"]:
        pathlib.Path(option("-o")).write_bytes(b"mock archive\n")
        payload = pathlib.Path(args[-1])
        file_hashes = {str(path.relative_to(payload)): hashlib.sha256(path.read_bytes()).hexdigest()
                       for path in payload.rglob("*") if path.is_file()}
        (test_dir / "kit-inputs.json").write_text(json.dumps(file_hashes))
    else:
        failure(f"Unexpected xorriso command: {args!r}")
elif tool == "qemu-img":
    command = args[0]
    if command == "check":
        if scenario == "corrupt-qcow" and "qcow2" in args:
            failure("Corrupt image", 2)
        output({"check-errors": 0, "corruptions": 0})
    elif command == "info":
        fmt = option("-f", "qcow2")
        value = {"format": fmt, "virtual-size": 16 * 1024**3}
        if fmt == "vmdk":
            value["format-specific"] = {
                "type": "vmdk",
                "data": {
                    "create-type": "monolithicSparse" if scenario == "bad-subformat" else "streamOptimized",
                    "extents": [{"filename": args[-1], "format": "SPARSE"}],
                },
            }
        if scenario == "wrong-size" and fmt == "vmdk":
            value["virtual-size"] *= 2
        if scenario == "backing-file" and fmt == "qcow2":
            value["backing-filename"] = "/foreign.qcow2"
        output(value)
    elif command == "convert":
        if scenario == "convert-fails":
            failure("Mock conversion failed")
        assert option("-f") == "qcow2" and option("-O") == "vmdk"
        assert "subformat=streamOptimized" in args
        pathlib.Path(args[-1]).write_bytes(b"mock streamOptimized VMDK\n")
    elif command == "compare":
        if scenario == "compare-fails":
            failure("Logical blocks differ", 1)
    elif command == "create":
        candidate = next((value for value in reversed(args[1:]) if value.endswith(".qcow2")), None)
        if candidate is None:
            failure("No qcow2 path")
        pathlib.Path(candidate).write_bytes(b"mock disk\n")
    else:
        failure(f"Unexpected qemu-img command: {args!r}")
elif tool.startswith("qemu-system-"):
    if any(flag in args for flag in ("--version", "-version", "-help")):
        print("QEMU emulator version 9.2.0 (test double)")
    elif scenario == "mock-tcg" and option("-accel") == "tcg":
        print("Mock QEMU session ended without a guest boot")
    elif scenario == "mock-kvm" and option("-accel") == "kvm":
        print("Mock QEMU session ended without a guest boot")
    else:
        failure("Unexpected test VM launch")
elif tool == "aws":
    service, command = args[:2]
    account_id = "123456789012"
    fixture_ami = os.environ.get("MOCK_AMI_ID", "ami-00000000000000001")
    fixture_snapshot = os.environ.get("MOCK_SNAPSHOT_ID", "snap-00000000000000001")
    state_path = test_dir / "aws.json"
    state = json.loads(state_path.read_text()) if state_path.exists() else {}
    if service == "sts" and command == "get-caller-identity":
        account = "000000000000" if scenario == "wrong-account" else account_id
        output(account if option("--query") == "Account" else {"Account": account})
    elif service == "s3api" and command == "get-bucket-location":
        output("ap-northeast-1" if option("--query") else {"LocationConstraint": "ap-northeast-1"})
    elif service == "s3api" and command == "get-public-access-block":
        output({"PublicAccessBlockConfiguration": {
            "BlockPublicAcls": scenario != "public-access-block-incomplete", "IgnorePublicAcls": True,
            "BlockPublicPolicy": True, "RestrictPublicBuckets": True,
        }})
    elif service == "s3api" and command == "get-bucket-policy-status":
        if scenario == "no-bucket-policy":
            failure("\naws: [ERROR]: An error occurred (NoSuchBucketPolicy) "
                    "when calling the GetBucketPolicyStatus operation: No bucket policy in lab fixture.", 254)
        if scenario == "bucket-policy-access-denied":
            failure("\naws: [ERROR]: An error occurred (AccessDenied) "
                    "when calling the GetBucketPolicyStatus operation: mock access denied", 254)
        output({"PolicyStatus": {"IsPublic": scenario == "public-bucket-policy"}})
    elif service == "s3api" and command == "head-bucket":
        output({"BucketRegion": "ap-northeast-1"})
    elif service == "s3api" and command == "head-object":
        if not state.get("uploaded"):
            failure("\naws: [ERROR]: An error occurred (404) when calling the HeadObject operation: Not Found", 254)
        output(state["uploaded"])
    elif service == "s3api" and command == "put-object":
        if state.get("uploaded") and option("--if-none-match") == "*":
            failure("\naws: [ERROR]: An error occurred (PreconditionFailed) when calling the PutObject operation: "
                    "Conditional write conflict in lab fixture.", 254)
        path = pathlib.Path(option("--body").removeprefix("fileb://"))
        digest = hashlib.sha256(path.read_bytes()).digest()
        metadata = {"sha256": digest.hex()}
        if scenario == "bad-s3-hash":
            metadata["sha256"] = "0" * 64
            digest = bytes(32)
        state["uploaded"] = {
            "ContentLength": path.stat().st_size, "Metadata": metadata,
            "ChecksumSHA256": base64.b64encode(digest).decode("ascii"),
            "ETag": '"mock-etag"',
        }
        output(state["uploaded"])
    elif service == "ec2" and command == "import-snapshot":
        if scenario == "import-submit-fails":
            failure("Mock AWS import submission failed", 254)
        state["imported"] = True
        task_id = "import-snap-00000000000000001"
        output(task_id if option("--query") == "ImportTaskId" else {"ImportTaskId": task_id})
    elif service == "ec2" and command == "describe-import-snapshot-tasks":
        value = {"Status": "completed", "SnapshotId": fixture_snapshot, "Progress": "100"}
        if scenario == "import-fails":
            value = {"Status": "deleted", "StatusMessage": "Mock rejected disk"}
        if scenario == "different-import-snapshot":
            value["SnapshotId"] = "snap-00000000000000002"
        output({"ImportSnapshotTasks": [{"ImportTaskId": "import-snap-00000000000000001", "SnapshotTaskDetail": value}]})
    elif service == "ec2" and command == "describe-snapshots":
        tags = state.get("snapshot_tags", [])
        if scenario == "conflicting-snapshot-tag":
            tags = [{"Key": "BuildRunId", "Value": "unrelated"}]
        output({"Snapshots": [{"SnapshotId": fixture_snapshot, "State": "completed",
                               "OwnerId": account_id, "VolumeSize": 16, "Tags": tags}]})
    elif service == "ec2" and command == "create-tags":
        assert option("--resources") == fixture_snapshot
        if scenario == "snapshot-tag-denied":
            failure("Mock tag permission denied", 254)
        state["snapshot_tags"] = json_argument("--tags")
        output({})
    elif service == "ec2" and command == "register-image":
        if "--dry-run" in args:
            error = "UnauthorizedOperation" if scenario == "register-permission-denied" else "DryRunOperation"
            failure(f"\naws: [ERROR]: An error occurred ({error}) when calling the RegisterImage operation: mock request.",
                    254)
        state["registered"] = True
        name = option("--name") or json_argument("--cli-input-json").get("Name")
        state["image_name"] = name
        state["image_boot_mode"] = option("--boot-mode", "legacy-bios")
        tags = json_argument("--tag-specifications")
        state["image_tags"] = tags[0]["Tags"] if isinstance(tags, list) else [{"Key": "BuildRunId", "Value": "test-run"}]
        state["image_imds_support"] = option("--imds-support")
        state["image_tpm_support"] = option("--tpm-support")
        image_id = fixture_ami
        output(image_id if option("--query") == "ImageId" else {"ImageId": image_id})
    elif service == "ec2" and command == "describe-images":
        image = {"ImageId": fixture_ami, "Name": state.get("image_name"),
                 "State": "available", "Public": scenario == "public-ami", "OwnerId": account_id,
                 "Architecture": "x86_64", "RootDeviceName": "/dev/sda1", "EnaSupport": True,
                 "BootMode": state.get("image_boot_mode", "uefi"), "VirtualizationType": "hvm",
                 "Tags": state.get("image_tags", []),
                 "BlockDeviceMappings": [{"DeviceName": "/dev/sda1", "Ebs": {"SnapshotId": fixture_snapshot}}]}
        if state.get("image_imds_support"):
            image["ImdsSupport"] = state["image_imds_support"]
        if state.get("image_tpm_support"):
            image["TpmSupport"] = state["image_tpm_support"]
        output({"Images": [image] if state.get("registered") else []})
    elif service == "ec2" and command == "describe-image-attribute":
        assert option("--attribute") == "launchPermission" and option("--image-id") == fixture_ami
        output({"ImageId": fixture_ami, "LaunchPermissions": [{"UserId": "111122223333"}] if scenario == "shared-ami" else []})
    elif service == "ec2" and command == "describe-instance-types":
        output({"InstanceTypes": [{"InstanceType": "m7i.large",
            "ProcessorInfo": {"SupportedArchitectures": ["x86_64"]},
            "SupportedBootModes": ["uefi"], "Hypervisor": "nitro",
            "NetworkInfo": {"EnaSupport": "required"}}]})
    elif service == "ec2" and command == "run-instances":
        state["instance"] = "i-00000000000000001"
        output({"Instances": [{"InstanceId": state["instance"]}]})
    elif service == "ec2" and command == "describe-instances":
        details = {"InstanceId": state.get("instance"), "State": {"Name": "running"},
                   "CurrentInstanceBootMode": state.get("image_boot_mode", "uefi"),
                   "ImageId": fixture_ami, "SubnetId": "subnet-00000000000000001",
                   "MetadataOptions": {"HttpTokens": "required"},
                   "Tags": [{"Key": "BuildRunId", "Value": "test-run"}]}
        output({"Reservations": [{"OwnerId": account_id,
                                  "Instances": [details] if state.get("instance") else []}]})
    elif service == "ec2" and command == "describe-instance-status":
        output({"InstanceStatuses": [{"InstanceId": "i-00000000000000001",
            "InstanceStatus": {"Status": "ok"}, "SystemStatus": {"Status": "ok"}}]})
    elif service == "ec2" and command == "get-console-output":
        output({"InstanceId": "i-00000000000000001",
                "Output": base64.b64encode(b"mock serial output\n").decode("ascii")})
    elif service == "ec2" and command == "wait":
        pass
    else:
        failure(f"Unexpected AWS call: {args!r}", 254)
    state_path.write_text(json.dumps(state))
else:
    failure(f"Unrecognized tool: {tool}")
