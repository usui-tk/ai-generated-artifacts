---
doc-provenance:
  layer-1-format: 1.0.0
  layer-2-template: 1.3.0
  rendered: 2026-12-08
---
# ISO-to-EC2 AMI Builder

> Read this in [Japanese](README.ja.md).

## Disclaimer

**USE AT YOUR OWN RISK.** OpenAI Codex generated this artifact with user direction. The assertion, heredoc, and command-mock test helpers were adapted from the Bash RHEL container test suite authored by Claude. Review the code before running it. This software is provided "AS IS", without warranty. Operators are responsible for applicable laws and terms, rights to redistribute operating system components, AWS charges, and deletion of test resources. See the [repository disclaimer](https://github.com/usui-tk/ai-generated-artifacts/blob/main/README.md).

## License

This project is covered by the repository's MIT License. Preserve copyright and license notices when redistributing it. Third-party operating systems, packages, and signing keys retain their own terms. [LICENSE](https://github.com/usui-tk/ai-generated-artifacts/blob/main/LICENSE)

## Why this exists

Build a private x86_64 Amazon EC2 AMI from installer media using a nested KVM host. A shared Bash entry point verifies the inputs, runs QEMU, checks guest boot evidence, exports a stream-optimized VMDK, and imports it through AWS VM Import/Export and EC2. Build-host and guest profiles carry RPM requirements, firmware policy, Kickstart, and guest preparation details.

### Suitable for

- Operators preparing Oracle Linux 10, Azure Linux 4.0, or Photon OS 5.0 images and evaluating AWS CLI v2, ENA, and SSM Agent inputs.
- Maintainers adding qualified Linux installer profiles to the shared x86_64 pipeline.

### Out of scope

Oracle Linux 10, Azure Linux 4.0, and Photon OS 5.0 have unattended ISO profiles. Other installer media can use a compatible profile or the generic interactive profile with verified inputs. Photon OS 5.0 has a separate, local disk preparation tool for the pinned vendor AWS RAW archive. EC2 qualification and public AMI release require separate acceptance.

### Reader's roadmap

- [SPEC.md](SPEC.md) covers the operating contract and repository intake status.
- [TESTING.md](TESTING.md) covers local tests, the OCI matrix, and EC2 acceptance.
- [Release review checklist](review-checklist.md) provides repeatable candidate checks and a result template.
- [CHANGELOG.md](CHANGELOG.md) records changes by version.
- [Repository agent guide](https://github.com/usui-tk/ai-generated-artifacts/blob/main/AGENTS.md) covers governance and contribution requirements.

## Folder layout

| Path | Contents |
| --- | --- |
| `build-iso-to-ec2-ami.sh` | Main Bash entry point |
| `tools/setup-build-host.sh` | Inspect and prepare a selected build host |
| `lib/`, `guest/`, `tools/` | Shared host, disk, AWS, and guest helpers |
| `profiles/` | Direct OS/version siblings such as `amazon-linux-2023/`, `amazon-linux-2027/`, `azure-linux-4.0/`, `oracle-linux-10/`, and `photon-os-5.0/` |
| `config/` | Config examples, VM Import IAM template, and shared AWS CLI artifact lock |
| `tests/` | Common runner and scope-prefixed Bats cases, launchers, support tools, OCI image definitions, and checked-in fixtures |
| `README.md`, `README.ja.md`, `SPEC.md`, `TESTING.md`, `review-checklist.md`, `CHANGELOG.md` | Operator and maintainer documentation |

Set aside a working directory outside the checkout for install media, signed RPMs and other downloaded fixtures, run configurations containing AWS details, output images, logs, and evidence.

## Quick start

Use an x86_64 host with nested KVM. Host readiness requires SELinux Enforcing by default. Unattended builds boot the verified ISO and access official repositories and signed input downloads during installation and preparation. Photon runs offline during Kickstart and accesses its official repositories during guest preparation. Standard Amazon Linux 2023 and 2027 preview QEMU uses `passt`. The host setup tool installs the prerequisites for the selected profile. For repository access, `host-check` tests whether the local QEMU and passt commands support the necessary backend. Guest DNS and repository reachability are exercised during the build. For AMI publication, set up credentials, a private S3 bucket, and a VM Import role. [VM Import](config/vm-import-prerequisites.yaml) / [Caller IAM, KMS, and cleanup](config/aws-caller-policies.md)

### Chained EC2 builds with command options

Use one `build` invocation on each prepared EC2 host. `./build-iso-to-ec2-ami.sh presets` lists the [host and guest pairs](config/build-presets.json). No JSON editing or separate ISO download is needed. Run from the same committed project revision on both hosts. Replace the sample account, Region, bucket and parent AMI ID. Use a private work root outside the checkout owned by the build user. Publication incurs charges. Both roles need [EC2 read permissions in addition to publication](config/aws-caller-policies.md).

Both presets default to Enforcing. The first example uses the approved private trial on a Permissive host. For an Enforcing first host, omit `--allow-selinux-permissive` from setup, host verification and build. The switch permits either mode on `al2023-ol10`. It never lowers the mode. Check `ec2_host.selinux_mode` and `selinux.permissive_used` in the result. Use a fresh run ID if the mode or options change. The second preset always requires Enforcing.

A kernel argument of `selinux=0` or `enforcing=0` blocks even a plain `host-check`. Record `aws_cli.rpm_upgrade_requested` on setup and the first KVM result with stderr. The host profile controls the independent vendor warning. Oracle Linux 10 reports `nested-kvm-not-supported-by-oracle` and RHEL 10 reports `aws-l0-not-tested-by-red-hat`.

**1. Amazon Linux 2023 → Oracle Linux 10.3.** Use the local account that will run the build. Run these commands one at a time. Plan makes no changes. Apply checks EC2 and boots a disposable VM as the named user. If `nested_kvm.provisioning.relogin_required` is true, start a new login before the third command.

Before applying changes on the first host, run `rpm -q coreutils coreutils-single` once and retain both messages, the exit code and setup stderr. A missing alternative can make the query return nonzero. Run the plan before adding jq. Setup accepts an installed `coreutils-single` on this profile after checking the RPM owner and execution of eight commands. Inspect `coreutils_provider` after apply. Do not force a package swap.

For both hosts use a current host image or approved current repositories. Apply with `--kvm-user` checks ten S3 operations on the actual publishing CLI offline. An EC2-only companion cannot supply missing upload fields. The nested check also inspects the selected QEMU's PCI NVMe support. On `qemu-nvme-model-unavailable` stop on that host and review its QEMU package. Preserve the runtime KVM and firmware checks.

```bash
./tools/setup-build-host.sh --host-profile amazon-linux/2023 --plan --allow-selinux-permissive --kvm-user ec2-user
sudo ./tools/setup-build-host.sh --host-profile amazon-linux/2023 --apply --allow-selinux-permissive --kvm-user ec2-user
./build-iso-to-ec2-ami.sh host-check --host-profile amazon-linux/2023 --allow-selinux-permissive --verify-nested-kvm
```

Require `status: ready` with `nested_kvm.assessment.passed: true` from apply, then `ready: true` and `nested_kvm.passed: true` from the user session. A warning about the explicitly allowed Permissive mode is expected on this first host. The exception is for this private trial only. See [host verification and failure handling](TESTING.md#nested-kvm-host-qualification).

```bash
./build-iso-to-ec2-ami.sh build --preset al2023-ol10 \
  --work-root /data/iso-ami --run-id ol10-uat-01 \
  --account-id 123456789012 --region ap-northeast-1 --bucket REPLACE_BUCKET \
  --allow-selinux-permissive --apply
```

Require exit 0, `success: true`, `ami_available: true` and `launch_permissions_verified: true`. Keep the returned `ami_id` and `run_id`. Launch a **new** builder from that exact image in the same account and Region with UEFI, Nested Virtualization, IMDSv2 required, a builder instance profile, and room for the next build. The source disk is 16 GiB. Check actual free space after root growth or mount a separate data volume. Connect as `cloud-user`. Host provisioning is a separate administrative operation. A smoke instance is not a builder.

**2. That Oracle Linux host → Azure Linux 4.0.** Wait for initialization to finish and keep SELinux Enforcing. Use the same check sequence and log in again if group membership changed.

After initialization on the second host, save `cloud-init status --long` once. Check the EC2 data source separately from completion.

```bash
./tools/setup-build-host.sh --host-profile oracle-linux/10 --plan --kvm-user cloud-user --verify-default-kernel
sudo ./tools/setup-build-host.sh --host-profile oracle-linux/10 --apply --kvm-user cloud-user --verify-default-kernel
./build-iso-to-ec2-ami.sh host-check --host-profile oracle-linux/10 --verify-nested-kvm
```

Require the same positive KVM results plus `default_kernel_verified: true` on apply. Oracle excludes nested KVM from support. Its vendor warning remains visible even if the live test passes. A failed or missing test stops this trial. The build rechecks the actual parent before acquiring Azure media.

```bash
./build-iso-to-ec2-ami.sh build --preset ol10-azure4 \
  --work-root /data/iso-ami --run-id az4-uat-01 \
  --account-id 123456789012 --region ap-northeast-1 --bucket REPLACE_BUCKET \
  --parent-ami-id ami-REPLACE_FROM_STAGE_1 --parent-run-id ol10-uat-01 \
  --apply
```

Require the same success fields and `ec2_host.parent_verified: true`. For a separate reading of saved state, run `./build-iso-to-ec2-ami.sh status --config /data/iso-ami/az4-uat-01.json`. `last_result` describes the recorded operation. Reuse identical arguments to recover a completed checkpoint. Keep both workspaces until you reconcile the [resource inventory](config/aws-caller-policies.md). For an optional live SSM test, add the smoke options in [TESTING.md](TESTING.md#two-stage-user-acceptance) **before the first build**. A plain build launches no smoke instances.

### Builds using a configuration file

Set `host_profile` to the actual host, assign a new `run_id`, and set `iso.path` to the downloaded file. Each example selects a guest with `profile`. Relative paths such as `iso.path` and `work_root` resolve from the configuration file. For AMI publication, replace the placeholders in `aws.account_id` and `aws.bucket`, and set `aws.region` and `aws.role_name` for the target account. Run the project commands below from the project directory.

The automated profiles build ENA by default and provision SSM Agent, AWS CLI v2, and the `ttyS0` serial console. The guest CLI installer prefers an official OS RPM and uses the signed AWS ZIP only after a successful repository query finds no eligible v2 RPM. `fetch-iso.sh` tries an approved Metalink when available and falls back to the verified official URL. [Specification](SPEC.md#b8-automated-build)

The automated guests use the pinned SSM Agent 3.3.5828.0 x86_64 RPM and detached signature. Oracle Linux 10 verifies the detached signature and RPM digests under its existing crypto policy. Azure Linux and Photon also verify the embedded RPM signature. AWS's published Systems Manager support covers Oracle Linux through 9.x and omits Azure Linux and Photon OS. For all three profiles, this tool's local tests verify package installation, and target-account smoke verifies the running agent and managed-node communication. [AWS supported systems](https://docs.aws.amazon.com/systems-manager/latest/userguide/operating-systems-and-machine-types.html)

The official OCI base image is each vendor's selection of a minimal userspace. Its digest-locked RPM inventory provides the baseline for choosing the minimum VM package set. Each VM profile adds boot and cloud packages or maps incompatible container-specific packages to VM equivalents. The installer resolves the selected names and architectures from approved OS repositories and records the resolved and installed NEVRA values. [OCI-based RPM provisioning](SPEC.md#b11-oci-based-rpm-provisioning)

### Prepare an EC2 build host

In the intended Region, choose an x86_64 instance type that advertises `nested-virtualization`. AWS lists families including M7i, M8i, C7i, C8i, R8i, and I7i. Set `aws_region` and run the query from a workstation with permission to describe instance types.

```bash
aws ec2 describe-instance-types --region "$aws_region" \
  --filters Name=processor-info.supported-features,Values=nested-virtualization \
  --query 'InstanceTypes[].InstanceType' --output table
```

At launch, enable **Nested virtualization** under **Advanced details**. The EC2 CLI launch option is `--cpu-options NestedVirtualization=enabled`. To change an existing instance, stop it, select **Actions > Instance settings > Change CPU options**, enable Nested virtualization, and start it. For CLI changes use `modify-instance-cpu-options` with `--nested-virtualization enabled` and retain the intended core and thread counts. [EC2 nested virtualization](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nested-virtualization.html)

Host setup installs the selected profile's RPMs. It prefers a native AWS CLI v2 RPM and uses the pinned, signed AWS installer when the profile permits it and a repository query confirms the native package is unavailable. Choose the workflow by host OS and the required SELinux mode. [Build host contract](SPEC.md#b2-inputs)

#### Amazon Linux 2023 with SELinux Permissive

Amazon Linux 2023 starts with SELinux enabled in Permissive mode by default. Run `getenforce` to confirm the current mode. For an explicitly authorized diagnostic on a host already in Permissive, select the exception when planning and applying setup and when checking readiness. Run `host-check` as the account that will run the build. [Amazon Linux 2023 SELinux defaults](https://docs.aws.amazon.com/linux/al2023/ug/default-SELinux-modes-states.html)

```bash
getenforce
./tools/setup-build-host.sh --host-profile amazon-linux/2023 --plan --allow-selinux-permissive
sudo ./tools/setup-build-host.sh --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
./build-iso-to-ec2-ami.sh host-check --host-profile amazon-linux/2023 --allow-selinux-permissive
```

Diagnostic setup installs the required packages and leaves the SELinux configuration as it found it. When the exception is used, setup reports `selinux.reboot_required: false`. Setup and `host-check` emit a warning on stderr and record `selinux.permissive_used: true` and `selinux-permissive-allowed` in their JSON. Confirm `ready: true` in `host-check` before building.

Set these top-level fields in your copy of the guest build example. The run records the exception in `host-evidence.json` as `selinux.permissive_used_in_run: true`, including after a later operation on the same run with an Enforcing host.

```json
{
  "host_profile": "amazon-linux/2023",
  "allow_selinux_permissive": true
}
```

Use the media steps below for [Oracle Linux 10](#oracle-linux-10) and [Azure Linux 4.0](#azure-linux-40) to verify both vendor ISOs. Save the guest configurations outside the checkout as `oracle-diagnostic.json` and `azure-diagnostic.json` in the directory below. Set each `iso.path` and give each guest a fresh, distinct `run_id`. Start Azure after Oracle exports successfully.

```bash
run_dir="$HOME/iso-to-ec2-ami-work"
./build-iso-to-ec2-ami.sh build --config "$run_dir/oracle-diagnostic.json" --apply --build-only &&
  ./build-iso-to-ec2-ami.sh build --config "$run_dir/azure-diagnostic.json" --apply --build-only
```

The diagnostics end at verified VMDK export with no AWS publication. Start formal qualification on an Enforcing host with fresh run IDs and artifacts. The private chain described above is a separate test exception.

For formal host qualification on Amazon Linux 2023, use standard setup to configure Enforcing. Set `host_profile` to `amazon-linux/2023` and `allow_selinux_permissive` to `false` or omit it in the build JSON. After applying setup, run `sudo reboot` and reconnect when the report shows `selinux.reboot_required: true`. Run `host-check` as the build account after Enforcing is active. [Change to Enforcing](https://docs.aws.amazon.com/linux/al2023/ug/enforcing-mode.html)

```bash
./tools/setup-build-host.sh --host-profile amazon-linux/2023 --plan
sudo ./tools/setup-build-host.sh --host-profile amazon-linux/2023 --apply
```

```bash
getenforce
./build-iso-to-ec2-ami.sh host-check --host-profile amazon-linux/2023
```

#### RHEL 10 family with SELinux Enforcing

RHEL 10 defaults to Enforcing. Run `getenforce` to confirm Enforcing on the build host, then select the profile matching the host distribution. [RHEL 10 documentation](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/10/) covers this under **Get started with SELinux → SELinux states and modes**.

| Build host | Profile ID |
| --- | --- |
| Red Hat Enterprise Linux 10 | `rhel/10` |
| AlmaLinux 10 | `almalinux/10` |
| Rocky Linux 10 | `rocky/10` |
| Oracle Linux 10 | `oracle-linux/10` |

```bash
host_profile=rhel/10
getenforce
./tools/setup-build-host.sh --host-profile "$host_profile" --plan
sudo ./tools/setup-build-host.sh --host-profile "$host_profile" --apply
```

A host already running with Enforcing and configured to start in Enforcing reports `selinux.reboot_required: false`. If setup reports `true`, reboot and reconnect. Run the readiness check as the build account and confirm `ready: true`, `selinux.mode: "Enforcing"`, and `selinux.permissive_used: false`. Review KVM, firmware, and the network backend before using an ISO.

```bash
host_profile=rhel/10
./build-iso-to-ec2-ami.sh host-check --host-profile "$host_profile"
```

Set the following top-level fields in your copy of the guest build example, substituting the actual host profile. Omitting `allow_selinux_permissive` also uses the Enforcing default.

```json
{
  "host_profile": "rhel/10",
  "allow_selinux_permissive": false
}
```

For formal EC2 acceptance on either host, check `selinux.permissive_used_in_run: false` in each new run's `host-evidence.json` and apply the guest SELinux checks. [Acceptance procedure](TESTING.md#ec2-acceptance)

### Oracle Linux 10

Use the official Oracle Linux 10.3 x86_64 full DVD. The installer uses Oracle BaseOS Latest, AppStream, and UEKR8. It selects the latest available UEK 8 with matching development RPMs and sets it as the UEFI default. Guest preparation builds ENA with Kbuild for that release. For the first EC2 login, use `cloud-user` and the EC2 SSH key. Oracle and Photon require a rebuilt ENA module and initramfs when changing their kernel. The example stops at VMDK export. `--build-only` skips host AWS CLI and account/API requirements. The guest still accesses official OS and AWS artifact endpoints during installation and preparation.

```bash
run_dir="$HOME/iso-to-ec2-ami-work"
mkdir -p "$run_dir/media"
cp config/oracle-linux-10-build.example.json "$run_dir/oracle-build.json"
tools/fetch-iso.sh --profile oracle-linux/10 \
  --output "$run_dir/media/OracleLinux-R10-U3-x86_64-dvd.iso"
vi "$run_dir/oracle-build.json"
./build-iso-to-ec2-ami.sh build --config "$run_dir/oracle-build.json" --apply --build-only
```

To create the AMI directly, omit `--build-only` after filling in the AWS settings. To publish an existing sealed VMDK, add those settings and run `publish --config FILE --apply` with the same run ID and local build inputs. The acceptance procedure covers the vendor DVD through EC2 startup and the Oracle Linux 10.3 media and release guard. [Oracle Linux 10 UEFI acceptance](TESTING.md#oracle-linux-10-uefi-acceptance)

### Azure Linux 4.0

Use the official Microsoft x86_64 ISO. The installer updates the guest from the Microsoft production repository, selects matching kernel and development RPMs, and builds ENA with DKMS. The example uses the publication settings above to register a private AMI. Add `--build-only` to stop at VMDK export.

```bash
run_dir="$HOME/iso-to-ec2-ami-work"
mkdir -p "$run_dir/media"
cp config/azure-linux-4-build.example.json "$run_dir/build.json"
tools/fetch-iso.sh --profile azure-linux/4.0 \
  --output "$run_dir/media/AzureLinux-4-x86_64.iso"
vi "$run_dir/build.json"
./build-iso-to-ec2-ami.sh build --config "$run_dir/build.json" --apply
```

Microsoft supports Azure Linux in Azure scenarios. Use this EC2 profile for workload evaluation and run the documented acceptance on the deployment account. [Azure Linux support scope](https://learn.microsoft.com/en-us/azure/azure-linux/report-issues-request-features)

On EC2, the Azure cloud-init package selects the SSH user `azureuser`. The instance uses its configured EC2 SSH public key.

The builder checks the host and inputs, installs and prepares the guest, verifies a fresh boot with NVMe, exports the VMDK, and registers the private AMI. It prints a JSON result after the AMI is available. The AWS stages can incur charges. To qualify the image on EC2, include `aws.smoke` with `aws.smoke.ssm.instance_profile_arn` and run `smoke --config FILE --apply` after registration. [AWS configuration example](config/aws.example.json)

### Photon OS 5.0

Select `photon-os/5.0` with the configuration below. The official GA Minimal x86_64 ISO is the default. The installer runs Photon Kickstart offline under UEFI. On the next boot, TDNF uses the official release and updates repositories to install the matched `linux` and `linux-devel` packages and the 38 approved OCI-derived RPM requests. Guest preparation builds ENA with Kbuild for that kernel, sets up GRUB and the NVMe-ready initramfs, and installs the AWS tools. `--build-only` stops at the sealed VMDK. To register a private AMI, fill in the AWS settings and omit `--build-only`, or use `publish --config FILE --apply` for the same run after export. [Photon configuration](config/photon-5-build.example.json) / [Photon ISO acceptance](TESTING.md#photon-os-50-iso-acceptance)

```bash
run_dir="$HOME/iso-to-ec2-ami-work"
mkdir -p "$run_dir/media"
cp config/photon-5-build.example.json "$run_dir/photon-build.json"
tools/fetch-iso.sh --profile photon-os/5.0 \
  --output "$run_dir/media/photon-minimal-5.0-dde71ec57.x86_64.iso"
vi "$run_dir/photon-build.json"
./build-iso-to-ec2-ami.sh build --config "$run_dir/photon-build.json" --apply --build-only
```

The Photon profile sets the EC2 SSH user to `photon`. The instance uses its configured EC2 SSH public key.

To use the full GA x86_64 ISO, add `--variant full` to the downloader, point `iso.path` at that file, and set `iso.sha256` to `98857f075c0d1bbb778a9a7ba1677a167b4340b0583793a3958bc938f968d0b5`. Both variants use the publisher SHA-512, the exact byte length, and a checked-in SHA-256. `--check-source` reports the checked-in Photon media lock. Use `--output FILE` to verify the ISO bytes. Photon is absent from the AWS VM Import/Export and Systems Manager supported OS tables. Validate registration, Nitro, and SSM in the deployment account. [Photon downloads](https://github.com/vmware/photon/wiki/Downloading-Photon-OS#photon-os-50-ga-binaries) / [AWS VM Import requirements](https://docs.aws.amazon.com/vm-import/latest/userguide/prerequisites.html) / [SSM supported OS](https://docs.aws.amazon.com/systems-manager/latest/userguide/operating-systems-and-machine-types.html)

### Photon OS 5.0 disk diagnostic

Download the published Photon OS 5.0 GA x86_64 Amazon image archive into the work directory below. The tool checks the full archive SHA-512, extracts its declared 8 GiB RAW member, and prepares a verified QCOW2 and a source receipt in a new output directory. Use the QCOW2 for local boot investigation. The EC2 publication workflow accepts sealed VMDK artifacts from the ISO build pipeline. [Photon OS downloads](https://github.com/vmware/photon/wiki/Downloading-Photon-OS#photon-os-50-ga-binaries) / [Disk diagnostic and acceptance](TESTING.md#photon-os-50-disk-diagnostic)

```bash
disk_dir="$HOME/iso-to-ec2-ami-work/photon"
mkdir -p "$disk_dir"
tools/prepare-disk-input.sh --profile photon-os/5.0 \
  --source "$disk_dir/photon-ami-5.0-dde71ec57.x86_64.tar.gz" \
  --out "$disk_dir/uefi-probe"
```

### Advanced recovery

Each stateful run writes a private command stderr log in its run directory once the command has passed its preflight and acquired its lock. Installer and verification serial logs are separate. Inspect these records in your work directory and remove sensitive values before sharing excerpts.

Use `plan` with the same configuration to check the ISO and host. Use `status` to read the saved run and its automation phase. For a retry from a completed checkpoint, rerun `build` with the same configuration and run ID. If installation or guest preparation was interrupted before a verified checkpoint, keep that run directory for diagnosis and use a new run ID. A manual profile can use the individual phase commands below. [Build retry contract](SPEC.md#b8-automated-build) / [Manual Azure operations](SPEC.md#b6-azure-linux-guest-preparation-and-operations) / [Caller IAM, KMS, and cleanup](config/aws-caller-policies.md)

## CI status

| Stage | Entry point | Coverage |
| --- | --- | --- |
| Local syntax, static analysis, CLI and regression | `bash tests/run-all.sh` | Bats CLI cases and existing offline regressions run without a configured AWS account |
| Signed artifacts in containers | `bash tests/oci-run-container.sh --list` | Locked fixture cases. Full runs require fixtures and an output path on a qualifying SELinux Enforcing host |
| Official guest containers | `bash tests/oci-run-guest.sh --list` | Oracle and Azure matrix. See the test guide for the Photon native OCI component observations. [Container qualification](TESTING.md#official-guest-container-qualification) |
| Image and guest qualification | EC2 build and smoke procedure | Explicit AWS execution with external evidence |

The project is at the repository sandbox stage. Version 0.18.3 includes the GNU stat 8.32 fix, jq 1.8-compatible publication checks, an updated signed Azure Linux ISO pin and VM-specific package choices. Live Nested KVM and AWS qualification require evidence for the exact tested revision. [Verification status](TESTING.md#verification-status-summary)

## ChatGPT Work and QEMU testing

In a ChatGPT Work session with a suitable Linux execution environment, ChatGPT can start QEMU virtual machines, inspect their serial output and exit status, revise scripts or profile assets, and rerun the affected phases. This requires a usable QEMU binary and enough execution time, memory, and workspace capacity. An installer run also needs compatible firmware and verified media and guest inputs. Check what is available in each session before scheduling a VM test. [Capability contract](SPEC.md#c3-chatgpt-work-qemu-validation-capability) / [QEMU preflight and test procedure](TESTING.md#chatgpt-work-qemu-validation)

On 2026-12-07 JST, the Azure Linux offline diagnostic exercised the signed ISO, fresh NVMe boot, and VMDK content comparison. A repository-backed diagnostic on 2026-12-08 JST reached the ISO package transaction. The full repository-backed build and an Oracle full-DVD boot of the selected UEK require VM acceptance. [Azure Linux diagnostic](TESTING.md#recorded-azure-linux-40-run) / [Oracle Linux 10 UEFI acceptance](TESTING.md#oracle-linux-10-uefi-acceptance)

On 2026-12-08 JST, QEMU 10.0.13 with OVMF/TCG completed Photon Minimal ISO installation and booted the pre-update disk to a `ttyS0` login from NVMe. An online preparation diagnostic stopped on repository DNS resolution. [Photon ISO acceptance](TESTING.md#photon-os-50-iso-acceptance) / [Photon disk diagnostic](TESTING.md#photon-os-50-disk-diagnostic)

Use this workflow to diagnose installer and guest boot failures or to test a new distribution profile before EC2 acceptance. The recorded executor had no `/dev/kvm`. The supported build host uses Nested KVM under the SELinux policy in the [host setup procedure](#prepare-an-ec2-build-host). AWS API behavior was covered by local mocks. Actual AMI registration and EC2 startup require the [EC2 acceptance procedure](TESTING.md#ec2-acceptance).

## Action reference

| Action | Effect |
| --- | --- |
| `presets`, `build --preset NAME --apply` | List presets or render a configuration, verify the host, acquire media and publish |
| `build --config FILE --apply` | Run the selected unattended profile through private AMI registration |
| `build --config FILE --apply --build-only` | Run the selected unattended profile through verified VMDK export |
| `profiles`, `host-profiles`, `--version`, `--help` | Show catalogs, application version, or help |
| `tools/setup-build-host.sh --host-profile ID` | Preview with `--plan` or apply build host setup with `--apply` |
| `host-plan`, `host-check` | Report package sources or check a matching local host |
| `plan`, `status`, `challenge` | Check configured inputs, read run and recorded AWS resource state, or read the last fresh-boot challenge |
| `install`, `boot`, `guest-kit` | Run the installer, boot a target disk, or build guest preparation media |
| `accept-guest`, `export` | Bind evidence to the stopped disk or create the stream-optimized VMDK |
| `publish`, `abort-upload`, `smoke` | Register the AMI, abort an incomplete owned upload, or launch a test instance |
| `tools/prepare-disk-input.sh --profile photon-os/5.0 --source FILE --out DIR` | Prepare a verified local diagnostic disk from the pinned Photon archive |

## Phase reference

| Phase | Boundary |
| --- | --- |
| Prepare | Host, profile, installation and guest assets agree |
| Install | Installer produces the target QCOW2 and guest preparation completes |
| Verify | Fresh boot challenge and guest evidence bind to the stopped disk |
| Export | VMDK conversion and integrity checks finish |
| Publish | Verified S3 object, snapshot import, and private AMI are recorded |
| Smoke | EC2 control-plane checks finish and configured SSM guest checks complete |

## Parameters

| Option | Scope |
| --- | --- |
| `--preset NAME` | Exclusive with `--config`. Supply `--work-root`, `--run-id`, `--account-id`, `--region` and `--bucket`. The second preset also requires `--parent-ami-id` and `--parent-run-id` |
| `--fetch-iso`, `--smoke` | Fetch the configured ISO (automatic for presets), or add SSM verification after publication |
| `--kvm-user NAME` | Prepare KVM and qualify EC2 and actual firmware I/O as this user on setup apply. Includes `--require-nested-cli` |
| `--verify-nested-kvm` | Add live verification as the current non-root user to `host-check` |
| `--require-nested-cli` | Host setup checks CLI support for EC2 NestedVirtualization |
| `--verify-default-kernel` | On setup apply, check the saved GRUB default against the running kernel before and after provisioning |
| `--config FILE` | Run commands. Relative JSON paths resolve from that file's directory |
| `--host-profile ID` | Host setup, `host-plan`, and `host-check`, e.g. `amazon-linux/2023` |
| `--allow-selinux-permissive` | Host setup (`--plan` and `--apply`), `host-plan`, and `host-check`. Optional for `al2023-ol10` and forbidden for `ol10-azure4`. For a file-based build, set `allow_selinux_permissive` in the top-level JSON |
| `--aws-cli-fixtures DIR` | Host setup with `--apply`. Supply the pinned AWS CLI archive and detached signature when the signed installer is needed |
| `--resume` | `install`, resume its existing target |
| `--fresh`, `--nvme` | `boot`, isolated media-free verification and optional NVMe control |
| `--evidence FILE` | `accept-guest`, console JSON payload |
| `--build-only` | Stop an unattended build after VMDK export, without host AWS CLI, credentials, or publication API calls |
| `--apply` | Required for `build`, `publish`, `abort-upload`, and `smoke` |

## Configuration

Use the [Oracle Linux 10 example](config/oracle-linux-10-build.example.json), the [Azure Linux 4.0 example](config/azure-linux-4-build.example.json), or the [Photon OS 5.0 example](config/photon-5-build.example.json) for `build`. For individual phase commands, use the [manual Azure Linux 4.0](config/azure-linux-4.example.json), [generic Linux](config/generic.example.json), or [BIOS profile](config/bios-profile.example.json) example. The host ID and guest ID are independent. The current host catalog includes Amazon Linux 2023 and 2027 public preview, RHEL 10, AlmaLinux 10, Oracle Linux 10, and Rocky Linux 10. The guest catalog provides Oracle Linux 10, Azure Linux 4.0, Photon OS 5.0, and the generic interactive profile. A catalog entry describes prerequisites and configuration. Live qualification requires evidence for the exact host and guest pair.

UEFI is the default in QEMU and EC2. A target that requires BIOS needs an explicit guest profile with QEMU BIOS, EC2 `legacy-bios`, and a nonempty `target.bios_reason`. Firmware is retained across each stage of the run.

## Self-verification

From the project directory, prepare the locked Bats-core 1.14.0 cache and run the CLI and gate cases. `builder-cli` covers seven CLI contracts, `harness-gate` covers the gate and report validation scenarios, and `regression` runs the cases in the registered regression catalog. The runner uses Bats from `PATH`. Tool preparation is a separate command.

Test filenames start with the scope and role. For example, `aws-test-release.bats` contains AWS release cases, `builder-run-cli.sh` launches the builder CLI checks, and `oci_tool_matrix.py` manages the OCI test matrix. Use the descriptive `--tier` IDs to select a local gate. [Scope prefixes and file roles](TESTING.md#scope-prefixes-and-file-roles)

```bash
bats_bin=$(python3 tests/harness_setup_bats.py --out "$HOME/.cache/iso-to-ec2-ami")
export PATH="${bats_bin:?Bats setup failed}:$PATH"
bash tests/run-all.sh --list
bash tests/run-all.sh --tier builder-cli --tier harness-gate --require-no-skips
bash tests/oci-run-container.sh --list
```

For the full local gate, prepare the signed fixtures and run `bash tests/run-all.sh --require-no-skips`. Set `ISO_AMI_TEST_REPORT_DIR` to a directory outside the checkout to retain TAP, JUnit, and stderr. Python 3 supports report validation, fixture tools, and Python components under test. See the test guide for the regression map, offline setup, individual case selection, and OCI and EC2 prerequisites. [TESTING.md](TESTING.md)

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Host check reports a blocker | Match the OS/version, confirm usable `/dev/kvm`, SELinux Enforcing, and profile-specific QEMU, firmware, and AWS CLI tools |
| Build stopped before AMI registration | Check `status` and the serial logs in the run directory. Retry from a verified checkpoint with the same settings. Use a new run ID if installation or preparation was interrupted before a checkpoint |
| Existing manual installation state cannot resume | Use the release that created the run or start the current release with a new run ID |
| Guest evidence is rejected | Use the last completed fresh boot of the same stopped disk. Capture the correct nonce and bare JSON payload |
| The disk boots in QEMU but EC2 networking is unavailable | Verify root NVMe and ENA for the booted kernel and inspect the optional SSM proof |
| S3 multipart upload is incomplete | Check `status` and reuse the same run state. Use `abort-upload --apply` to cancel an upload owned by the run |
| Strict local tests report a Bats prerequisite skip | Verify that `bats --version` prints `Bats 1.14.0` and that the verified cache's `bin` directory precedes other Bats versions on `PATH` |

## Provenance

OpenAI Codex generated this edition under user direction on December 8, 2026. It is provided "AS IS".
