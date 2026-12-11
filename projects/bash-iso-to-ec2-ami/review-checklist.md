# ISO-to-EC2 AMI Builder release review checklist

Use the checklist from the candidate under review. [TESTING.md](TESTING.md) defines the local gates and live acceptance procedures. [SPEC.md](SPEC.md) defines the behavior that those checks verify.

1. Before sending a candidate to Claude, copy the [review record](#review-record-template) to the external evidence directory. Record one result per check ID as **Pass**, **Needs changes**, **Not run**, or **Not applicable**, with evidence or a reason.
2. Match findings to the candidate diff and test evidence. Recheck affected items against the final candidate after a correction. Keep check IDs stable and carry open finding IDs forward with their owners and next steps.
3. Include this checklist with the project files in the candidate ZIP. Keep the completed record and other handoff material under `non-repository/`. Record live acceptance against the exact committed revision after intake.

## 1. Baseline and diff

| ID | Check |
| --- | --- |
| BASE-01 | Record the published base commit SHA, its project tree, and the release version. If the target has moved, inspect intervening changes and record the actual parent. |
| BASE-02 | Apply the patch in a clean review worktree. Compare the changed paths, executable bits, whitespace check, and resulting project tree with the proposed candidate. |
| BASE-03 | Map requirements and audit finding IDs to the affected paths and checks. For each deferred finding, record the remaining work, reason, and owner. |

Run from the repository root in a disposable clean worktree. Set `base` to the expected full commit SHA and `patch_path` to the absolute path of the extracted review patch. Compare the printed base and candidate project trees with the handoff.

```bash
(
  set -euo pipefail
  project=projects/bash-iso-to-ec2-ami
  test -z "$(git status --porcelain)"
  test "$(git rev-parse HEAD)" = "$base"
  git rev-parse "$base:$project"
  git apply --check --index "$patch_path"
  git apply --index "$patch_path"
  git diff --cached --check "$base"
  git diff --cached --name-status "$base"
  git diff --cached --summary "$base"
  candidate_tree=$(git write-tree)
  git rev-parse "$candidate_tree:$project"
)
```

## 2. Host, build, and AWS

| ID | Check |
| --- | --- |
| HOST-01 | Compare each target host's OS ID, version, architecture, package manager, required RPMs, and AWS CLI v2 source with its profile. Verify the read-only `--plan`, `--apply` privilege checks, failure exit status, and effects of reapplying setup. |
| HOST-02 | Use SELinux Enforcing for formal acceptance. For AL2023, check the standard transition from Permissive to Enforcing. For RHEL 10 family hosts, use the profile for the actual distribution. For an authorized Permissive diagnostic, check the explicit opt-in, warning, preserved config and runtime mode, default readiness refusal, and rejection when SELinux is disabled or overridden by boot parameters. |
| HOST-03 | Run `host-check` as the build user and verify usable nested KVM, firmware, the selected network backend, and SELinux. Inspect `selinux.permissive_used` in preflight and the cumulative `selinux.permissive_used_in_run` in each run's `host-evidence.json`. |
| BUILD-01 | Verify vendor media, applicable signatures and digests, the selected profile, and inputs such as Kickstart. Check the UEFI default and document when an explicit BIOS path applies. Exercise `plan` and the profile-driven entry point through the CLI. |
| BUILD-02 | Verify installation, preparation, and a fresh boot with no optical media attached. Match serial evidence to each phase's challenge and verify rejection of failures and missing or duplicate records. Check fresh UEFI variables, NVMe root, and the unchanged base disk hash. |
| BUILD-03 | Verify the matching kernel and development RPMs, source-built ENA, corresponding initramfs, cloud-init, AWS CLI v2, SSM Agent, and applicable guest SELinux and relabeling. Match the Oracle Linux 10.3 Kbuild and Azure Linux 4.0 DKMS results to their running kernels. |
| BUILD-04 | Verify that `--build-only` stops at validated VMDK export and can run without the host AWS CLI, AWS credentials, or publication API calls. Check format and structure, comparison against the source disk, `image.vmdk.sha256`, and `artifact.json`. |
| AWS-01 | For changes to publication or smoke, check the explicit `--apply`, authorized account and Region, verified artifact, private AMI, VM Import state transitions, and error handling. Verify that timeouts and retries avoid duplicate uploads or registrations. |
| AWS-02 | Run live publication and smoke only within the authorized AWS scope. Record AMI ID and visibility, EC2 status, Nitro NVMe and ENA, applicable SSM managed-node and Run Command evidence, and resource teardown. |
| VM-01 | Identify whether each check used command doubles, actual QEMU/TCG, nested KVM, or live AWS APIs. If ChatGPT Work is used for QEMU, record the executable and version, accelerator, input digests, completed phase, and exit status. |

### Post-commit live acceptance

Record the exact commit SHA and project tree. For AL2023, also record the build-host AMI ID and name, initial SELinux mode, jq and Python versions, and the separate results of `rpm -q coreutils` and `rpm -q coreutils-single`. Plan and apply the standard setup, reboot when requested, confirm Enforcing, and reapply to verify idempotence. When qualifying a RHEL 10 family host, use its actual profile ID and retain equivalent evidence. [Host setup procedure](TESTING.md#build-host-setup-and-selinux-policy)

Run the examples from the project directory as the build user. Set `host_profile` to the correct host profile ID and `evidence` to an existing writable directory outside the checkout. Retain the exit status, stdout, and stderr for each operation.

```bash
(
  set -euo pipefail
  ./build-iso-to-ec2-ami.sh host-check --host-profile "$host_profile" \
    > "$evidence/host-check.json" 2> "$evidence/host-check.stderr.log"
  jq -e '
    .ready == true and .warnings == [] and
    .selinux.mode == "Enforcing" and .selinux.permissive_used == false
  ' "$evidence/host-check.json"
)
```

For the initial VMDK acceptance sequence, run Oracle Linux 10.3 first and Azure Linux 4.0 after Oracle exports successfully. Use verified vendor ISOs and a new run ID, configuration file, and evidence directory per guest. Set the host profile in the configuration and omit `allow_selinux_permissive` or set it to `false`. Set `config_path` to the absolute path of the guest configuration.

```bash
(
  set -euo pipefail
  ./build-iso-to-ec2-ami.sh build --config "$config_path" --apply --build-only \
    > "$evidence/build.stdout.json" 2> "$evidence/build.stderr.log"
  run_dir=$(jq -er '.run_dir | select(type == "string" and length > 0)' \
    "$evidence/build.stdout.json")
  jq -e '.selinux.permissive_used_in_run == false' "$run_dir/host-evidence.json"
  cd "$run_dir"
  sha256sum --check --strict image.vmdk.sha256
)
```

Record VMDK acceptance and the separately authorized AWS publication and smoke in their respective stages. Link the evidence for each stage to the tested commit. [EC2 acceptance procedure](TESTING.md#ec2-acceptance)

## 3. Tests, dependencies, and documentation

| ID | Check |
| --- | --- |
| TEST-01 | Exercise the shipped entry point. Map success, failure, and external side effects to checks. Verify that invalid inputs or insufficient evidence halt the action, and check intermediate and resumed state for changes affecting interrupted or retried runs. |
| TEST-02 | Run `tests/run-all.sh --require-no-skips` with the pinned Bats-core and documented prerequisites. Record exit status, pass/fail/skip totals by tier, and matching TAP/JUnit cases and verdicts. Check suite-name scope prefixes, catalog entries, and the stability of existing IDs and filter tags. |
| TEST-03 | Confirm that relevant tests detect the failure they cover. Distinguish command-double results, real vendor signature verification, and runtime observations in the record. For OCI contract changes, verify the pinned image, relevant guest profile, and native package lookup independently. |
| DEP-01 | Match the AWS CLI ZIP and detached signature to their lock. Prepare the expected SSM RPM, detached signature, and AWS public key. Retain hash and signature evidence from the strict suite. |
| DEP-02 | Review provenance, versions or digests, signer identity, and hashes for the ISO, ENA source, and applicable OCI images and RPM inventories against their locks. Document the reason and evidence for any pin change. |
| DOC-01 | Reconcile the README pair, SPEC, TESTING, and CHANGELOG with the implementation and evidence. Check the quick start, host and guest configuration, CLI arguments, release version, test totals, and scope of publication and live acceptance. |
| DOC-02 | Run the applicable document checks and verify local paths, links, JSON fields, profile IDs, and shell examples. Scope any ChatGPT Work and QEMU claims to the environment and phase actually observed. |

Prepare the tools and signed inputs described in [TESTING.md](TESTING.md#local-execution-and-diagnostics). From the project root, set `tool_cache`, `awscli_fixtures`, `ssm_fixtures`, and `report_dir` to absolute paths outside the checkout. Record skipped checks as coverage gaps. The strict gate requires zero failures and zero skips.

```bash
(
  set -euo pipefail
  bats_bin=$(python3 tests/harness_setup_bats.py --out "$tool_cache")
  mkdir -p -- "$report_dir"
  export PATH="$bats_bin:$PATH"
  export ISO_AMI_AWSCLI_ZIP_FIXTURES="$awscli_fixtures"
  export ISO_AMI_SSM_TEST_FIXTURE="$ssm_fixtures"
  export ISO_AMI_TEST_REPORT_DIR="$report_dir"
  bash --version
  bats --version
  shellcheck --version
  python3 --version
  bash tests/run-all.sh --list
  bash tests/run-all.sh --require-no-skips
)
```

Run the document checks from the full repository root. The reconstructed doc-set check covers the five templated project documents. Include this supplemental checklist in the explicit path check.

```bash
(
  set -euo pipefail
  project=projects/bash-iso-to-ec2-ami
  docs=("$project"/{README.md,README.ja.md,SPEC.md,TESTING.md,CHANGELOG.md})
  gate=quality-tools/document-conformance-gate/doc_gate.py
  python3 "$gate" --path "${docs[@]}" "$project/review-checklist.md"
  python3 "$gate" --reconstructed "${docs[@]}"
)
```

## 4. Packaging and handoff

| ID | Check |
| --- | --- |
| PACK-01 | Compare the files, bytes, and executable bits under `repository/projects/bash-iso-to-ec2-ami/` with the candidate project tree, including this checklist. Store review records, logs, patches, and handoff messages under `non-repository/`. Exclude credentials and private keys from shared material. |
| PACK-02 | Check ZIP extraction and CRC. Verify that the internal manifest covers every regular file except itself and that each SHA-256 matches. Record the ZIP name, size, and SHA-256 in the separate handoff. |
| HAND-01 | Give the maintainer the request ID, base commit, base and candidate project trees, changed paths, review patch, test results, and open items. Confirm that the standalone and packaged requests identify the same candidate. |
| HAND-02 | The maintainer sends the request and ZIP to Claude. Match the returned request ID and candidate identifiers. Require a disposition for each finding and actual rerun results. For any follow-up patch, record its base and expected resulting tree. |
| HAND-03 | Use `git apply` for a raw review diff. Obtain an email-format patch for `git am` intake and record the resulting commit SHA after the maintainer applies and pushes it. For work jointly developed by the maintainer and Codex, verify that the maintainer is the author and that the commit contains `Co-authored-by: Codex <codex@openai.com>`. Track additional Claude-authored changes as separate commits. |
| HAND-04 | After intake, reconcile the shared commit, resulting project tree, and live evidence. Record which stages passed and which are pending. Carry open findings into the next review under the same IDs. |

Set `zip_path` to the absolute path of the archive and `review_extract` to a new empty directory. Compare the printed digest with the handoff. Inspect the entry names for duplicates and confirm that they stay within `repository/` and `non-repository/` before extracting.

```bash
(
  set -euo pipefail
  sha256sum "$zip_path"
  unzip -t "$zip_path"
  unzip -Z1 "$zip_path"
)
```

```bash
(
  set -euo pipefail
  unzip -q "$zip_path" -d "$review_extract"
  cd "$review_extract"
  sha256sum --check --strict non-repository/MANIFEST.sha256
)
```

## Review record template

```markdown
# Release review record

- Request ID, release version, and review date with time zone
- Published base commit and actual parent commit
- Base and candidate project trees, and intake commit SHA when available
- Changed paths, scope, and previous finding IDs
- ZIP name, size, SHA-256, and number of matching manifest entries
- Gate environment, tool versions, exact command, exit status, per-tier totals, and TAP/JUnit location
- Document check commands and results
- Post-commit host identity and tested SHA, guest run IDs, VMDK hashes, and evidence paths when available
- AWS publication and smoke scope, disposition, and evidence paths when authorized and executed

| Check ID | Result | Evidence or reproduction steps | Open item and owner |
| --- | --- | --- | --- |
| BASE-01 | | | |
| BASE-02 | | | |
| BASE-03 | | | |
| HOST-01 | | | |
| HOST-02 | | | |
| HOST-03 | | | |
| BUILD-01 | | | |
| BUILD-02 | | | |
| BUILD-03 | | | |
| BUILD-04 | | | |
| AWS-01 | | | |
| AWS-02 | | | |
| VM-01 | | | |
| TEST-01 | | | |
| TEST-02 | | | |
| TEST-03 | | | |
| DEP-01 | | | |
| DEP-02 | | | |
| DOC-01 | | | |
| DOC-02 | | | |
| PACK-01 | | | |
| PACK-02 | | | |
| HAND-01 | | | |
| HAND-02 | | | |
| HAND-03 | | | |
| HAND-04 | | | |
```

See [evidence retention](TESTING.md#evidence-retention) for what to store outside the checkout. [Repository agent guide](https://github.com/usui-tk/ai-generated-artifacts/blob/main/AGENTS.md)
