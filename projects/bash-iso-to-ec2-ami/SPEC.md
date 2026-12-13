---
doc-provenance:
  layer-1-format: 1.0.0
  layer-2-template: 1.3.0
  rendered: 2026-12-08
---
# ISO-to-EC2 AMI Builder Specification

## Table of contents

- [Part A - Common specification](#part-a---common-specification)
- [Part B - Script-specific specification](#part-b---script-specific-specification)
- [Part C - Quality gates and validation checklist](#part-c---quality-gates-and-validation-checklist)
- [Part D - Known pitfalls and lessons learned](#part-d---known-pitfalls-and-lessons-learned)

## Part A - Common specification

Canonical Bash text from the repository intake baseline. [Bash family specification](https://github.com/usui-tk/ai-generated-artifacts/blob/9bfdfb96ca7714a7b66a2d0cd3e6f6c2d0e35301/governance/spec/bash.md)

<!-- >>> CANONICAL unit_id=spec.bash.part-a.reference-assets version=1.0.1 hash=f3c69969142a70bd policy=canonical binding=follow-latest >>> -->
### A.1 Reference assets

Every Bash script in the canon draws on a shared set of reference assets: (1) the
static-analysis configuration and gate (see A.6); (2) the companion specification
documents that make up the doc-set (README + README.ja, SPEC, and where applicable
TESTING and CHANGELOG); (3) the family's worked-example consumer
(`{{REFERENCE_PROJECT}}`), the concrete demonstration of these conventions; and (4) the
self-test harness (`tests/run-all.sh` plus the `tests/lib/` assertion/mock/heredoc
helpers), reused by porting rather than re-invention. The specific reference assets a
consumer uses are recorded in that consumer's own SPEC; this region only fixes that the
assets exist and where their conventions are defined.
<!-- <<< CANONICAL unit_id=spec.bash.part-a.reference-assets <<< -->

<!-- >>> CANONICAL unit_id=spec.bash.part-a.source-file-format version=1.0.1 hash=06308f39d34cdc95 policy=canonical binding=follow-latest >>> -->
### A.2 Source file format

Script source files are encoded **UTF-8 without BOM** and use **LF** line endings
(repository File Format Policy). Every executable script starts with the shebang
`#!/usr/bin/env bash` and follows the canonical top-to-bottom layout: shebang; header
comment banner; shell options (A.5); constants; execution-mode globals; logging helpers
(A.3); argument/environment parsing (A.4); domain functions; `main()`; and a
bottom-of-file `main "$@"` invocation (single-purpose helper scripts may omit `main()`
but keep the remaining order). The header banner MUST carry the five sections required
by the repository README header convention (canonical home: the `governance/templates/` README template canon): **Purpose**, **Prerequisites**,
**Usage examples**, **Known limitations**, and **AI generation info** (tool and
generation date). Non-ASCII characters are confined to intentional data/string literals;
identifiers and code are ASCII.
<!-- <<< CANONICAL unit_id=spec.bash.part-a.source-file-format <<< -->

<!-- >>> CANONICAL unit_id=spec.bash.part-a.logging version=1.0.1 hash=9e85866ab961f01a policy=canonical binding=follow-latest >>> -->
### A.3 Logging conventions

Operator-facing logging uses a **curated, append-only marker set**: a phase/step banner
helper (no literal severity tag, the one channel with no timestamp), `[INFO]` to stdout
for routine progress, `[WARN]` to **stderr** for degraded-but-continuing advisories, and
`[ERROR]` to **stderr** for failures (usually followed by `die`, A.5). Extended markers
(for example `[BUILD]`, `[DEBUG]`, `[EXTERNAL]`) are consumer-defined additions for a
genuine new severity or source - never ad-hoc one-offs such as `[OK]` - and are catalogued
in the consumer's SPEC. Timestamped lines use the unified form
`YYYY-MM-DD HH:MM:SS  [SEVERITY]  [{{PROJECT_CODE}}-<AREA><NN>]  <message>` where the
logic-code tag is **optional** and appears only on curated decision points. Colour is
enabled only on an interactive stdout so captured output parses cleanly.
**Machine-consumed output channels** (for example a single-line result-JSON contract
parsed by a harness) are a separate per-consumer contract defined in Part B; log markers
MUST NOT interleave into a machine channel, and machine lines MUST NOT depend on log
formatting.
**Role scoping (observed).** The full marker set is realized by a family's primary
operator-facing pipeline script(s). Auxiliary scripts - self-contained installers,
matrix runners, generators, checkers - MAY instead use a minimal `log()` helper
(timestamped for long-running scripts, carrying a `[<script>]` source tag, single
stream) plus `die` (A.5) for the fatal path. When a script's stdout is itself a
machine channel, ALL human-facing log lines are routed to **stderr** so the machine
channel stays clean.
<!-- <<< CANONICAL unit_id=spec.bash.part-a.logging <<< -->

<!-- >>> CANONICAL unit_id=spec.bash.part-a.parameter-handling version=1.0.1 hash=88917cb6d61bc732 policy=canonical binding=follow-latest >>> -->
### A.4 Parameter handling

Command-line switches use long-form kebab-case (`--skip-prereq`, `--env <file>`); `-h` /
`--help` prints usage and exits 0. The argument parser MUST `die "Unknown option: $1"`
on any unrecognised switch - silently ignored options are how typos slip into CI
configurations and disable safety checks. Mutually exclusive or synonymous switches are
documented in the consumer's SPEC and enforced in the parser (synonym duplication logs a
notice, contradictions die). Environment-variable configuration follows the
`${VAR:-default}` override pattern; any `${VAR:?...}` / `${VAR:=...}` resolution MUST be
paired with an `[INFO]` line confirming the resolved value so operators can verify
configuration from the log. The concrete switch and environment-variable inventory is
per-consumer (Part B).
<!-- <<< CANONICAL unit_id=spec.bash.part-a.parameter-handling <<< -->

<!-- >>> CANONICAL unit_id=spec.bash.part-a.error-diagnostic version=1.0.1 hash=e395575128fdec10 policy=canonical binding=follow-latest >>> -->
### A.5 Error, diagnostics, and shell options

Output is three-tier: **fatal** `die "message"` (emits `[ERROR]`, exits 1; where a
machine channel exists, `die` also emits the structured failure record so every failure
stays parseable); **degraded** `log_warn` (continues, used when a fallback applies);
**informational** `log_info`. A `die` on a recoverable misconfiguration MUST be
actionable: what went wrong, why it matters, and how to fix it (concrete commands or
keys) - never a bare `Invalid X`.

Shell options are scoped by script role, a distinction observed in both consumers and
canonical here (it corrects the first consumer's earlier blanket "every script" text):

* **Production and operational scripts** - installers, builders, matrix runners,
  generators, checkers - MUST use `set -euo pipefail`.
* **The self-test harness** - the suite runner, `tNNN_*` tiers, and read-only verifiers -
  uses `set -uo pipefail` **deliberately**: assertion helpers count failures and must
  continue to the suite summary, so `errexit` is omitted there and failure propagation is
  explicit.

Defensive rules under these options: use `${VAR:-}` for any variable that may
legitimately be unset; trailing `|| true` is acceptable only when the failure is
genuinely tolerated (an optional probe) and is followed by an empty-result check; a
function whose final statement is a `[[ ... ]] && ...` list MUST end with an explicit
`return 0` so the success branch does not leak exit 1 to an `errexit` caller. Know the
**substitution-inheritance asymmetry**: `pipefail` IS inherited into command
substitutions while `errexit` is NOT (default Bash, `inherit_errexit` unset) - therefore
`x="$(probe | filter)"` inside a bare-called function is the recurring abort hazard
under `-e`, and every tolerated-empty probe of that shape MUST carry `|| true` on the
assignment. Do not enable `shopt -s inherit_errexit` casually: it re-arms every probe
that the asymmetry currently leaves inert.
<!-- <<< CANONICAL unit_id=spec.bash.part-a.error-diagnostic <<< -->

<!-- >>> CANONICAL unit_id=spec.bash.part-a.static-analysis version=1.0.1 hash=034f640d941dedee policy=canonical binding=follow-latest >>> -->
### A.6 Static analysis

Two static gates apply to every `.sh` file and run as the self-test suite's L0 tiers:
(1) `bash -n` syntax validation, and (2) **ShellCheck**, clean at **default severity
and at `-S style`** (the canonical gate severity). Project-sanctioned suppressions live
in the per-project `.shellcheckrc`; an inline `# shellcheck disable=SCnnnn` requires an
adjacent justifying comment stating why the finding is intentional. A change is not
gate-clean unless the whole suite (`tests/run-all.sh`) reports zero failures with the
static tiers green.
<!-- <<< CANONICAL unit_id=spec.bash.part-a.static-analysis <<< -->

<!-- >>> CANONICAL unit_id=spec.bash.part-a.doc-language-policy version=1.0.1 hash=ae89cf1a97795729 policy=canonical binding=follow-latest >>> -->
### A.7 Documentation language policy

The repository-wide root `README.md` Language Policy applies: the project `README.md`
(English master) and `README.ja.md` (Japanese translation) are maintained in
**bilingual lock-step** - same commit, matching section structure, tables, and code
blocks; `SPEC.md`, `TESTING.md`, and `CHANGELOG.md` are **English only**. In
English-only artifacts, Japanese may appear **only as quoted data** (for example a
documented Japanese section title or punctuation rule); navigational labels - including
the cross-link to a `.ja` companion - are written in English ("Japanese"), per the
AGENTS.md authoring-language rules. `README.ja.md` style: preserve technical terms in
English, use full-width Japanese punctuation, and keep code spans verbatim. Each README
carries the language-switcher banner at the top and a Provenance section (AI tool,
generation date, AS-IS disclaimer) at the bottom.
<!-- <<< CANONICAL unit_id=spec.bash.part-a.doc-language-policy <<< -->

<!-- >>> CANONICAL unit_id=spec.bash.part-a.development-workflow version=1.0.1 hash=e4be8f1484f5d2f4 policy=canonical binding=follow-latest >>> -->
### A.8 Development workflow

The iteration cycle is: reproduce the issue (or write the unit tier first); modify the
code; `bash -n` (syntax gate); `tests/run-all.sh` with **zero failures** (static +
hermetic gate); exercise the affected functional path; update `README.md` +
`README.ja.md` in lock-step if behaviour or contract changed; commit. **Revision
discipline** follows the root Revision History Policy: per-revision release notes live
**exclusively** in the project `CHANGELOG.md` (revision tags such as `rNN`, or the commit
hash where a consumer records that choice in Part B) - never as inline revision comments
in script bodies, never in the README beyond a pointer, and never in the SPEC, which
describes *current* behaviour only. Root-cause analyses of closed defects belong in the
SPEC's **Part D - Known Pitfalls**, cross-referenced from CHANGELOG entries.
**Reuse before invention**: before adding a helper, search the existing script and the
family reference assets (A.1) for an equivalent, extend it if found, and place genuinely
new helpers near their functional relatives rather than at file end.
<!-- <<< CANONICAL unit_id=spec.bash.part-a.development-workflow <<< -->

### A.9 Consumer references and current adoption

The reference assets are the repository's canonical Bash family, the project [Bash self-test runner](tests/run-all.sh), and [TESTING.md](TESTING.md). Code imported from the existing builder retains diagnostic formats at the operational entry points. The primary entry point routes human text to stderr and emits a timestamped `[ERROR]` diagnostic for fatal errors. Actions with machine output use their existing JSON or scalar format. The production executables carry the five banner fields. Full A.2 through A.5 conformance still requires evaluating helper structure, diagnostic formatting, and action-specific failure responses. Preserve the machine interface when adapting diagnostics. Intake maturity is **sandbox**, independently of the product's production-code maintenance and application version. [Repository lifecycle rules](https://github.com/usui-tk/ai-generated-artifacts/blob/main/AGENTS.md)

## Part B - Script-specific specification

### B.1 Identification

| Field | Value |
| --- | --- |
| Name | ISO-to-EC2 AMI Builder |
| Project | `projects/bash-iso-to-ec2-ami` |
| Entry point | `build-iso-to-ec2-ami.sh` for ISO builds, `tools/setup-build-host.sh` for host setup, and `tools/prepare-disk-input.sh` for the Photon diagnostic disk |
| Version | Semantic Versioning, reported by `--version` |
| Platform | x86_64 Linux build host with nested KVM and SELinux Enforcing by default, x86_64 Linux guest, Amazon EC2 target |
| References | [Predecessor Bash builder](https://github.com/usui-tk/ai-generated-artifacts/tree/main/projects/bash-ol-aws-ami-builder), [Oracle Linux image tools](https://github.com/oracle/oracle-linux/tree/main/oracle-linux-image-tools), [Azure Linux 4 installer](https://github.com/microsoft/azurelinux/blob/4.0/docs/iso-installer-in-local-vm.md) |

The project is at the repository sandbox stage. The [test record](TESTING.md#verification-status-summary) identifies the releases covered by completed local checks. Live Nested KVM and AWS qualification requires evidence for the exact committed revision. The vendored Bash Part A is kept in sync with the canonical text. Sandbox intake does not register this project in the canonical `consumers[]` inventory. A future maturity change follows the repository lifecycle procedure. [Repository lifecycle rules](https://github.com/usui-tk/ai-generated-artifacts/blob/main/AGENTS.md)

### B.2 Inputs

| Input | Contract |
| --- | --- |
| `--config FILE` | Readable JSON object, schema 1. Set `host_profile`, `profile`, `run_id`, `work_root`, and `iso.path`. The `qemu`, `guest`, `automation`, and `aws` objects carry per-run settings. Paths resolve from the file's directory. See B.8 for inputs required by `build` |
| `--host-profile ID` | Required for host setup, `host-plan`, and `host-check`. Run commands read `host_profile` from the JSON |
| `--allow-selinux-permissive` | Host setup with `--plan` or `--apply`, `host-plan`, and `host-check`. Explicit opt-in to an enabled host running in Permissive mode, with a warning |
| `allow_selinux_permissive` | Optional top-level JSON boolean for configured operations. Defaults to `false` |
| `--plan`, `--apply` | Exactly one for `tools/setup-build-host.sh`. `--plan` reports selected changes. `--apply` requires root and performs the setup |
| `--aws-cli-fixtures DIR` | Optional source for the pinned AWS CLI ZIP and detached signature during host setup with `--apply` |
| `--resume` | For `install`, resumes an existing installation for the same inputs and invalidates guest proof. Automated checkpoint recovery uses the original `build` command |
| `--fresh`, `--nvme` | `boot` options. Fresh boots use temporary disk and firmware state. Profile-defined boot evidence forces NVMe in the fresh boot |
| `--evidence FILE` | One JSON object captured from the completed fresh boot, required for `accept-guest` |
| `--build-only` | For `build`, stop after verified VMDK export and skip host AWS account checks and publication. Guest repository and artifact access still applies |
| `--apply` | Required for `build`, `publish`, `abort-upload`, and `smoke` |
| ISO and RPMs | Azure ISO acquisition verifies the Microsoft detached signature, signer fingerprint, approved SHA-256, filename, and size. Oracle ISO acquisition uses Oracle's clear-signed checksums, the pinned signer and SHA-256, an exact filename match, and a download size ceiling. Photon GA Minimal and Full use a pinned publisher SHA-512, exact byte length, and checked-in SHA-256. Generic media require a configured SHA-256. Azure offline guest RPMs must be signed by keys trusted by the guest and match the installed kernel where applicable |
| Host profiles | Resolve `OS/VERSION` through `profiles/OS-VERSION/host.json`. Profile data lists RPMs, package repositories, AWS CLI v2 strategy, executable and firmware candidates, and label capability |
| Guest profiles | Resolve `OS/VERSION` through `profiles/OS-VERSION/guest.json`. Profile relatives are files within that directory. Each automated profile keeps its Kickstart, repository definitions, approved OCI RPM inventory, and preparation helpers in its directory. Shared guest code verifies and installs the AWS tools |
| AWS | Use the AWS CLI credential chain. Publication requires an explicit `aws.account_id`, `aws.region`, and `aws.bucket` for a private bucket. Set `aws.role_name` for the existing VM Import role if it differs from `vmimport`. Configure the smoke network and SSM instance profile separately. Use the [AWS config example](config/aws.example.json), [VM Import prerequisites](config/vm-import-prerequisites.yaml), and [caller permissions](config/aws-caller-policies.md) |
| Environment | AWS CLI credential/configuration sources follow AWS CLI semantics. `ISOAMI_HEARTBEAT_SECONDS` controls QEMU heartbeat. Test fixture environment variables are documented in [TESTING.md](TESTING.md) |

The build accepts Amazon Linux 2023, Amazon Linux 2027 public preview, RHEL 10, AlmaLinux 10, Oracle Linux 10, and Rocky Linux 10 profile definitions. The host profiles declare RPMs, package managers, and AWS CLI v2 sources. `host-plan` reports prerequisite packages, source metadata, and descriptive profile fields. The complete profile contributes to the run fingerprint. `host-check` checks actual local OS identity, SELinux mode, KVM availability, QEMU and VMDK support, firmware, and AWS CLI v2. Host readiness also probes QEMU networking support from `-netdev help`. For repository access it prefers QEMU stream with a compatible passt and then tries QEMU user networking with SLIRP. This probe checks local backend availability. The guest transaction verifies DNS and repository access. Guest-side relabel and policy verification run using the guest's native tools to match the installed policy.

#### EC2 build presets

`presets` reports the [preset catalog](config/build-presets.json). A preset selects the existing configuration template, host and guest profiles, host SELinux policy and parent requirements. All presets in this release use x86_64, KVM, UEFI output, IMDSv2 and recorded component versions. `build --preset NAME --apply` uses the same builder, guest adapters and publication code as `build --config FILE --apply`. The caller supplies these options.

| Options | Contract |
| --- | --- |
| `--work-root DIR --run-id ID` | Absolute dedicated path outside the checkout, owned by the build user. Use a new 3–63 character run ID with an alphanumeric first character and alphanumerics, underscores or hyphens thereafter |
| `--account-id ACCOUNT --region REGION --bucket BUCKET` | Required 12-digit expected owner, Region and private S3 bucket. Never pass credentials as options |
| `--role-name ROLE --prefix PREFIX --kms-key-id KEY` | Optional VM Import role, S3 prefix and EBS key. Default role `vmimport` and prefix `iso-to-ec2-ami` |
| `--allow-selinux-permissive` | Optional for `al2023-ol10`. Without it the host must be Enforcing. With it an enabled host may also be Permissive. No parent parameters are accepted |
| `--parent-ami-id ID --parent-run-id RUN` | Required for `ol10-azure4`. Supply the first AMI and its distinct run ID. Permissive is forbidden |
| `--smoke` | Explicitly request billable EC2 launches after registration. Requires `--smoke-subnet-id`, `--smoke-security-group-id`, `--smoke-instance-type` and `--smoke-instance-profile-arn`. Optional `--smoke-key-name`, `--smoke-launch-count` (1 or 2, default 2), `--smoke-allowed-agent-version` (one approved, newer, four-part Agent version). Smoke parameters without the switch are rejected |

Each entry specifies `mode: Enforcing` and Boolean `allow_permissive`. Only a preset with that capability accepts the switch. In the generated configuration `ec2_host.mode` describes the selected policy. It is `Permissive` only when the switch was supplied, preserving the previous opt-in configuration format. The top-level Boolean `allow_selinux_permissive` must agree with that policy. A resumed configuration must still match the catalog, both profiles and parent requirements. The actual mode is recorded in `ec2-host.json` as `selinux_mode` and in `result.json` as `ec2_host.selinux_mode`. An Enforcing host with the switch records `permissive_allowed: true` and `permissive_used: false`. Changing the observed mode after binding the EC2 host requires a new run ID.

The preset parser creates `DIR/ID.json` with mode 0600. It reuses only an identical regular, caller-owned private configuration. The media cache is `DIR/media` and the run is `DIR/runs/ID`. The selected preset and parent, SELinux exception policy and AWS settings contribute to the run fingerprint. A changed parent or omitted binding cannot silently resume the same run. Preserve the generated JSON for `status` and recovery. Use the identical preset invocation on retry. `--preset` is exclusive with `--config`, `--build-only` and explicit `--fetch-iso`. A separate ordinary JSON build may use `--fetch-iso`, including during local export, or `--smoke` for a publishing build with `aws.smoke.ssm` configured.

Before media acquisition the preset checks the running host against its profile, active SELinux mode, boot arguments, STS caller, IMDSv2 instance identity and EC2 DescribeInstances. The account, Region, instance ID, image ID, architecture and state must match. Nested virtualization must be explicitly enabled. The build repeats the live firmware and NVMe probe described below, even when setup has already passed. The normal automated phases still have to install and boot the guest.

The second preset requires a new builder launched from the first AMI. It checks actual UEFI boot, IMDSv2 enforcement, the parent AMI's owner, availability, privacy, empty launch permissions, architecture, HVM, UEFI, ENA, root snapshot mapping, run/profile/kernel tags, and the local OS version and running UEK. It verifies local EFI, no pending relabel, cloud-init completion, active and enabled SSM Agent, NVMe root and ENA. A readable GRUB default must match. Restricted access to the saved default produces a warning and `default_kernel_verified: null`. The installed guest already checked its persistent default while preparing the image. The local Agent check does not establish SSM connectivity. The EC2 host identity and parent snapshot must remain stable across retries.

The child snapshot must differ from the parent before registration. The registered AMI and snapshot must also be distinct from the parent when publishing or running smoke. Both presets check the registered image with DescribeImages and require empty launch permissions from DescribeImageAttribute. The private chain is an explicit test exception. Retain the first host's cumulative Permissive flag and assess full Enforcing acceptance separately. Hosting EC2 instances, IAM, network and data-volume provisioning and resource retirement remain operator actions. [Oracle KVM support boundary](https://docs.oracle.com/en/operating-systems/oracle-linux/10/kvm-user/kvm-SystemRequirementsandRecommendations.html) · [EC2 nested virtualization](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nested-virtualization.html)

#### Build-host setup

`tools/setup-build-host.sh --host-profile ID --plan` previews setup without writing configuration, installing RPMs, or querying repositories. It matches the selected profile to the local OS ID, major version, and architecture. When `jq` is missing, setup uses the vendor Python runtime to validate the profile before any package installation. Apply installs `jq` where needed and uses the profile's package manager to install required RPMs. The [host setup regression](TESTING.md#build-host-setup-and-selinux-policy) compares the two validation paths.

Setup also ensures `curl` and `gpg` are available for verified ISO acquisition, installing the distribution packages that provide those commands when needed.

The AL2023 host profile alone permits `coreutils_alternate: "coreutils-single"`. Prefer `coreutils`. To use an already installed alternate, require RPM ownership and successful `--version` execution for `stat`, `realpath`, `sha256sum`, `readlink`, `id`, `mktemp`, `timeout` and `truncate`. Repeat after package installation. Fail on an invalid alternate. If neither provider exists, request the profile's standard package. No forced swaps are allowed. `coreutils_provider` records the selected provider or null when no provider was identified.

For AWS CLI v2, setup checks the profile's native package first. When the profile permits the ZIP and a successful catalog query confirms the required package is unavailable, setup verifies an existing managed installation or uses the pinned AWS installer. It accepts the archive and detached signature from `--aws-cli-fixtures DIR` or obtains the locked files from AWS. The shared installer verifies the locked digests and publisher key. A repository query, RPM transaction, or CLI verification failure stops setup. [AWS CLI installer](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)

The setup receipt distinguishes `aws_cli.verified_source` from the CLI that provided `aws_cli.nested_model`. Boolean `aws_cli.rpm_upgrade_requested` records whether setup ran the targeted package upgrade for a missing nested model. It is false for a plan, initial install alone or an already capable CLI. An upgrade request may leave the installed version unchanged. On early failure there may be no receipt. Retain stderr and the package transaction record.

With `--apply --kvm-user NAME`, verify the primary publisher again after CLI selection. Run `tools/check-awscli-model.sh --s3-only` against its absolute path with credentials disabled. Verify ten S3 input models, including conditional writes, part checksums, completion type and object size. Missing fields, failed commands or malformed responses stop setup before KVM provisioning. This does not test IAM or send S3 requests. The optional EC2 companion is limited to host identity checks. Standalone `--require-nested-cli` retains its EC2-only scope.

**KVM provisioning and qualification.** `--kvm-user NAME` on the setup tool authorizes preparation of the specified non-root local account and implies `--require-nested-cli`. It is required by the two-host operating procedure. Without that switch, setup retains the package and policy workflow. Plan validates the local identity and records the request without calling AWS, changing groups or starting QEMU. Apply uses a privileged host lock. It selects `kvm_intel` or `kvm_amd` from the exposed VMX or SVM flag and loads a missing module. It checks the real character node against the kernel device number and tests an open in the named user's context. When access is missing it permits only append-only membership in the matching local `kvm` group with read/write permissions, followed by another open test. No device permissions or nested module parameters are changed. Group membership persists. No automatic rollback is implied on failure.

For the fixed path `/dev/kvm`, require a character device and reject a symbolic link. Read `%t:%T %u %g %a` with GNU stat, require a successful exit and validate the entire record before arithmetic. Convert each one-to-eight-digit hexadecimal device number to decimal and compare the pair with `/sys/class/misc/kvm/dev`. Preserve owner, group and mode checks. GNU stat 8.32 can silently print `?r:?r` for `%Hr:%Lr`. Never accept an unreadable or malformed result or substitute a fixed device number.

When a reboot is necessary the assessment stays null and `status` is `reboot-required`. Reapply afterwards. Otherwise setup starts the public `host-check --verify-nested-kvm` through `runuser` in a fresh context with a clean environment and the instance role. The project must be executable by that account. The receipt must contain a single matching profile, effective UID, successful runtime and verified EC2 status with an empty blocker list and exit zero. A failed qualification returns nonzero with `status: kvm-failed`. Earlier input, privilege or provisioning failures may stop before the final JSON. Preserve stderr and any partial changes. A new group assignment requires a fresh operator login, indicated by `nested_kvm.provisioning.relogin_required`.

**Host assessment.** Standard `host-check` retains its offline scope. All readiness reports reject `selinux=0` and `enforcing=0` as separate kernel arguments (`selinux-boot-override`), including opted-in diagnostics. Failure to read the command line gives `selinux-boot-args-unreadable`. With `--verify-nested-kvm` the current session must be non-root. Prerequisites include the matching OS and SELinux policy, visible CPU extension, usable device, firmware, CLI and tools. The local runtime and read-only EC2 checks run separately after preflight. A local success cannot mask a failed IMDSv2, STS or DescribeInstances check. The instance must be running, in the matching account and Region, with explicit `NestedVirtualization: enabled`. Host-level checks do not replace binding to the intended deployment account, parent AMI, guest kernel and actual UEFI in the build preset. Vendor support is reported independently in `nested_kvm.vendor_support`. A host profile may omit both `nested_vendor_support` and `nested_vendor_warning` for an unassessed policy. Otherwise supply a lowercase alphanumeric identifier with single intervening hyphens and a Boolean respectively. Both profile readers reject missing partners and invalid types. A true flag emits the identifier on stderr and in the host check's `warnings` array, independent of the runtime verdict. Oracle Linux 10 uses `nested-kvm-not-supported-by-oracle`. RHEL 10 uses `aws-l0-not-tested-by-red-hat`. An advisory does not certify support or change readiness.

Standalone host planning and checks use the host profile for UEFI firmware and require the repository network for full readiness. Ignore inherited `OVMF_CODE`, `OVMF_VARS`, `EC2_PRESET` and `REPOSITORY_UPDATES` settings. A build can still specify a validated firmware pair in JSON.

For nested checks and preset builds, inspect `-device help` with a bounded timeout. `qemu_nvme_model` is true for the PCI `nvme` controller, false for a recognized listing without it, and null for inconclusive or unrequested checks. A namespace alone is insufficient. When the listing excludes the controller, try only other configured paths advertising that controller. If none qualifies, report `qemu-nvme-model-unavailable`. An inconclusive result still requires runtime validation. Do not change repositories or install an alternate virtualization stack automatically.

**Execution evidence.** Bash calls the isolated standard-library Python QMP worker with the selected QEMU and OVMF pair. Each probe uses a private temporary directory, disposable OVMF copies, a blank 32 MiB sparse NVMe device, q35, two virtual CPUs, 512 MiB RAM, no NIC and KVM only. After a correlated QMP handshake it checks `query-kvm`, prelaunch state, both CPU indices and the named disk's baseline bytes. After `cont` it requires a running VM and a positive read delta for that disk. Only an expected host-requested shutdown is accepted during `quit`. Commands share a 30-second deadline. Invalid replies, timeouts, unverified acceleration or a failed child exit prevent success. The test stops at firmware I/O. It cannot certify a guest OS, networking or AMI. Build evidence is under `ec2_host.kvm_runtime`. Saved evidence is not a fresh check. [QEMU QMP reference](https://www.qemu.org/docs/master/interop/qemu-qmp-ref.html) · [Linux nested guests](https://docs.kernel.org/virt/kvm/x86/running-nested-guests.html)

With `--verify-default-kernel` the plan records the request without running GRUB commands. Apply checks the saved GRUB default as root against `/boot/vmlinuz-$(uname -r)` before and after provisioning. Failure to read the saved kernel or a mismatch stops setup. Retain `default_kernel_verified: true` from apply when the unprivileged build cannot repeat the read. The switch never changes the boot loader.

With `--require-nested-cli` the plan records `aws_cli.require_nested_cli`. Apply probes the verified CLI's offline RunInstances input model. If the RPM lacks the nested CPU option, setup requests an upgrade of that package and verifies the RPM and model again. If the field is still absent, an allowed signed CLI may be installed alongside the RPM. The report distinguishes `aws_cli.verified_source` from `aws_cli.nested_model`. A missing field in a valid native DescribeInstances response permits one new read with the independently verified companion. An explicit disabled state is never overridden. A failed repository transaction, invalid CLI or unverifiable EC2 response stops execution. The Oracle host profile includes passt and its SELinux policy for QEMU stream networking.

Standard setup sets the persistent SELinux configuration to `SELINUX=enforcing`. It reports the running and configured modes and whether the operator must reboot. A successful exit confirms completion of the requested setup operation. When the report marks a required reboot, complete it and run `host-check` as the build user to determine readiness. [Amazon Linux 2023 Enforcing](https://docs.aws.amazon.com/linux/al2023/ug/enforcing-mode.html)

For an enabled host running in Permissive mode, setup accepts the explicit `--allow-selinux-permissive` exception when the saved mode is Permissive or Enforcing. The diagnostic plan reports `selinux.configuration_change_required: false`. Apply installs the required packages, preserves the saved SELinux mode and file, and completes with `status: "ready"` and `selinux.reboot_required: false`. Setup emits a warning on stderr and records `selinux.permissive_used: true` and `warnings: ["selinux-permissive-allowed"]`. Setup records whether the option was supplied in `selinux.permissive_allowed`. An already Enforcing runtime takes the standard setup path even when the option is supplied. Disabled SELinux, the `selinux=0` and `enforcing=0` kernel options, and an attempt to use the exception with a saved Disabled mode require operator remediation.

#### Host SELinux policy

For an AL2023 Permissive diagnostic, select `amazon-linux/2023`, pass `--allow-selinux-permissive` to setup and the host checks, and set `allow_selinux_permissive` to `true` in the top-level build JSON. For Enforcing operation on AL2023 or a RHEL 10 family host, use the matching host profile and the standard setup and host checks. Set `allow_selinux_permissive` to `false` or omit it. The [host setup procedure](README.md#prepare-an-ec2-build-host) lists the RHEL family profile IDs and commands.

The default host check requires both an enabled SELinux policy and the actual mode `Enforcing`. With explicit opt-in, the host check accepts `Permissive` only when SELinux reports itself enabled. A successful exception adds `selinux-permissive-allowed` to `warnings` and emits a diagnostic on stderr. The report preserves `selinux.required_mode` as `Enforcing` and records `selinux.permissive_allowed` and `selinux.permissive_used`. Disabled and unknown SELinux modes remain blockers under either policy. A run keeps the exception on record. Each configured operation writes `selinux.permissive_used_in_run` to the run's `host-evidence.json`, and the value stays `true` once any operation of that run used the exception. A later operation that does not use the exception adds `selinux-permissive-used-earlier-in-run` to `warnings`. Both cases repeat the notice as a `[WARN]` line in the operation's diagnostic log. An unreadable `host-evidence.json` stops the operation. All other host readiness gates, the guest's own SELinux requirements, and the Enforcing host-qualification procedure apply.

### B.3 Outputs

Read-only reports such as `host-plan`, `host-check`, `plan`, and `status` use JSON on stdout. Host setup, `build`, `publish` and `smoke` also print JSON on success. Host setup reports the operation, profile ID, package manager, package list, ISO acquisition commands, AWS CLI source, SELinux status, and warnings. Its `status` distinguishes `planned`, `ready`, and `reboot-required`. Its `selinux.reboot_required` indicates whether the selected setup requires a reboot. `challenge`, `--version`, and the profile catalogs print scalar or line-oriented values. Failures exit nonzero. Operator diagnostics go to stderr. See the action help for argument scope.

Each run stores its output under `work_root/run_id`. This includes `run.json`, `host-evidence.json`, `install.qcow2`, `fresh-boot.json`, `guest-evidence.json`, `artifact.json`, the VMDK, and `aws-state.json` as phases complete. The guest kit ISO carries an internal `profile.json`. After preflight and run lock acquisition, each stateful command records its stderr under `work_root/run_id/<command>.stderr.<unique>.log` with mode 0600 and also emits it to the terminal. Machine-readable stdout is unaffected. Early preflight errors and QEMU serial outputs are separate. Keep logs, downloads, AWS configuration, and evidence in the run workspace.

The builder preserves `build-host.json` at build time, `media-evidence.json` for integrated acquisition and `ec2-host.json` for verified presets. `result.json` records the operation result once the run is locked and logging has started. A failure records `success: false`, command, run ID, phase and exit code. An error before the lock may leave no new record. Check the invocation exit status first. `status` is local and includes `basis`, `last_result`, `host_at_build`, `media` and `ec2_host`. A previously registered AMI may remain available after a later check fails.

### B.4 Phase map

| Phase | Individual commands | Required result |
| --- | --- | --- |
| Prepare | `profiles`, `host-profiles`, `tools/setup-build-host.sh`, `host-plan`, `host-check`, `plan` | Host readiness and immutable input checks succeed |
| Install | `install`, `guest-kit`, `boot` | The verified installer creates a target disk and guest preparation completes using the read-only kit |
| Verify | `boot --fresh`, `challenge`, `accept-guest` | A stopped disk and completed challenge match the guest evidence |
| Export | `export` | A stream-optimized VMDK passes QEMU conversion and integrity checks and is sealed in the artifact manifest |
| Publish | `publish --apply`, `abort-upload --apply`, `status` | S3 verification, snapshot import, and private AMI registration are recorded or an owned incomplete upload is canceled |
| Smoke | `smoke --apply` | EC2 launch and infrastructure checks complete and any configured SSM guest verification is recorded |

`build --apply` executes Prepare through Publish under one run lock. `build --apply --build-only` runs Prepare through Export under the same lock. Use the individual commands for manual profiles and diagnostic operations. Use `build --smoke --apply` to include the SSM smoke phase, or `smoke --apply` for the existing separate entry point.

### B.5 Firmware, image identity, and retry

UEFI is default, including when the profile omits firmware fields. The project uses read-only OVMF code and per-run variable state. A guest or target that requires BIOS must declare `vm.firmware=bios`, `target.boot_mode=legacy-bios`, and a nonempty `target.bios_reason`. The operator must provide readable SeaBIOS firmware if it cannot be detected. The same boot contract continues through EFI or BIOS installation, media-free boot, export, and EC2 registration. All three automated profiles use UEFI and require fresh, media-free NVMe root evidence before export.

The run captures an input fingerprint and serializes mutating local phases with a lock. The fingerprint covers profile data, staged installer and guest inputs, the shared CLI and SSM verification assets, and the guest evidence collector. AWS publication settings can be completed after a local build. State writes use atomic replacement. A completed fresh boot records a nonce and the original disk hash after an isolated boot. Any later writable boot invalidates the proof. Evidence binds the proof to the stopped disk, declared architecture, requested boot mode, required services, SDK/tool versions where enabled, and guest identity. Normal resumption uses the same release, settings and run state. Start a new run ID when migrating prior inputs. Consult `status` after interruptions.

### B.6 Azure Linux guest preparation and operations

The interactive installer and guest login instructions below apply to the individual phase commands. See B.8 for unattended control of installation, preparation, and fresh-boot acceptance.

`tools/build-azure-kickstart-seed.sh` generates the seed from a public SSH key and returns the ISO path and SHA-256. Supply both as `qemu.seed_iso` and `qemu.seed_sha256` before starting the run. In the stock live ISO, choose **Try**, mount `ISOAMI_KS` read-only and run the wrapper for the empty, disposable `/dev/vda`. The wrapper verifies UEFI, the manifest, and the target before invoking Anaconda against the offline repository. With QEMU SLIRP support, `qemu.bootstrap_ssh_port` can expose only the ordinary guest boot to `127.0.0.1` for the temporary `isoami-build` account. Guest preparation uses a read-only `ISOAMI_GUEST` kit. Wait for initial SELinux relabel where applicable. The guest helper checks RPM signatures with guest keys, disables online package repositories, rejects incompatible kernel-development inputs, and applies `restorecon` and context checks inside the guest.

Microsoft support and lifecycle commitments cover Azure scenarios. The Azure Linux profile is an evaluation path for EC2. [Azure Linux support scope](https://learn.microsoft.com/en-us/azure/azure-linux/report-issues-request-features)

The Azure Kickstart includes the upstream firewalld package and a 512 MiB swap LV. Check the desired ingress policy and the root-volume growth separately during EC2 acceptance. The Microsoft [Linux packages guide](https://learn.microsoft.com/en-us/linux/packages) and [Azure Linux 4 x86_64 production repository](https://packages.microsoft.com/azurelinux/4/prod/base/x86_64/Packages/k/) are the source of the Azure package catalog. The recorded RPM evaluation baseline is kernel `6.18.64-1.1.azl4.x86_64` and DKMS `3.4.1-4.azl4`. Provisioning requires the runtime and matching development packages for the kernel actually booted. The project verifies the pinned ENA archive and DKMS result, the effective ENA module, and the ENA copy in the initramfs. Preserve signed package and kernel evidence when changing the baseline.

The legacy offline Azure preparation accepts optional SSM Agent and AWS CLI v2 inputs from their signed artifact paths. Current automated builds provision both tools by default. The SSM workflow verifies both supplied RPM pins and the trusted signer, and the AWS CLI ZIP workflow verifies the locked archive, detached signature, and signer fingerprint. To upgrade an existing signed SSM install, follow `install-ssm-agent.sh` usage for `--replace-from` and provide the approved signer and both identities. For a locally managed Azure kernel transition, use the installed kernel transition helper's `checkpoint`, `stage`, `commit`, `confirm`, and `rollback` actions with `--apply` according to help. Preserve the previous kernel and match the replacement RPMs, ENA, GRUB, initramfs and booted state. The current transition procedure is scoped to the Azure ISO's fixed GRUB UEFI layout. Secure Boot, BLS, UKI, and a host with other DKMS drivers require a separately qualified transition procedure.

Before sealing an Azure AMI, remove the temporary build account and its SSH key and sudo configuration. Remove the build-time private DKMS signing key from `/var/lib/dkms/mok.key` if present. Preserve the intended trust policy and boot files. Run a fresh, media-free NVMe boot after cleanup. The kit provisions a systemd service that reads the SMBIOS challenge and records `ISO_AMI_GUEST_EVIDENCE` on serial. Retain the verifier and its helper files in the image, so verification of the booted kernel, services, and disk uses the same bytes later exported. The service only runs the evidence path for the explicit `isoami-validation-` SMBIOS serial marker. A normal EC2 boot uses ordinary instance serial identity. Collect only the JSON payload and accept it once the guest shuts down. Confirm the service stays inactive on a normal EC2 boot.

### B.7 AWS ownership and smoke proof

The VM Import workflow uses the configured account, region, private bucket and role. The default S3 object prefix is `iso-to-ec2-ami`. Explicitly configured prefixes control the object path. S3 checks verify object ownership and checksum, with composite checksum tracking for multipart VMDKs. The default multipart threshold is 134217728 bytes. The operation's state identifies uploaded objects and imports for retries. The abort command requires `--apply` and targets the run's incomplete upload. `status` reads the run's recorded resource IDs via `aws_resources`. Confirm them against the target account and Region before teardown. [Cleanup procedure](config/aws-caller-policies.md) Keep the external state directory through recovery.

A smoke request checks EC2 state with a fresh test launch. With an SSM instance-profile ARN configured at `aws.smoke.ssm.instance_profile_arn`, the configured smoke path waits for SSM to report `Online` with the sealed agent version and uses an authorized read-only `AWS-RunShellScript` probe. To accept a known newer agent after an authorized AWS-side update, set `aws.smoke.ssm.allowed_updated_agent_version` to one exact, numerically newer, four-field version before publication. The version in SSM and the probe must agree. The result records the sealed version, observed version, and whether an update was observed. The sealed image check always uses the pinned version. The probe uses IMDSv2 and binds the instance ID, challenge nonce, OS, kernel, NVMe root, and ENA to the launched guest. A guest prepared with SSM requires that instance profile. Launch count defaults to two with SSM or one without. Set `aws.smoke.launch_count` to 1 or 2 to override it. A smoke run without the SSM path reports `control-plane-ok-guest-unverified`. Preserve source state and AWS resource identifiers in the acceptance record. Clean up test instances and other temporary resources explicitly under the operator's AWS account.

Integrated smoke validates the SSM policy before guest installation. Running instances must report the expected `CurrentInstanceBootMode`. The `ISOAMI_PROBE_V2` guest record also binds OS ID, version, cloud-init completion and the observed AWS CLI v2 version to sealed evidence. The V2 marker requires the agent unit to be both enabled and active at probe time. It does not attest to persistence after reboot or the exact cloud-init datasource name. Two smoke slots must return distinct boot IDs. V1 intents and completions cannot satisfy a V2 probe. Retain their original state and use a new run for V2.

### B.8 Automated build

Run `./build-iso-to-ec2-ami.sh build --config FILE --apply` on a prepared build host. An unattended profile declares a profile-relative `installer.automation` path. The adapter validates and stages distribution-specific inputs, supplies QEMU installer arguments, and emits installer and preparation completion records. The coordinator handles common host checks, locks, fresh-boot verification, sealing, and AWS publication. The `installer.mode` field selects behavior for individual phase commands. The presence of `installer.automation` selects the unattended path when invoking `build`. A new repository-backed profile declares its package manager, inventory stage (installer or prepare), optional preparation assets and kernel release constraint, and the supported SSM verification policy. Shared logic uses these capabilities. The profile adapter keeps its own OS-specific installation and preparation commands. The generic interactive profile uses the individual phase commands. Keep a dedicated run ID for each automated build.

| Configuration | Requirement |
| --- | --- |
| `host_profile`, `profile`, `run_id`, `work_root` | Choose the actual host profile and one of `azure-linux/4.0`, `oracle-linux/10`, or `photon-os/5.0` as the guest profile. Put the configuration, input assets, and work directory outside the checkout |
| `iso.path` | Local original vendor ISO matching the approved guest profile digest. The companion `tools/fetch-iso.sh` applies the selected profile's acquisition policy in B.10 |
| `iso.sha256` | Use an explicit approved digest to select Photon Full. Configured generic media require their own SHA-256. See B.13 for Photon variant selection |
| `guest.source_archive` | Optional local copy of the pinned ENA source. Omit it to acquire the official AWS source defined by the lock and its exact SHA-256. If the codeload archive is unreachable or its bytes change, provide an archived copy that matches the approved SHA-256. Changes to the approved artifact require verifying the upstream source and reviewing the lock and profile together before rebuilding. `guest.rpm_dir` belongs to the offline preparation path |
| `guest.ssm_agent_dir`, `guest.aws_cli_dir` | Optional local caches of verified AWS artifacts. CLI priority remains official OS repository, then the signed AWS installer after confirmed no candidate |
| `aws.account_id`, `aws.region`, `aws.bucket` | Required for AMI publication. Set the explicit target account and Region, with a pre-provisioned private S3 bucket. Use an AWS CLI credential source for that account and configure the existing VM Import role and publish options |
| `automation.install_timeout_seconds`, `automation.prepare_timeout_seconds`, `automation.verify_timeout_seconds` | Integer seconds from 1 through 14400, defaulting to 7200, 3600, and 900 respectively |

Use the example for [Azure Linux 4.0](config/azure-linux-4-build.example.json), [Oracle Linux 10](config/oracle-linux-10-build.example.json), or [Photon OS 5.0](config/photon-5-build.example.json). The builder resolves relative paths from the supplied JSON's directory and binds the run to its effective settings and inputs. User-supplied `qemu.seed_iso`, `qemu.seed_sha256`, and `qemu.bootstrap_ssh_port` are for manual runs.

Before starting the installer, `build` checks the supported profile, host readiness, original ISO hash, and profile-specific guest inputs. A build that publishes also checks AWS caller identity and bucket ownership, Region, and public-access settings. The bucket must have all four bucket-level Block Public Access settings enabled, with a private policy if a policy is present. The caller needs permissions for the bucket location, Block Public Access, and policy status queries as well as the publication operations. The invocation requires `--apply`. AWS publication can create billable storage and AMI resources.

The adapters use the verified original ISO as the installer bootstrap. They install or update the guest package set through explicit HTTPS repositories operated by the OS vendor. Azure uses `isoami-azurelinux-base` with RPM and repository metadata signature checks. Oracle uses `isoami-ol10-baseos`, `isoami-ol10-appstream`, and `isoami-ol10-uekr8` with RPM signature checks. Photon uses TDNF with `photon-release` and `photon-updates`, HTTPS, and RPM signature checks during guest preparation. Each selects one x86_64 kernel release and installs the exact matching runtime and development RPMs. `/var/lib/iso-ami/repository-install.json` records the selected kernel, enabled repositories, and SHA-256 of the sorted OS RPM inventory in `repository-install.rpms`. The final verification boot must run the selected kernel. The Photon preparation stage can build for a newly installed kernel before the final reboot. A new run can resolve newer official packages. The OCI inventory supplies additional package name and architecture requirements. See [B.11](#b11-oci-based-rpm-provisioning) for the resolution and provisioning receipt.

The host uses `passt` over a private QEMU stream socket when available, or QEMU's SLIRP user network. They provide outbound repository access without forwarded ports. The Photon installer runs without a NIC, and the installed guest enables egress during preparation. The verification VM is disk-only with no NIC. Amazon Linux's standard stack uses `passt`. The operator's host network policy governs guest outbound access during the package phases. [Amazon Linux virtualization](https://docs.aws.amazon.com/linux/al2023/ug/virtualization-getting-started.html)

The automated profiles build ENA from the pinned AWS source. Azure uses DKMS against its official runtime and development packages. Oracle uses Kbuild against the selected UEK. Photon uses Kbuild against the selected standard Photon kernel. A Kbuild module applies to the exact kernel for which it was built. An Oracle or Photon kernel change requires rebuilding and validating the ENA module and the corresponding initramfs for that kernel before the AMI is accepted. The Oracle and Azure preparation stages load the module on the running target kernel. The Photon verification boot loads it after switching to the prepared kernel. The verification VM checks real NVMe root ancestry, the serial kernel console and enabled serial getty, repository receipts, SELinux Enforcing where specified, effective ENA ABI and initramfs bytes, an enabled and active SSM unit with the expected version, and AWS CLI v2 origin. The generic interactive profile needs an OS-specific adapter for this automated provisioning contract.

Common guest tooling uses the declared distribution and verification policy in `guest.ssm_agent`. The installer checks the declared guest identity and allows the detached-signature transaction only for the guarded Oracle Linux 10 policy. Oracle Linux uses `oracle-linux`, and Azure Linux uses `amazon-linux`. The Photon policy is `photon-os`. AWS Systems Manager lists Oracle Linux through 9.x and omits Azure Linux and Photon OS. For all three automated profiles, the tool verifies the packaged agent locally and verifies managed-node communication in the target account. All three policies specify `guest.ssm_agent.base_url` as `https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent`. The build fetches `VERSION/linux_amd64/amazon-ssm-agent.rpm` and its `.rpm.sig`, with `version` locked to `3.3.5828.0`. The `rpm_sha256` and `signature_sha256` locks apply to downloads and local caches. The installer requires the pinned AWS key fingerprint `1C5B395CBE5E74E2F1CA21592784DBF388D19D46`. [Oracle Linux instructions](https://docs.aws.amazon.com/systems-manager/latest/userguide/agent-install-oracle.html) / [Amazon Linux instructions](https://docs.aws.amazon.com/systems-manager/latest/userguide/agent-install-al2.html) / [SSM supported systems](https://docs.aws.amazon.com/systems-manager/latest/userguide/operating-systems-and-machine-types.html)

Oracle Linux 10 RPM rejects the SHA-1 self-certification in the AWS publisher certificate. The Oracle installer path checks guest identity and architecture, authenticates a private copy using the locked hashes and AWS SHA-2 detached signature, and verifies RPM digests with a package-scoped transaction policy. The guest and host system crypto policy files stay intact. Azure Linux and Photon verify the detached signature and use a temporary RPM keyring to verify the embedded signature. The common installer checks the package's identity, version, and installed file integrity and enables its unit for subsequent guest boot. It leaves the service stopped during preparation. A fresh boot verifies the service locally. Online registration is part of EC2 smoke. [AWS SSM Agent signature verification](https://docs.aws.amazon.com/systems-manager/latest/userguide/verify-agent-signature.html)

The guest CLI installer queries the enabled official repositories in package-name order `awscli2`, `awscli-2`, `aws-cli-v2`, `aws-cli`, then `awscli`. DNF selects the latest eligible RPM per name and architecture. The Photon TDNF query collapses identical results and rejects conflicting candidate versions for the same name and architecture. The installer prefers x86_64 over noarch for that name and verifies the installed NEVRA and executable. The fallback uses the locked AWS ZIP version `2.43.3` only after a successful query finds zero eligible v2 candidates. Metadata, signature, dependency, installation, and executable verification errors fail the phase. The guest records its verified executable version and RPM or ZIP origin. A selected native RPM uses its packaged executable. The signature-verified fallback links `/usr/local/bin/aws` to the pinned executable under `/opt/iso-ami/aws-cli/`. A conflicting launcher stops preparation. The build-host AWS CLI strategy is defined separately in B.2. [AWS CLI installer](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)

The run lock covers the entire sequence. `automation-run.json` records `pending`, `installing`, `installed`, `preparing`, or `prepared` and records the disk SHA-256 at completed checkpoints. `automation-install.serial.*`, `automation-prepare.serial.*`, and `automation-verify.serial.*` retain serial diagnostics. Reinvoke `build` with the original configuration, inputs, and run ID to retry from a completed checkpoint or recover a stateful publication failure. Use a new run ID after changing the bound inputs or settings. Keep the state and logs when installation or preparation was interrupted at an unverified checkpoint, and start a new run ID. Use `status` before retrying. Its `automation` field reports the checkpoint in the saved run directory.

After all requested checks pass, `build` emits one JSON object with `run_id`, `profile_id`, `run_dir`, `ami_id`, `ami_name`, `ami_available`, `snapshot_id`, `account_id`, `region`, and `artifact_path`. The extended result includes `success`, `config_path`, `artifact_sha256`, `boot_mode`, `host_profile_id`, `selinux`, `ec2_host`, `launch_permissions_verified`, `smoke_requested`, `smoke_status` and `aws_resources`. Without smoke in this invocation, `smoke_status` is null. For an actual EC2 test launch with required SSM guest proof on automated repository profiles, use `smoke --apply` with the same run state. [EC2 acceptance](TESTING.md#ec2-acceptance)

With `--build-only`, the host preflight requires QEMU, KVM, UEFI firmware, the host SELinux policy in B.2, and the applicable local packages. Host AWS CLI v2 and AWS account configuration are needed during publication. The guest still obtains SSM Agent and CLI v2 during the build. Success returns `run_id`, `profile_id`, `run_dir`, `artifact_path`, `artifact_sha256`, `manifest_path`, and `guest_evidence_path`. You can add AWS settings and use `publish --apply` or rerun `build --apply` with the same run ID. Keep all local build inputs and settings fixed. Publication verifies the sealed VMDK before using it.

The AWS backend uploads the standalone VMDK and uses the VM Import/Export disk-as-snapshot operation before calling `RegisterImage`. The AMI uses the name `iso-to-ec2-ami-<guest-slug>-<version>-<run-id>`. The version comes from the pinned guest identity or defaults to the selected profile version. For Oracle Linux 10.3 the prefix is `iso-to-ec2-ami-oracle-linux-10.3-`. The AMI and imported root snapshot carry `Name`, `BuildRunId`, and `GuestProfile`. Snapshot tagging verifies the completed import and snapshot owner before registration. Each automated profile requires separate EC2 acceptance. The published VM Import operating system list omits Azure Linux 4.0 and Photon OS 5.0. It lists Oracle Linux 10.0-10.1. The Oracle profile pins 10.3. [AWS disk snapshot import](https://docs.aws.amazon.com/vm-import/latest/userguide/vmimport-import-snapshot.html) / [AWS VM import requirements](https://docs.aws.amazon.com/vm-import/latest/userguide/prerequisites.html)

At the end of preparation, the automated profiles clean downloaded RPM package files from the package-manager cache without a new repository lookup. Repository metadata, receipts, and operational logs remain available for diagnosis. The automated profiles install the official guest resize utilities as VM boot dependencies. Oracle and Photon use cloud-init to grow the root partition and ext4. Azure uses a one-PV root VG/LV resize service that checks the final root GPT partition before extending the partition, PV, LV, and ext4 in order. Initial EC2 login uses the configured SSH key with `cloud-user` on Oracle, `azureuser` on Azure, and `photon` on Photon. Test expansion on a larger boot volume as part of EC2 acceptance. [Disk growth, login, and smoke](TESTING.md#ec2-acceptance)

### B.9 Oracle Linux 10 guest profile

The `oracle-linux/10` profile pins the Oracle Linux 10.3 x86_64 full DVD for installer bootstrap. It stages Anaconda and a read-only Kickstart seed, uses OVMF, and writes GPT and an EFI System Partition to the disposable target. The installer uses the official Oracle BaseOS Latest, AppStream and UEKR8 repositories, records and installs an exact `kernel-uek`, `kernel-uek-core`, `kernel-uek-modules`, `kernel-uek-modules-core` and `kernel-uek-devel` set, and selects that UEK with `grubby`. It checks `grubby --default-kernel`, configures `ttyS0,115200n8` and `serial-getty@ttyS0.service`, and preserves Oracle shim, GRUB, and the EFI fallback at `/boot/efi/EFI/BOOT/BOOTX64.EFI`. The bootstrap DVD kernel and the installed default kernel are independent. [Installer boot options](https://docs.oracle.com/en/operating-systems/oracle-linux/10/install/install-InstallationBootOptions.html) / [Oracle UEKR8 package index](https://yum.oracle.com/repo/OracleLinux/OL10/UEKR8/x86_64/)

Oracle selects UEK persistently with `DEFAULTKERNEL=kernel-uek-core` and `UPDATEDEFAULT=yes` and sets the exact `grubby` default. Guest preparation and fresh boot evidence check the persistent kernel choice. Oracle builds ENA with Kbuild from AWS source against the selected UEK's versioned headers and symbol versions. Preparation installs that module, rebuilds the NVMe-ready initramfs and verifies the module contents. Rebuild and requalify the Oracle image when changing UEK release. On the release-candidate date, the official index exposed `6.12.0-209.119.7.el10uek.x86_64`; the installer resolves the latest eligible release while installing the guest. [Oracle profile](profiles/oracle-linux-10/guest.json) / [Oracle acceptance](TESTING.md#oracle-linux-10-uefi-acceptance)

After the target RPM transaction, the installer requires `VERSION_ID=10.3`. Preparation verifies both `ID=ol` and the declared minor version. A different DVD or a repository update that advances the installed release causes the build to stop. The Oracle profile installs firewalld. Verify the effective firewall policy and ingress in the target instance. The guest toolkit binds the same expected release. To qualify a new minor release, verify the matching official DVD and checksum, update the media lock and target identity as one profile change, verify the repositories, Kickstart, and kernel/development RPM pair, and then re-run the documented acceptance before adopting the new pin. Use a new run ID with the changed profile. [Oracle Linux 10 UEFI acceptance](TESTING.md#oracle-linux-10-uefi-acceptance)

### B.10 ISO acquisition transport

Oracle Linux and Azure Linux verify the vendor signature, signer, expected filename, and SHA-256 before accepting any alternate transport. Photon loads the approved variant from the checked-in publisher SHA-512, SHA-256, and byte length. Its acquisition receipt uses `verification_method=publisher-checksum-pin` with a null signature source and signer fingerprint.

The downloader tries an optional profile Metalink URL or an advertised HTTPS `Link` with a Metalink media type. It accepts authorized HTTPS hosts and descriptors whose filename, trusted digest, and any declared size agree with the profile. Invalid or unavailable descriptors and exhausted mirrors fall back to the official direct URL. The downloader verifies the content digests and applies the profile's exact size or size ceiling before atomic publication. [Metalink RFC 5854](https://www.rfc-editor.org/rfc/rfc5854)

`tools/fetch-iso.sh --profile ID --check-source` verifies signed source metadata for Oracle and Azure. On Photon, it reports `status=publisher-checksum-pinned` from the local lock without fetching the publisher page or the ISO. Use `--output FILE` to obtain and verify the ISO. The JSON receipt for a new transfer records `download_transport`, `metalink_source_url` when attempted, and `effective_source_url`. The builder consumes the verified local file through `iso.path`.

Maintain a new vendor ISO as a reviewed profile update. Verify the newly published signature or publisher checksum according to the profile policy. Update the permitted file name, size bound and digests together, validate the updated installer and repository package inputs, then requalify a fresh run. The pinned AWS CLI signing key (`FB5DB77FD5C118B80511ADA8A6310ACC4672475C`) expires on 2027-07-01 and the pinned SSM Agent signing key (`1C5B395CBE5E74E2F1CA21592784DBF388D19D46`) on 2027-11-25. If an AWS signing key expires or changes, obtain the vendor's approved public key and fingerprint, review the key and artifact pins together, and re-run verification with the official release artifacts. [AWS CLI signature verification](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) / [SSM Agent signature verification](https://docs.aws.amazon.com/systems-manager/latest/userguide/verify-agent-signature.html)

### B.11 OCI-based RPM provisioning

The official OCI base image is the vendor's minimal userspace selection. The digest-locked inventory provides a baseline for choosing the minimum VM package set. Profile assets add boot and EC2 requirements and describe any container-specific package mappings or exclusions. The approved OS repositories supply the RPMs, and the guest records resolved and installed NEVRA values. [Inventory maintenance](TESTING.md#maintain-a-pinned-oci-inventory)

Unattended Oracle Linux 10, Azure Linux 4.0, and Photon OS 5.0 ISO builds use the approved `oci-rpms.tsv` and `oci-rpm-policy.json` in the guest profile. The policy binds the inventory to the digest of the provider's official linux/amd64 OCI manifest and fixes the approved repository IDs. The tab-separated inventory contains the installed RPM name, epoch, version, release, and architecture. The inventory digest and decision policy travel in the verified installer seed for Oracle and Azure, and in the verified guest preparation kit for Photon. All contribute to the run fingerprint. Build-time package retrieval uses the existing vendor HTTPS repositories and RPM signature policy. [OCI image manifests](https://github.com/opencontainers/image-spec/blob/main/manifest.md) / [RPM query format](https://rpm.org/docs/latest/man/rpm-queryformat.7)

| Guest | Source rows | Effective policy |
| --- | ---: | --- |
| Oracle Linux 10 | 167 | Include 165 RPMs. Exclude the two `gpg-pubkey` inventory records. The Oracle repository configuration supplies the trusted key |
| Azure Linux 4.0 | 81 | Include 76 RPMs. Keep `coreutils.x86_64` and `libcurl.x86_64` in place of their single and minimal variants (`coreutils-single.x86_64` and `libcurl-minimal.x86_64`). Map `azurelinux-release-container`, `azurelinux-release-identity-container`, and `systemd-standalone-sysusers.x86_64` to `azurelinux-release.noarch`, `azurelinux-release-identity-basic.noarch`, and `systemd-sysusers.x86_64` respectively |
| Photon OS 5.0 | 40 | Include 38 RPMs. Exclude the two `gpg-pubkey` records. The Photon repository configuration supplies the trusted key |

The policy produces include, map, and exclude decisions with an auditable source identity and reasons for mappings and exclusions. For each required name and architecture, DNF queries the approved repositories for the latest eligible result on Oracle and Azure. Photon uses native TDNF with RPM epoch-version-release comparison for candidates from its approved repositories. The policy verifies the exact package NEVRA and repository identities before the package transaction and checks the installed RPM identities afterward. Missing or ambiguous targets, unexpected repository or architecture, an unapproved downgrade, and mismatching installed packages stop progress. The OCI image supplies inventory, while the installed RPMs come from the repository and may have newer versions.

The target preserves resolved decisions and installed proof under `/var/lib/iso-ami/`. The `oci_rpm` object in `repository-install.json` binds the OCI image and source policy digests, decision counts, and the resolved receipt digest. The fresh-boot collector and host require matching package evidence before sealing the disk. Maintainers review changes to digest, inventory, and policy as one versioned update. A tag such as `oraclelinux:10` can move while a pinned manifest stays fixed. [Qualification tests](TESTING.md#official-guest-container-qualification)

### B.12 Photon OS 5.0 disk preparation

Run `tools/prepare-disk-input.sh --profile photon-os/5.0 --source FILE --out NEW_DIRECTORY` with Bash 4.4+, GNU coreutils, jq, Python 3.9+, and `qemu-img`. It takes a local regular file and uses the official Photon OS 5.0 GA x86_64 Amazon archive SHA-512 and exact archive length from `profiles/photon-os-5.0/disk.json`. The selected tar member is the locked 8 GiB `photon-ami-5.0-dde71ec57.x86_64.raw`. The declared archive member name applies to the raw member. The local archive may be renamed. [Photon OS downloads](https://github.com/vmware/photon/wiki/Downloading-Photon-OS#photon-os-50-ga-binaries)

The tool verifies a private copy before opening the archive. It bounds extraction to the expected member, converts the RAW to standalone QCOW2, checks QCOW2 integrity, and compares its contents against the RAW device image. It atomically writes mode-0400 `disk.qcow2` and `source-receipt.json` into a new directory outside the project. The receipt includes the pinned source and verified checksum, member and output SHA-256, disk size, tool identity, and diagnostic outcome. The operator supplies an existing parent directory and space for temporary files. Processing uses local file boundaries and leaves the original archive intact.

The output is a diagnostic disk for local boot investigation. The tested archive and normalized QCOW2 reached Photon userspace and cloud-init pre-networking through OVMF and NVMe. The receipt carries `status=normalized-for-diagnostics` and `ami_publication_authorized=false`. The ISO build and publication workflow requires its own supported guest profile, guest proof, and sealed VMDK as specified in B.8. The HW15 OVA remains a separate validation candidate. [Photon disk diagnostic](TESTING.md#photon-os-50-disk-diagnostic)

### B.13 Photon OS 5.0 ISO profile

`photon-os/5.0` uses the official GA x86_64 Minimal ISO by default. To use the Full ISO, acquire it with `tools/fetch-iso.sh --profile photon-os/5.0 --variant full --output FILE`, set `iso.path` to that file, and set `iso.sha256` to `98857f075c0d1bbb778a9a7ba1677a167b4340b0583793a3958bc938f968d0b5`. The downloader verifies the exact size, publisher SHA-512, and SHA-256. The builder verifies both digests for the selected variant and rejects unknown digest overrides. [Photon build configuration](config/photon-5-build.example.json) / [Official media and checksums](https://github.com/vmware/photon/wiki/Downloading-Photon-OS#photon-os-50-ga-binaries)

The installer boots the kernel and initrd from the verified ISO under UEFI. It uses `photon.media=/dev/sr0` for the original ISO, `ks=/dev/sr1:/ks.cfg` for the read-only seed, and `console=ttyS0,115200n8` for its serial output. Photon Kickstart runs offline and checks the boot mode, read-only optical inputs, seed integrity, and the single blank writable VirtIO target at `/dev/vda`. The coordinator requires a matching installer completion marker. It starts a separate preparation boot with the read-only kit and outbound-only user networking. [Photon Kickstart](https://vmware.github.io/photon/docs-v5/user-guide/working-with-kickstart/) / [Photon profile](profiles/photon-os-5.0/guest.json)

TDNF installs an exact matching x86_64 `linux` and `linux-devel` pair and the approved OCI RPMs from `photon-release` and `photon-updates`. The guest builds source ENA with Kbuild into the selected kernel's module tree under `updates/iso-ami/`. It configures module precedence and builds a portable initramfs with `dracut --nostrip` so the selected ENA bytes match the installed module. It updates the kernel selection and serial options using padded GRUB environment files, preserving existing assignments other than the values it sets. The EFI fallback at `/boot/efi/EFI/BOOT/BOOTX64.EFI` is required. Preparation enables serial getty, configures cloud-init for EC2, installs the pinned SSM RPM, and uses the repository-first AWS CLI v2 policy from B.8. The fresh NVMe verification boot checks the prepared system and exercises the selected ENA module load under the booted kernel. It binds the accepted evidence to the stopped disk before VMDK export. Driver attachment to an EC2 ENA NIC requires target-account acceptance.

The Photon profile sets `guest.require_selinux_enforcing=false`. The build host requires KVM and the host SELinux policy in B.2. Photon requires EC2 acceptance on the target account. The AWS VM Import/Export and SSM supported OS tables omit Photon. Run the target-account import, Nitro networking, and SSM managed-node checks for the exact sealed artifact. [Photon ISO acceptance](TESTING.md#photon-os-50-iso-acceptance) / [AWS VM import requirements](https://docs.aws.amazon.com/vm-import/latest/userguide/prerequisites.html) / [SSM supported operating systems](https://docs.aws.amazon.com/systems-manager/latest/userguide/operating-systems-and-machine-types.html)

## Part C - Quality gates and validation checklist

### Static checks

- Validate `.sh` sources, Bash-compatible `.bats` sources, and the embedded POSIX Run Command probe with static-syntax.
- Run ShellCheck at default severity and `-S style` with static-shellcheck. Include the project Bats sources in both static checks.

### CI gates

- Run `bash tests/run-all.sh --require-no-skips` with the signed fixture set and the locked development prerequisites. Apply the local test contract below to the release candidate.
- Check the OCI matrix separately on x86_64 with rootful Podman and SELinux Enforcing.
- Preserve the post-commit Nested KVM and AWS acceptance evidence with the tested commit SHA. Repository sandbox intake has no project CI registration. [CI and rollout requirements](TESTING.md)

### Functional checks

- Check help, version, the guest catalog, the host catalog, and the missing-`--apply` rejection of `abort-upload`, `publish`, and `smoke` in builder-cli. Use per-case AWS CLI and QEMU sentinels.
- Run harness-gate to verify that prerequisite, execution, and report failures produce the specified gate result.
- Run regression to exercise configuration, diagnostic disk intake, media verification, signing, OCI RPM policy and receipts, ENA, AWS release state, SSM contracts, and unattended orchestration with local doubles.
- Exercise both public preset commands, reject missing and changed parents before acquisition, verify non-sharing, simulate CLI model fallback and confirm the optional two-slot V2 smoke result.
- For image qualification, verify install, clean disk-only boot, VMDK, private EC2 AMI, and guest smoke evidence on the exact host profile.

### C.1 Local test contract

`tests/run-all.sh` is the common local entry point. Its registry maps `static-syntax`, `static-shellcheck`, `builder-cli`, `harness-gate`, and `regression` to their scoped launcher files and defines the execution order. The default selects every tier. Repeated `--tier` options select tiers in registry order and each tier runs once. `--list` prints the registered launcher filenames in that order. Exit 0 means the selected tiers satisfy the requested gate, exit 1 means a gate failed, and exit 2 means invalid arguments. `--require-no-skips` requires zero skips in the selected tiers. [Selector and launcher mapping](TESTING.md#local-gate)

The [Bats lock](tests/harness-lock-bats-core.json) pins Bats-core 1.14.0, its source commit, and archive SHA-256. [Provisioning](tests/harness_setup_bats.py) checks the archive digest and embedded commit and verifies the extracted runtime's bytes and file modes before returning its `bin` directory. Provisioning supports a pre-staged archive or an existing verified cache. At runtime, the Bats tiers select Bats from `PATH` and require `bats --version` to print `Bats 1.14.0`. Missing Bats or a different reported version produces a prerequisite skip. A failed version command is a tier failure.

builder-cli runs the seven cases in [the CLI suite](tests/builder-test-cli.bats) with separate stdout and stderr. Each case must leave its external-command spy log empty. The tier unsets `BATS_NO_FAIL_FOCUS_RUN` and `BATS_REPORT_FILENAME` for the test invocation. The [report validator](tests/harness_tool_bats_report.py) requires the complete seven-case TAP plan, contiguous result numbering, one JUnit suite, and exactly the expected case IDs in both reports. It checks JUnit totals against individual verdicts and reconciles each TAP and JUnit verdict with the Bats result. Bats exit 0 must have no failed cases. Exit 1 must have at least one failure. Any other Bats exit status, missing or malformed report, duplicate or unexpected ID, partial result, or disagreement fails the tier. Consistent skip verdicts remain visible to the aggregator.

harness-gate and regression use the same report validation for their cataloged Bats case sets. The [regression inventory](tests/harness-catalog-regressions.json) registers the complete case set for each `.bats` file. The validator uses that inventory to reconcile the suite name, expected count, case IDs, verdicts, and Bats exit status. An incomplete suite fails even when Bats exits 0. Test assertions use Bash and Bats. Python tools may prepare fixtures, drive calls to Python components in isolation, or validate report data. Bash owns the CLI, orchestration, and acceptance gates. Python 3.9 or later supports bounded parsing, digest and disk processing, and guest kernel checks.

Each Bats tier creates a fresh report directory and removes it after execution by default. `ISO_AMI_TEST_REPORT_DIR` retains `report.tap`, `report.xml`, and `stderr.log` in a unique child directory. The `regression` tier creates one subdirectory per suite. Relative paths start from the invocation directory. The resolved path must be outside the enclosing Git checkout or the project directory for a standalone copy. Direct Bats case selection supports diagnosis. The release gate runs the complete registered suites. [Commands and result examples](TESTING.md)

The shared automation suite runs 14 cases against the shipped `build` command and checks the proof gate, publication order, and recoverable state. The preset, host and chain tests cover CLI validation, identity, parent binding and the two-stage flow. The Photon ISO cases cover variant selection, checksum validation, guest proof, and publication order. These suites use QEMU and AWS doubles. These cases establish local orchestration behavior. Actual installer, VM Import, and EC2 launch evidence require the separate qualification procedure. [Testing procedure](TESTING.md#automated-build)

### C.2 Test file names and scope

Name test assets under `tests/` with a scope, role, and subject. Use `<scope>-<role>-<subject>.<ext>` for shell, Bats, and data files. Use `<scope>_<role>_<subject>.py` for Python. Use lower-case ASCII words. The first word identifies the domain, feature, or device. The second identifies how the file is used. For example, `ena-test-guest.bats` defines device cases, `oci-run-container.sh` launches container tests, and `oci_tool_matrix.py` manages their matrix data. `tests/run-all.sh` is the shared entry-point filename required by the Bash family convention.

Use `.bats` for test definitions, scoped `run` shell scripts for launchers, and `tool` or `setup` roles for support programs. Keep source libraries in `tests/lib/` and checked-in fixture assets in `tests/fixtures/`. Select a scope that covers the behavior being verified. Reuse a prefix when extending that scope and introduce a descriptive prefix for a distinct service, operating system, feature, or device. The registry sets execution order independently of filenames.

When renaming a Bats suite, update its registrations, expected suite name, and report lookup together. Keep case IDs and filter tags stable so historical results remain traceable. JUnit uses the suite filename, and the regression tier uses the filename stem for its report subdirectory. OCI reuse checks the staged source paths and hash, so evidence from an earlier layout remains historical. Requalify on the current source when current OCI evidence is required. [Scope prefixes and file roles](TESTING.md#scope-prefixes-and-file-roles)

### C.3 ChatGPT Work QEMU validation capability

ChatGPT can use shell access in a provisioned ChatGPT Work Linux execution environment to run QEMU, retain serial logs, inspect failures, and repeat a validation stage on a disposable disk. Availability depends on the selected executor, host architecture, runnable QEMU binaries and their dependencies, compatible firmware, verified inputs, and available memory, disk space, and run time. Check these conditions for each new environment. A successful QMP startup probe establishes that the tested QEMU binary can initialize the requested accelerator and machine. Guest boot and disk tests each require their own execution evidence. [Capability probe and validation procedure](TESTING.md#chatgpt-work-qemu-validation)

A ChatGPT Work executor can run TCG for firmware and installer diagnostics when KVM is unavailable. The supported build host requires KVM with Nested Virtualization and follows the SELinux policy in B.2. On 2026-12-08 JST, a QEMU 10.0.13 TCG diagnostic completed Photon Minimal ISO UEFI installation, and a separate fresh NVMe boot reached serial login on the pre-update kernel. Guest preparation stopped on repository DNS in a disposable diagnostic run. [Photon ISO evidence](TESTING.md#photon-os-50-iso-acceptance) / [QEMU test procedure](TESTING.md#chatgpt-work-qemu-validation)

| Stage | Evidence and scope |
| --- | --- |
| UEFI installation and guest preparation | Record the ISO and kit digests, QEMU exit status, matching install and prepare challenges from the serial console, and any guest reboot. Record the first-boot SELinux relabel where required and the selected profile's signed package and driver checks |
| Fresh disk-only boot | Detach the installer and kit. Use fresh OVMF variables and a writable NVMe overlay. Accept a new challenge-bound guest record covering UEFI fallback, NVMe, ENA, cloud-init, and any configured optional components. Verify SELinux Enforcing when the guest profile requires it. Compare the source disk SHA-256 before and after the boot |
| Local VMDK export | Check the standalone stream-optimized VMDK structure, compare its virtual disk contents with the stopped qcow2, and bind the VMDK digest to the accepted guest evidence |
| AWS acceptance | Record a separate run on an authorized, supported EC2 Nested KVM host. Establish VM Import, private AMI registration, Nitro boot and networking, and any configured SSM guest proof from that account |

An uninterrupted installation qualification runs the candidate with verified original vendor media and final inputs without changing the target between stages. Record a smaller fixture run at the stage it covers.

Retain the source revision, versions and identities of tools and firmware, effective VM settings, input hashes, commands, time limits, exit status, serial and error logs, challenge records, resulting digests, and any diagnostic changes outside the checkout. Use the captured outputs to determine the verdict. When a prerequisite is unavailable, report a blocked planned run or a skipped optional run with the reason. Count missing or stale proof after a stage runs, a mismatched challenge, an unexpected exit, or a timeout as a failed stage.

Suitable regression candidates include read-only installer media handling, first-boot SELinux relabel and reboot, serial service ordering, guest kit installation, UEFI fallback with an empty variable store, NVMe root boot, and VMDK integrity. Run focused probes while diagnosing a defect and rerun the affected stages against the resulting candidate. Keep these real-guest results attributable to their emulator and inputs. The local Bats suite still provides separate coverage of orchestration and AWS contract handling with test doubles.

### Documentation checks

- Check links, document metadata, and synchronized English/Japanese README section and example structure.
- Update the [test specification](TESTING.md) with exact cases and assertions when touching a contract.
- Validate external evidence separation before packaging. [Repository contribution guide](https://github.com/usui-tk/ai-generated-artifacts/blob/main/CONTRIBUTING.md)

## Part D - Known pitfalls and lessons learned

Device numbers used in `/dev/block/` must come from raw `findmnt -nr -o MAJ:MIN` output. Display formatting may insert spaces that break an otherwise valid NVMe root check in the guest, parent host or SSM probe. Never infer the root device from the mere presence of an NVMe driver.

| ID | Failure mode | Control |
| --- | --- | --- |
| D.01 | An RPM can be signed and still mismatch the running kernel | Lock runtime, headers, ENA build output, and initramfs to the booted release |
| D.02 | QEMU exit or EC2 status checks can succeed while the intended guest is unusable | Verify the fresh-disk nonce and enforce guest-level EC2 proof for acceptance |
| D.03 | A new tool or input set can resume stale artifacts | Keep input fingerprints and version-specific run IDs |
| D.04 | A SELinux relabel can succeed against the wrong policy | Apply and verify labels within the installed guest |
| D.05 | A successful container test can omit host, firmware and Nitro behavior | Track hermetic, OCI, and live EC2 evidence independently |
| D.06 | Moving an upload to a new work directory loses retry state | Keep the original run directory and inspect the owned multipart operation |
| D.07 | A test run can exit successfully after skipping or selecting only part of the intended suite | Match the report to the complete case set and reject skips at the strict gate |
| D.08 | An apostrophe in a temporary path can break the generated command spy's log redirection | Quote the log path when generating the spy and verify that injected AWS CLI and QEMU calls are detected |
| D.09 | Bash can lose an upstream pipeline status in command substitution, as reproduced with Bash 4.4.18 during SSM key inspection | Check the GnuPG exit status before parsing its key records and assert the inspection diagnostic for malformed keys |
