#!/usr/bin/env python3
"""Authored socket-free AWS response fixture for the Bash release contract tests."""

import base64
import hashlib
import json
import os
from pathlib import Path
import sys


ACCOUNT = "123456789012"
REGION = "ap-northeast-1"
BUCKET = "ami-test-bucket"
AMI = "ami-0a1b2c"


def b64(data):
    return base64.b64encode(data).decode("ascii")


def aws_mock(args):
    """Simulate typed S3 and EC2 responses. This entry point opens no sockets."""
    root = Path(os.environ["AWS_RELEASE_DATA_DIR"])
    scenario = os.environ["AWS_RELEASE_SCENARIO"]
    state_path = root / "aws-response-state.json"
    state = json.loads(state_path.read_text()) if state_path.exists() else {}
    with (root / "calls.jsonl").open("a", encoding="utf-8") as calls:
        calls.write(json.dumps(args) + "\n")
    service, operation = args[:2]

    def opt(option, default=None):
        if option in args:
            return args[args.index(option) + 1]
        return next((item.partition("=")[2] for item in args if item.startswith(option + "=")), default)

    def send(value):
        state_path.write_text(json.dumps(state))
        if value is not None:
            print(json.dumps(value))

    def error(name, code, message="fixture"):
        state_path.write_text(json.dumps(state))
        # Use the header observed with AWS CLI 2.43.3 in legacy mode.
        print(f"\naws: [ERROR]: An error occurred ({code}) when calling the {name} operation: {message}",
              file=sys.stderr)
        raise SystemExit(254)

    if service == "sts" and operation == "get-caller-identity":
        send({"Account": ACCOUNT})
        return
    if service == "ec2" and operation == "describe-images":
        send({"Images": [state["image"]] if "image" in state else []})
        return
    if service == "ec2" and operation == "register-image":
        if "--dry-run" in args:
            if scenario == "dry-run-false-success":
                send({})
                return
            error("RegisterImage", "UnauthorizedOperation" if scenario == "deny-register" else "DryRunOperation")
        request_tags = json.loads(opt("--tag-specifications"))[0]["Tags"]
        state["image"] = {"Name": opt("--name"), "ImageId": AMI, "State": "available", "Public": False,
                          "OwnerId": ACCOUNT, "Architecture": opt("--architecture"),
                          "VirtualizationType": opt("--virtualization-type"), "BootMode": opt("--boot-mode"),
                          "RootDeviceName": opt("--root-device-name"), "EnaSupport": "--ena-support" in args,
                          "BlockDeviceMappings": json.loads(opt("--block-device-mappings")), "Tags": request_tags,
                          "ImdsSupport": opt("--imds-support") if scenario != "wrong-imds" else None,
                          "TpmSupport": opt("--tpm-support")}
        send({"ImageId": AMI})
        return
    assert service == "s3api"
    assert opt("--expected-bucket-owner") == ACCOUNT and opt("--bucket") == BUCKET
    if operation == "get-bucket-location":
        send({"LocationConstraint": REGION})
        return
    if operation == "get-public-access-block":
        send({"PublicAccessBlockConfiguration": {key: True for key in
              ("BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets")}})
        return
    if operation == "get-bucket-policy-status":
        send({"PolicyStatus": {"IsPublic": False}})
        return
    if operation == "list-multipart-uploads":
        assert "--no-paginate" in args
        candidates = [{"Key": opt("--prefix"), "UploadId": "unrecorded"}] if scenario == "unknown-id" else []
        send({"IsTruncated": False, "Uploads": candidates})
        return
    if operation == "head-object":
        assert opt("--checksum-mode") == "ENABLED"
        if "object" not in state:
            error("HeadObject", "404")
        send(state["object"])
        return
    if operation == "create-multipart-upload":
        assert state.get("upload_id") is None
        assert opt("--checksum-type") == "COMPOSITE" and opt("--checksum-algorithm") == "SHA256"
        if scenario == "initiate-ambiguous":
            error("CreateMultipartUpload", "InternalError")
        state["upload_id"] = "owned-id"
        state["parts"] = {}
        state["sha256"] = opt("--metadata").split("=", 1)[1]
        send({"UploadId": "owned-id", "Bucket": opt("--bucket"), "Key": opt("--key")})
        return
    if operation == "abort-multipart-upload":
        assert opt("--upload-id") == "owned-id"
        if state.get("upload_id") is None:
            error("AbortMultipartUpload", "NoSuchUpload")
        state.pop("upload_id")
        send(None)
        return
    assert opt("--upload-id") == state["upload_id"]
    if operation == "upload-part":
        number = opt("--part-number")
        if scenario == "second-part-fails" and number == "2":
            error("UploadPart", "RequestTimeout")
        assert opt("--checksum-algorithm") == "SHA256"
        body = Path(opt("--body")).read_bytes()
        digest = b64(hashlib.sha256(body).digest())
        assert opt("--checksum-sha256") == digest
        state["parts"][number] = {"PartNumber": int(number), "ETag": f'"etag-{number}"', "ChecksumSHA256": digest}
        send({"ETag": f'"etag-{number}"', "ChecksumSHA256": "invalid" if scenario == "bad-part-checksum" else digest})
        return
    if operation == "complete-multipart-upload":
        assert opt("--if-none-match") == "*" and opt("--checksum-type") == "COMPOSITE"
        completion = json.loads(Path(opt("--multipart-upload").removeprefix("file://")).read_text())["Parts"]
        assert completion == [state["parts"][str(i + 1)] for i in range(len(completion))]
        digest = b64(hashlib.sha256(b"".join(base64.b64decode(part["ChecksumSHA256"]) for part in completion)).digest())
        assert opt("--checksum-sha256") == digest
        if scenario == "complete-409":
            error("CompleteMultipartUpload", "ConditionalRequestConflict")
        state["object"] = {"Metadata": {"sha256": state["sha256"]}, "ContentLength": int(opt("--mpu-object-size")),
                           "ChecksumType": "COMPOSITE", "ChecksumSHA256": f"{digest}-{len(completion)}"}
        if scenario == "legacy-head-shape":
            state["object"].pop("ChecksumType")
        if scenario == "bad-composite":
            state["object"]["ChecksumSHA256"] = "invalid"
        if scenario == "competing-object":
            error("CompleteMultipartUpload", "PreconditionFailed")
        state.pop("upload_id")
        if scenario == "lost-complete-response":
            error("CompleteMultipartUpload", "RequestTimeout")
        send({"ChecksumType": "COMPOSITE", "ChecksumSHA256": f"{digest}-{len(completion)}"})
        return
    raise AssertionError(args)


if __name__ == "__main__":
    aws_mock(sys.argv[1:])
