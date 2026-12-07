---
doc-provenance:
  layer-1-format: 1.0.0
  layer-2-template: 1.0.0
  rendered: 2026-06-06
---
# Oracle Linux AWS AMI Builder

English | [日本語](./README.ja.md)

> 📂 Part of [`ai-generated-artifacts`](https://github.com/usui-tk/ai-generated-artifacts) → [`projects/bash-ol-aws-ami-builder/`](https://github.com/usui-tk/ai-generated-artifacts/tree/main/projects/bash-ol-aws-ami-builder)
> ⚠️ **AI-generated content** — review the source before executing. See the [repository AI-content policy](https://github.com/usui-tk/ai-generated-artifacts/blob/main/README.md) for the full disclaimer.
> 📐 **Developer specification**: [SPEC.md](./SPEC.md) (English only) — phase contract, log conventions, env property keys, and the historical pitfalls already accounted for in the current implementation.

A set of wrapper scripts that build AWS AMIs for **Oracle Linux 8, 9, or 10** (x86_64) using the official Oracle [`oracle-linux-image-tools`](https://github.com/oracle/oracle-linux/tree/main/oracle-linux-image-tools) project.

Experimental support is also provided for **Oracle Linux 7** (x86_64) — see the OL7 note at the end of [section 1](#1-repository-layout), [section 9.6](#96-oracle-linux-7-support-experimental), and the dedicated warnings in [section 10](#10-known-limitations-and-caveats).

Even more experimental support is provided for **Oracle Linux 6** (x86_64). The upstream tooling does not ship a `distr/ol6-slim/` directory at all, so this wrapper synthesizes the entire `distr/ol6-slim/` directory (four files) at runtime in addition to applying two `sed` patches. See [section 9.7](#97-oracle-linux-6-support-experimental) for the mechanism and [section 10](#10-known-limitations-and-caveats) item 8 for the caveats.

The deepest legacy target is **Oracle Linux 5** (x86_64), added on the same synthesis model as OL6 plus a **full host-supply pipeline**: EL5 has no TLS 1.2 path, so every guest package beyond the ISO (the UEK R2 kernel set, the ENA build toolchain, the EPEL5 cloud-init 0.6.3 closure, gdisk, the ENA source tarball, and the AWS CLI v2 bundle) is downloaded on the build host and delivered through the standard `provision.d` files channel. See [section 9.8](#98-oracle-linux-5-support-experimental) for the mechanism and [section 10](#10-known-limitations-and-caveats) item 9 for the caveats. **Real EL5 anaconda contact and real EC2 boots are verified (2026-07-27)**: `t2` (Xen: `xvda` root, `vif` netfront) and `c5` (Nitro: NVMe root, self-built `ena 2.12.3g` driving the NIC), with growroot expanding the 7 GB image to the full EBS volume on both device-naming schemes — see TESTING.md "Boot-E2E evidence note (2026-07-27)".

Created in response to the discontinuation of Oracle's official AMI offerings (owner ID `131827586825`) on the AWS Marketplace, with the goal of establishing an independent build and operations workflow for Oracle Linux AMIs.

> **Aligned with the AWS nested-virtualization feature (February 2026, expanded June 2026)**
> AWS supports nested virtualization on regular (non-bare-metal) EC2 instances — launched on C8i / M8i / R8i in February 2026 and expanded in June 2026 to the -id/-flex variants, X8i, the C7i / M7i / R7i generation (plus C7i-flex / M7i-flex), and I7i. This guide **recommends building on M8i-class instances as the primary path** (R8i for parallel multi-AMI builds). This removes the need for bare-metal instances (`.metal`) and brings the cost down to **approximately 1/18 of the previous approach** (Tokyo on-demand, measured 2026-08).

---

## ⚠️ Disclaimer (read before running)

**USE AT YOUR OWN RISK.** These scripts are provided "AS IS" without warranty of any kind, express or implied. The authors and contributors are not liable for any damages, data loss, unintended cloud spend, account suspension, or any other problems — direct or indirect — that may arise from using, modifying, or distributing these scripts.

By running these scripts, you acknowledge that:

* You are solely responsible for verifying that your use complies with **Oracle's End User License Agreement** for Oracle Linux, **AWS's Service Terms** (especially for VM Import/Export and EC2), and any applicable laws or regulations.
* The scripts will **invoke `sudo`** on the build host to install KVM/libvirt and modify ACLs on directories under `${WORKSPACE}`. You will review what is installed (Phase 1) and consent to those changes.
* The scripts will **incur AWS charges**: EC2 instance hours on the builder, EBS snapshot storage for the imported image, and S3 storage for the staged VMDK. **You are responsible for monitoring and cleaning up these resources.**
* `import-snapshot` and `register-image` calls will create **persistent AWS resources** (EBS snapshots and AMIs). Deletion is your responsibility — orphaned snapshots are a common source of unexpected AWS bills.
* You will review the script source code (or the [SPEC.md](./SPEC.md) specification) before running it in any environment.
* The build process modifies kernel-level features on the **temporary inner VM** only — your build host is not modified beyond the package installation in Phase 1 and the ACL adjustments in Phase 2. Even so, the build host is best treated as **ephemeral** (a dedicated EC2 instance is ideal).

Operate these tools considerately. **Always prefer official Oracle-distributed AMIs when they exist.** This repository targets the narrow case where Oracle does not publish AMIs for the desired release on the AWS Marketplace and you are willing to operate self-built AMIs on your own AWS account.

---

## Why this script exists

AWS Marketplace publishes official AMIs for some Oracle Linux
releases (notably OL 8.x and 9.x), but coverage is partial: OL 6 /
7 / 10 are either absent, unmaintained, or behind paid Marketplace
listings. Operators who need self-built AMIs — for compliance, for
testing cross-version upgrades, or for early access to a release
before Oracle publishes the Marketplace AMI — must bridge that gap
themselves. Oracle's official `oracle-linux-image-tools` (the
canonical upstream builder) requires a working KVM host plus careful
glue work to land the resulting raw image as an AMI in your AWS
account.

`build-ol-aws-ami.sh` automates the entire 9-phase pipeline:
build-host prerequisites (KVM/libvirt), workspace ACL bootstrap,
Oracle upstream clone, version-specific runtime patches (OL 6 / OL
7), `build-image.sh` invocation, post-build conversion to streamable
VMDK, S3 staging, EC2 `import-snapshot`, and `register-image`. A
single env-properties file (`env.properties.aws-ol{6,7,8,9,10}`)
parameterises everything; re-running on a different OL release is a
one-file change.

### Suitable for

- **Operators who need an OL release not yet on AWS Marketplace**
  (currently OL 6, OL 7 retirement-window, OL 10 early)
- **Build-host hosting** on a dedicated EC2 instance with nested
  virtualization (M8i family) or on an on-premises KVM host
- **Compliance and audit scenarios** where a self-built AMI is
  preferred over a Marketplace blob the operator did not produce

### Out of scope

- **Daily-driver AMI production for releases Oracle already
  publishes** on AWS Marketplace (always prefer the official AMI)
- **Non-AWS targets** (Azure, GCP, OCI — the import flow is
  AWS-specific via `import-snapshot` + `register-image`)
- **Air-gapped builds** (the build host needs internet access for
  Oracle upstream clone, package repos, and AWS API)
- **Multi-tenant build hosts** (the wrapper invokes `sudo` and
  modifies workspace ACLs on the build host)

### Reader's roadmap

- For a **first-time operator**, read the Disclaimer above and start
  at section 5 (Initial Setup) and section 6 (Running a Build).
- For **environment selection** (M8i nested virt vs on-prem KVM, OL
  version coverage matrix), see section 3 (Choosing a Builder
  Environment).
- For **review of internal behaviour** (the 9 phases, error-resilience
  strategy, ACL bootstrap, OL6 runtime synthesis), see
  [`SPEC.md`](./SPEC.md) Part A and Part B.
- For the **repository-wide LLM-agent operating guide** (governance
  hierarchy, ground-truth extraction, Doc-Touching Matrix, Part A
  inheritance rule, anti-patterns), see
  [`AGENTS.md`](https://github.com/usui-tk/ai-generated-artifacts/blob/main/AGENTS.md) at the repository root. Note
  that this script's `SPEC.md` Part A serves as the **canonical
  inheritance source for sibling Bash / AWS scripts** in this
  repository — the parallel role to the canonical PowerShell SPEC
  at [`projects/powershell-download-speakerdeck-oracle4engineer/SPEC.md`](../powershell-download-speakerdeck-oracle4engineer/SPEC.md).

---

## 1. Repository Layout

| File | Purpose |
|------|---------|
| `build-ol-aws-ami.sh` | Main build orchestrator. Runs the entire pipeline (prep through AMI registration) in nine phases. Version-agnostic — pick the target OL version via `--env`. |
| `env.properties.aws-ol10` | Build parameters for **Oracle Linux 10** (x86_64). The target update release is pinned solely by `ISO_URL` inside the template. |
| `env.properties.aws-ol9` | Build parameters for **Oracle Linux 9** (x86_64). The target update release is pinned solely by `ISO_URL` inside the template. |
| `env.properties.aws-ol8` | Build parameters for **Oracle Linux 8 Update 10** (x86_64). |
| `env.properties.aws-ol7` | Build parameters for **Oracle Linux 7 Update 9** (x86_64) — **experimental / deprecated upstream**. See sections 9.6 and 10 for important caveats. |
| `env.properties.aws-ol6` | Build parameters for **Oracle Linux 6 Update 10** (x86_64) — **experimental / not shipped upstream**. Boots on Intel and AMD ≤ Zen2 (`c5a`) instance generations only — the frozen UEK4 kernel panics on AMD Zen3+ (measured 2026-07-18). See sections 9.7 and 10 for important caveats. |
| `env.properties.aws-ol5` | Build parameters for **Oracle Linux 5 Update 11** (x86_64) — **deepest legacy / not shipped upstream / real-boot E2E verified 2026-07-27** (`t2` Xen + `c5` Nitro; sosreport-backed). Full host-supply model (no in-guest network on EL5); the operator-measured SHA256 `ISO_CHECKSUM` is recorded in the template (2026-07-19; mirror-MD5 cross-checked — the media is terminal, so the value is permanent). See sections 9.8 and 10 for important caveats. |
| `setup-vmimport-role.sh` | One-time setup script that creates the `vmimport` IAM service role for AWS VM Import/Export. |
| `install-ena-driver.sh` | Self-contained script that builds and installs a pinned (OL6 → 2.9.1, OL7 → 2.17.2) or latest-resolved (OL8/9/10 — see SPEC B.9) Amazon ENA driver via DKMS, and states the ENA Express readiness of the installed module. Installs its own deps (EPEL, gcc/make, dkms, `kernel-uek-devel`) and can be run **standalone on a stock OL instance** for validation, or injected into the guest's AWS provisioning by Phase 3 when the ENA build is enabled (the default on **OL6–OL10** — ENA Express generation; OL8/9/10 receive the host-resolved amzn-drivers latest via `ENA_DRIVER_VERSION`, real AMI boot with the OL8/9/10 self-built driver was E2E-verified on 2026-07-13: `ethtool -i` = `2.17.2g` on real EC2 — see SPEC B.3.4 / TESTING.md). Additionally supports **OL5 (UEK R2 / `el5uek`)**: plain `make` only (no DKMS), host-pre-provisioned toolchain/headers/source (EL5 has no in-OS TLS 1.2 path), and the proven `el5uek` shim set applied and recorded per build — build-test proven and now wired into the OL5 AMI build path (Phase 3 host-stages the toolchain and source; see section 9.8) — see SPEC B.9 (OL5) and D.29. |
| `install-ssm-agent.sh` | Self-contained script that installs the Amazon SSM Agent RPM and enables it for boot (OL6-OL10 → `latest`; OL6 was pinned until 2026-07-13, re-pin policy in SPEC B.11). Fetches the RPM with `curl` and installs via `rpm -Uvh` (sidesteps the EL6 yum-over-HTTPS quirk); can be run **standalone** for the install+run test matrix (`tests/ssm/`), or injected into the guest's AWS provisioning by Phase 3 when the SSM install is enabled (the default). OL5 is a **measured exclusion** (unlike ENA/AWS CLI v2): the entire AWS-supported band is walled at both the package-install layer (xz/sha256 rpmlib vs EL5 rpm 4.4) and the kernel layer (triple-attested 3.2 floor vs terminal el5uek) — see SPEC D.31. |
| `install-awscli.sh` | Self-contained script that installs AWS CLI v2 (OL6 → pinned `2.17.51`, OL7/OL8 → `latest`) and excludes the OL-repo `awscli` (v1) via versionlock. Unzips the self-contained v2 bundle and installs it with the bundle's own `aws/install`; can be run **standalone** for the install+run test matrix (`tests/awscli/`), or injected into the guest's AWS provisioning by Phase 3 when the AWS CLI install is enabled (the default, OL6/OL7/OL8 — OL9/OL10 use their default package manager). Additionally supports **OL5** (ceiling pin 2.17.51 = the OL6 pin, measured same glibc-wall reason; bundle host-pre-staged — EL5 has no in-OS TLS 1.2 path) — install-test proven and now wired into the OL5 AMI build path (Phase 3 host-stages the bundle zip; see section 9.8) — see SPEC B.12 (OL5) and D.30. |
| `README.md` | End-user documentation (English, baseline). |
| `README.ja.md` | End-user documentation (Japanese). |
| `SPEC.md` | Developer specification (English) — phase contract, log conventions, design decisions. |

---

## 2. End-to-End Flow

```
[Builder EC2 (M8i family, nested-virt enabled)]    [AWS]
      │                                              │
      │ (1) Download ISO                             │
      │ (2) Install OS via virt-install              │
      │     (run OL10 as L2 inside KVM L1)           │
      │ (3) Provision via virt-customize             │
      │ (4) Produce VMDK                             │
      │                                              │
      ├─── (5) aws s3 cp ─────────────────────►   S3 Bucket
      │                                              │
      ├─── (6) import-snapshot ───────────────►   EBS Snapshot
      │                                              │
      └─── (7) register-image ────────────────►   AMI ready
```

---

## 3. Choosing a Builder Environment

`oracle-linux-image-tools` relies on KVM/libvirt, so the build host must expose CPU virtualization extensions (Intel VT-x / AMD-V). You have **three options**.

### 3.1 Recommended: a nested-virtualization-capable AWS EC2 instance family

Since February 2026, AWS supports **nested virtualization** on regular (non-bare-metal) EC2 instances; the June 2026 expansion broadened the capable list to 16 Intel families. This lets you run the builder on inexpensive instances like `m8i.xlarge`.

| Item | Detail |
|------|--------|
| Supported instances | C8i, C8i-flex, C8id / M8i, M8i-flex, M8id / R8i, R8i-flex, R8id / X8i / C7i, C7i-flex / M7i, M7i-flex / R7i / I7i (AWS User Guide list as of 2026-08) |
| Architecture | x86_64, Intel only (8i generation = Intel Xeon 6; 7i generation = 4th Gen Intel Xeon, Sapphire Rapids). Graviton is not supported. |
| Regions | All commercial regions (including Tokyo `ap-northeast-1`) and AWS GovCloud (US) |
| Extra cost | **None** — nested virtualization itself adds no charge on top of the instance price |
| Recommended size (single build) | `m8i.xlarge` (4 vCPU / 16 GB) — meets `oracle-linux-image-tools` defaults |
| Recommended size (parallel multi-AMI builds) | `r8i.xlarge` / `r8i.2xlarge` (4 / 8 vCPU, 32 / 64 GB) — memory-optimized; the operationally proven choice when building several majors concurrently (each build hosts its own guest VM, so memory is the binding constraint) |
| Cheapest capable option | `c7i-flex.xlarge` / `m7i-flex.xlarge` — see section 7 (flex families use a baseline/burst CPU model; the build is I/O-bound, so this is not a practical concern) |

**Launch example:**
```bash
aws ec2 run-instances \
  --image-id <Oracle Linux 9-based AMI ID> \
  --instance-type m8i.xlarge \
  --cpu-options "NestedVirtualization=enabled" \
  --key-name your-keypair \
  --security-group-ids sg-xxxxx \
  --subnet-id subnet-xxxxx \
  --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":60,"VolumeType":"gp3"}}]' \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=ol10-builder}]' \
  --region ap-northeast-1
```

> Important: You must specify `--cpu-options "NestedVirtualization=enabled"` **at launch time**, or stop the instance later and enable it via `modify-instance-cpu-options`.

### 3.2 Alternative 1: AWS EC2 `.metal` instances

The legacy approach without using nested virtualization. More expensive than M8i but a reliable fallback.

| Item | Detail |
|------|--------|
| Supported instances | `c5n.metal`, `m5.metal`, `c6i.metal`, `m6i.metal`, `i3.metal`, etc. |
| Price | Roughly $4–$5 / hour (Tokyo region, on-demand) |
| Pros | KVM works out of the box, no configuration needed |
| Cons | Expensive, unsuitable for frequent builds |

### 3.3 Alternative 2: On-premises KVM host

If you already have a KVM-capable Linux host on premises, the build runs there with no AWS compute cost. Be mindful of bandwidth when uploading the resulting VMDK to AWS.

### 3.4 Common Requirements

| Item | Requirement |
|------|-------------|
| OS | **Latest two generations only** (older releases are refused at Phase 1). dnf family: OL / RHEL / Rocky / AlmaLinux / CentOS Stream **10 or 9**, Fedora **44 or 43**. apt family: Ubuntu **26.04 or 24.04 LTS**, Debian **13 or 12**. See [SPEC B.6](./SPEC.md) for the full package matrix and the reference-only refusals (e.g. Ubuntu 22.04, OL / RHEL 8 and older). |
| Architecture | **x86_64** (must match the target AMI architecture) |
| Memory | 8 GB or more (allocated to the build VM) |
| Disk | At least **30 GB free** in the workspace |
| Network | HTTPS reachability to `yum.oracle.com` and `github.com` |
| Privileges | A regular user with sudo. Direct execution as `root` is not allowed. |

---

## 4. Enabling Nested Virtualization (capable families only)

### 4.1 Enable at launch

```bash
aws ec2 run-instances \
  --instance-type m8i.xlarge \
  --cpu-options "NestedVirtualization=enabled" \
  ...(other options)
```

### 4.2 Enable on an existing (stopped) instance

```bash
INSTANCE_ID=i-xxxxxxxxxxxxx
REGION=ap-northeast-1

# Stop the instance
aws ec2 stop-instances --instance-ids ${INSTANCE_ID} --region ${REGION}
aws ec2 wait instance-stopped --instance-ids ${INSTANCE_ID} --region ${REGION}

# Enable nested virtualization
aws ec2 modify-instance-cpu-options \
  --instance-id ${INSTANCE_ID} \
  --region ${REGION} \
  --nested-virtualization enabled

# Start the instance
aws ec2 start-instances --instance-ids ${INSTANCE_ID} --region ${REGION}
```

### 4.3 Verify nested virtualization

After SSH'ing into the builder EC2 instance:

```bash
# Check CPU virtualization flags (should include "vmx")
grep -E '(vmx|svm)' /proc/cpuinfo | head -n 1

# Confirm /dev/kvm exists
ls -l /dev/kvm

# Verify from the AWS side (requires ec2:DescribeInstances)
aws ec2 describe-instances --instance-ids ${INSTANCE_ID} --region ${REGION} \
  --query 'Reservations[0].Instances[0].CpuOptions.NestedVirtualization'
# -> Returns "enabled" if successfully configured
```

### 4.4 List supported instance types in your region

```bash
aws ec2 describe-instance-types \
  --filters "Name=processor-info.supported-features,Values=nested-virtualization" \
  --query "sort(InstanceTypes[].InstanceType)" \
  --region ap-northeast-1
```

---

## 5. Initial Setup

### 5.1 Obtain the repository

```bash
git clone <your repository hosting these scripts> ol-aws-ami-builder
cd ol-aws-ami-builder
chmod +x build-ol-aws-ami.sh setup-vmimport-role.sh
```

### 5.2 Configure the AWS CLI

```bash
aws configure
aws sts get-caller-identity
```

Minimum IAM permissions required:
- `s3:CreateBucket`, `s3:PutObject`, `s3:GetObject`, `s3:HeadBucket`
- `iam:CreateRole`, `iam:PutRolePolicy`, `iam:GetRole`
- `ec2:ImportSnapshot`, `ec2:DescribeImportSnapshotTasks`, `ec2:RegisterImage`
- `ec2:CreateTags`, `ec2:DescribeImages`, `ec2:DescribeSnapshots`

### 5.3 Create the vmimport IAM role (one-time)

```bash
./setup-vmimport-role.sh my-oracle-linux-ami-import-bucket
```

This role is required by AWS VM Import/Export to read the staged VMDK from S3. Run this **only once per AWS account**. The bucket name above matches the `S3_BUCKET` value shared by every `env.properties.aws-ol{N}` template in this directory, so the single role covers builds for OL5 / OL6 / OL7 / OL8 / OL9 / OL10 alike. The `S3_KEY_PREFIX` in each env file (e.g. `ol10-ami-import`) keeps the per-version VMDKs isolated within the bucket.

### 5.4 Edit the environment file

Pick the env template that matches your target Oracle Linux version:

```bash
# Oracle Linux 10 (update release pinned by ISO_URL in the template)
cp env.properties.aws-ol10 env.properties.local

# Oracle Linux 9 (update release pinned by ISO_URL in the template)
cp env.properties.aws-ol9 env.properties.local

# Oracle Linux 8 Update 10
cp env.properties.aws-ol8 env.properties.local

# Oracle Linux 7 Update 9 (experimental — see 9.6 and section 10)
cp env.properties.aws-ol7 env.properties.local

# Oracle Linux 6 Update 10 (experimental — see 9.7 and section 10)
cp env.properties.aws-ol6 env.properties.local

vi env.properties.local
```

The script auto-detects the OL major and update version from `ISO_URL`, so switching versions is just a matter of using a different env file (or editing `ISO_URL` to point at a different release).

**Minimum settings to update:**

| Parameter | Example |
|-----------|---------|
| `WORKSPACE` | `/tmp/ol10-build-ws` (default — universally accessible by the qemu user; switch to `/var/tmp/ol10-build-ws` if `/tmp` is tmpfs and too small) |
| `S3_BUCKET` | `my-oracle-linux-ami-import-bucket` (shared across all OL versions; must match `setup-vmimport-role.sh`) |
| `AWS_REGION` | Leave empty for auto-detection via EC2 IMDSv2/v1 (falls back to `ap-northeast-1` outside EC2). Set explicitly to override. |
| `UPDATE_TO_LATEST` | Defaults to `yes` — runs `dnf/yum update` inside the guest after install, addressing kernel and userspace CVEs published after the ISO date. Override with `security` or `no` only when you understand the trade-off. |
| `DISK_SIZE_GB` | Defaults to `7` (uniform across OL6-10, aligned with Oracle's own AWS AMIs; OL5 uses `10` — the host-staged artifact set is larger and EL5 has no growpart, so growth is handled by the baked one-shot `ol-aws-growroot` + cloud-init `resizefs` instead). The root partition auto-grows and `cloud-utils-growpart` is baked in, so instances launched with a larger EBS volume expand automatically — this is a floor, not a ceiling. See SPEC B.3.4. |
| `LINUX_FIRMWARE` | `no` in the OL8 template only. Removes the bulk `linux-firmware` **before the in-guest update** so the `UPDATE_TO_LATEST` transaction fits the 7 GB root (EL8's firmware is uniquely uncompressed, ~1.9 GB installed, and otherwise overflows it). Build-time headroom knob: the booted 2026-07-13 images were observed to carry `linux-firmware` again via the later provisioning flow (functionally benign); `linux-firmware-core` stays either way. See SPEC B.3.4. |
| `AMAZON_TIME_SYNC` | Defaults to `no` (time configuration is left to the AMI's end user). Set `yes` — or pass `--enable-amazon-time-sync` — to prefer the link-local Amazon Time Sync Service (`169.254.169.123`) in the guest. |
| `ENA_DRIVER_VERSION` | Optional user pin (emergency lever; leave unset normally). A concrete `x.y.z` becomes the highest-priority self-built ENA driver version on every OL major — it enters the AMI name AND the guest build, so identity and artifact stay in lock-step. Unset = installer pin (OL6/7) → amzn-drivers latest (OL8-10) → fallback pin. |
| `AMI_NAME` | Optional; auto-generates with timestamp if unset |

---

## 6. Running a Build

### 6.1 Standard run (full pipeline)

```bash
./build-ol-aws-ami.sh --env env.properties.local
```

Expected total time: **40–90 minutes** (depends on bandwidth and instance performance).

| Phase | Description | Approximate time |
|-------|-------------|------------------|
| 0 | Preflight checks | A few seconds |
| 1 | Install KVM and other prerequisites | 2–5 min (first run only) |
| 2 | Grant qemu user traverse ACL on the workspace path | A few seconds |
| 3 | Clone the repository | A few seconds |
| 4 | Resolve ISO checksum / generate env file | A few seconds |
| 5 | Build the VMDK (`virt-install` runs the OS installer) | **20–40 min** |
| 6 | Upload to S3 | 2–10 min |
| 7 | `import-snapshot` (creates EBS snapshot) | **10–30 min** |
| 8 | `register-image` (registers the AMI) | Less than 1 min |

### 6.2 Execution modes

| Option | Use case |
|--------|----------|
| `--skip-prereq` | Skip KVM package installation (Phase 1). Useful for re-runs. |
| `--build-only` | Run through Phase 6 (VMDK build + Nitro readiness check), then stop before the AWS import phases (7–9). Run the AWS import separately. Equivalent to `--skip-aws-import`. |
| `--skip-aws-import` | Skip Phases 7–9 (equivalent to `--build-only`). |
| `--skip-ena-driver` | Do **not** build/install the Amazon ENA driver in the guest. The default builds it on OL5-OL10 (AWS-optimized, ENA-Express-capable AMI; Nitro v4+/ENAv3); this switch produces a pure, unmodified OL AMI. |
| `--skip-ssm-agent` | Do **not** install the Amazon SSM Agent in the guest. The default installs and boot-enables it (OL6-OL10), so the AMI is AWS SSM Run Command compliant out of the box; this switch leaves the agent out. OL5 is a **measured exclusion** (SPEC D.31): the agent is forced off there regardless of this switch and the AMI name never carries an ssm marker. |
| `--skip-awscli` | Do **not** install AWS CLI v2 in the guest. The default installs it on OL5/OL6/OL7/OL8 (the standard CLI, since AWS CLI v1 is increasingly unsupported) and excludes the v1 package via versionlock; this switch leaves it out. OL9/OL10 are out of scope (they install AWS CLI v2 from their default package manager) and unaffected by this switch. |
| `--enable-amazon-time-sync` | **OPT-IN (default OFF).** Configure the link-local Amazon Time Sync Service (`169.254.169.123`) as the *preferred* guest time source (chrony on OL7-OL10, ntpd on OL6), keeping the distribution pool as fallback. By default the builder leaves time configuration to the end user of the AMI. Equivalent to `AMAZON_TIME_SYNC="yes"` in the env file. |
| `--imds-support <mode>` | IMDS support baked into the AMI: `default` (IMDSv1+v2, `HttpTokens=optional`) or `v2.0` (IMDSv2-required, **OL7+ only**). Default `default`. OL6 + `v2.0` is rejected (its cloud-init 0.7.5 cannot use IMDSv2), and OL5 + `v2.0` likewise (its cloud-init 0.6.3 speaks plain IMDSv1 only). |
| `--log-file <path>` | Write the full run log here. Default: `${WORKSPACE}/build-ol-aws-ami-YYYYMMDD-hhmmss.log` (console output is mirrored to the file either way; the file is ANSI-stripped). |
| `--debug` | Also print `[DEBUG]` lines to the console (they are always written to the log file regardless). |

In addition to the switch-controlled components above, every AMI bakes in the `sos` package (sosreport tooling) via the kickstart — OL6 through its wrapper-synthesized kickstart, OL7-10 through the `sos-package` kickstart patch — so a diagnostic `sosreport` can be produced out of the box on any instance (always on; no switch).

Every build also records **upstream provenance** and self-checks its patched artifacts before installing. The upstream `oracle-linux` tools are tracked at their latest commit by design; as the compensating control, each run logs the exact upstream HEAD (`[OLAWS-UPSTREAM01]`) and writes `${WORKSPACE}/upstream-provenance.txt` (upstream SHA/date/subject, the applied wrapper patch markers, and the sha256 of every patched artifact), then runs a Phase-3 exit gate (`[OLAWS-P3GATE01]`) that validates the actually patched kickstart and provisioning scripts on the build host — a mis-applied patch or an unexpected upstream shape change fails in seconds with a precise finding (and the provenance file for reproduction) instead of tens of minutes later inside the installer.

At the end of Phase 5 every build prints a **build evidence report** into the console log (and so into the `--log-file`): the in-guest facts that upstream copies out to the VM directory on the build host — the directory's files with sizes (`[OLAWS-EVID01]`), the default kernel and the `kernel*` packages left in the image (`[OLAWS-EVID02]`), the repositories (`[OLAWS-EVID03]`), on OL8–OL10 the ENA installer's boot-default record (`[OLAWS-ENA03]`), and an excerpt of the in-guest log `builder.log` (`[OLAWS-EVID04]`: upstream's step messages, the kickstart's kernel lines and this project's hook lines). In-guest lines appear verbatim as `[GUEST] [<file>] …`. The evidence therefore survives after the build host is deleted. Set the wrapper key `BUILD_EVIDENCE` (environment or env file) to `full` to print every `builder.log` line, or to `off` to skip the report; the default is `summary`. When `build-image.sh` fails after the in-guest step, the same report is printed before the run stops.

### 6.3 Phase 0 self-diagnosis

Phase 0 inspects the runtime environment and emits targeted guidance when something is wrong.

**Case A: An M8i-family instance with nested virtualization currently disabled**
```
2026-06-08 07:32:35 [ERROR] CPU virtualization extensions are NOT exposed on this EC2 host
2026-06-08 07:32:35 [INFO]  Detected instance type: m8i.xlarge
2026-06-08 07:32:35 [WARN]  [Case A] m8i supports nested virtualization, but the feature is currently disabled.
2026-06-08 07:32:35 [INFO]  Action: enable nested virtualization on this instance.
2026-06-08 07:32:35 [INFO]    aws ec2 stop-instances --instance-ids i-xxxxx --region ap-northeast-1
2026-06-08 07:32:35 [INFO]    aws ec2 modify-instance-cpu-options ...
```

**Case B: Running on an instance family that does not support nested virtualization**
```
2026-06-08 07:32:35 [WARN]  [Case B] m5 does NOT support nested virtualization.
2026-06-08 07:32:35 [INFO]  Option 1 (recommended): Use a nested-virtualization-capable instance
2026-06-08 07:32:35 [INFO]    (C8i/M8i/R8i incl. -id/-flex, X8i, C7i/M7i/R7i, C7i-flex/M7i-flex, I7i)
2026-06-08 07:32:35 [INFO]  Option 2: Switch to a bare-metal instance
```

**Case C: A bare-metal instance that has /dev/kvm missing**
```
2026-06-08 07:32:35 [WARN]  [Case C] m5.metal is bare metal but /dev/kvm is unavailable.
2026-06-08 07:32:35 [INFO]  Action:
2026-06-08 07:32:35 [INFO]    1) Check whether the kvm module is loaded: lsmod | grep kvm
2026-06-08 07:32:35 [INFO]    2) If not loaded, load it manually: sudo modprobe kvm-intel
```

This automation **minimizes the trial-and-error of first-time setup**.

---

## 7. Cost Comparison

Tokyo region on-demand pricing (Linux / Shared tenancy), assuming roughly one hour per build. Prices measured from the AWS Price List API on **2026-08-21** — always check current pricing, as these drift.

| Approach | Builder | Hourly | Per build | 4 builds/mo | 30 builds/mo |
|----------|---------|--------|-----------|-------------|--------------|
| **Recommended: M8i + nested virt** | `m8i.xlarge` | $0.273/h | **$0.27** | $1.09 | **$8.20** |
| Cheapest capable: 7i-flex | `c7i-flex.xlarge` | $0.214/h | $0.21 | $0.85 | $6.41 |
| **Parallel multi-AMI builds: R8i** | `r8i.xlarge` (32 GB) | $0.335/h | $0.34 | $1.34 | $10.06 |
| Parallel multi-AMI builds: R8i | `r8i.2xlarge` (64 GB) | $0.670/h | $0.67 | $2.68 | $20.11 |
| Recommended: C8i (compute-heavy) | `c8i.2xlarge` | $0.472/h | $0.47 | $1.89 | $14.16 |
| Legacy: bare metal | `c5n.metal` | $4.896/h | $4.90 | $19.58 | $146.88 |
| Legacy: bare metal | `m5.metal` | $5.952/h | $5.95 | $23.81 | $178.56 |

**At 30 builds per month, you save approximately $138/month** compared to the bare-metal approach (m8i.xlarge vs c5n.metal). The pricing easily supports CI/CD pipeline integration. For memory-per-dollar, the R8i family is the strongest capable option — the same 32 GB costs about 39% less on `r8i.xlarge` than on `m8i.2xlarge` — which is why R8i is the operationally preferred family for concurrent multi-major builds.

---

## 8. Verifying the AMI

### 8.1 List your AMIs

```bash
aws ec2 describe-images \
  --owners self \
  --filters "Name=tag:OS,Values=OracleLinux10U*" \
  --query 'Images[*].[ImageId,Name,CreationDate,BootMode]' \
  --output table
```

Every AMI the script registers carries an `OS` tag of the form `OracleLinux<major>U<update>` (for example, an OL10 build from the `OracleLinux-R10-U<N>` ISO is tagged `OracleLinux10U<N>`). The `*` wildcard matches every update release of that major, so the command keeps working unchanged when the template moves to a newer ISO; replace `*` with a specific update number to narrow the list.

### 8.2 Smoke test by launching an instance

```bash
AMI_ID=ami-xxxxxxxxxxxxx
KEY_PAIR=your-keypair
SG_ID=sg-xxxxxxxx
SUBNET_ID=subnet-xxxxxxxx

aws ec2 run-instances \
  --image-id "${AMI_ID}" \
  --instance-type t3.small \
  --key-name "${KEY_PAIR}" \
  --security-group-ids "${SG_ID}" \
  --subnet-id "${SUBNET_ID}" \
  --metadata-options "HttpTokens=required,HttpEndpoint=enabled" \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=ol10-test}]'
```

SSH login:
```bash
ssh -i your-keypair.pem ec2-user@<public-ip>
```

cloud-init deploys your public key under the `ec2-user` account on first boot.

---

## 9. Key Design Decisions (summary)

> **Full rationale** for every design choice — phase numbering, log conventions, env property auto-detection, AWS quirks — lives in [SPEC.md](./SPEC.md) (English only). The summary below highlights the points most relevant to operators; refer to SPEC for the historical context (Part D) behind each.

### 9.1 `import-snapshot` + `register-image` over `import-image`

The two-step flow (`import-snapshot` to create the EBS snapshot, then `register-image` to attach AMI attributes) gives explicit control over `BootMode`, ENA, NitroTPM, and IMDS settings. `import-image` is convenient but relies on AWS auto-detecting the OS, and newer Oracle Linux releases may not yet appear in AWS's supported-OS list. See SPEC §B.1 for which `register-image` flags are unconditional vs. conditional.

### 9.2 ENA / NVMe drivers in the resulting AMI

The `cloud=aws` target of `oracle-linux-image-tools` bundles the Amazon ENA driver and `cloud-init` into the image. The OL8/9/10 kernels (UEK or RHCK) ship `ena` and `nvme` modules natively, so no extra driver injection is required for full Nitro-instance compatibility.

### 9.3 `BOOT_MODE_BUILD = "bios"` (mandatory for AWS)

Oracle's upstream `bin/build-image.sh` enforces `BOOT_MODE=bios` for AWS targets and rejects `uefi` or `hybrid`. The resulting AMI is registered as `legacy-bios`. This is the **only** working combination today — see SPEC §D.4 for the discovery history. The AMI boots on every Nitro instance type; the trade-off is that NitroTPM and UEFI Secure Boot cannot be enabled.

### 9.4 cloud-init / ec2-user

**EC2 login user.** Every AMI this builder produces — OL6, OL7, OL8, OL9, OL10 — uses **`ec2-user`** as the first-boot login account (SSH key only; password and root login are disabled). Connect with:

```
ssh -i your-keypair.pem ec2-user@<public-ip>
```

**Who decides the name (authority and precedence).** The login user is cloud-init's `system_info.default_user.name`, resolved at first boot from three layers, lowest to highest precedence:

1. **OS package default** — the Oracle Linux `cloud-init` RPM ships `/etc/cloud/cloud.cfg` with `default_user.name: cloud-user`. This is the distro package's value, **not** this project's.
2. **Upstream image-tools** — `oracle-linux-image-tools`' `cloud/aws` provisioning writes the drop-in `/etc/cloud/cloud.cfg.d/90_ol.cfg` with `name: ${CLOUD_USER}`. cloud-init merges `cloud.cfg.d` drop-ins over the base `cloud.cfg` with the drop-in taking precedence, so this **overrides** the package default.
3. **This builder** — every `env.properties.aws-ol{N}` template sets `CLOUD_USER="ec2-user"`, so layer 2 resolves to `ec2-user`. The deciding entity for the effective login name is therefore **this project's env templates**.

**Default user is unified to `ec2-user` across all versions.** Treat `ec2-user` as the single, canonical login account for every OL version; do not rely on `cloud-user`, which is never the operative account. The literal string `cloud-user` may still appear, inert, in the package's `/etc/cloud/cloud.cfg` (it is overridden per layer 2). On OL6 this builder's provisioning hook additionally (a) removes the `systemd-journal` group from the default user — that group exists only on systemd distros (OL7+), and its presence makes cloud-init's `useradd` fail so that no login account is created (see SPEC D.26) — and (b) rewrites that inert `cloud-user` string to `ec2-user`, so an operator inspecting the built image sees a consistent name. OL7-10 obtain `ec2-user` through layers 1-3 unchanged.

### 9.4a Shared `S3_BUCKET` across versions

Every `env.properties.aws-ol{N}` template ships with `S3_BUCKET="my-oracle-linux-ami-import-bucket"`, so a single bucket and a single `vmimport` IAM role (created by `./setup-vmimport-role.sh my-oracle-linux-ami-import-bucket`) cover builds for every OL version. The per-version `S3_KEY_PREFIX` (e.g. `ol10-ami-import`) keeps each build's staged VMDK isolated within the bucket.

### 9.4b Dynamic `AWS_REGION` resolution

Every env template ships with `AWS_REGION=""`. When empty, the wrapper resolves the region at `load_env` time via the following chain:

1. **IMDSv2** — token-based call to `http://169.254.169.254/latest/meta-data/placement/region`.
2. **IMDSv1** — token-less GET to the same endpoint, used only when the IMDSv2 PUT call to obtain a token fails (typical on legacy hosts where `HttpTokens` is set to `disabled`, or in network-restricted setups).
3. **Fallback constant `ap-northeast-1`** — used when neither IMDS path returns a value, which is the normal case for on-premises KVM build hosts.

Each curl call is capped at 2 seconds (`--max-time 2`), so a non-EC2 host adds at most ~4 seconds to startup. The chosen value and its source are logged at the top of every build: `AWS_REGION = us-east-1 (source: imdsv2)`.

To pin a specific region regardless of where the build runs, set `AWS_REGION="ap-northeast-1"` (or another region) in your `env.properties.local`.

### 9.4c `UPDATE_TO_LATEST` and kernel-level CVE remediation

Every env template ships with `UPDATE_TO_LATEST="yes"`. The setting flows through Phase 4 into the upstream `distr/ol{N}-slim/provision.sh` `distr::configure` routine, which runs `dnf update -y` (OL8/9/10) or `yum update -y` (OL6/7) inside the guest after the ISO-based install completes. Without this step the resulting AMI would ship only the packages bundled on the ISO, missing every kernel and userspace fix published afterwards — a meaningful exposure for OL10 in particular, where Linux kernel CVEs continue to surface frequently. Operators who explicitly do not want post-ISO updates (e.g. for byte-for-byte reproducibility) can set `UPDATE_TO_LATEST="no"` in `env.properties.local`; `"security"` is also accepted to restrict the update to security-tagged errata.

### 9.5 Why nested virtualization is the primary recommendation

Now that AWS officially supports nested virtualization on regular EC2 instances (C8i / M8i / R8i since February 2026; expanded in June 2026 to the -id/-flex variants, X8i, the 7i generation, and I7i), this approach delivers:

1. **Compatibility with the official Oracle tooling** at a **dramatically lower cost** (≈$0.27/build on `m8i.xlarge` vs. ≈$4.90/build on `c5n.metal`; Tokyo on-demand, measured 2026-08).
2. **Realistic CI/CD integration** thanks to the pricing.
3. Faster end-to-end time, avoiding the multi-minute startup latency typical of bare-metal instances.
4. Compatibility with Spot Instances and Auto Scaling for further cost optimization.

### 9.6 Oracle Linux 7 support (experimental)

OL7 is supported on a best-effort basis with the following key behaviors:

- **Runtime patch.** The upstream `cloud/aws/image-scripts.sh` hard-codes a check that rejects OL7 (`AWS images builder only supports OL8 and above`). Phase 3 of `build-ol-aws-ami.sh` detects `OL_MAJOR_VERSION == 7` after the repository clone and rewrites that single line to a no-op (a backup file `image-scripts.sh.ol7-patch.bak` is left next to the patched file for reference).
- **No upstream commits.** The patch is applied only to the local working clone in `${WORKSPACE}/oracle-linux/`. No changes are pushed back to `oracle/oracle-linux`.
- **Why this works.** OL7 is otherwise still a complete distribution in the upstream tooling (`distr/ol7-slim/` is intact, and the AWS provisioning step installs `kernel-uek-modules` which OL7's UEK6 provides). The OL7 rejection is purely a policy guard, not a technical incompatibility.
- **Forced settings.** `BOOT_MODE_BUILD=bios` is mandatory on two grounds: the AWS target enforces it, **and** OL7 itself enforces it (`bin/build-image.sh`: `OL7 only supports bios BOOT_MODE`). Setting anything else aborts the build immediately.
- **Recommended kernel.** Leave `KERNEL=uek` for OL7. The RHCK path requires a separate `kernel-modules` package that OL7 does not split out, so the upstream `cloud/aws/provision.sh` invocation will fail with `KERNEL=rhck` on OL7. UEK6 includes the Amazon ENA driver and is the upstream OL7 default.
- **Boot startup banner.** When `OL_MAJOR_VERSION == 7` is detected at `load_env` time, the script emits a prominent multi-line warning summarizing the EOL status, the runtime patch behavior, and the production-use prohibition.

See [section 10](#10-known-limitations-and-caveats) item 7 for the full list of OL7 caveats.

### 9.7 Oracle Linux 6 support (experimental)

OL6 is supported as a deeper workaround than OL7. The upstream tooling does **not** ship a `distr/ol6-slim/` directory at all, so this wrapper synthesizes it at runtime from embedded templates. In addition, a second runtime patch is required against `cloud/aws/provision.sh`.

- **Runtime patch #1 (shared with OL7).** `cloud/aws/image-scripts.sh` rejects any release below OL8 with `AWS images builder only supports OL8 and above`. Phase 3 of `build-ol-aws-ami.sh` rewrites that line to a no-op when `OL_MAJOR_VERSION <= 7`. A backup `image-scripts.sh.ol6-patch.bak` is left in place.
- **Runtime patch #2 (OL6-specific).** `cloud/aws/provision.sh` unconditionally runs `yum install -y "${YUM_VERBOSE}" kernel-uek-modules` for `KERNEL=uek`. This package **does not exist** in the OL6 UEKR4 repository (all ENA/NVMe/virtio modules are bundled directly inside the `kernel-uek` RPM). Phase 3 gates that install behind `ORACLE_RELEASE >= 7`. A backup `provision.sh.ol6-patch-uek-modules.bak` is left in place. The patch is idempotent (a marker grep skips a second application).
- **Runtime-generated `distr/ol6-slim/`.** Four files (`env.properties`, `image-scripts.sh`, `ol6-ks.cfg`, `provision.sh`) are written under `${WORKSPACE}/oracle-linux/oracle-linux-image-tools/distr/ol6-slim/` from heredocs embedded in `build-ol-aws-ami.sh`. They mirror `distr/ol7-slim/`'s structure with OL6-specific adjustments: Upstart instead of systemd (`service`/`chkconfig` calls), GRUB Legacy instead of GRUB2 (`/boot/grub/grub.conf` edits), Anaconda 13.x kickstart syntax (no `inst.` prefix), and an ext4 root (no lvm/btrfs at this layer; anaconda-13 also refuses an xfs root on OL6 — see SPEC D.16).
- **No upstream commits.** All three artifacts (two patches plus the synthesized `distr/ol6-slim/`) are local to `${WORKSPACE}/oracle-linux/`. Nothing is pushed back to `oracle/oracle-linux`.
- **Forced settings.** `BOOT_MODE_BUILD=bios` is mandatory on three independent grounds: the AWS target enforces it, the upstream OL7 path enforces it (and the OL6 templates inherit that constraint), and OL6 anaconda 13.x predates UEFI entirely.
- **Kernel constraint.** `KERNEL=uek` with `UEK_RELEASE=4` is the only valid combination for OL6+AWS. UEK2/3 lack the ENA driver. UEK5/6/7 are not available for OL6. RHCK 2.6.32 also lacks ENA. The OL6 `image-scripts.sh` `distr::validate` enforces `UEK_RELEASE=4`.
- **`linux-firmware` is sticky.** `kernel-uek` on OL6 declares a hard install dependency on `linux-firmware`. Setting `LINUX_FIRMWARE="No"` removes it, but any subsequent `yum install kernel-uek` will pull it back in.
- **Boot startup banner.** When `OL_MAJOR_VERSION == 6` is detected at `load_env` time, the script emits a prominent multi-line warning summarizing EOL status, the two runtime patches, the runtime-generated `distr/ol6-slim/`, and the production-use prohibition.

See [section 10](#10-known-limitations-and-caveats) item 8 for the full list of OL6 caveats.

### 9.8 Oracle Linux 5 support (experimental)

OL5 is the deepest legacy target, built on the OL6 synthesis model plus a **full host-supply pipeline** (EL5's openssl 0.9.8e tops out at TLS 1.0, so the guest can reach no current repository at all).

- **Runtime-generated `distr/ol5-slim/`.** Four files (`env.properties`, `image-scripts.sh`, `ol5-ks.cfg`, `provision.sh`) are written from embedded heredocs, mirroring the OL6 flow with EL5 adjustments: anaconda-11.1 kickstart syntax (**no `%end`**, `key --skip`, `cdrom`, no `services`/`--ondisk`/`rootpw --lock`), an **ext3** root with LABEL-based partitions, GRUB Legacy serial console, and guest-side code kept **bash-3.2/POSIX clean** (EL5's bash predates `${var,,}`, `mapfile`, etc. — mechanically enforced by the `t025` test tier).
- **Full host-supply (`[OLAWS-OL5S1]`).** The build host downloads and verifies every guest artifact into `distr/ol5-slim/files/` — the frozen 11-RPM ENA build toolchain (byte-identical to the ENA test matrix's proven list), `kernel-uek`/`-devel`/`-firmware` (UEK R2, live-resolved from the frozen channel with a pinned fallback), the 9-RPM EPEL5 cloud-init 0.6.3 closure + `gdisk` (frozen immutable-archive NVRs), the ENA source tarball, and the AWS CLI v2 bundle zip. Upstream's standard files channel carries them into the guest (`provision.d` → `virt-customize --copy-in`), and a source-time executor installs them in load-bearing order: `modprobe.conf` aliases (so the kernel RPM's own `mkinitrd` bakes `nvme` in) → `DEFAULTKERNEL=kernel-uek` → one `rpm -Uvh` transaction → `/usr/src` staging → hard asserts (el5uek kernel present; initrd contains `nvme.ko` with one `mkinitrd` remediation retry; the grub default boots el5uek; cloud-init installed).
- **EL5-safe provisioning overrides (`[OLAWS-OL5S2]`).** The upstream `cloud::install_aws_packages` / `cloud::cloud_init` bodies are yum/dracut-based; appended redefinitions (bash last-definition-wins) replace them with verify-only EL5-safe versions. The dracut-based Nitro-initramfs hook is not injected on OL5, and the ENA hook's dracut drop-in lines are omitted.
- **`ec2-user` + cloud-init 0.6.3.** EPEL5's cloud-init cannot create users (`setup_user_keys` is getpwnam-only), so the kickstart `%post` pre-creates `ec2-user` (locked password, passwordless sudo) and `CLOUD_USER` is pinned. Its `DataSourceEc2` speaks plain IMDSv1 only, so `--imds-support v2.0` is rejected.
- **Root growth without growpart.** EL5 has no `cloud-utils-growpart`; a baked one-shot SysV script (`ol-aws-growroot`, S08) implements the **growpart decision model**: the PRIMARY execution criterion is the actual disk/partition state, re-evaluated every boot (sysfs geometry + on-disk table; `NOCHANGE` below a 1 MiB fudge; only a plain `Id=83` last partition is grown), and the attempt marker is SECONDARY — a reboot-loop breaker that self-heals on success, so a later EBS enlargement grows again. The write mechanism mirrors real growpart: `sfdisk -d` dump → single size-field edit (addressed by start sector — util-linux 2.13 misnames NVMe partitions) → `--no-reread --force` apply with backup/restore and a post-write verify. One reboot is required on this kernel line (`BLKPG_RESIZE_PARTITION` is 3.6+; UEK R2 is 3.0.36); cloud-init's `resizefs` then grows ext3. `gdisk` is staged as a diagnostic tool but never used against the MBR disk (GPT there would break GRUB Legacy).
- **virt-install disk bus.** Upstream pins the build VM disk to virtio-scsi, which the EL5 installer kernel cannot see; Phase 3 patches the bus to plain `virtio` (present in both the 5.11 installer kernel and UEK R2) for OL5 only.
- **ISO + checksum contract.** The 5.11 media lives on the kernel.org mirror under the original "Enterprise Linux" naming (`Enterprise-R5-U11-Server-x86_64-dvd.iso`). Upstream accepts SHA1/SHA256 checksums only while the mirror publishes MD5SUMS, so the operator computed the SHA256 once (cross-checking the mirror MD5 recorded in the env template) and it is now baked into `ISO_CHECKSUM` with its full provenance chain (MD5 + size + SHA256, measured 2026-07-19); the wrapper's fail-fast on an empty value stays as the safety net.
- **SSM Agent: measured exclusion.** Unlike ENA/AWS CLI v2, the agent's entire AWS-supported band is walled on EL5 (xz/sha256 rpmlib vs rpm 4.4, kernel 3.2 floor vs terminal el5uek — SPEC D.31); it is forced off regardless of flags.
- **E2E status.** **Verified end to end on 2026-07-27** (sosreport-backed; TESTING.md "Boot-E2E evidence note (2026-07-27)"): real EL5 anaconda completed the synthesized kickstart, the host-supplied rpm transaction and grub ownership held (`uname -r` = the staged `2.6.39-400.297.3.el5uek` on both instances), **Nitro boot is proven on `c5`** (NVMe root via the in-box `nvme`; `ethtool -i` = the self-built `ena 2.12.3g`) and the Xen path on `t2` (`xvda`/`vif`), with growroot expanding to the full EBS size on both naming schemes. The UEK R2 instance-generation boundary beyond `c5` is unmeasured — Phase 6 advisory tiers only.

See [section 10](#10-known-limitations-and-caveats) item 9 for the full list of OL5 caveats.

---

## 10. Known Limitations and Caveats

1. **aarch64 (Graviton) AMIs are not supported.**
   `oracle-linux-image-tools` only targets x86_64 for AWS, and AWS nested virtualization is not available on Graviton. Building aarch64 AMIs requires a separate path.

2. **Build host architecture must match the target.**
   You need an x86_64 host to build x86_64 AMIs. Cross-architecture builds via libguestfs/virt-install are impractical.

3. **AWS service quotas.**
   `import-snapshot` is rate-limited per AWS account (default: 5 concurrent tasks). If you build at high volume, check AWS Service Quotas.

4. **Official VM Import support for OL10.**
   As of May 2026, OL10 may not appear in the AWS VM Import/Export supported-OS matrix. Using `import-snapshot` + `register-image` (as this script does) sidesteps that limitation.

5. **License and support.**
   If you need an Oracle Linux support contract, purchase Oracle Linux Premier Support separately.

6. **Performance of nested virtualization.**
   AWS still recommends bare-metal for workloads with strict performance/latency requirements. The build process here is I/O bound, so the overhead of nested virtualization is not a practical concern.

7. **Oracle Linux 7 specific limitations.**
   - **EOL.** Premier Support ended on 2024-12-31. Oracle marks OL7 as deprecated in the upstream `oracle-linux-image-tools` README.
   - **Not supported upstream for AWS.** The upstream tool explicitly rejects OL7 for `cloud=aws`. This wrapper patches the rejection at runtime in Phase 3 (see [9.6](#96-oracle-linux-7-support-experimental)). Future upstream refactors may break the patch.
   - **x86_64 only.** OL7 has no aarch64 AMI path. The OL8/9/10 `_aarch64` directories under `distr/` have no OL7 counterpart.
   - **BIOS only.** UEFI / hybrid boot modes are unavailable; NitroTPM and UEFI Secure Boot cannot be enabled on the resulting AMI.
   - **UEK kernel mandatory in practice.** Although `KERNEL=rhck` is theoretically accepted, the upstream AWS provisioning step requires the `kernel-modules` package which OL7's RHCK does not split out. Stay with `KERNEL=uek` (the default in the OL7 env template).
   - **No `lvm` root filesystem.** OL7 supports only `xfs` and `btrfs` at this layer; the `lvm` option (added in OL8) is not available.
   - **Production prohibited.** Use the resulting AMI strictly for verification, learning, or legacy-migration scenarios.

8. **Oracle Linux 6 specific limitations.**
   - **EOL.** Premier Support ended on 2021-03-31. Extended Life Support (ELS) ended in 2024. Oracle has shipped no security updates for OL6 since then.
   - **Not shipped upstream at all.** The upstream `oracle-linux-image-tools` repo has no `distr/ol6-slim/` directory. This wrapper synthesizes the four required files (`env.properties`, `image-scripts.sh`, `ol6-ks.cfg`, `provision.sh`) at runtime in Phase 3 (see [9.7](#97-oracle-linux-6-support-experimental)). The AWS `image-scripts.sh` guard is patched the same way as for OL7.
   - **Extra runtime patch.** `cloud/aws/provision.sh` is patched at runtime to skip `yum install kernel-uek-modules` on OL6 — this package does not exist in OL6/UEKR4 (modules are bundled inside `kernel-uek` itself).
   - **x86_64 only.** OL6 has no aarch64 release on any media; there is no aarch64 AMI path.
   - **BIOS only.** OL6 anaconda 13.x predates UEFI install support entirely. NitroTPM and UEFI Secure Boot cannot be enabled.
   - **UEK4 mandatory.** `KERNEL=uek` with `UEK_RELEASE=4` is the only valid combination. UEK2/3 lack the ENA driver; UEK5/6/7 do not have OL6 builds; RHCK 2.6.32 also lacks ENA.
   - **Filesystem: ext4 root only.** anaconda-13 refuses an xfs (and lvm/btrfs) root on OL6, so the root partition must be ext4 — confirmed by a live install (see SPEC D.16/D.18).
   - **`linux-firmware` cannot be removed permanently.** `kernel-uek` declares a hard install dependency on it; any `yum install kernel-uek` reinstall will pull it back in.
   - **AWS VM Import/Export marks OL6 as EOL.** This wrapper bypasses the policy by using `import-snapshot` + `register-image`. AWS may tighten this policy in the future.
   - **Phase A/B/C all verified (Phase C on 2026-07-13).** Static checks (osinfo-db entries, ISO checksum, repo HTTPS, dracut flags, cloud-init availability, upstream OL-version branches) and the OL6 ISO boot test (virt-install + isolinux + Anaconda 13.21.263 TUI) were verified first; the full end-to-end path — kickstart completion, provision.sh execution on OL6, cloud-init `ec2-user` creation (SSH login), and AMI launch on AWS **Nitro** (r5dn.large, NVMe root, self-built ENA 2.9.1g driving the NIC) — was verified on 2026-07-13 (sosreport-backed; see TESTING.md "Boot-E2E evidence note (2026-07-13)").
   - **Modern AMD instance generations panic at boot (measured 2026-07-18).** The frozen UEK4 kernel (`4.1.12`) hits `kernel BUG at arch/x86/kernel/alternative.c:708` (jump-label `text_poke` verification) during early boot on `c6a`/`c7a`/`c8a` (AMD Zen3/Zen4/Zen5) — before any module loads, so this is a kernel×CPU incompatibility, not an artifact of this pipeline. Measured working: Intel generations (through `r8i-flex`, 2026-07-13) and AMD ≤ Zen2 (`c5a.large`, 2026-07-18). The kernel is terminal/frozen; no fix is possible — launch OL6 AMIs on Intel or AMD Zen2-generation instance types only. See the TESTING.md "Boot-E2E evidence note (2026-07-18)".
   - **Production prohibited.** Even more strongly than OL7: use the resulting AMI only for verification, learning, or legacy-migration scenarios.

9. **Oracle Linux 5 specific limitations.**
   - **EOL long past.** Premier Support ended in 2017; Extended Support ended in 2021. No updates of any kind have shipped for years; the repositories are terminal/frozen.
   - **Real-boot E2E verified (2026-07-27).** Measured instance types: **`t2` (Xen) and `c5` (Nitro)** — Nitro boot proven with NVMe root + the self-built ENA driving the NIC; growroot proven on real EBS on both device-naming schemes. The UEK R2 generation boundary beyond `c5` is unmeasured (the frozen 2.6.39 kernel may not boot newer generations — advisory only; cf. the measured OL6/UEK4 AMD Zen3+ boundary).
   - **No in-guest network, ever.** EL5 has no TLS 1.2 path; every package beyond the ISO is host-staged. The image cannot `yum update` after launch either — what is baked is what runs, permanently.
   - **cloud-init 0.6.3 limits.** Plain IMDSv1 only (IMDSv2-only AMIs rejected); no user creation (ec2-user is pre-created at install time); no growpart (replaced by the baked `ol-aws-growroot` one-shot on the growpart decision model — disk state PRIMARY, marker secondary — + `resizefs`); first boot includes **one automatic reboot** when the EBS volume is larger than the image, and any LATER volume enlargement grows again on the next boot.
   - **x86_64 / BIOS / MBR / GRUB Legacy / ext3 / UEK R2 only.** Every one of these is a hard EL5 constraint enforced by `distr::validate` or the kickstart shape.
   - **SSM Agent excluded (measured).** No wiring exists on OL5 and none can: the exclusion is triple-walled (SPEC D.31).
   - **Nitro compatibility rests on two pillars.** The in-box `nvme` driver in UEK R2 (measured from the kernel payload: v0.9-era with class-match PCI binding) and the self-built ENA (pinned at the swept build boundary). Whether this 3.0.36-base kernel boots current Nitro hardware is exactly what the pending E2E must prove; Xen-generation instances are the measured fallback.
   - **Production prohibited.** The strongest prohibition in this repository: verification, learning, and archaeology only.

---

## 11. Troubleshooting

### Phase 0 reports "CPU virtualization extensions are NOT exposed"

→ Follow the targeted guidance from the Phase 0 self-diagnosis. In most cases, nested virtualization simply has not been enabled. See section 4.2 to apply `modify-instance-cpu-options`.

### Phase 1: `qemu-kvm` install fails

→ EPEL or CodeReady Builder repositories may need to be enabled.
```bash
sudo dnf config-manager --set-enabled crb  # Oracle Linux 9 / RHEL 9
sudo dnf install -y epel-release
```

### Phase 5: `KVM acceleration not available, using 'qemu'` warning

→ Either nested virtualization is off, or `/dev/kvm` permissions are wrong.
```bash
ls -l /dev/kvm
sudo modprobe kvm-intel
sudo usermod -aG kvm,libvirt $USER
# Log out and back in for the new groups to take effect
```

### Phase 5: `The operation would result in removing the following protected packages: kernel-core`

→ Fixed in the 2026-12-06 release (see CHANGELOG and SPEC D.33). The guest's provisioning runs under the libguestfs appliance, which boots the **build host's** newest kernel. On an up-to-date host of the same major as the target (first seen building OL10.3 on an OL10.3 EC2 host), the guest can hold a RHCK build identical to that kernel — the ENA hook's `dkms` pulls the latest RHCK in through its `kernel-devel-matched` dependency — and dnf's running-kernel protection then refused upstream's removal of the RHCK when the image is configured for UEK. The wrapper now patches upstream's package-removal function (OL8–OL10) to skip that protection during the build only; the protection in the shipped AMI is unchanged. If you run an older copy of this project: build on a host of a different major (e.g. an OL9 or Fedora host for an OL10 target), or update to the current version.

### Phase 5: `Package kernel-uek-core is not installed` (after `--- Removing kernel modules and linux firmware ---`)

→ Fixed in the 2026-12-06 release (see CHANGELOG and SPEC D.34). First seen building OL9.9: the ENA hook's `dkms` pulls the latest RHCK into the guest (through its `kernel-devel-matched` dependency), that RHCK became the boot default, and upstream — which takes its target kernel from the boot default (`--- Target kernel: 5.14.0-… ---` in the log) — then removed every UEK. The ENA installer now restores the boot default after its package installs (OL8–OL10) and stops the build if it cannot; the build evidence report at the end of Phase 5 prints its record as `[OLAWS-ENA03]`. If you run an older copy of this project, update to the current version (`--skip-ena-driver` also avoids it, but produces an AMI without the self-built ENA driver).

### Phase 8: `ClientError: Unsupported kernel version`

→ AWS VM Import does not recognize the OL10 kernel. This is the typical failure with `import-image`, but **should not occur** with this script since it uses `import-snapshot`. If it does occur, file a support request asking AWS to extend OL10 support.

### cloud-init hangs on first boot of the new AMI

→ Confirm `SERIAL_CONSOLE_RUNTIME="Yes"` is set. You can inspect the boot log via the EC2 Serial Console:
```bash
aws ec2 get-console-output --instance-id i-xxxxx --region <region>
```

---

## 12. References

- [oracle/oracle-linux/oracle-linux-image-tools](https://github.com/oracle/oracle-linux/tree/main/oracle-linux-image-tools) — The Oracle official tool used internally
- [Use nested virtualization to run hypervisors in Amazon EC2 instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nested-virtualization.html) — AWS nested virtualization documentation
- [Amazon EC2 supports nested virtualization on virtual Amazon EC2 instances (What's New)](https://aws.amazon.com/about-aws/whats-new/2026/02/amazon-ec2-nested-virtualization-on-virtual/) — February 2026 release announcement
- [Nested virtualization is now available on additional Intel platforms and AWS GovCloud (US) regions (What's New)](https://aws.amazon.com/about-aws/whats-new/2026/06/nested-virtualization-intel-us-gov-cloud/) — June 2026 expansion announcement (7i generation, -id/-flex variants, X8i, I7i)
- [Oracle Linux ISOs](https://yum.oracle.com/oracle-linux-isos.html) — ISO downloads and checksums
- [AWS VM Import/Export User Guide](https://docs.aws.amazon.com/vm-import/latest/userguide/) — Detailed documentation for `import-snapshot` / `register-image`
- [Boot modes in EC2](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ami-boot.html) — Behavior of `uefi-preferred` and friends

---

## 13. Provenance

### AI generation

This wrapper was **iteratively developed with Anthropic Claude (Sonnet 4.5)** in 2026-05, then refined based on real build runs against Oracle Linux 8 / 9 / 10 on AWS until all three versions completed end-to-end successfully. Oracle Linux 7 experimental support was added in a subsequent 2026-05 revision using Anthropic Claude (Opus 4.7); the OL7 patch mechanism has been verified (sed substitution, syntax integrity, idempotency) but **end-to-end OL7 AMI builds have not been validated by the author**. Oracle Linux 6 experimental support was added in a further 2026-05 revision using Anthropic Claude (Opus 4.7) after a two-phase verification session (Phase A: 9 static checks against osinfo-db, ISO/checksum, repo HTTPS, dracut, cloud-init; Phase B: virt-install + Anaconda 13.21.263 TUI boot test on libvirt 11.5 / qemu 10.0). The two OL6 runtime patches and the runtime-generated `distr/ol6-slim/` have been syntactically validated, but **end-to-end OL6 AMI builds (kickstart completion through AWS Nitro launch) had not been validated by the author at that time**. *(Superseded 2026-07-13: the current-generation pipeline completed real 7 GB builds AND real EC2 boots on ALL five majors — OL6-OL10, Nitro instance types up to the r8i generation, sosreport-backed. The OL7 and OL6 end-to-end gaps above are closed; see TESTING.md "Boot-E2E evidence note (2026-07-13)" and the CHANGELOG.)*

A subsequent 2026-05 cross-version refactor (also using Anthropic Claude Opus 4.7) unified `S3_BUCKET` to `my-oracle-linux-ami-import-bucket` across all five templates, added the `resolve_aws_region()` runtime resolution chain (IMDSv2 → IMDSv1 → `ap-northeast-1` fallback) so every template ships with `AWS_REGION=""`, surfaced the upstream `UPDATE_TO_LATEST="yes"` default explicitly in every env file with wrapper-layer passthrough through Phase 4, switched the OL6 template's `ROOT_FS` default from `ext4` to `xfs` (with a targeted sed pattern that keeps `/boot` on ext4 to preserve GRUB Legacy compatibility — **this was later reverted to `ext4` after a live install proved anaconda-13 refuses an xfs root on OL6; see CHANGELOG / SPEC D.16**), and verified the five `ISO_CHECKSUM` reference values against `linux.oracle.com/security/gpg/checksum/` on a RHEL 10.1 build host. The refactor includes corresponding README and SPEC updates and was statically validated (bash `-n`, shellcheck error-class clean); **the resulting env files have not been re-run end-to-end against AWS in the refactored configuration**.

The upstream `oracle-linux-image-tools` project that this wrapper drives is independent and produced by Oracle. License terms for this wrapper are recorded in the [License](#license) section at the end of this document.

### Feedback / corrections / contributing

If you encounter a problem, want to suggest an improvement, or have used these scripts on a new Oracle Linux release we should add a template for, please open an issue at:

https://github.com/usui-tk/ai-generated-artifacts/issues

When filing a bug, please include:

- **Build host**: OS / version / instance type (if EC2) / whether nested-virt is enabled
- **Target**: which `env.properties.aws-ol{N}` you used, plus any keys you customized
- **Phase that failed**: the `========== Phase N: ...` banner just before the error
- **Log excerpt**: 10–50 lines around the failure (not the whole 1000+ line log)
- **What you already tried**: e.g. cleaned `${WORKSPACE}`, switched WORKSPACE filesystem, etc.

For code-level changes, please consult [SPEC.md](./SPEC.md) first — Part D ("Known Pitfalls & Lessons Learned") documents bugs the current implementation already handles, and Part A defines the conventions any new code must follow.

---

## License

`build-ol-aws-ami.sh`, `setup-vmimport-role.sh`, and the related
`env.properties.aws-ol{6,7,8,9,10}` files in this directory are
released under the same **MIT License** as the rest of this
`ai-generated-artifacts` repository. See the
[`LICENSE`](../../../LICENSE) at the repository root for the full
license text.

In short: you are free to use, modify, and distribute these scripts
for any purpose — including embedding them in commercial AMI build
pipelines or in sister repositories — provided that the original
copyright and license notices are preserved when redistributed. The
scripts are provided without warranty as detailed in the Disclaimer
above and in the `LICENSE` file. The upstream `oracle-linux-image-tools`
project (which this wrapper drives) is licensed independently by
Oracle and is **not covered by this License**; consult Oracle's
upstream repository for its terms.
