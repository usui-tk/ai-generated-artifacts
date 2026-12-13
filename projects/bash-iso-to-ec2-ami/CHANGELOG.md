---
doc-provenance:
  layer-1-format: 1.0.0
  layer-2-template: 1.3.0
  rendered: 2026-12-08
---
# Changelog

All notable changes to `ISO-to-EC2 AMI Builder` are documented in this file.

The format is based on
[Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/).
Versions use [Semantic Versioning](https://semver.org/), reported by
`build-iso-to-ec2-ami.sh --version`.

This CHANGELOG is **English only** per the repository-wide
[documentation language policy](https://github.com/usui-tk/ai-generated-artifacts/blob/main/README.md).

## [Unreleased]

## [0.18.3] - 2026-12-13

### Fixed

- Recognize a verified `coreutils-single` provider on AL2023. Check the S3 model of the primary CLI during host qualification and identify QEMU builds without PCI NVMe before media acquisition.
- Isolate standalone host checks from inherited firmware paths and repository network settings.
- Bind snapshot and image records before boolean tests to retain ownership, count, tags and privacy checks across jq 1.7 and 1.8.
- Refresh the signed Azure Linux 4 ISO digest and size. Keep the full coreutils and libcurl packages from the installer. Apply all five VM mappings in the OCI test, starting with the release identity.

## [0.18.2] - 2026-12-13

### Fixed

- Read hexadecimal device numbers on Amazon Linux 2023 with GNU stat 8.32. Convert them to decimal for the kernel check to avoid rejecting a valid KVM device during host setup.
- Test the actual metadata reader, conversion and malformed responses. Record package provenance before setup and cloud-init details on the second host.

## [0.18.1] - 2026-12-12

### Fixed

- Default both EC2 presets to SELinux Enforcing. Permit explicit first-host diagnostics in either enabled mode, retain the observed mode, and reject SELinux boot overrides during ordinary host readiness checks.
- Read nested KVM advisory policy from validated host profiles. Use the preset catalog for discovery. Reject trailing newlines in preset, publication, smoke and KVM identifiers.
- Isolate test doubles from installed QEMU and temporary checkout paths. Exercise QMP correlation and shutdown, group identity, configuration integrity, upload verification and retries.

### Added

- Report whether host setup requested an AWS CLI RPM upgrade to obtain nested virtualization support.

## [0.18.0] - 2026-12-12

### Added

- Prepare KVM for a named local build user with `--kvm-user`. Check the module, device access, effective identity and EC2 settings at setup time. Repeat the test from the active session with `host-check --verify-nested-kvm`.
- Add bounded QMP and CLI tests for firmware I/O, disabled acceleration, stale replies, missing permissions, role and host mismatches, post-reboot qualification and cleanup.

### Changed

- Both EC2 build presets repeat the KVM-only UEFI/NVMe execution check before ISO acquisition. Keep the Oracle vendor warning separate from observed technical readiness.

## [0.17.0] - 2026-12-12

This intermediate candidate was first included in the repository with 0.18.0.

### Added

- Add `presets` and `build --preset` for the private AL2023 to Oracle Linux 10.3 to Azure Linux 4.0 chain. Generate a reusable configuration and run the existing verified media, install, export and publication pipeline.
- Bind the second builder to its parent AMI and run ID. Verify actual boot mode, host identity, SELinux, nested KVM and empty AMI launch permissions. Save per-operation results and host evidence.
- Add `--fetch-iso` to configuration-based builds, opt-in `--smoke` with SSM and `--require-nested-cli` and `--verify-default-kernel` for host setup. Add CLI, recovery, host-origin and SSM regression cases.

### Changed

- Check the running guest OS, cloud-init, CLI version and actual EC2 boot mode with the V2 probe. Existing V1 state remains readable and requires a new run for V2 qualification.
- Include the required SSM profile in the smoke example and provision passt with SELinux policy for Oracle builders. Report publication and smoke results as JSON.

### Fixed

- Use raw device numbers for NVMe root checks in guest evidence, host validation and the SSM probe. Reject reuse of the parent snapshot or AMI in a child build.

## [0.16.0] - 2026-12-12

### Added

- Allow host setup to provision packages on an active SELinux Permissive
  host for diagnostics with `--allow-selinux-permissive`. Setup preserves
  the SELinux configuration in this case and records a warning.
- Add the English [release review checklist](review-checklist.md) and
  result template to the project documentation.

### Changed

- Document separate setup and readiness procedures for Amazon Linux 2023
  and the RHEL 10 family. Clarify where to check the current SELinux mode
  and where to check a run's cumulative Permissive history.
- Extend regression coverage for trailing newlines in host profile fields.
  `host-plan` and `host-check` already used strict profile validation.

## [0.15.2] - 2026-12-09

### Fixed

- Validate the setup profile before RPM installation whether setup starts with
  `jq` or the distribution Python. A Bats case compares both paths for the
  shipped profiles and malformed manifests.
- Link the AL2023 default SELinux mode and the Enforcing procedure separately
  in both READMEs.

## [0.15.1] - 2026-12-08

### Fixed

- A run keeps the build-host SELinux Permissive exception on record. In
  0.15.0 each configured operation replaced `host-evidence.json`, so a later
  operation on an Enforcing host removed the only record of the exception, and
  the stderr warning never reached the run's diagnostic log. Operations now
  write `selinux.permissive_used_in_run`, add
  `selinux-permissive-used-earlier-in-run` to `warnings` when an earlier
  operation used the exception, and repeat the notice as a `[WARN]` line in
  the diagnostic log. An unreadable `host-evidence.json` stops the operation.

## [0.15.0] - 2026-12-08

### Added

- Profile-driven build-host setup with a read-only plan, explicit package and
  SELinux configuration changes, and JSON reporting for reboot and verification.
- Explicit build-host SELinux Permissive opt-in with stderr warnings and
  machine-readable evidence. Enforcing remains the default requirement.
- Bats coverage for host provisioning, applied settings, and SELinux exceptions.

### Changed

- Amazon Linux build-host profiles include a signed AWS CLI ZIP fallback.
  Complete existing runs with the release that opened them, since their input
  fingerprints include the selected host profile.

## [0.14.1] - 2026-12-08

### Changed

- README (English and Japanese) and SPEC describe the sandbox stage and the
  pending live acceptance without referring to the intake commit itself.
- SPEC records the expiry dates of the pinned AWS CLI and SSM Agent signing
  keys.
- `.gitattributes` pins LF line endings for the repository definitions, the
  Photon vendor key, and the tool dotfiles.
- Two release publication cases now verify that a journal whose object key,
  AMI name, or image tags belong to another run stops before any AWS call.

### Removed

- Handling for the unreleased `iso-to-ami` S3 key prefix and AMI name. The
  default prefix is `iso-to-ec2-ami`, the AMI name always carries the guest
  profile and version, and the imported snapshot is always tagged. A run
  journal without `image_tags` no longer matches.

## [0.14.0] - 2026-12-08

### Added

- Shared x86_64 Linux ISO-to-EC2 AMI build and publication with separate
  local-only VMDK builds, verified guest boot evidence, private image
  registration, and optional EC2 smoke validation. The run records private
  diagnostic logs and identifies AWS resources for teardown.
- Unattended Azure Linux 4.0, Oracle Linux 10, and Photon OS 5.0 profiles,
  plus the generic interactive ISO path and configurable build-host profiles.
- Verified installation media acquisition with an approved Metalink where
  available, and a Photon vendor RAW archive intake for local disk diagnostics.
- Guest preparation from official repositories using digest-locked OCI
  inventories, source-built ENA, SSM Agent, and repository-first AWS CLI v2.
- First-boot root volume growth for the unattended guest profiles.
- Locked Bats tests and official guest container qualification procedures.
