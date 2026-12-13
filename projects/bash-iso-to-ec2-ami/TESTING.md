---
doc-provenance:
  layer-1-format: 1.0.0
  layer-2-template: 1.3.0
  rendered: 2026-12-08
---
# ISO-to-EC2 AMI Builder Testing

## Verification status summary

| Layer | Entry point | Evidence boundary |
| --- | --- | --- |
| L0 syntax | `--tier static-syntax` | Project `.sh` and Bash-compatible `.bats` sources, plus the POSIX shell probe embedded in the AWS smoke implementation |
| L0 static analysis | `--tier static-shellcheck` | ShellCheck default and `-S style` with source following |
| L1 shell CLI contract | `--tier builder-cli` | Seven named Bats cases covering help, version, both catalogs, and three missing-`--apply` guards |
| L1 CLI report contract | `--tier harness-gate` | Bats cases for prerequisite, runner, and report failure handling |
| L2 hermetic regression | `--tier regression` | Registered Bats cases for host setup and readiness, QEMU, media verification, guest evidence, AWS behavior, and unattended build orchestration |
| Local disk intake | `tools/prepare-disk-input.sh` | Pinned Photon archive, normalized QCOW2, and source receipt for local boot diagnosis |
| Local QEMU TCG | [ChatGPT Work QEMU validation](#chatgpt-work-qemu-validation) | 2026-12-07 JST Azure offline ISO-to-VMDK and Oracle synthetic UEFI transport. 2026-12-08 JST Photon vendor disk and Minimal ISO boot diagnostics and Azure repository-backed installer observation |
| Offline OCI fixtures | `tests/oci-run-container.sh` | Locked upstream images and signed input fixtures |
| Official repository OCI | `tests/oci-run-guest.sh` | Pinned Oracle and Azure Linux matrix. Separate Photon OCI component results are listed below |
| EC2 | `build --apply` and `smoke --apply` | Target-host acceptance procedure for Nested KVM, actual vendor media, guest boot, private AMI, Nitro, and SSM |

The 0.18.3 strict inventory contains 531 checks across five tiers. It includes 94 source and syntax checks, 2 ShellCheck runs and 435 Bats cases in 27 suites (7 CLI, 19 harness and 409 regression). Verify the same case IDs on both jq 1.7 and 1.8. A compatibility run using AL2023 Bash, jq and core utilities on a Debian kernel covers user-space behavior only. Keep a second run with the independent host tools. Compare all TAP/JUnit pairs and preserve the environment and first failure outside the checkout.

The 0.18.2 candidate passed 517 local checks with zero failures or skips. The 27 TAP/JUnit pairs cover 421 Bats cases (7 CLI, 19 harness and 395 regression). The other checks cover syntax and source modes (94) and ShellCheck (2).

The published 0.18.1 baseline passed 514 local checks with zero failures or skips on Bash 5.2.37, Python 3.12.16, ShellCheck 0.11.0 and Bats-core 1.14.0. The suite includes 94 syntax and source-mode checks, 2 ShellCheck invocations and 418 Bats cases (7 CLI, 19 harness and 392 regression) across 27 TAP/JUnit pairs. See [nested KVM host qualification](#nested-kvm-host-qualification) for the required post-commit hardware evidence.

The 0.17.0 candidate passed 459 local checks with zero failures or skips on Bash 5.2.37, Python 3.12.16, ShellCheck 0.11.0 and Bats-core 1.14.0. The inventory includes 90 syntax and source-mode checks, 2 ShellCheck invocations and 367 Bats cases (7 CLI, 19 harness and 341 regression) across 25 TAP/JUnit pairs. Use [two-stage user acceptance](#two-stage-user-acceptance) after the reviewed commit. No live EC2 result is claimed.

Version 0.16.0 passed 409 checks with zero failures or skips on Bash 5.2.37 with Python 3.12.16. The run covered 84 syntax and source-mode checks, 2 ShellCheck 0.11.0 invocations, and 323 Bats 1.14.0 cases (7 CLI, 19 harness, and 297 regression) across 22 reconciled TAP/JUnit pairs.

Version 0.15.2 passed 405 checks with zero failures or skips on Bash 5.2.37 with Python 3.12.16. The run covered 84 syntax and source-mode checks, 2 ShellCheck 0.11.0 invocations, and 319 Bats 1.14.0 cases (7 CLI, 19 harness, and 293 regression) across 22 reconciled TAP/JUnit pairs.

Version 0.15.1 passed 404 checks with zero failures or skips on Bash 5.2.21 with Python 3.13.18. The run covered 84 syntax and source-mode checks, 2 ShellCheck 0.11.0 invocations, and 318 Bats 1.14.0 cases (7 CLI, 19 harness, and 292 regression) across 22 reconciled TAP/JUnit pairs. Version 0.15.0 passed its 402 checks on Bash 5.2.37 with Python 3.12.16. The host setup cases use command doubles and disposable configuration files. Live host setup and reboot are part of EC2 acceptance.

Version 0.14.1 passed 384 checks with zero failures or skips on Bash 5.2.21 with Python 3.13.18. The run covered 82 syntax checks, 2 ShellCheck invocations, and 300 Bats cases (7 CLI, 19 harness, and 274 regression) across 21 reconciled TAP/JUnit pairs.

Version 0.14.0 passed the same 384 checks on each of Bash 4.4.0 and 5.2.37, and in a separate strict run with Bash 5.2.37 and Python 3.9.25 on the Linux validation host. Version 0.14.1 changes `lib/aws.sh` and two release publication cases. The Bash 4.4.0 and Python 3.9.25 runs have not been repeated for 0.14.1.

On 2026-12-08 JST, focused Nitro, kernel transition, and SSM smoke regressions passed 31 cases on each of Bash 4.4.0 and 5.2.37 with Python 3.9.25. A local QEMU 10.0.13 capability probe selected passt when the compatible helper was present and SLIRP when it was absent. The probe exercised executable capabilities. Guest DNS and EC2 services require their respective acceptance runs.

The December 7 and 8, 2026 JST observations below cover signed media, official OCI components, and QEMU TCG. Qualification from the vendor ISO through an accepted VMDK and private AMI requires the corresponding live Nested KVM and target-account runs. [Photon ISO acceptance](#photon-os-50-iso-acceptance) / [Oracle Linux 10 UEFI acceptance](#oracle-linux-10-uefi-acceptance) / [EC2 acceptance](#ec2-acceptance)

## Static analysis gate

### Procedure

```bash
bash tests/run-all.sh --list
bash tests/run-all.sh --tier static-syntax --tier static-shellcheck
```

Install Bash, POSIX `sh` for the embedded Run Command probe, and ShellCheck. The syntax test checks project `.sh` and `.bats` inputs and the extracted POSIX probe. The Bats cases use the `function name { #@test` comment annotation so they remain valid Bash source. The ShellCheck gate checks both extensions at both severity settings. Record the ShellCheck version used in a run and reproduce findings with that version. [Bats comment syntax](https://bats-core.readthedocs.io/en/stable/writing-tests.html#comment-syntax) / [ShellCheck](https://github.com/koalaman/shellcheck)

### Required gate

Before the sandbox intake commit, complete the local suite with the signed fixtures, zero failures, and zero skips, and run the applicable documentation checks. Evaluate the OCI matrix independently when a change affects its contract. Live Nested KVM and AWS acceptance follow sandbox intake and qualify the exact committed revision. The local gate uses actual version and statement-level failure text to help pinpoint errors. It reports pass, fail, and skip separately.

### Suppression policy

Keep suppressions narrowly scoped and state the reason next to each source comment. Use an explicit ShellCheck source path where the runtime loads trusted relative libraries. Protect AWS calls with authored doubles in offline tests. AWS success payloads and synthetic QEMU guest evidence describe expected behavior. Keep these labeled as authored. Use the vendor-signed live RPM, installer archive and checksum fixtures for signature tests. Preserve the real CLI version and capture method when exercising AWS error output. Add a sanitized native guest evidence fixture after the first accepted build through the actual runtime. [Canonical Bash static analysis](https://github.com/usui-tk/ai-generated-artifacts/blob/main/governance/spec/bash.md)

## Discovered bugs and fix history

| Failure class | Regression contract | Design reference |
| --- | --- | --- |
| An unapproved AWS call can reach a mutation | builder-cli checks that three AWS actions reject missing `--apply` at the real entry point and make zero AWS CLI and QEMU calls | [SPEC B.2](SPEC.md#b2-inputs) |
| An apostrophe in a temporary path can break a generated command spy's log redirection | The shared mock helper quotes the log path for Bash. The shell gate injects AWS and QEMU calls under the affected path and verifies that each attempt is recorded and fails the case | [Mock helper](tests/lib/harness-lib-mock.sh) |
| A partial run or an incomplete result can pass a test gate | builder-cli validates the complete case set and verdict totals. harness-gate exercises the report validation failures | [SPEC C.1](SPEC.md#c1-local-test-contract) |
| A media, RPM or package pin can drift | regression covers invalid signatures, nonmatching trusted identity, and unexpected build inputs | [SPEC B.6](SPEC.md#b6-azure-linux-guest-preparation-and-operations) |
| A copied or moved machine state can change despite a valid contract | regression covers fresh challenges, artifact integrity, and publish retry ownership | [SPEC B.5](SPEC.md#b5-firmware-image-identity-and-retry) and [SPEC B.7](SPEC.md#b7-aws-ownership-and-smoke-proof) |
| The serial login can reset the terminal during unattended guest preparation | Run the preparation and evidence services before the serial login unit. Inspect the serial transcript and verify the matching completion or evidence record for each VM | [SPEC B.8](SPEC.md#b8-automated-build) |
| OCI component success can be mistaken for EC2 readiness | The qualification procedure checks host, firmware, disk and AWS identity independently | [SPEC D.05](SPEC.md#part-d---known-pitfalls-and-lessons-learned) |

[CHANGELOG.md](CHANGELOG.md) records revision-level changes.

## Continuous integration coverage

| Trigger or owner | Suite | Required inputs |
| --- | --- | --- |
| Local iteration and a future pull-request job | L0-L2 using the stable `tests/run-all.sh` interface | Checked-out source, staged Bats-core 1.14.0 and other tools, version-controlled fixtures, and staged signed bytes for strict mode |
| Manual or authorized host qualification | OCI runner and matrix | Rootful Podman, SELinux Enforcing, locked image digests, signed fixture caches, and separately allocated output |
| AWS image release acceptance | Operator-run EC2 builder and smoke | Authorized AWS account, nested KVM on the chosen build host, IAM and networking prerequisites |

The delivered project is a repository sandbox intake. Project workflow registration and promotion follow the repository lifecycle. [Repository agent guide](https://github.com/usui-tk/ai-generated-artifacts/blob/main/AGENTS.md)

## Verification procedure

### Scope prefixes and file roles

Use `<scope>-<role>-<subject>.<ext>` for Bash, Bats, and data files. Use `<scope>_<role>_<subject>.py` for Python. Use lower-case ASCII words. The scope comes first so related files sort together. The role explains whether the file defines a case, starts a suite, or supports execution.

| Scope | What belongs there | Example |
| --- | --- | --- |
| `aws` | AWS CLI, release, SSM, and public signing-key assets | `aws-test-release.bats` |
| `builder` | Builder CLI, host, guest preparation, and image lifecycle | `builder-test-host-guest.bats` |
| `disk` | Local virtual disk input validation and normalization | `disk-test-source-intake.bats` |
| `ena` | ENA device and driver behavior | `ena-test-guest.bats` |
| `nitro` | Nitro guest readiness and kernel transitions | `nitro-test-preflight.bats` |
| `media` | Installation media, signature checks, and seed creation | `media-test-production.bats` |
| `oci` | Container execution, RPM inventory policy, fixtures, and evidence matrix | `oci-run-container.sh` |
| `harness` | Bats setup, shared helpers, and report validation | `harness_tool_bats_report.py` |
| `static` | Syntax and static analysis launchers | `static-run-shellcheck.sh` |
| `regression` | Launcher for the cross-scope local regression gate | `regression-run-all.sh` |

| Role | Use | Example |
| --- | --- | --- |
| `test` | Executable Bats case definitions | `builder-test-cli.bats` |
| `run` | Bash entry point for a scope or gate | `builder-run-cli.sh` |
| `tool`, `setup` | Python matrix, fixture, or bootstrap command | `oci_tool_matrix.py`, `harness_setup_bats.py` |
| `lib`, `mock` | Sourced helper or simulated command | `lib/harness-lib-assert.sh`, `aws_mock_release.py` |
| `catalog`, `lock`, `image` | Inventory, pinned inputs, or container build definition | `harness-catalog-regressions.json`, `oci-lock-fixtures.json`, `oci-image-al2023.containerfile` |
| `key`, `fixture`, `doc` | Checked-in test input, fixture helper, or input documentation | `fixtures/aws-key-al2023.asc`, `fixtures/media-fixture-signature-good.bin`, `fixtures/media-doc-signature-fixtures.md` |

`tests/run-all.sh` is the common Bash-family entry point. For new assets, reuse the scope that owns the behavior. Use a descriptive prefix for a distinct service, operating system, feature, or device scope. When adding or renaming a suite, register its filename, keep existing case IDs and filter tags stable, and update its launchers and links together. JUnit uses the suite filename, and the regression tier uses the filename stem for its report subdirectory. [Naming contract](SPEC.md#c2-test-file-names-and-scope)

### Local gate

Run from the project root. The default selects every tier. Give each selected ID with its own `--tier`. Each tier runs once in registry order, including when its descriptive ID is selected more than once. `--list` reports the registered launcher filenames in that order, and `--help` lists the descriptive IDs. The runner exits 0 for successful checks, 1 for test failures or for skips under strict mode, and 2 for invalid options. Keep audit captures outside the checkout.

Use the [release review checklist](review-checklist.md) before handing off a candidate. Record the exact candidate tree, check results, and outstanding acceptance work outside the repository.

| `--tier` selector | Launcher in `tests/` |
| --- | --- |
| `static-syntax` | `static-run-syntax.sh` |
| `static-shellcheck` | `static-run-shellcheck.sh` |
| `builder-cli` | `builder-run-cli.sh` |
| `harness-gate` | `harness-run-gate.sh` |
| `regression` | `regression-run-all.sh` |

### Bats setup

Prepare the Bats-core 1.14.0 source runtime with the [pinned setup helper](tests/harness_setup_bats.py). The [lock file](tests/harness-lock-bats-core.json) records the source commit, archive URL, archive SHA-256, and license identifier. The digest was recorded after comparing the archive's file content and executable attributes with the release commit's Git tree. The helper returns the absolute `bin` directory on stdout. Keep the entire extracted runtime together in the external cache. Bats is a development tool for this suite. Preparing it requires no privileged installation or plugin.

Use the pinned cache for this test tier. Amazon Linux 2023 SPAL and EPEL 10 have published other Bats versions. [Amazon Linux 2023 SPAL package list](https://docs.aws.amazon.com/linux/al2023/release-notes/al-2023-spal-packages.html) / [Fedora EPEL 10 package listing](https://packages.fedoraproject.org/pkgs/bats/bats/epel-10.html)

```bash
tool_cache="$HOME/iso-to-ec2-ami-test-tools"
bats_bin=$(python3 tests/harness_setup_bats.py --out "$tool_cache")
export PATH="${bats_bin:?Bats setup failed}:$PATH"
bats --version
```

The first provisioning run downloads the pinned archive when a local copy is unavailable. To provision offline, stage the exact archive identified by the lock file and run the following from the project root.

```bash
tool_cache="$HOME/iso-to-ec2-ami-test-tools"
bats_bin=$(python3 tests/harness_setup_bats.py --out "$tool_cache" \
  --archive /path/to/bats-core-v1.14.0.tar.gz)
export PATH="${bats_bin:?Bats setup failed}:$PATH"
bats --version
```

Later setup runs verify the cached archive and runtime before reusing them. If the ENA upstream archive is unreachable or no longer matches its pinned byte digest, reuse a verified copy via `guest.source_archive`. Confirm its SHA-256 against `config/ena-source.lock.json` before building. GitHub can regenerate the compressed archive with the same contents and different bytes. Revalidate the upstream revision, artifact, and module build before adopting any updated lock. [Source archive stability](https://docs.github.com/en/repositories/working-with-files/using-files/downloading-source-code-archives#stability-of-source-code-archives) The test runner uses the Bats already on `PATH` and performs no tool download. See [SPEC C.1](SPEC.md#c1-local-test-contract) for the run contract.

### Local execution and diagnostics

```bash
bash tests/run-all.sh
bash tests/run-all.sh --tier builder-cli --tier harness-gate --require-no-skips
bash tests/run-all.sh --require-no-skips
```

Use Python 3.9 or later, Bash 4.4 or later, `jq`, ShellCheck, GnuPG, `xorriso`, and bubblewrap with usable namespace support. The Azure kernel-transition tests cover the guest helper without APIs introduced after Python 3.9. Python supports report validation, test fixtures and command doubles, and the Python components that Bats exercises. The regression real-artifact tests read `ISO_AMI_SSM_TEST_FIXTURE` and `ISO_AMI_AWSCLI_ZIP_FIXTURES`. Supply both directories with verified inputs before strict execution. The SSM directory contains the RPM, detached signature, and AWS public key expected by the test. The AWS CLI ZIP directory contains the versioned archive and detached signature expected by the lock file. The runner can use the repository's bundled AWS public key. The fixtures in `tests/fixtures/` are deliberately small, checked-in test sources. Consult [ISO signature fixtures](tests/fixtures/media-doc-signature-fixtures.md).

| Case ID | Filter tag | CLI contract |
| --- | --- | --- |
| `cli_help` | `CLI-HELP` | `--help` exits 0 and includes `build-iso-to-ec2-ami.sh` in the usage text |
| `cli_version` | `CLI-VERSION` | `--version` exits 0 and writes a version in `N.N.N` form |
| `cli_guest_catalog` | `CLI-GUEST-CATALOG` | `profiles` exits 0 and lists `azure-linux/4.0` as a complete ID |
| `cli_host_catalog` | `CLI-HOST-CATALOG` | `host-profiles` exits 0 and lists `amazon-linux/2023` and `amazon-linux/2027` as complete IDs |
| `cli_abort_no_apply` | `CLI-ABORT-NO-APPLY` | `abort-upload` exits 1 with empty stdout and `abort-upload requires --apply` on stderr |
| `cli_publish_no_apply` | `CLI-PUBLISH-NO-APPLY` | `publish` exits 1 with empty stdout and `publish requires --apply` on stderr |
| `cli_smoke_no_apply` | `CLI-SMOKE-NO-APPLY` | `smoke` exits 1 with empty stdout and `smoke requires --apply` on stderr |

The four successful commands must have empty stderr. Each case captures stdout and stderr separately and invokes the shipped builder with per-case AWS CLI and QEMU mocks. A missing spy log or any recorded mock call fails the case. Use the tag to reproduce a single case. Run builder-cli through the aggregator to satisfy the complete seven-case gate. [Bats CLI options](https://bats-core.readthedocs.io/en/stable/usage.html)

```bash
env -u BATS_NO_FAIL_FOCUS_RUN bats --formatter tap \
  --filter-tags CLI-PUBLISH-NO-APPLY tests/builder-test-cli.bats
ISO_AMI_TEST_REPORT_DIR="$HOME/iso-to-ec2-ami-test-reports" \
  bash tests/run-all.sh --tier builder-cli --require-no-skips
```

builder-cli matches the case IDs and verdicts from fresh TAP and JUnit reports with the Bats exit status before returning counters to `tests/run-all.sh`. The table gives the aggregate exit status for builder-cli in isolation. With multiple selected tiers, failures in any of them also fail the run.

| Observed condition in builder-cli | Recorded result | Default exit | Strict exit |
| --- | --- | --- | --- |
| Seven unique expected cases pass in both reports and Bats exits 0 | Seven passes | 0 | 0 |
| Bats is missing or reports a version other than 1.14.0 | One prerequisite skip | 0 | 1 |
| `bats --version` fails, Python is unavailable, or the report directory cannot be resolved or created | Tier failure | 1 | 1 |
| Either report is missing or malformed, the case set is empty or partial, or an ID is duplicate or unexpected | Tier failure | 1 | 1 |
| Case verdicts, report totals, or the Bats exit status disagree | Tier failure | 1 | 1 |
| The complete, consistent result contains a failed case | Case failure | 1 | 1 |
| The complete, consistent result contains a skip and no failure | Case skip | 0 | 1 |

The adapter clears inherited `BATS_NO_FAIL_FOCUS_RUN` and `BATS_REPORT_FILENAME`. A direct Bats invocation with `--filter-tags` is a diagnostic run. Use the full builder-cli gate to check all seven contracts.

By default the Bats tiers delete their temporary report directories on exit. Set `ISO_AMI_TEST_REPORT_DIR` to a writable parent outside the checkout to retain each tier run in a unique `iso-ami-bats.*` child. A path that resolves into the checkout, including through a symbolic link, fails the tier. The adapter prints the retained directory path. A completed invocation writes `report.tap`, `report.xml`, and `stderr.log`. regression saves those files under each suite's name. An early abort can leave only diagnostic files. Preserve the reports together with the command's exit status.

Put new Bash CLI contracts in [the Bats case file](tests/builder-test-cli.bats) with a stable function ID and tag. Update the expected case set together with the cases. Exercise the shipped entry point and record the expected exit status, stdout, stderr, and external calls. Reuse the temporary mock helpers in `tests/lib/`. For regression changes, update the Bats case and its inventory entry together. Keep case IDs stable so old evidence remains traceable. When editing the OCI contract, update the corresponding matrix case, fixture provenance, and expected status together.

### Pre-UAT compatibility checks

- Run the five-tier gate on a clean checkout with signed fixtures. Repeat on the AL2023 tools or an isolated overlay. Ensure correct snapshots and private AMIs pass before testing invalid ownership, multiple records and privacy failures. See the [jq binding change](https://github.com/jqlang/jq/releases/tag/jq-1.8.0).
- Exercise the AL2023 single-provider case, missing commands and wrong RPM owner. Capture `coreutils_provider` and the status of setup. For `--kvm-user` test a capable native publisher, the signed primary fallback, a valid EC2 companion paired with an incapable native S3 model and a duplicate model response. The S3 check is offline.
- Inspect `qemu_nvme_model`, record the selected executable and preserve the real KVM read test. Repeat the standalone check with conflicting exported OVMF and network variables. Require the profile firmware and repository network. A valid list without the PCI controller must block both presets before ISO acquisition. Check explicitly that a namespace alone cannot qualify.
- For a moving ISO alias, compare the live signed checksum and the bytes with the recorded pin. Verify that the ISO installer packages and official repository upgrade can coexist with all 81 Azure RPM decisions. A package database simulation cannot validate package scripts, a booted ENA driver or SSM connectivity.
- Exercise multipart and single-part registration with real CLI parsers against isolated local responses when available. Validate re-entry, distinct child identity, private permissions and the two SSM results. Only a real AWS run qualifies the service.

### Registered Bats suites

The inventory lists the registered Bats case IDs. The CLI and gate harness cases have their own launchers. All verdicts are generated by Bash/Bats. Python is used for supporting tools and for exercising Python components where applicable. [Regression inventory](tests/harness-catalog-regressions.json)

| Scope | Suite file | Cases |
| --- | --- | ---: |
| Builder CLI contract | `builder-test-cli.bats` | 7 |
| Gate failure handling | `harness-test-gate.bats` | 19 |
| AWS CLI v2 and signed ZIP installation | `aws-test-cli.bats` | 8 |
| Guest SSM distribution and repository-first AWS CLI | `aws-test-guest-tools.bats` | 14 |
| AWS release and multipart recovery | `aws-test-release.bats` | 20 |
| AWS smoke and SSM | `aws-test-smoke.bats` | 22 |
| EC2 builder identity, boot and parent AMI | `aws-test-ec2-host.bats` | 24 |
| Signed SSM Agent RPM installation | `aws-test-ssm-install.bats` | 4 |
| Unattended build and checkpoint recovery | `builder-test-automation.bats` | 14 |
| Preset CLI and immutable configuration | `builder-test-presets.bats` | 15 |
| Two-host CLI and integrated registration | `builder-test-chain.bats` | 16 |
| Azure Linux repository-backed installation | `builder-test-azure-repository.bats` | 3 |
| Host checks, guest evidence, and guest kit | `builder-test-host-guest.bats` | 53 |
| Profile-driven build host setup | `builder-test-host-setup.bats` | 33 |
| KVM provisioning and user access | `builder-test-kvm-setup.bats` | 12 |
| QMP, UEFI and NVMe runtime probe | `builder-test-kvm-probe.bats` | 15 |
| Install lifecycle, disk export, and AMI publishing | `builder-test-lifecycle.bats` | 35 |
| Oracle Linux repository and UEK selection | `builder-test-oracle-repository.bats` | 5 |
| Oracle Linux UEFI and guest evidence | `builder-test-oracle-uefi.bats` | 17 |
| ENA build and verification | `ena-test-guest.bats` | 14 |
| Signature and publisher-checksum media verification, Metalink, and seed handling | `media-test-production.bats` | 24 |
| Nitro and kernel transitions | `nitro-test-preflight.bats` | 15 |
| OCI inventory and evidence contracts | `oci-test-matrix.bats` | 15 |
| Photon diagnostic disk intake | `disk-test-source-intake.bats` | 10 |
| Official OCI RPM planning, resolution, and reconciliation | `oci-test-rpm-policy.bats` | 9 |
| Photon ISO installer, guest proof, VMDK, and publication contracts | `builder-test-photon-iso.bats` | 7 |
| Azure GPT, LVM, and ext4 root growth | `linux-test-azure-root-growth.bats` | 5 |
| **Total** | **27 suites** | **435** |

The Bats assertions cover accepted and rejected requests, expected mock argument boundaries, file state, and the absence of writes or calls in guarded paths. The kernel transition fixture runs Python internals with guest writes and host commands replaced by test observation hooks. OCI matrix cases exercise local evidence handling. Use the container runner for the separate OCI qualification procedure.

```bash
bash tests/run-all.sh --tier regression --require-no-skips
bats --formatter tap --filter '^test_register_permission_denial_prevents_mutation$' \
  tests/aws-test-release.bats
```

The direct filtered command is useful for diagnosis. The strict regression gate validates each registered suite against its full inventory. `--require-no-skips` also makes missing signed artifacts or unavailable namespace support visible as a failure of the requested gate.

### Preset and host regression checks

Run the strict suite from an external checkout and repeat the host and chain suites from a temporary checkout under `/tmp` on a machine with QEMU installed. The per-test project pins the emulator to its own test double and keeps mock symlink targets inside the visible mount. The sandbox masks host firmware and supplies a test command line. Missing namespace prerequisites cause explicit skips. The strict gate rejects any skip. Do not remove QEMU to get a pass.

- Verify the first preset without the switch accepts Enforcing and rejects Permissive before media acquisition. With the switch, verify both modes and the observed mode, actual exception use and re-entry guard. Reject the switch and a modified permissive configuration for the second preset.
- Reject checkout-local work, an existing 0644 generated file, policy or profile mismatches on resume, `--build-only` with a generated configuration, a missing verified upload and IDs ending in a newline.
- Exercise an earlier integer QMP reply ID, an active guest before resume, failure after `quit`, divergent local and NSS group records, and each SELinux override. Check ordinary host readiness as well as the nested path. Verify both profile readers reject malformed advisory pairs.
- Confirm `nested-kvm-not-supported-by-oracle` and `aws-l0-not-tested-by-red-hat` follow the host profile. A suppressed advisory, an unassessed profile and a failed technical probe must remain distinguishable.

### Nested KVM host qualification

Use the [two-stage commands](#two-stage-user-acceptance) before any ISO retrieval. Run each line separately. Replace `ec2-user` or `cloud-user` with the actual non-root build account if necessary. Use a trusted checkout accessible to that account. The setup invocation through `runuser` uses a clean environment, IMDSv2, the host's instance profile, STS and read-only EC2 access. Do not rely on an administrator's home directory or credentials.

| Point | Required evidence | Action if missing |
| --- | --- | --- |
| Plan | `nested_kvm.requested: true`, intended local account, null provisioning and assessment | Correct the OS selection or user before applying |
| Apply | Exit zero, `status: ready`, `nested_kvm.provisioning.device_access: true`, `nested_kvm.assessment.passed: true` | If `reboot-required`, restart and rerun setup. If `kvm-failed`, retain stderr and the blockers, correct the cause and reapply |
| Session | Log in again after a membership change. Run `host-check --verify-nested-kvm` without sudo. Require exit zero, `ready: true`, `nested_kvm.passed: true` and the same effective UID as provisioning | Check stale sessions, SELinux, ACLs, permissions and access to the checkout |
| Local runtime | `nested_kvm.runtime.kvm_enabled: true`, `vcpus: 2`, `nvme_read_bytes` greater than zero and `phase: complete` | Check virtualization exposure, QEMU/NVMe, matched OVMF files and stderr. Never enable TCG for this acceptance |
| EC2 | `nested_kvm.ec2.verified: true`, expected instance, Region and account, `nested_virtualization: enabled` | Check IMDSv2, role, EC2 read permissions, network and instance CPU options |
| Build | `ec2_host.kvm_runtime.passed: true` before media acquisition | Treat new failure as current. An earlier positive result cannot override it |

Preserve the first setup and session results and stderr even when a retry succeeds. For setup record `aws_cli.rpm_upgrade_requested`, `verified_source`, `nested_model` and `nested_kvm.provisioning.group_added`. When the group changed, save the old session check for comparison and repeat in a fresh login. Only a successful current session qualifies. At each step record runtime `phase`, `blocker`, `elapsed_ms` and `nvme_read_bytes`. A successful q35/OVMF probe with actual NVMe reads demonstrates these devices in that run. Require positive read growth, independent of block size. Preserve QEMU stderr on exit and investigate any early guest stop before retrying.

The first operator test can use the approved AL2023 Permissive exception. The second requires Oracle Enforcing. Record `nested_kvm.vendor_support` and the Oracle warning separately. Changing vendor support status is outside the test's scope. A missing CPU extension may require changing the EC2 instance type or enabling nested virtualization while stopped. The kernel nested parameter on the build host controls another level of virtualization. It is not a substitute for the EC2 setting. Never grant world access to the device or turn off SELinux to satisfy a check.

Reproduce local negative and positive test contracts with the following suites. The Bats peers exercise QMP event ordering, identifiers, CPU count, disabled acceleration, unrelated disk I/O, timeout and cleanup. The user and package tests simulate module loading and group membership. None requires changing an account or provisioning an EC2 instance.

```bash
bats --formatter tap tests/builder-test-kvm-setup.bats tests/builder-test-kvm-probe.bats \
  tests/builder-test-host-setup.bats tests/aws-test-ec2-host.bats tests/builder-test-chain.bats
```

The setup suite reads metadata from `/dev/null`, rejects links and regular files, exercises the hexadecimal pair `a:e8` against decimal `10:232` and rejects malformed output even on exit zero. The fixture values are examples. The live kernel supplies the KVM numbers. All 12 setup tests also passed locally with extracted Amazon Linux 2023 Bash 5.2.15 and GNU stat 8.32. This covers the formatter. Package installation, device ownership, a real open and KVM acceleration still need the target host.

On 2026-12-12 JST a separate local QEMU 10.0.13 diagnostic used TCG, OVMF 2025.02, q35, two vCPUs and 512 MiB. The named NVMe read counter increased from 0 to 4096 bytes after starting firmware. A separate disposable NVMe boot reached a synthetic EFI application. `query-kvm` reported `enabled: false`. The production worker rejected the unavailable KVM accelerator, and the actual CLI returned nonzero on this non-EC2 host. This validates the diagnostic method and the rejection path. Live KVM qualification remains pending.

### Two-stage user acceptance

Test the end-user interface from the same reviewed commit on both hosts. Use a new private workspace for each host. Prepare IAM, a private bucket, an instance profile, a supported EC2 type with nested virtualization enabled, networking and writable storage before the test. Grant the [caller permissions](config/aws-caller-policies.md), including the EC2 host and image attribute reads. Replace the example account, Region, bucket, parent image ID and any smoke parameters. Use a normal build user except for setup apply. Apply the [nested KVM qualification criteria](#nested-kvm-host-qualification) on both hosts. If group membership changes, start a new login session before running the third command in each preparation block. Require a successful setup assessment and `host-check` with `ready: true` and `nested_kvm.passed: true` before building.

1. On AL2023 in active Permissive, plan and apply the exception only on this host. This run explicitly authorizes a private, unshared Oracle AMI for the second host. Retain the warning. Do not count it as Enforcing qualification.

Before applying changes on the first host, run `rpm -q coreutils coreutils-single` once and retain both messages, the exit code and setup stderr. A missing alternative can make the query return nonzero. Check for actual package conflicts before changing packages. Run the plan before adding jq.

```bash
./tools/setup-build-host.sh --host-profile amazon-linux/2023 --plan --allow-selinux-permissive --kvm-user ec2-user
sudo ./tools/setup-build-host.sh --host-profile amazon-linux/2023 --apply --allow-selinux-permissive --kvm-user ec2-user
./build-iso-to-ec2-ami.sh host-check --host-profile amazon-linux/2023 --allow-selinux-permissive --verify-nested-kvm
```

```bash
./build-iso-to-ec2-ami.sh build --preset al2023-ol10 \
  --work-root /data/iso-ami --run-id ol10-uat-01 \
  --account-id 123456789012 --region ap-northeast-1 --bucket REPLACE_BUCKET \
  --allow-selinux-permissive --apply
```

2. Require exit zero, `success: true`, `ami_available: true`, `boot_mode: uefi`, `launch_permissions_verified: true`, `ec2_host.kvm_probe_passed_in_run: true` and `selinux.permissive_used_in_run: true`. Keep the returned `ami_id` and `run_id`. Provision a fresh EC2 builder from that AMI in the same account and Region with UEFI, IMDSv2 required, nested virtualization enabled and sufficient separate storage. Do not substitute a vendor image or a smoke instance. This is an experimental nested KVM host on Oracle Linux. [Oracle support boundary](https://docs.oracle.com/en/operating-systems/oracle-linux/10/kvm-user/kvm-SystemRequirementsandRecommendations.html)

3. On that Oracle Linux 10.3 UEK 8 host in Enforcing, wait for cloud-init and relabeling to complete. Keep the original running kernel. Use the exact parent IDs in the Azure build.

After initialization on the second host, save `cloud-init status --long` once. Check the EC2 data source separately from completion.

```bash
./tools/setup-build-host.sh --host-profile oracle-linux/10 --plan --kvm-user cloud-user --verify-default-kernel
sudo ./tools/setup-build-host.sh --host-profile oracle-linux/10 --apply --kvm-user cloud-user --verify-default-kernel
./build-iso-to-ec2-ami.sh host-check --host-profile oracle-linux/10 --verify-nested-kvm
```

```bash
./build-iso-to-ec2-ami.sh build --preset ol10-azure4 \
  --work-root /data/iso-ami --run-id az4-uat-01 \
  --account-id 123456789012 --region ap-northeast-1 --bucket REPLACE_BUCKET \
  --parent-ami-id ami-REPLACE_FROM_STAGE_1 --parent-run-id ol10-uat-01 \
  --apply
```

Require the same successful build fields, now with `selinux.permissive_used_in_run: false`, `ec2_host.parent_verified: true`, `ec2_host.image_id` equal to the first AMI and `ec2_host.parent_run_id` equal to the first run. Check that setup apply returned `default_kernel_verified: true`. A null `ec2_host.default_kernel_verified` during the build means the non-root reread was unavailable. Keep the privileged setup result as the independent check. If neither check succeeded, leave host acceptance pending. Require a different AMI and root snapshot from the parent. An active local SSM service alone does not establish managed-node connectivity.

**Optional live smoke.** If the scope includes EC2 launches and SSM, replace the third step's build command with this complete variant from the first attempt. It launches two billable instances, requires an authorized guest role and SSM connectivity, and leaves the instances for operator cleanup.

```bash
./build-iso-to-ec2-ami.sh build --preset ol10-azure4 \
  --work-root /data/iso-ami --run-id az4-uat-01 \
  --account-id 123456789012 --region ap-northeast-1 --bucket REPLACE_BUCKET \
  --parent-ami-id ami-REPLACE_FROM_STAGE_1 --parent-run-id ol10-uat-01 \
  --smoke --smoke-instance-type m8i.large --smoke-launch-count 2 \
  --smoke-subnet-id subnet-REPLACE --smoke-security-group-id sg-REPLACE \
  --smoke-instance-profile-arn arn:aws:iam::123456789012:instance-profile/REPLACE_SSM \
  --apply
```

Require `smoke_requested: true`, `smoke_status: guest-probe-ok` and the expected distinct instances. The probe checks current firmware, guest identity, kernel, storage, networking, cloud-init and component versions. Preserve the instance IDs and boot IDs. A null smoke result or control-plane evidence alone cannot pass guest acceptance. Confirm cleanup in AWS. SSH key delivery, expanded volumes, reboot persistence and residual secret inspection belong to the extended [EC2 acceptance](#ec2-acceptance).

**Recovery and evidence.** Stop on any nonzero exit. Use `./build-iso-to-ec2-ami.sh status --config /data/iso-ami/az4-uat-01.json` on the original host (use `ol10-uat-01.json` for the first build). Preserve the run, `last_result`, `aws_resources`, and stderr. Status is a local snapshot, including any prior success before an early failure. Retry the identical command after correcting a transient cause. Reconcile AWS resources first if publication or smoke may already have started. Never edit the generated configuration to change parameters in place.

The CLI tests use simulated EC2 identities, AWS calls and QEMU with synthetic installation media. They exercise the real entry point, including propagation of the first result to the second request. They cannot establish live hardware or service support. Exercise the focused cases with this command.

```bash
bats --formatter tap tests/builder-test-presets.bats tests/aws-test-ec2-host.bats \
  tests/builder-test-chain.bats tests/aws-test-smoke.bats
```

### Build host setup and SELinux policy

Run the setup and readiness suites with the pinned Bats runtime. The setup doubles capture package-manager calls and use a disposable SELinux configuration. The profile validation case compares setup plans for all six shipped host profiles with and without `jq`, and checks that both paths reject malformed profiles before invoking a package manager. Setup checks cover the standard Enforcing path and explicit Permissive diagnostics that install packages while preserving the SELinux configuration. Readiness doubles cover Enforcing, rejected default Permissive, an explicit Permissive opt-in with the JSON and stderr warning, and refusal of Disabled or unavailable SELinux. They also check that another failed prerequisite still blocks an opted-in run, and that a run keeps the exception on record after a later operation on an Enforcing host.

```bash
bats --formatter tap tests/builder-test-host-setup.bats tests/builder-test-host-guest.bats
```

On 2026-12-09 JST, a Debian 13 user namespace with temporary `/opt` and `/tmp` exercised the locked AWS CLI ZIP download, detached signature verification, installation, and local probe. The probe reported AWS CLI 2.43.3 and `ready: true`. Testing native RPM absence and fallback selection with the complete setup command remains part of supported-host qualification.

#### Amazon Linux 2023 starting in Permissive

Qualify setup on a disposable AL2023 instance before using it on a reusable builder. Record the AMI ID and name, initial `getenforce`, and the output and exit status of separate RPM queries for `coreutils` and `coreutils-single`. Use `--host-profile amazon-linux/2023` in both setup and host checks, and `"host_profile": "amazon-linux/2023"` in the build JSON. Retain each setup JSON, stderr, and exit status in the external evidence directory. [Host setup contract](SPEC.md#build-host-setup)

- **Formal host qualification** uses `--plan` followed by `sudo` with `--apply` and the default Enforcing policy. Check the package manager, AWS CLI source, configured mode, runtime mode, and `selinux.reboot_required`. Reboot when requested, capture `getenforce`, the context of `/etc/selinux/config`, and boot AVC observations if audit is available. Apply setup again to verify idempotence. Set `allow_selinux_permissive` to `false` or omit it in the build JSON. [Amazon Linux 2023 Enforcing](https://docs.aws.amazon.com/linux/al2023/ug/enforcing-mode.html)
- **Explicit Permissive diagnostic** uses `--allow-selinux-permissive` with setup `--plan` and `--apply`, and with `host-check`. Verify package installation, unchanged runtime mode and `/etc/selinux/config` checksum and label, `selinux.reboot_required: false`, and the warning on stderr and in JSON. After setup, record the nonzero status and `selinux-not-enforcing` blocker from the default `host-check`. Check `ready: true` and `selinux.permissive_used: true` in the opted-in report.

For the independent same-host VMDK diagnostic only, prepare separate guest configurations and verified vendor ISOs outside the checkout. Set `allow_selinux_permissive` to `true` in both build configurations and choose a fresh, distinct `run_id` for each guest. Follow the configuration and media steps in the [Permissive quick start](README.md#amazon-linux-2023-with-selinux-permissive). Start Azure Linux 4.0 after Oracle Linux 10 exports successfully.

```bash
run_dir="$HOME/iso-to-ec2-ami-work"
./build-iso-to-ec2-ami.sh build --config "$run_dir/oracle-diagnostic.json" --apply --build-only &&
  ./build-iso-to-ec2-ami.sh build --config "$run_dir/azure-diagnostic.json" --apply --build-only
```

Check `selinux.permissive_used_in_run: true` in each run's `host-evidence.json`. Retain the phase logs, `guest-evidence.json`, `artifact.json`, and the VMDK checksum. These diagnostics stop at VMDK export with no AWS publication. For formal EC2 acceptance, build again with fresh run IDs and artifacts on the Enforcing host before using `publish` or `smoke`.

#### RHEL 10 family starting in Enforcing

Confirm `getenforce` reports Enforcing, then use the actual host profile (`rhel/10`, `almalinux/10`, `rocky/10`, or `oracle-linux/10`). Run setup `--plan` and `sudo` with `--apply`. A host already running and configured to start in Enforcing should report `selinux.reboot_required: false`. If setup requests a reboot, verify Enforcing again after reconnecting. Set the same profile ID in the build JSON and set `allow_selinux_permissive` to `false` or omit it. [RHEL 10 documentation](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/10/) covers this under **Get started with SELinux → SELinux states and modes**.

For formal qualification on either host, run the default `host-check` under the build user's account. Check `ready: true`, empty `warnings`, `selinux.mode: "Enforcing"`, `selinux.permissive_used: false`, KVM, firmware, and the selected network backend. Verify `selinux.permissive_used_in_run: false` in `host-evidence.json` for each new EC2 acceptance run. Record native DNF5 results on the AL2027 preview independently.

### Automated build

The registered automation Bats cases exercise the shipped `build` command. Media preparation, QEMU, and AWS API doubles make phase entry, serial evidence, conversion, and publication observable. Cases cover missing `--apply`, unsupported profiles, a full private UEFI AMI build, idempotent rerun after success, missing and duplicate guest evidence, preservation of a pre-existing disk, interrupted installation, AWS import retry without a new installation or upload, VMDK conversion retry without a new boot, and a verification-only retry after a guest readiness rejection. [Automated build suite](tests/builder-test-automation.bats)

```bash
bash tests/run-all.sh --tier regression --require-no-skips
bats --formatter tap tests/builder-test-automation.bats
```

The strict regression run requires `xorriso` for the Oracle and Photon installer fixtures and a working Bubblewrap namespace. It reconciles TAP, JUnit, and the complete case inventory. The direct run diagnoses only the automation suite. The focused suite recorded 11 passes and zero skips on both Bash 5.2.37 and 4.4.18 with Bats-core 1.14.0. Results with command doubles cover orchestration and state transitions.

The 23 media cases cover signed checksums, the Photon publisher pin, local HTTPS Metalink mirror success, corrupted mirror fallback, and redirect rejection. `tools/fetch-iso.sh --profile ID --check-source` validates signed metadata for Oracle and Azure. It reports the checked-in publisher lock for Photon. Verifying ISO bytes and observing any live Metalink discovery require a fetch with `--output FILE`. [Media acquisition contract](SPEC.md#b10-iso-acquisition-transport)

### Photon OS 5.0 disk diagnostic

Download the Photon OS 5.0 GA x86_64 Amazon archive to a work directory outside the checkout. Compare the published SHA-512 with the checked-in lock. Run the tool and retain its receipt. The earlier feasibility assessment inspected the tar and partition metadata from a byte range. Candidate validation matched the publisher SHA-512 against the full 324,587,884-byte archive. QEMU 10.0.13 checked the standalone 8 GiB QCOW2 and compared its contents against the extracted RAW successfully. The receipt records the RAW SHA-256 `2ca7d01a6040aa27e14fc7b7f3250fc54e62a0429e31a6ada5b136bc0e0e73fc`. [Official Photon OS downloads](https://github.com/vmware/photon/wiki/Downloading-Photon-OS#photon-os-50-ga-binaries)

```bash
disk_dir="$HOME/iso-to-ec2-ami-work/photon"
mkdir -p "$disk_dir"
tools/prepare-disk-input.sh --profile photon-os/5.0 \
  --source "$disk_dir/photon-ami-5.0-dde71ec57.x86_64.tar.gz" \
  --out "$disk_dir/uefi-probe"
```

1. Check `source-receipt.json` for the full archive checksum, member size of 8,589,934,592 bytes, output digest, and diagnostic disposition. Confirm the QCOW2 is standalone and the source archive digest still matches.
2. Boot a disposable overlay in QEMU with an empty OVMF variable store and networking disabled. Record the QEMU version, controller, boot phase, serial output or display capture, and guest kernel and userspace evidence. Distinguish a UEFI bootloader observation from an operating system startup. Validate source and base-disk invariance. TCG evidence documents local execution.
3. For further EC2 qualification, verify a supported import path, Linux startup on real Nitro NVMe and ENA, cloud-init, network identity, and an authorized SSM managed-node check. A local diagnostic receipt has no AMI publication authority. The HW15 OVA is a separate candidate requiring its own checksum and boot checks. [AWS import requirements](https://docs.aws.amazon.com/vm-import/latest/userguide/prerequisites.html) / [SSM supported systems](https://docs.aws.amazon.com/systems-manager/latest/userguide/operating-systems-and-machine-types.html)

On 2026-12-08 JST, the verified RAW and the normalized QCOW2 both booted under QEMU 10.0.13 with q35/TCG, OVMF and fresh firmware variables. The serial capture showed the NVMe boot entry, root mount, `Switch Root`, Photon userspace, and completion of cloud-init pre-networking. In a 210-second offline trial, the metadata crawler completed and the RAW boot reached `photon-machine login:` on `ttyS0`. The guest powered off cleanly after an ACPI request. The normalized QCOW2 separately reached Photon userspace, and its base checksum remained unchanged. Inspection found the vendor ENA 2.8.3g module for kernel `6.1.10-11.ph5`. The stock-image inspection did not find AWS CLI or SSM Agent in their expected paths. A project-built ENA driver, Secure Boot, IMDS, and EC2 managed-node registration remain separate checks.

The official HW15 OVA passed the published SHA-512 and its extracted single 16 GiB VMDK passed the QEMU structure check. Separate NVMe and SATA attempts in OVMF reached GRUB. The booted guest root was unverified in both attempts. The OVA is an independent diagnostic comparison. [Photon release and checksums](https://github.com/vmware/photon/wiki/Downloading-Photon-OS#photon-os-50-ga-binaries)

### Photon OS 5.0 ISO acceptance

The following checks ran on 2026-12-08 JST in a Linux x86_64 Work executor with QEMU 10.0.13 and TCG or in an isolated Photon userspace. [Photon media](https://github.com/vmware/photon/wiki/Downloading-Photon-OS#photon-os-50-ga-binaries)

| Scope | Recorded observation |
| --- | --- |
| Official media | Minimal (563,587,072 bytes) and Full (4,624,398,336 bytes) passed whole-image SHA-512 and SHA-256. The Full result covers download and integrity |
| ISO installation | OVMF/TCG ran the shipped installer functions in a diagnostic harness and completed the unattended offline Minimal install. The matching install marker, clean VM exit, and disk digest established the `installed` checkpoint |
| Pre-update boot | Fresh OVMF variables and an NVMe overlay reached the `ttyS0` login on kernel `6.1.10-11.ph5` without installer ISO, kit, or NIC. ACPI shutdown succeeded and the base disk digest matched |
| Online preparation diagnostic | A disposable copy with a refreshed bootstrap and staged preparation kit reached Photon userspace. TDNF failed to resolve the official repository while bootstrapping jq. The challenge-bound failure marker prevented acceptance even though QEMU exited 0 |
| Native Photon components | The official OCI userspace verified matching signed `6.12.119-3.ph5` kernel packages, ENA 2.18.0g with 186 matching version CRCs, and byte-identical ENA in the initramfs. A separate SSM 3.3.5828.0 install verified RPM integrity and unit enablement. The native CLI candidate query was empty. Bats doubles cover the AWS CLI installer fallback |

The Full ISO installer, latest online guest preparation, media-free proof from the updated disk, and sealed VMDK remain acceptance targets. AWS API ordering has Bats coverage. Real VM Import, private AMI registration, Nitro boot and networking, and SSM online are pending. The earlier RAW and OVA records cover diagnostics on vendor-preinstalled disks. [Preinstalled disk diagnostic](#photon-os-50-disk-diagnostic) / [EC2 acceptance](#ec2-acceptance)

Run the focused tests for Photon orchestration, guest tooling, and media acquisition during diagnosis.

```bash
bats --formatter tap tests/builder-test-photon-iso.bats \
  tests/aws-test-guest-tools.bats tests/media-test-production.bats
```

Run `bash tests/run-all.sh --tier regression --require-no-skips` with verified fixtures to reconcile the complete scope against the case catalog. For VM acceptance, start with the Minimal ISO and a fresh run ID using the [Photon configuration](config/photon-5-build.example.json). Use `build --config FILE --apply --build-only` on a qualified host. Capture the matching install, prepare, and fresh-boot evidence and the sealed VMDK. Check UEFI fallback, NVMe root, the selected kernel, OCI receipt, source-built ENA and initramfs, serial console, cloud-init, AWS CLI v2 origin, and the SSM unit. Use the same run inputs to publish and smoke-test in the deployment account. [Photon profile contract](SPEC.md#b13-photon-os-50-iso-profile) / [EC2 acceptance](#ec2-acceptance)

### Oracle Linux 10 UEFI acceptance

On 2026-12-08 JST, Oracle Linux 10.3 full DVD and UEKR8 repodata requests returned HTTP 403 in the Work executor. Oracle's official package index exposed UEK `6.12.0-209.119.7.el10uek.x86_64` and the same-version development RPM. The updated Kickstart passed the RHEL10 parser. The Bash tests use verified synthetic optical media, test DNF queries and install results, and assert the exact UEK default in GRUB and the fresh-boot ENA, serial and package evidence. They check failure if any required repository or the exact development RPM is unavailable. On 2026-12-07 JST, a separate QEMU 10.0.13 TCG UEFI transport test used synthetic optical media and reached the local UEFI boot probe. It did not run the official installer. [Oracle UEKR8 packages](https://yum.oracle.com/repo/OracleLinux/OL10/UEKR8/x86_64/)

1. On a Nested KVM build host with SELinux Enforcing, obtain and verify the full DVD using `tools/fetch-iso.sh --profile oracle-linux/10 --output FILE`. Allow access to Oracle BaseOS, AppStream, UEKR8 and AWS distribution endpoints during package provisioning.
2. Prepare the [Oracle configuration](config/oracle-linux-10-build.example.json) outside the checkout and choose a new run ID. Run `build --config FILE --apply --build-only` from the verified full DVD. Record the QEMU version and network backend, OVMF version, installer and prep serial completions, and clean power-off. Confirm the UEFI fallback boot with an empty variable store.
3. Confirm `guest-evidence.json` identifies a real UEK 8 default boot and the matching repository and OCI RPM receipts. Inspect the effective source-built ENA and initramfs digests, NVMe root, `ttyS0` with a serial getty, SSM active, AWS CLI v2, and SELinux Enforcing. Record the sealed VMDK checksum.
4. With authorized AWS settings, run `publish --config FILE --apply` for the sealed image, then run `smoke --config FILE --apply` for the same run ID with `aws.smoke.ssm.instance_profile_arn`. Record real ENA attachment on a Nitro interface, NVMe root, IMDSv2, cloud-init, and SSM online plus the nonce-bound Run Command output. [EC2 acceptance](#ec2-acceptance)

The AWS VM Import/Export list checked for this release covers Oracle Linux 10.0-10.1 and omits Azure Linux 4.0. Oracle Linux 10.3 disk import, the registered UEFI AMI, and actual Nitro boot require acceptance in the deployment account. The Systems Manager OS list shows Oracle Linux through 9.x and omits Azure Linux. A valid SSM installation in these guests establishes component readiness. Record the real service registration result separately. [AWS VM import requirements](https://docs.aws.amazon.com/vm-import/latest/userguide/prerequisites.html) / [Systems Manager operating systems](https://docs.aws.amazon.com/systems-manager/latest/userguide/operating-systems-and-machine-types.html)

### OCI RPM inventory acceptance

The digest-locked official Oracle inventory has 167 records, including 165 requested RPMs and two excluded key records. The official Azure inventory has 81 records. The Azure plan includes 76 RPMs and maps five. Use `coreutils` and `libcurl` in place of `coreutils-single` and `libcurl-minimal`. In a disposable OCI run, replace the container release identity before the container release package and process every mapping from the resolved plan. Keep the VM transaction free of forced erasures. The two container release identities map to the VM release and basic identity packages. The standalone sysusers package maps to `systemd-sysusers.x86_64`, the VM RPM provider. Photon has 40 records. Its plan includes 38 RPMs and excludes two `gpg-pubkey` records. [OCI RPM contract](SPEC.md#b11-oci-based-rpm-provisioning)

1. Preserve the source OCI manifest digest and inventory hash. Compare native RPM output from the pinned image with the versioned inventory. Keep differences from newly resolved container tags separate from the approved inventory.
2. Compare each include, map, or exclude decision to the profile policy. Verify the resolved name, architecture, version, and repository for each package selected for installation. Regression checks cover unavailable or conflicting candidates, unapproved source identities, and mismatches in the installed RPM set.
3. On a qualified nested KVM host, build each guest from the verified vendor ISO with `--build-only`. Retain the selected repository and OCI receipts and the fresh-boot evidence. Confirm package identities match the final guest's RPM database and the pinned installer inputs. Follow the EC2 acceptance procedure for the sealed VMDK when the deployment account is ready. [EC2 acceptance](#ec2-acceptance)

| Candidate evaluation | Observation | Acceptance boundary |
| --- | --- | --- |
| Local regression | Temporary test repositories and synthetic installed-package inventories exercise exact package selection, mappings, receipt matching, and failure paths | Hermetic contract coverage |
| Azure Linux 4.0 | Native DNF5 resolved all 81 requests using signed Microsoft Base metadata. In the pinned OCI clone, three explicit VM-package swaps and four updates succeeded. Verification found 81 exact installed NEVRAs and confirmed the three replaced container RPMs were absent | Signed package transaction in a disposable OCI. The candidate ISO build and booted target proof still require qualification |
| Photon OS 5.0 | Native TDNF resolved all 38 requests in `photon-release` and `photon-updates`. A dry solver run resolved the combined set with the matching kernel and development RPMs | Package queries and dependency resolution. Final ISO guest installation and RPM reconciliation are pending |
| Oracle Linux 10.3 | Native DNF4 failed at the metadata bootstrap. The BaseOS Latest, AppStream, and UEKR8 endpoints returned HTTP 403 in the validation environment | Exact live resolution and package installation are pending |

### Maintain a pinned OCI inventory

1. Resolve the vendor's official base image tag to the `linux/amd64` platform manifest digest. Verify the manifest, config, and layer digests against the vendor image. Run the new digest in a disposable environment, and regenerate the sorted inventory with native RPM.

   ```bash
   LC_ALL=C rpm -qa --qf '%{NAME}\t%{EPOCHNUM}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\n' |
     LC_ALL=C sort
   ```

2. Review the candidate TSV against the checked-in profile `oci-rpms.tsv`. Evaluate every added, removed, or changed RPM identity. Keep VM boot and EC2 requirements in profile inputs. Exclude RPM key records and review VM replacements for container-only packages. Update the profile's `oci-rpms.tsv` and `oci-rpm-policy.json` together. Record the image digest (`image`), TSV SHA-256 (`inventory_sha256`), line count (`inventory_rows`), and changes to any explicit policy decisions. For Oracle or Azure, update the matching digest in `tests/oci-lock-guest-images.json`.
3. Run `bash guest/oci-rpm-policy.sh plan POLICY INVENTORY PROFILE_ID` with the updated files, and run `bats tests/oci-test-rpm-policy.bats` for planning, selection, and reconciliation. For Oracle or Azure, run the official guest container metadata and component checks below with a fresh output directory. For Photon, collect the native RPM inventory and verify the approved TDNF repository queries and transaction in a fresh digest-locked container.
4. On a qualified host, build from the pinned vendor ISO with a new run ID and `--build-only`. Verify the expected installed NEVRAs, OCI and repository receipts, sealed VMDK, and boot evidence before rolling out the new lock. Publish only after the target-account acceptance is complete.

### Official guest container qualification

Use x86_64 with local rootful Podman, host SELinux Enforcing, and SELinux enabled in the engine. The runner selects the two digest-locked official guest images for Oracle and Azure by default. Use `--profile oracle-linux/10` or `--profile azure-linux/4.0` to select a guest, `--pull` to fetch missing locked images, and `--out DIR` for an external evidence directory. `--metadata-only` checks the source RPM inventory, kernel package resolution, and AWS CLI candidates. The Azure component case explicitly replaces the three container RPMs with the matching VM RPMs in the disposable OCI before running the package installer. Full component mode also requires repository and OCI RPM receipts, ENA build evidence, and AWS CLI and SSM Agent records. Runs with `--allow-unqualified-host` provide component evidence only.

```bash
bash tests/oci-run-guest.sh --pull --metadata-only --out "$HOME/iso-to-ec2-ami-tests/guest-metadata"
bash tests/oci-run-guest.sh --pull --out "$HOME/iso-to-ec2-ami-tests/guest-components"
```

Runner exit status is 0 for passing cases on a qualified host, 1 for failed cases, 2 for invalid arguments, and 3 for a blocker or unqualified host. Retain the `guest.*/result.json` summary, per-profile `result.json`, and associated logs and receipts. OCI records set `uefi_boot_checked`, `guest_kernel_loaded`, and `aws_managed_node_checked` to `false`.

On 2026-12-08 JST, the Oracle and Azure component investigations verified the vendor amd64 manifests, configs, and layers, then ran the official userspaces through rootless extraction and Bubblewrap. A separate native Photon component trial used its digest-locked official OCI userspace. The `oci-run-guest.sh` matrix lists Oracle and Azure.

| Guest | Observed evidence | Acceptance pending |
| --- | --- | --- |
| Oracle Linux 10.3 | The SSM replay used read-only, host-supplied GnuPG in the minimal fixture and native Oracle RPM and systemctl to verify and install SSM Agent 3.3.5828.0-1 and enable its unit. `rpm -V` passed, two crypto policy files stayed byte-identical, and replay retained the package header and installation time | Repository access during the Work metadata trial returned HTTP 403. A live official repository transaction, native guest CLI selection, real UEK and ENA build, and subsequent VM boot remain unqualified |
| Azure Linux 4.0 | DNF5 resolved matching signed `6.18.64-1.1.azl4.x86_64` kernel inputs and observed no CLI v2 RPM candidate in the tested production channels. Component tests verified the AWS CLI v2 ZIP and SSM RPM. A separate DKMS run built ENA 2.18.0g with 213 matching CRCs, and `dracut` produced a LVM-aware initramfs with the matching ENA bytes. A separate SSM installation replay verified the RPM signature, enabled unit, and retained package metadata and installation time | The full 210-RPM transaction stopped on dhcpcd file ownership in the single-UID Work namespace. Full package preparation and VM boot remain unqualified |

Verify real firmware, boot-time SELinux, guest driver operation, and SSM online status in the corresponding VM or EC2 runs. [Photon component results](#photon-os-50-iso-acceptance)

### OCI matrix

Use the checked-in `tests/oci-catalog-matrix.json` and `tests/oci-lock-fixtures.json`. Four executable cases cover AL2023 native AWS CLI v2, Azure Linux 4 SSM Agent, and Azure Linux 4 ENA for the locked 6.18.62 and 6.18.64 kernels. Additional AWS CLI cases for RHEL 10, Rocky 10, AlmaLinux 10, Oracle Linux 10 and AL2027 require approved pinned OCI and artifact inputs. Case availability is printed by the runner.

```bash
out_root="$HOME/iso-to-ec2-ami-tests"
mkdir -p "$out_root"
python3 tests/oci_tool_matrix.py check
python3 tests/oci_tool_fetch_fixtures.py --out "$out_root/fixtures"
bash tests/oci-run-container.sh --list
bash tests/oci-run-container.sh --check
bash tests/oci-run-container.sh --fixtures "$out_root/fixtures" \
  --out "$out_root/results" --all --pull
```

Use `--case ID` for a targeted run. Preserve the case result, source and fixture hashes, OCI provenance, runtime prerequisites, and diagnostics. Record a run made with `--allow-unqualified-host` as component evidence only. Use the guest seal and EC2 procedure below for release acceptance.

OCI reuse checks the staged source paths and hash. Rerun any affected case after changing the staged sources, even when the case and package pins stay the same.

### EC2 acceptance

This is the extended Enforcing release qualification. Use [two-stage user acceptance](#two-stage-user-acceptance) for the AL2023 Permissive → Oracle Enforcing → Azure trial.

Start live acceptance after the GitHub sandbox intake commit. Check out the exact commit in a clean worktree, record its full SHA, and include it with evidence kept outside the checkout. For the first live host qualification, use Oracle Linux 10 through a verified VMDK with `--build-only`. Retain the phase logs, `guest-evidence.json`, and `artifact.json` for review. Subsequent AMI publication and smoke qualify the selected AWS account and Region.

Use the scoped caller and VM Import permissions and preserve a resource inventory for teardown. [IAM, KMS, and cleanup](config/aws-caller-policies.md)

1. Prepare the host using the [setup procedure](#build-host-setup-and-selinux-policy). Record the exact host ID, machine type and nested virtualization, KVM access, package and firmware versions, and the result of the default `host-check` run as the build user with SELinux Enforcing. Check `selinux.permissive_used: false` in the preflight and `selinux.permissive_used_in_run: false` in each run's `host-evidence.json`. For a repository-backed run, record the selected network backend and check guest DNS and repository access in the relevant phase.
2. Verify vendor identity, the install media digest, official repository and OCI RPM receipts, and pinned ENA and SSM inputs. For the first live run, use a fresh run ID and record the `build --config FILE --apply --build-only` result. Retain the install and preparation serial logs and note the exact stage reached.
3. Inspect the automated media-free boot evidence from the unchanged disk. For the selected automated profile, record UEFI, NVMe root, the repository-selected booted kernel and effective source-built ENA, serial console, cloud-init, SSM Agent and AWS CLI versions. For Oracle, confirm UEK 8 and the persistent default kernel, and for Photon verify the recorded ENA load for the booted kernel. Retain the accepted challenge JSON and artifact checksums.
4. With authorized AWS settings, run `publish --config FILE --apply` using the same sealed artifact and run configuration. Verify target account and Region, private AMI, encryption and policy settings required by the target account, snapshot ancestry, S3 identity, and recorded firmware/ENA metadata. Preserve AWS identifiers in the external evidence.
5. Run `smoke --config FILE --apply` against the same saved run and record EC2 checks for the exact registered image. With SSM configured, verify guest status and the read-only nonce-bound Nitro probe. Record `control-plane-ok-guest-unverified` when guest proof is unavailable and keep release acceptance pending. If the deployment updates SSM Agent at first boot, configure the exact authorized newer version before publishing and confirm that the SSM control plane and the guest probe agree. Keep the sealed agent version and observed live version in the result. [SSM Agent updates](https://docs.aws.amazon.com/systems-manager/latest/userguide/ssm-agent-automatic-updates.html)
6. Launch a disposable instance with a larger root volume to check partition and ext4 growth. On Azure verify partition, PV, LV, and ext4 sizes individually. Verify SSH with the deployed EC2 key as `cloud-user` (Oracle), `azureuser` (Azure), or `photon` (Photon), and confirm EC2 console events and cloud-init completion. Confirm unchanged capacity on a subsequent reboot.
7. Check that provisioning and validation leave no bootstrap credentials, build host keys, or signing private keys in the final guest. Inspect remaining system and installer logs for local setup details or stale identities, and verify that intended operational journal entries can be retained safely. Use the same run configuration with `status` to collect the recorded AWS resources. Confirm current ownership and state in AWS, then record resource teardown, remaining resources, and the final disposition outside the checkout. [Operator quick start](README.md)

## ChatGPT Work QEMU validation

On 2026-12-07 JST, ChatGPT Work started a locally staged QEMU 10.0.13 executable, drove VM phases through shell commands, collected serial output and JSON, and checked the resulting disk. QEMU TCG provided CPU emulation. The environment had no `/dev/kvm`. Check each new execution environment for executable access, working libraries, CPU and memory limits, writable disk space, and the available time budget. [Capability contract](SPEC.md#c3-chatgpt-work-qemu-validation-capability)

### Probe the current executor

Use Bash and GNU `timeout`. Set `QEMU_PROBE_BIN` to the absolute path of an executable QEMU or its launcher when it is staged outside `PATH`. Use the runtime or package sources available to the current executor, and record the provenance and version of the binary. Run this bounded QEMU Machine Protocol (QMP) probe before allocating guest disks.

```bash
(
    set -eu
    probe_qemu=${QEMU_PROBE_BIN:-}
    if [[ -z $probe_qemu ]]; then
        probe_qemu=$(command -v qemu-system-x86_64)
    fi
    [[ $probe_qemu == /* && -x $probe_qemu ]]
    "$probe_qemu" --version
    if [[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then
        printf '%s\n' 'kvm-device=accessible'
    else
        printf '%s\n' 'kvm-device=unavailable'
    fi
    timeout 10s "$probe_qemu" -machine q35 -accel tcg -m 128 -nodefaults \
        -display none -S -qmp stdio <<'QMP'
{"execute":"qmp_capabilities"}
{"execute":"query-status"}
{"execute":"quit"}
QMP
)
```

The probe passes when QMP returns its greeting, accepts capabilities, reports `status: prelaunch` with `running: false`, acknowledges `quit`, and exits 0. Keep the transcript and exit status. These results confirm initialization of a paused, diskless TCG machine. Report a missing executable, dependency, unavailable TCG backend, timeout, or insufficient resources as a blocker for the affected scope. Record device access separately. A KVM device check reports accessibility only.

The 2026-12-07 JST Linux x86_64 preflight used QEMU 10.0.13 in TCG mode and returned the paused QMP status. Separate probes booted to a diskless OVMF UEFI Shell and used `qemu-img` to convert and compare a synthetic 16 MiB disk to VMDK. The Azure Linux run below exercised the vendor ISO and a separate guest disk.

### Run a local profile diagnostic

For a VM run, stage working `qemu-system-x86_64` and `qemu-img`, OVMF code and a template variable store, the profile's ISO tooling, the verified vendor ISO, and any signed guest preparation inputs. Use a disposable working directory outside the checkout with separate serial logs, new writable firmware variables, and run-owned disks. Use `qemu-img measure` and available storage to plan space for the qcow2, overlay and VMDK. The observed run sizes below describe that execution.

Use a maintainer-owned diagnostic harness with the shared media, disk, and evidence helpers. The internal disk helper reads `qemu.allow_tcg=true` from the temporary diagnostic configuration and the diagnostic accelerator, CPU model, and vCPU count from the temporary profile. Use the configured isolated user network for stages that access official repositories. Photon runs the installer offline and adds the NIC during preparation. The historical offline Azure diagnostic kept networking disabled. Detach the NIC for the media-free verification boot. Limit TCG diagnostics to local stages through VMDK verification. The shipped CLI validates `vm.accelerator=kvm`, and its `build --config FILE --apply` command checks the configured host profile, KVM and host SELinux before building or publishing. Plan the [EC2 acceptance](#ec2-acceptance) run separately on the target host.

On Azure Linux 4.0 and Photon OS 5.0, `profile_auto_media` assembles the unattended media. The disk helpers provide `disk_install`, `disk_boot`, and `disk_export`. The entry point contains `fresh_boot` and `accept_guest`, which establish the boot challenge and bind the accepted JSON to the base disk. These function names identify the implementation to exercise from a disposable diagnostic harness. [Azure media helper](profiles/azure-linux-4.0/automation.sh) / [Photon media helper](profiles/photon-os-5.0/automation.sh) / [Disk helpers](lib/disk.sh) / [Entry point and evidence checks](build-iso-to-ec2-ami.sh)

1. Verify the profile and original ISO digest, record the firmware versions and hashes, and inspect the VM launch arguments and attached media. Attach the original ISO and the seed as read-only media, and target an empty disposable disk for installation.
2. Run unattended installation and signed guest preparation with distinct challenges. Preserve the installer and preparation serial transcripts, wait for clean VM exit, and require exactly one completion record matching the current challenge and zero matching failure records for each stage. Use the offline Bats cases to exercise orchestration and retry behavior on missing or duplicate evidence and other failure paths.
3. Boot the stopped prepared disk through NVMe with disposable qcow2 overlay and fresh UEFI variables. Remove the installation and preparation ISOs. Require a single fresh `ISO_AMI_GUEST_EVIDENCE` JSON record bound to that boot challenge and the unchanged base disk SHA-256, then run the shared guest acceptance checks.
4. Convert the stopped base disk to a standalone `streamOptimized` VMDK. Retain the `qemu-img` structural check and source-to-VMDK content comparison results, VMDK SHA-256, and `artifact.json` evidence binding. Keep this output as local validation evidence.

### Recorded Azure Linux 4.0 run

On 2026-12-08 JST, the Work executor fetched and independently verified the Microsoft ISO and ran the repository-backed adapter in a QEMU TCG diagnostic. OVMF reached Anaconda, which created the target GPT and EFI and began the ISO package transaction. A bounded 540-second attempt reached 232 of 268 ISO RPM operations before timeout. The official-repository post-install phase, prepared guest boot, and VMDK output remain unverified for that diagnostic.

The offline diagnostic on 2026-12-07 JST used QEMU 10.0.13, machine `q35`, TCG, CPU `max`, and OVMF UEFI. The Live probe used 2 vCPU and 3072 MiB. The install and preparation diagnostic used 4 vCPU and 4096 MiB with guest networking off. The verified original ISO had SHA-256 `0b2f198fe663ed2db07deacc103e70ffb6c90884f38c730346886c07d84d519e`.

| Stage | Recorded evidence |
| --- | --- |
| Live bootstrap | Booted the original ISO's kernel and initrd in UEFI mode. A read-only `ISOAMI_KS` seed reached the Live environment and found Anaconda and the offline repository. The probe issued `ISOAMI_DIRECT_SUCCESS`, powered off, and QEMU exited 0. |
| Kickstart install | Installed 264 offline RPMs onto the disposable `/dev/vda`. The shared launcher captured the matching `ISO_AMI_INSTALL_COMPLETE` record and clean shutdown. |
| Preparation retry | Observed a reboot for SELinux relabel and a serial getty conflict during preparation. A diagnostic ISO refreshed the final preparation script and service on the test disk. The run also installed sudo from the signed original ISO offline repository. The shipped unattended Kickstart adds sudo during installation. The corrected service ran before the serial login unit, verified the signatures of the 213 RPM inputs, completed a DNF transaction processing 135 packages, and emitted the matching `ISO_AMI_PREPARE_COMPLETE` record. |
| Fresh UEFI/NVMe boot | Confirmed EFI fallback, NVMe root, SELinux Enforcing with relabel complete, ENA 2.18.0 with 213 matching kernel symbol CRCs, cloud-init, SSM Agent 3.3.5828.0, and AWS CLI 2.43.3. The source disk's SHA-256 matched before and after the overlay boot. |
| Local disk export | Created a standalone `streamOptimized` VMDK with a 16 GiB virtual size. `qemu-img check` validated its structure and `qemu-img compare` matched its contents against the stopped qcow2. The manifest bound the VMDK and accepted guest evidence hashes. |

The offline result includes a diagnostic refresh between installation and preparation. Account for that refresh when comparing this result with a new uninterrupted build.

### Use the evidence for regression work

Use the strict Bash/Bats suite for CLI, guard, retry, and AWS API contracts. Its QEMU and AWS doubles make negative paths reproducible. Use a real TCG run for installer service ordering, serial markers, actual guest configuration, disk portability and format checks. When adapting another profile, start with the Live or installer probe, add the install and preparation markers, and verify a fresh boot and disk conversion as separate phases. Give each run a new ID and record the exact profile revision, input hashes, diagnostic changes, VM limits, commands, timeouts, exit statuses, serial transcripts, verdicts and output hashes. Real KVM, AWS VM Import/Export, registration, and EC2/Nitro/SSM acceptance require the target environment. Keep a TCG pass scoped to the local stages shown by its evidence.

## Evidence retention

Store source revision, command, start and finish time, versions, fixture lock and relevant artifact hashes, exit status, pass/fail/skip totals, and scope in the external run record. Retain stdout, stderr, and evidence JSON outside the checkout. Use the private per-command stderr file and separate QEMU serial logs in the run directory for diagnosis. Review the files before sharing excerpts. Exclude credentials, signing private keys, and bootstrap private keys from records and distribution. Version-controlled fixture inputs and generated evidence have different retention paths.
