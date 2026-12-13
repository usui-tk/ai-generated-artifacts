#!/usr/bin/env bash

# Purpose: Build, verify, and publish x86_64 Linux disk images as private EC2 AMIs.
# Prerequisites: Bash, jq, GNU coreutils, and the toolchain in a supported host profile.
# Usage examples: ./build-iso-to-ec2-ami.sh build --config build.json --apply
# Known limitations: Unattended installation requires a profile with a supported automation adapter.
# AI generation info: OpenAI Codex, 2026-12-07.

set -Eeuo pipefail
umask 077
export LC_ALL=C

TOOL_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly TOOL_ROOT
readonly TOOL_VERSION=0.18.3

usage() {
    cat <<'USAGE'
Usage: ./build-iso-to-ec2-ami.sh COMMAND --config FILE [OPTIONS]
       ./build-iso-to-ec2-ami.sh build --preset NAME --apply --work-root DIR --run-id ID
         --account-id ACCOUNT --region REGION --bucket BUCKET [PRESET OPTIONS]

  presets                      List EC2 host-to-guest presets and their requirements
  Use --allow-selinux-permissive only where the selected preset permits it.
  A parent-bound preset requires --parent-ami-id ID --parent-run-id ID.
  Presets fetch verified media, check the actual EC2 host, and publish a private AMI.
  Optional: --role-name ROLE --prefix PREFIX --kms-key-id KEY
  Optional --smoke requires --smoke-subnet-id ID --smoke-security-group-id ID
    --smoke-instance-type TYPE --smoke-instance-profile-arn ARN
    [--smoke-key-name KEY] [--smoke-launch-count 1|2] [--smoke-allowed-agent-version VERSION].
  Smoke launches billable instances. No instances are automatically terminated.
  Use status --config DIR/ID.json for the local record. Repeat the same build to retry.

  plan                         Verify inputs and report host capabilities
  build --apply                Install, verify, export and register a private AMI automatically
    --fetch-iso                Acquire or verify the configured official ISO
    --smoke                    Also launch and verify the configured SSM smoke guests
  build --apply --build-only   Install, verify and export a sealed VMDK without publishing AWS resources
  guest-kit                    Build a read-only ISO with guest preparation assets
  install [--resume]           Boot the original installer with a writable target
  boot [--fresh] [--nvme]      Boot the disk; --fresh probes it without installation media
  challenge                   Show the last completed fresh-boot challenge
  accept-guest --evidence FILE Bind the console evidence to the stopped disk
  export                       Produce a verified, stream-optimized VMDK
  publish --apply              Upload and register a private AMI in the profile boot mode
  abort-upload --apply         Abort this run's incomplete S3 multipart upload
  smoke --apply                Request and observe a test EC2 launch
  status                       Read the recorded state
  profiles                     List guest OS profiles
  host-profiles                List build-host profiles
  host-plan --host-profile ID   Report RPMs and AWS CLI v2 installation sources
  host-check --host-profile ID  Check OS, SELinux Enforcing and full prerequisites
    --verify-nested-kvm         As the build user, verify EC2 and run a disposable UEFI/NVMe KVM probe
    --allow-selinux-permissive  Accept enabled Permissive with a warning for host-plan or host-check
  --version                    Show the tool version

Set relative paths in FILE relative to FILE's directory.
Set allow_selinux_permissive to true in FILE to accept enabled Permissive with a warning.
USAGE
}

log() { printf '%(%Y-%m-%d %H:%M:%S)T  [INFO]  %s\n' -1 "$*" >&2; }
warn() { printf '%(%Y-%m-%d %H:%M:%S)T  [WARN]  %s\n' -1 "$*" >&2; }
die() { printf '%(%Y-%m-%d %H:%M:%S)T  [ERROR]  %s\n' -1 "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Required command missing: $1"; }

single_json() {
    jq -se 'length == 1 and (.[0] | type == "object")' "$1" >/dev/null ||
        die "Expected exactly one JSON object: $1"
}

sha256_file() {
    local result
    result=$(sha256sum < "$1") || die "Cannot hash $1"
    printf '%s\n' "${result%% *}"
}

state_write() {
    local target=$1 temporary
    temporary=$(mktemp -- "${target}.tmp.XXXXXXXX")
    if ! cat > "$temporary" || ! jq -se 'length == 1 and (.[0] | type == "object")' "$temporary" >/dev/null; then
        rm -f -- "$temporary"
        die "Cannot write JSON state: $target"
    fi
    mv -fT -- "$temporary" "$target"
}

absolute_path() {
    local path=$1 base=$2
    [[ -n $path && $path != *$'\n'* && $path != *$'\r'* ]] || die "Invalid path"
    if [[ $path == /* ]]; then
        realpath -m -- "$path"
    else
        realpath -m -- "$base/$path"
    fi
}

profile_asset() {
    local value=$1 resolved
    [[ -n $value && $value != /* ]] || die "Profile assets must use relative paths"
    resolved=$(absolute_path "$value" "$PROFILE_DIR")
    [[ $resolved == "$PROFILE_DIR/"* && -f $resolved ]] || die "Invalid profile asset: $value"
    printf '%s\n' "$resolved"
}

nullable_path() {
    local key=$1 raw
    raw=$(jq -r "$key // empty" "$CONFIG")
    if [[ -n $raw ]]; then absolute_path "$raw" "$CONFIG_DIR"; fi
}

verify_file_hash() {
    local path=$1 expected=$2 actual
    [[ -f $path && -r $path ]] || die "Cannot read input: $path"
    actual=$(sha256_file "$path")
    [[ $actual == "$expected" ]] || die "SHA-256 mismatch: $path (expected $expected, got $actual)"
}

load_profile() {
    PROFILE_ID=$(jq -r '.profile' "$CONFIG")
    [[ $PROFILE_ID =~ ^[a-z0-9][a-z0-9-]*/[0-9][a-z0-9.-]*$ ]] || die "Invalid profile ID"
    local expected_dir="$TOOL_ROOT/profiles/${PROFILE_ID/\//-}"
    PROFILE_DIR=$(realpath -e -- "$expected_dir") || die "Profile unavailable: $PROFILE_ID"
    [[ $PROFILE_DIR == "$expected_dir" ]] || die "Unexpected profile path"
    PROFILE="$PROFILE_DIR/guest.json"
    [[ -f $PROFILE && ! -L $PROFILE ]] || die "Profile JSON unavailable: $PROFILE_ID"
    single_json "$PROFILE"
    jq -e --arg id "$PROFILE_ID" '
        def boot_evidence_required:
            .guest.require_boot_evidence == true or .guest.require_nitro_preflight == true;

        type == "object" and .id == $id
        and (.media | type == "object")
        and (.media.sha256 == null or (.media.sha256 | type == "string" and test("^[0-9a-f]{64}$")))
        and (if .media.verification.format == "publisher-sha512" then
            ([.media] + [(.media.alternates // {})[]]
                | all(.[]; (.sha256 | type == "string" and test("^[0-9a-f]{64}$"))
                     and (.sha512 | type == "string" and test("^[0-9a-f]{128}$"))))
            else .media.alternates == null and .media.sha512 == null end)
        and (
            ((.vm.firmware // "uefi") == "uefi" and (.target.boot_mode // "uefi") == "uefi")
            or (.vm.firmware == "bios" and .target.boot_mode == "legacy-bios"
                and (.target.bios_reason | type == "string" and test("[^[:space:]]")))
        )
        and .vm.accelerator == "kvm"
        and (.vm.machine | type == "string" and test("^[A-Za-z0-9._-]+$"))
        and (.vm.cpu | type == "string" and test("^[A-Za-z0-9._-]+$"))
        and (.vm.vcpus | type == "number" and floor == . and . >= 1 and . <= 128)
        and (.vm.memory_mib | type == "number" and floor == . and . >= 1024 and . <= 262144)
        and (.vm.disk_gib | type == "number" and floor == . and . >= 1 and . <= 2048)
        and (.vm.disk_bus | IN("virtio","nvme","sata"))
        and (.vm.console | IN("serial","vga","vnc"))
        and (.vm.network | IN("none","user-restricted"))
        and (.installer.mode | IN(null,"interactive"))
        and (.installer.offline | IN(null,true,false))
        and (.installer.automation | IN(null, "automation.sh"))
        and .target.architecture == "x86_64"
        and (.target.ena_required | type == "boolean")
        and (.guest.require_cloud_init | type == "boolean")
        and (.guest.require_nitro_preflight | IN(null,true,false))
        and (.guest.require_boot_evidence | IN(null,true,false))
        and (.guest.require_selinux_enforcing | IN(null,true,false))
        and (.guest.require_nitro_preflight != true or .guest.prepare_script != null)
        and (.guest.kernel_transition_script == null or
            (.guest.require_nitro_preflight == true and .guest.ena_script != null
             and (.guest.kernel_transition_script
                  | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]*[.]py$"))))
        and (.guest.ena_provider | IN(null,"kernel","dkms","kbuild"))
        and (.guest.repository_updates | IN(null,true,false))
        and (.guest.require_ena_load | IN(null,true,false))
        and (.guest.require_ena_load != true or (.guest.ena_provider == "kbuild"
            and boot_evidence_required))
        and (.guest.preparation_assets == null or (.guest.preparation_assets
            | type == "array" and length == (unique | length)
              and all(.[]; type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]*$"))))
        and ((.guest.preparation_assets // [] | length) == 0 or .guest.prepare_script != null)
        and (if .guest.repository_updates == true then
            .installer.automation != null and boot_evidence_required
            and .guest.ena_script == "ena.sh" and .target.ena_required == true
            and (.guest.ena_provider | IN("dkms","kbuild"))
            and .guest.ssm_agent != null
            and (.guest.repository_package_manager | IN("dnf","dnf5","tdnf"))
            and (.guest.oci_inventory_stage | IN("installer","prepare"))
            and (.guest.kernel_release_pattern as $pattern
                | $pattern == null or ($pattern | type == "string" and length <= 256
                    and startswith("^") and endswith("$")
                    and (try ("" | test($pattern) | true) catch false)))
            and (.guest.kernel_update_package == null or (.guest.kernel_update_package
                | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.+-]*$")))
            and .guest.aws_cli_zip == true
            and (.guest.repository_ids | type == "array" and length > 0 and length == (unique | length)
                 and all(.[]; type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]*$")))
            else .guest.repository_ids == null and .guest.repository_package_manager == null
                 and .guest.oci_inventory_stage == null and .guest.kernel_release_pattern == null
                 and .guest.kernel_update_package == null end)
        and (if .guest.ena_provider == "kernel" then
            .guest.ena_script == null and .target.ena_required == true
            and boot_evidence_required
            and (.guest.ena_kernel_packages | type == "array" and length > 0 and length == (unique | length)
                 and all(.[]; type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.+-]*$")))
            else .guest.ena_kernel_packages == null end)
        and (.guest.source_archive == null or
            ((.guest.source_archive.filename | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._+-]+$"))
             and (.guest.source_archive.sha256 | type == "string" and test("^[0-9a-f]{64}$"))))
        and (.guest.ena_script == null or
            (.guest.ena_script == "ena.sh" and .guest.prepare_script != null
             and (.guest.source_archive.version | type == "string" and test("^[0-9]+(\\.[0-9]+)+$"))))
        and (.guest.ssm_agent == null or
            (.guest.prepare_script != null
             and (.guest.ssm_agent.distribution | type == "string" and test("^[a-z0-9][a-z0-9-]*$"))
             and (.guest.ssm_agent.verification | IN("signed-rpm","oracle-linux10-detached"))
             and (.guest.ssm_agent.verification != "oracle-linux10-detached"
                  or (.guest.identity_id == "ol" and .guest.ssm_agent.distribution == "oracle-linux"))
             and (.guest.repository_updates != true
                  or .guest.ssm_agent.base_url == "https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent")
             and (.guest.ssm_agent.version | type == "string" and test("^[0-9]+(\\.[0-9]+){3}$"))
             and ([.guest.ssm_agent.rpm_sha256,.guest.ssm_agent.signature_sha256]
                  | all(type == "string" and test("^[0-9a-f]{64}$")))))
        and ((.guest.aws_cli_zip // false) | type == "boolean")
        and (.guest.aws_cli_zip != true or .guest.prepare_script != null)
        and ([.installer.kickstart_file,.guest.packages_file,.guest.prepare_script,.guest.identity_id,.guest.identity_version]
            | all(. == null or (type == "string" and length > 0)))
    ' "$PROFILE" >/dev/null ||
        die "Invalid profile. Use x86_64/KVM; legacy BIOS requires matching modes and target.bios_reason."
    VM_FIRMWARE=$(jq -r '.vm.firmware // "uefi"' "$PROFILE")
    BOOT_MODE=$(jq -r '.target.boot_mode // "uefi"' "$PROFILE")
    BIOS_REASON=$(jq -r '.target.bios_reason // empty' "$PROFILE")
    BOOT_EVIDENCE_REQUIRED=$(jq -r '.guest.require_boot_evidence == true or .guest.require_nitro_preflight == true' "$PROFILE")
    GUEST_SELINUX_REQUIRED=$(jq -r '.guest.require_selinux_enforcing // false' "$PROFILE")
    GUEST_ENA_PROVIDER=$(jq -r '.guest.ena_provider // empty' "$PROFILE")
    REPOSITORY_UPDATES=$(jq -r '.guest.repository_updates // false' "$PROFILE")
    local asset
    mapfile -t GUEST_PREPARATION_ASSETS < <(jq -r '.guest.preparation_assets // [] | .[]' "$PROFILE")
    for asset in "${GUEST_PREPARATION_ASSETS[@]}"; do
        [[ -f $PROFILE_DIR/$asset && ! -L $PROFILE_DIR/$asset ]] ||
            die "Missing regular guest preparation asset: $asset"
    done
    OCI_INVENTORY_STAGE=$(jq -r '.guest.oci_inventory_stage // empty' "$PROFILE")
    PACKAGES_FILE=
    KICKSTART_FILE=
    PREPARE_SCRIPT=
    ENA_SCRIPT=
    SSM_SCRIPT=
    NITRO_SCRIPT=
    KERNEL_SCRIPT=
    AWSCLI_ZIP_SCRIPT=
    AWSCLI_ZIP_LOCK=
    AWSCLI_ZIP_KEY=
    AUTOMATION_SCRIPT=
    asset=$(jq -r '.guest.packages_file // empty' "$PROFILE")
    if [[ -n $asset ]]; then PACKAGES_FILE=$(profile_asset "$asset"); fi
    asset=$(jq -r '.installer.kickstart_file // empty' "$PROFILE")
    if [[ -n $asset ]]; then KICKSTART_FILE=$(profile_asset "$asset"); fi
    asset=$(jq -r '.installer.automation // empty' "$PROFILE")
    if [[ -n $asset ]]; then
        [[ ! -L $PROFILE_DIR/$asset ]] || die "Automation adapter must not be a symlink."
        AUTOMATION_SCRIPT=$(profile_asset "$asset")
    fi
    asset=$(jq -r '.guest.prepare_script // empty' "$PROFILE")
    if [[ -n $asset ]]; then PREPARE_SCRIPT=$(profile_asset "$asset"); fi
    if jq -e '.guest.ena_script != null' "$PROFILE" >/dev/null; then
        ENA_SCRIPT="$TOOL_ROOT/guest/ena.sh"
        [[ -f $ENA_SCRIPT ]] || die "Missing shared ENA installer"
    fi
    if jq -e '.guest.require_nitro_preflight == true' "$PROFILE" >/dev/null; then
        NITRO_SCRIPT="$TOOL_ROOT/guest/nitro_preflight.py"
        [[ -f $NITRO_SCRIPT ]] || die "Missing Nitro preflight helper"
    fi
    asset=$(jq -r '.guest.kernel_transition_script // empty' "$PROFILE")
    if [[ -n $asset ]]; then
        [[ ! -L $PROFILE_DIR/$asset ]] || die "Kernel transition helper must not be a symlink."
        KERNEL_SCRIPT=$(profile_asset "$asset")
    fi
    if jq -e '.guest.ssm_agent != null' "$PROFILE" >/dev/null; then
        SSM_SCRIPT="$TOOL_ROOT/guest/install-ssm-agent.sh"
        [[ -f $SSM_SCRIPT && ! -L $SSM_SCRIPT ]] || die "Missing shared SSM installer"
    fi
    if jq -e '.guest.aws_cli_zip == true' "$PROFILE" >/dev/null; then
        AWSCLI_ZIP_SCRIPT="$TOOL_ROOT/tools/install-awscli-zip.sh"
        AWSCLI_ZIP_LOCK="$TOOL_ROOT/config/aws-cli-zip.lock.json"
        AWSCLI_ZIP_KEY="$TOOL_ROOT/config/aws-cli-signing-key.asc"
        [[ -f $AWSCLI_ZIP_SCRIPT && -f $AWSCLI_ZIP_KEY ]] || die "Missing signed AWS CLI ZIP installer or key"
        single_json "$AWSCLI_ZIP_LOCK"
    fi
}

load_host_profile() {
    HOST_PROFILE_ID=$1
    HOST_PROFILE=$(host_profile_path "$HOST_PROFILE_ID")
    host_validate_profile
    [[ $(jq -r '.id' "$HOST_PROFILE") == "$HOST_PROFILE_ID" ]] ||
        die "Build-host profile ID does not match its directory"
}

load_config() {
    [[ -n $CONFIG_ARG && -f $CONFIG_ARG ]] || die "--config must identify a readable JSON file"
    CONFIG=$(realpath -e -- "$CONFIG_ARG")
    CONFIG_PATH=$CONFIG
    CONFIG_DIR=$(dirname -- "$CONFIG")
    if [[ $COMMAND == build ]]; then
        # The VM and AWS phases must read the same configuration bytes.
        BUILD_CONFIG_TMP=$(mktemp -d -- /tmp/iso-ami-build-config.XXXXXXXX)
        cp -- "$CONFIG" "$BUILD_CONFIG_TMP/build.json"
        CONFIG="$BUILD_CONFIG_TMP/build.json"
    elif [[ $COMMAND == publish || $COMMAND == smoke ]]; then
        CONFIG_DIGEST=$(sha256_file "$CONFIG")
    fi
    single_json "$CONFIG"
    jq -e '
        type == "object" and (.schema // 1) == 1
        and (.profile | type == "string")
        and (.host_profile == null or (.host_profile | type == "string" and length > 0))
        and (if has("allow_selinux_permissive") then (.allow_selinux_permissive | type == "boolean") else true end)
        and (.run_id | type == "string")
        and (.work_root | type == "string" and length > 0)
        and (.iso.path | type == "string" and length > 0)
        and (.iso.sha256 == null or (.iso.sha256 | type == "string" and test("^[0-9A-Fa-f]{64}$")))
        and (.qemu | type == "object")
        and (.qemu.bootstrap_ssh_port == null or
            (.qemu.bootstrap_ssh_port | type == "number" and floor == . and . >= 1024 and . <= 65535))
        and ([.qemu.ovmf_code,.qemu.ovmf_vars,.qemu.bios_rom,.qemu.seed_iso,.qemu.seed_sha256,
              .guest.rpm_dir,.guest.source_archive,.guest.ena_source_archive,.guest.ssm_agent_dir,.guest.aws_cli_dir]
             | all(. == null or (type == "string" and length > 0)))
        and ((.qemu.seed_iso == null) == (.qemu.seed_sha256 == null))
        and (.qemu.seed_sha256 == null or (.qemu.seed_sha256 | test("^[a-fA-F0-9]{64}$")))
        and (.aws == null or (.aws | type == "object"))
        and (.automation == null or (.automation | type == "object"
            and (keys - ["install_timeout_seconds","prepare_timeout_seconds","verify_timeout_seconds"] | length == 0)
            and (to_entries | all(.value | type == "number" and floor == . and . >= 1 and . <= 14400))))
        and (.qemu.firmware == null or (.qemu.firmware | IN("uefi","bios")))
    ' "$CONFIG" >/dev/null || die "Invalid configuration"
    ALLOW_SELINUX_PERMISSIVE=$(jq -r '.allow_selinux_permissive // false' "$CONFIG")
    EC2_PRESET=false
    if jq -e 'has("ec2_host")' "$CONFIG" >/dev/null; then
        validate_ec2_config
        EC2_PRESET=true
    fi
    RUN_ID=$(jq -r '.run_id' "$CONFIG")
    [[ $RUN_ID =~ ^[A-Za-z0-9][A-Za-z0-9_-]{2,62}$ ]] || die "Invalid run_id"
    WORK_ROOT=$(absolute_path "$(jq -r '.work_root' "$CONFIG")" "$CONFIG_DIR")
    [[ $WORK_ROOT != / ]] || die "work_root cannot be the filesystem root"
    RUN_DIR="$WORK_ROOT/$RUN_ID"
    [[ ! -L $RUN_DIR ]] || die "Run directory must not be a symlink"
    ISO=$(absolute_path "$(jq -r '.iso.path' "$CONFIG")" "$CONFIG_DIR")
    load_profile
    local selected_host
    selected_host=$(jq -r '.host_profile // empty' "$CONFIG")
    if [[ -n $selected_host ]]; then load_host_profile "$selected_host"; fi
    local requested_firmware
    requested_firmware=$(jq -r '.qemu.firmware // empty' "$CONFIG")
    [[ -z $requested_firmware || $requested_firmware == "$VM_FIRMWARE" ]] ||
        die "qemu.firmware conflicts with this profile"
    local from_config from_profile media_pin
    from_config=$(jq -r '.iso.sha256 // empty | ascii_downcase' "$CONFIG")
    from_profile=$(jq -r '.media.sha256 // empty' "$PROFILE")
    ISO_SHA512=
    if [[ $(jq -r '.media.verification.format // empty' "$PROFILE") == publisher-sha512 ]]; then
        media_pin=$(jq -er --arg sha "${from_config:-$from_profile}" '
            [.media] + [(.media.alternates // {})[]]
            | map(select(.sha256 == $sha))
            | select(length == 1) | .[0].sha512
        ' "$PROFILE") || die "ISO hash in configuration conflicts with the pinned profile"
        ISO_SHA512=$media_pin
    else
        [[ -z $from_config || -z $from_profile || $from_config == "$from_profile" ]] ||
            die "ISO hash in configuration conflicts with the pinned profile"
    fi
    ISO_SHA=${from_config:-$from_profile}
    [[ -n $ISO_SHA ]] || die "The generic profile requires .iso.sha256"
    OVMF_CODE=$(nullable_path '.qemu.ovmf_code')
    OVMF_VARS=$(nullable_path '.qemu.ovmf_vars')
    if [[ $VM_FIRMWARE == uefi ]]; then
        [[ ( -z $OVMF_CODE && -z $OVMF_VARS ) || ( -n $OVMF_CODE && -n $OVMF_VARS ) ]] ||
            die "Configure qemu.ovmf_code and qemu.ovmf_vars together"
        if [[ -z $OVMF_CODE && -n $HOST_PROFILE ]]; then
            OVMF_CODE=$(host_ovmf_file ovmf_code) || OVMF_CODE=
            OVMF_VARS=$(host_ovmf_file ovmf_vars) || OVMF_VARS=
        fi
    fi
    BIOS_ROM=$(nullable_path '.qemu.bios_rom')
    SEED_ISO=$(nullable_path '.qemu.seed_iso')
    SEED_SHA=$(jq -r '.qemu.seed_sha256 // empty | ascii_downcase' "$CONFIG")
    BOOTSTRAP_SSH_PORT=$(jq -r '.qemu.bootstrap_ssh_port // empty' "$CONFIG")
    RPM_DIR=$(nullable_path '.guest.rpm_dir')
    GUEST_SOURCE=$(nullable_path '(.guest.source_archive // .guest.ena_source_archive)')
    GUEST_SSM_DIR=$(nullable_path '.guest.ssm_agent_dir')
    [[ -z $GUEST_SSM_DIR || -n $SSM_SCRIPT ]] || die "This profile has no SSM Agent installer"
    GUEST_AWSCLI_DIR=$(nullable_path '.guest.aws_cli_dir')
    [[ -z $GUEST_AWSCLI_DIR || -n $AWSCLI_ZIP_SCRIPT ]] || die "This profile has no guest AWS CLI ZIP installer"
    GUEST_AWSCLI_VERSION=
    if [[ -n $GUEST_AWSCLI_DIR ]]; then
        GUEST_AWSCLI_VERSION=$(jq -er '.version | select(type == "string" and test("^2\\.[0-9]+\\.[0-9]+$"))' "$AWSCLI_ZIP_LOCK")
    fi
    MANIFEST="$RUN_DIR/artifact.json"
    AWS_STATE="$RUN_DIR/aws-state.json"
    GUEST_EVIDENCE="$RUN_DIR/guest-evidence.json"
    FRESH_STATE="$RUN_DIR/fresh-boot.json"
    HOST_EVIDENCE="$RUN_DIR/host-evidence.json"
    export ISO_SHA OVMF_CODE OVMF_VARS BIOS_ROM SEED_ISO SEED_SHA
}

input_fingerprint() {
    local asset path_hash
    local -a helpers=()
    [[ -z $ENA_SCRIPT ]] || helpers+=("$ENA_SCRIPT")
    if [[ -n $AUTOMATION_SCRIPT ]]; then
        for asset in "$PROFILE_DIR"/*; do
            if [[ -f $asset && ! -L $asset ]]; then helpers+=("$asset"); fi
        done
    fi
    if [[ -z $AUTOMATION_SCRIPT ]]; then
        for asset in "${GUEST_PREPARATION_ASSETS[@]}"; do helpers+=("$PROFILE_DIR/$asset"); done
    fi
    [[ -z $SSM_SCRIPT ]] || helpers+=("$SSM_SCRIPT")
    [[ -z $NITRO_SCRIPT ]] || helpers+=("$NITRO_SCRIPT")
    if [[ $REPOSITORY_UPDATES == true ]]; then
        helpers+=("$TOOL_ROOT/config/ena-source.lock.json"
                  "$TOOL_ROOT/config/aws-ssm-agent-signing-key.asc"
                  "$TOOL_ROOT/guest/install-aws-tools.sh" "$TOOL_ROOT/guest/aws-cli-proof.sh"
                  "$TOOL_ROOT/guest/oci-rpm-install.sh" "$TOOL_ROOT/guest/oci-rpm-policy.sh"
                  "$TOOL_ROOT/lib/aws-cli.sh" "$AWSCLI_ZIP_SCRIPT" "$AWSCLI_ZIP_LOCK" "$AWSCLI_ZIP_KEY")
    fi
    if [[ $BOOT_EVIDENCE_REQUIRED == true ]]; then
        helpers+=("$TOOL_ROOT/guest/console-evidence.sh" "$TOOL_ROOT/guest/iso-ami-console-evidence.service"
                  "$TOOL_ROOT/guest/collect-evidence.sh")
    fi
    [[ -z $KERNEL_SCRIPT ]] || helpers+=("$KERNEL_SCRIPT")
    if [[ -n $GUEST_SSM_DIR ]]; then
        helpers+=("$GUEST_SSM_DIR/amazon-ssm-agent.rpm" "$GUEST_SSM_DIR/amazon-ssm-agent.rpm.sig" "$GUEST_SSM_DIR/amazon-ssm-agent.asc")
    fi
    if [[ -n $GUEST_AWSCLI_DIR ]]; then
        local cli_name="awscli-exe-linux-x86_64-$GUEST_AWSCLI_VERSION.zip"
        helpers+=("$AWSCLI_ZIP_SCRIPT" "$AWSCLI_ZIP_LOCK" "$AWSCLI_ZIP_KEY" "$GUEST_AWSCLI_DIR/$cli_name"
                  "$GUEST_AWSCLI_DIR/$cli_name.sig" "$GUEST_AWSCLI_DIR/aws-cli-signing-key.asc")
    fi
    if [[ -n $RPM_DIR ]]; then
        for asset in "$RPM_DIR"/*.rpm; do
            if [[ -f $asset && ! -L $asset ]]; then helpers+=("$asset"); fi
        done
    fi
    {
        if [[ $EC2_PRESET == true ]]; then
            # Retain the old fingerprint for ordinary v0.16 configuration files.
            jq -cS '{ec2_host,allow_selinux_permissive,aws}' "$CONFIG"
        fi
        printf '%s\n' "$PROFILE_ID" "$HOST_PROFILE_ID" "$ISO" "$ISO_SHA" "$OVMF_CODE" "$OVMF_VARS" "$BIOS_ROM" "$SEED_ISO" "$SEED_SHA" "$RPM_DIR" "$GUEST_SOURCE"
        if [[ -n $BOOTSTRAP_SSH_PORT ]]; then printf 'bootstrap_ssh_port=%s\n' "$BOOTSTRAP_SSH_PORT"; fi
        for asset in "$PROFILE" "$HOST_PROFILE" "$PACKAGES_FILE" "$KICKSTART_FILE" "$PREPARE_SCRIPT" \
                     "$OVMF_CODE" "$OVMF_VARS" "$BIOS_ROM" "${helpers[@]}"; do
            if [[ -n $asset && -f $asset ]]; then
                path_hash=$(sha256_file "$asset")
                printf '%s %s\n' "$path_hash" "$asset"
            else
                printf 'missing %s\n' "$asset"
            fi
        done
    } | sha256sum | cut -d ' ' -f 1
}

open_run() {
    need flock
    mkdir -p -- "$WORK_ROOT"
    [[ ! -L $RUN_DIR ]] || die "Run directory must not be a symlink"
    mkdir -p -- "$RUN_DIR"
    [[ -d $RUN_DIR && ! -L $RUN_DIR && -O $RUN_DIR ]] || die "Unsafe run directory"
    [[ ! -L $RUN_DIR/lock ]] || die "Run lock must not be a symlink"
    exec {RUN_LOCK}>>"$RUN_DIR/lock"
    flock -n "$RUN_LOCK" || die "Another operation is active in $RUN_DIR"
    local fingerprint
    fingerprint=$(input_fingerprint)
    if [[ -e $RUN_DIR/run.json ]]; then
        [[ $(jq -r '.inputs_sha256' "$RUN_DIR/run.json") == "$fingerprint" ]] ||
            die "Run inputs or profile changed. Restore them or use a new run_id."
    else
        jq -n --arg run_id "$RUN_ID" --arg profile "$PROFILE_ID" --arg host_profile "$HOST_PROFILE_ID" \
            --arg sha "$ISO_SHA" --arg fp "$fingerprint" \
            '{schema:1,run_id:$run_id,profile_id:$profile,host_profile_id:$host_profile,
              iso_sha256:$sha,inputs_sha256:$fp}' |
            state_write "$RUN_DIR/run.json"
    fi
}

record_phase() {
    RESULT_PHASE=$1
}

open_operation() {
    [[ -n $HOST_PROFILE ]] || die "Set .host_profile before running $COMMAND"
    host_check "${1:-$COMMAND}" "$ALLOW_SELINUX_PERMISSIVE"
    open_run
    # A rejected publisher must not need a writable temp directory. Freeze its
    # validated input under the lock before any operation can call AWS.
    if [[ $COMMAND == publish || $COMMAND == smoke ]]; then
        BUILD_CONFIG_TMP=$(mktemp -d -- "$RUN_DIR/.config.XXXXXXXX")
        cp -- "$CONFIG" "$BUILD_CONFIG_TMP/build.json"
        CONFIG="$BUILD_CONFIG_TMP/build.json"
        verify_file_hash "$CONFIG" "$CONFIG_DIGEST"
    fi
    start_run_log
    if [[ $COMMAND == build || $COMMAND == publish || $COMMAND == smoke ]]; then
        record_phase preflight
        RESULT_ACTIVE=true
    fi
    record_host_evidence
    if [[ $COMMAND == build ]]; then
        state_write "$RUN_DIR/build-host.json" < "$HOST_EVIDENCE"
    fi
}

# A run keeps its SELinux Permissive exception on record once any operation used it.
# host_check reports before the run log starts, so the notice is repeated for that log.
record_host_evidence() {
    local earlier=false
    if [[ -e $HOST_EVIDENCE ]]; then
        earlier=$(jq -r '
            if type == "object"
            then (.selinux.permissive_used == true or .selinux.permissive_used_in_run == true)
            else error("unexpected host evidence") end
        ' "$HOST_EVIDENCE" 2>/dev/null) || earlier=invalid
        [[ $earlier == true || $earlier == false ]] ||
            die "Cannot read the recorded host evidence: $HOST_EVIDENCE"
    fi
    if jq -e '.selinux.permissive_used == true' <<< "$HOST_EVIDENCE_JSON" >/dev/null; then
        warn "This operation uses the build-host SELinux Permissive exception. The run evidence records it."
    elif [[ $earlier == true ]]; then
        warn "An earlier operation of this run used the build-host SELinux Permissive exception."
    fi
    jq -c --argjson earlier "$earlier" '
        .selinux.permissive_used_in_run = (.selinux.permissive_used == true or $earlier)
        | if $earlier and .selinux.permissive_used != true
          then .warnings = ((.warnings // []) + ["selinux-permissive-used-earlier-in-run"])
          else . end
    ' <<< "$HOST_EVIDENCE_JSON" | state_write "$HOST_EVIDENCE"
}

start_run_log() {
    local log_path
    need tee
    log_path=$(mktemp -- "$RUN_DIR/$COMMAND.stderr.XXXXXXXX.log") ||
        die "Cannot create a private diagnostic log in $RUN_DIR"
    exec {RUN_LOG_STDERR}>&2
    exec 2> >(tee --output-error=warn-nopipe -- "$log_path" >&"$RUN_LOG_STDERR" {RUN_LOCK}>&-)
    RUN_LOG_PID=$!
    log "Diagnostic log: $log_path"
}

finish_main() {
    local result=$?
    trap - EXIT
    if [[ -n ${RUN_LOG_PID:-} ]]; then
        # Some build phases send stdout to the diagnostic stream. Close it
        # before waiting when a fatal error exits inside such a phase.
        exec 1>&- 2>&"$RUN_LOG_STDERR" {RUN_LOG_STDERR}>&-
        if ! wait "$RUN_LOG_PID"; then
            printf '%s\n' 'Could not write the complete run diagnostic log.' >&2
            if (( result == 0 )); then result=1; fi
        fi
    fi
    if (( result != 0 )) && [[ ${RESULT_ACTIVE:-false} == true ]]; then
        jq -n --arg command "$COMMAND" --arg phase "$RESULT_PHASE" --arg id "$RUN_ID" \
            --argjson code "$result" \
            '{run_id:$id,command:$command,phase:$phase,success:false,exit_code:$code}' |
            state_write "$RUN_DIR/result.json" || printf '%s\n' 'Could not save failure summary.' >&2
    fi
    if [[ -n ${BUILD_CONFIG_TMP:-} ]]; then rm -rf -- "$BUILD_CONFIG_TMP"; fi
    exit "$result"
}

check_build_host() {
    local evidence
    evidence=$(host_report all "$ALLOW_SELINUX_PERMISSIVE")
    if [[ $VERIFY_NESTED_KVM == true ]]; then
        # shellcheck source=lib/aws.sh
        source "$TOOL_ROOT/lib/aws.sh"
        # shellcheck source=lib/ec2-host.sh
        source "$TOOL_ROOT/lib/ec2-host.sh"
        evidence=$(kvm_assess_host "$evidence")
    fi
    printf '%s\n' "$evidence"
    jq -e '.ready == true' <<< "$evidence" >/dev/null
}

verify_iso_input() {
    verify_file_hash "$ISO" "$ISO_SHA"
    if [[ -n $ISO_SHA512 ]]; then
        local digest
        digest=$(sha512sum < "$ISO") || die "Could not hash the original ISO"
        [[ ${digest%% *} == "$ISO_SHA512" ]] || die "ISO publisher SHA-512 does not match the pinned media"
    fi
}

plan() {
    verify_iso_input
    if [[ -n $SEED_ISO ]]; then verify_file_hash "$SEED_ISO" "$SEED_SHA"; fi
    local kvm=false qemu=false qemu_img=false aws_cli=false firmware=false bios_rom_ready=false build_host
    if [[ -n $HOST_PROFILE ]]; then
        build_host=$(host_report all "$ALLOW_SELINUX_PERMISSIVE")
    else
        build_host='{"ready":false,"blockers":["host_profile is not selected"]}'
    fi
    if [[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then kvm=true; fi
    if [[ -n $(jq -r '.qemu_system // empty' <<< "$build_host") ]] ||
        command -v qemu-system-x86_64 >/dev/null; then qemu=true; fi
    if command -v qemu-img >/dev/null; then qemu_img=true; fi
    if command -v aws >/dev/null; then aws_cli=true; fi
    if [[ -n $OVMF_CODE && -n $OVMF_VARS && -r $OVMF_CODE && -r $OVMF_VARS ]]; then firmware=true; fi
    if [[ $VM_FIRMWARE == bios && ( -z $BIOS_ROM || -r $BIOS_ROM ) ]]; then bios_rom_ready=true; fi
    jq -n --arg run "$RUN_DIR" --arg profile "$PROFILE_ID" --arg iso "$ISO" --arg sha "$ISO_SHA" \
        --arg mode "$VM_FIRMWARE" --arg ami_boot "$BOOT_MODE" --arg reason "$BIOS_REASON" \
        --argjson build_host "$build_host" --argjson bios_rom "$bios_rom_ready" --argjson kvm "$kvm" --argjson qemu "$qemu" --argjson qemu_img "$qemu_img" \
        --argjson aws_cli "$aws_cli" --argjson firmware "$firmware" \
        '{run_dir:$run,profile_id:$profile,iso:{path:$iso,sha256:$sha,verified:true},firmware:$mode,
          ami_boot_mode:$ami_boot,bios_reason:(if $mode=="bios" then $reason else null end),
          build_host:$build_host,
          host:{kvm_device_access:$kvm,qemu:$qemu,qemu_img:$qemu_img,ovmf_files:$firmware,
            bios_rom_ready:$bios_rom,aws_cli:$aws_cli}}'
}

# The prototype uses one stopped base disk and a firmware probe over an overlay.
ensure_unsealed() {
    [[ ! -e $MANIFEST && ! -e $AWS_STATE && ! -e $RUN_DIR/image.vmdk ]] || die "This run has exported state. Use a new run_id for a mutable guest."
}

acquire_ena_source() {
    local stage=$1 lock="$TOOL_ROOT/config/ena-source.lock.json" url expected path candidate
    expected=$(jq -er '.guest.source_archive.sha256' "$PROFILE")
    url=$(jq -er --arg sha "$expected" '
        select(.schema_version == 1 and .sha256 == $sha)
        | .url | select(test("^https://codeload[.]github[.]com/amzn/amzn-drivers/legacy[.]tar[.]gz/[a-f0-9]{40}$"))
    ' "$lock") || die "No official ENA source URL matching the profile SHA-256"
    path="$RUN_DIR/guest-ena-source.tar.gz"
    [[ ! -L $path ]] || die "Unsafe cached guest ENA source path"
    if [[ ! -e $path ]]; then
        need curl
        candidate="$stage/ena-source.tar.gz"
        curl -q --fail --silent --show-error --proto '=https' --tlsv1.2 \
            --connect-timeout 20 --max-time 300 --max-filesize 52428800 \
            --output "$candidate" -- "$url" || die "Could not download the pinned official ENA source"
        verify_file_hash "$candidate" "$expected"
        mv --no-clobber -T -- "$candidate" "$path"
    fi
    verify_file_hash "$path" "$expected"
    printf '%s\n' "$path"
}

build_guest_kit() (
    need xorriso
    local stage output rpm found=false expected filename asset source_archive=$GUEST_SOURCE
    stage=$(mktemp -d -- "$RUN_DIR/.kit.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    mkdir -p -- "$stage/payload"
    cp -- "$TOOL_ROOT/guest/collect-evidence.sh" "$stage/payload/"
    cp -- "$PROFILE" "$stage/payload/profile.json"
    if [[ -n $PREPARE_SCRIPT ]]; then
        cp -- "$PREPARE_SCRIPT" "$stage/payload/prepare-guest.sh"
    fi
    if [[ -n $ENA_SCRIPT ]]; then
        cp -- "$ENA_SCRIPT" "$stage/payload/ena.sh"
        jq -r '.guest.source_archive | [.version,.filename,.sha256] | @tsv' "$PROFILE" > "$stage/payload/ena-source.pin"
        if [[ $REPOSITORY_UPDATES == true && -z $source_archive ]]; then
            source_archive=$(acquire_ena_source "$stage")
        fi
    fi
    if [[ $REPOSITORY_UPDATES == true ]]; then
        cp -- "$TOOL_ROOT/guest/install-aws-tools.sh" "$TOOL_ROOT/guest/aws-cli-proof.sh" \
            "$TOOL_ROOT/lib/aws-cli.sh" "$SSM_SCRIPT" "$TOOL_ROOT/config/aws-ssm-agent-signing-key.asc" \
            "$AWSCLI_ZIP_SCRIPT" "$AWSCLI_ZIP_LOCK" "$AWSCLI_ZIP_KEY" "$stage/payload/"
    fi
    if [[ $OCI_INVENTORY_STAGE == prepare ]]; then
        cp -- "$TOOL_ROOT/guest/oci-rpm-policy.sh" "$TOOL_ROOT/guest/oci-rpm-install.sh" \
            "$PROFILE_DIR/oci-rpm-policy.json" "$PROFILE_DIR/oci-rpms.tsv" "$stage/payload/"
    fi
    if [[ -n $NITRO_SCRIPT ]]; then
        cp -- "$NITRO_SCRIPT" "$stage/payload/nitro-preflight.py"
    fi
    if [[ $BOOT_EVIDENCE_REQUIRED == true ]]; then
        cp -- "$TOOL_ROOT/guest/console-evidence.sh" \
            "$TOOL_ROOT/guest/iso-ami-console-evidence.service" "$stage/payload/"
    fi
    if [[ -n $KERNEL_SCRIPT ]]; then cp -- "$KERNEL_SCRIPT" "$stage/payload/kernel-transition.py"; fi
    if [[ -n $PACKAGES_FILE ]]; then cp -- "$PACKAGES_FILE" "$stage/payload/packages.txt"; fi
    if [[ -n $KICKSTART_FILE ]]; then
        mkdir -p -- "$stage/payload/kickstart"
        cp -- "$KICKSTART_FILE" "$stage/payload/kickstart/"
    fi
    if [[ -n $RPM_DIR ]]; then
        [[ -d $RPM_DIR ]] || die "Missing offline RPM directory: $RPM_DIR"
        mkdir -p -- "$stage/payload/rpms"
        for rpm in "$RPM_DIR"/*.rpm; do
            [[ -f $rpm && ! -L $rpm ]] || continue
            [[ ${rpm##*/} =~ ^[A-Za-z0-9_.+~-]+\.rpm$ ]] || die "Unsupported RPM filename: $rpm"
            cp -- "$rpm" "$stage/payload/rpms/"
            found=true
        done
        [[ $found == true ]] || die "No RPMs found in $RPM_DIR"
    fi
    if [[ -n $source_archive ]]; then
        expected=$(jq -er '.guest.source_archive.sha256' "$PROFILE") ||
            die "This profile has no pinned guest source archive"
        filename=$(jq -er '.guest.source_archive.filename' "$PROFILE")
        [[ ! -L $source_archive ]] || die "Guest ENA source archive must not be a symlink"
        verify_file_hash "$source_archive" "$expected"
        cp -- "$source_archive" "$stage/payload/$filename"
    fi
    if [[ -n $GUEST_SSM_DIR ]]; then
        local ssm_payload="$stage/payload/ssm"
        mkdir -p -- "$ssm_payload"
        for filename in amazon-ssm-agent.rpm amazon-ssm-agent.rpm.sig amazon-ssm-agent.asc; do
            [[ -f $GUEST_SSM_DIR/$filename && ! -L $GUEST_SSM_DIR/$filename ]] ||
                die "Missing regular SSM input: $GUEST_SSM_DIR/$filename"
            cp -- "$GUEST_SSM_DIR/$filename" "$ssm_payload/"
        done
        verify_file_hash "$ssm_payload/amazon-ssm-agent.rpm" "$(jq -er '.guest.ssm_agent.rpm_sha256' "$PROFILE")"
        verify_file_hash "$ssm_payload/amazon-ssm-agent.rpm.sig" "$(jq -er '.guest.ssm_agent.signature_sha256' "$PROFILE")"
        jq -r '.guest.ssm_agent | [.version,.rpm_sha256] | @tsv' "$PROFILE" > "$ssm_payload/ssm-agent.pin"
        cp -- "$SSM_SCRIPT" "$stage/payload/install-ssm-agent.sh"
    fi
    if [[ -n $GUEST_AWSCLI_DIR ]]; then
        local cli_payload="$stage/payload/aws-cli" cli_name="awscli-exe-linux-x86_64-$GUEST_AWSCLI_VERSION.zip"
        mkdir -p -- "$cli_payload"
        for filename in "$cli_name" "$cli_name.sig"; do
            [[ -f $GUEST_AWSCLI_DIR/$filename && ! -L $GUEST_AWSCLI_DIR/$filename ]] ||
                die "Missing regular AWS CLI input: $GUEST_AWSCLI_DIR/$filename"
            cp -- "$GUEST_AWSCLI_DIR/$filename" "$cli_payload/"
        done
        filename=aws-cli-signing-key.asc
        if [[ -e $GUEST_AWSCLI_DIR/$filename || -L $GUEST_AWSCLI_DIR/$filename ]]; then
            [[ -f $GUEST_AWSCLI_DIR/$filename && ! -L $GUEST_AWSCLI_DIR/$filename ]] ||
                die "AWS CLI signing key must be a regular file"
            cp -- "$GUEST_AWSCLI_DIR/$filename" "$cli_payload/"
        fi
        verify_file_hash "$cli_payload/$cli_name" "$(jq -er '.archive.sha256' "$AWSCLI_ZIP_LOCK")"
        verify_file_hash "$cli_payload/$cli_name.sig" "$(jq -er '.signature.sha256' "$AWSCLI_ZIP_LOCK")"
        cp -- "$AWSCLI_ZIP_SCRIPT" "$AWSCLI_ZIP_LOCK" "$AWSCLI_ZIP_KEY" "$stage/payload/"
    fi
    for asset in "${GUEST_PREPARATION_ASSETS[@]}"; do
        [[ ! -e $stage/payload/$asset && ! -L $stage/payload/$asset ]] ||
            die "Guest preparation asset conflicts with a reserved kit path: $asset"
        cp -- "$PROFILE_DIR/$asset" "$stage/payload/"
    done
    output="$stage/guest-kit.iso"
    xorriso -as mkisofs -quiet -R -V ISOAMI_GUEST -o "$output" "$stage/payload"
    mv -fT -- "$output" "$RUN_DIR/guest-kit.iso"
    sha256_file "$RUN_DIR/guest-kit.iso" > "$stage/kit.sha256"
    mv -fT -- "$stage/kit.sha256" "$RUN_DIR/guest-kit.sha256"
    jq -n --arg path "$RUN_DIR/guest-kit.iso" --arg hash "$(cat -- "$RUN_DIR/guest-kit.sha256")" \
        '{seed_iso:$path,seed_sha256:$hash}'
)

invalidate_guest() {
    rm -f -- "$FRESH_STATE" "$GUEST_EVIDENCE"
}

fresh_boot() {
    local challenge hash_before hash_after
    [[ -f $RUN_DIR/install.qcow2 ]] || die "No installed disk in this run"
    invalidate_guest
    challenge=$(cat /proc/sys/kernel/random/uuid)
    hash_before=$(sha256_file "$RUN_DIR/install.qcow2")
    log "Fresh boot challenge ($BOOT_MODE): $challenge"
    if [[ ${COMMAND:-} != build ]]; then
        log "Run the guest collector with this challenge and shut down the guest."
    fi
    if [[ $BOOT_EVIDENCE_REQUIRED == true ]]; then
        ISOAMI_VALIDATION_CHALLENGE=$challenge disk_boot --fresh --nvme
    else
        disk_boot --fresh "${BOOT_FLAGS[@]}"
    fi
    hash_after=$(sha256_file "$RUN_DIR/install.qcow2")
    [[ $hash_before == "$hash_after" ]] || die "Fresh boot changed the base disk"
    jq -n --arg challenge "$challenge" --arg hash "$hash_after" \
        '{schema:1,challenge:$challenge,disk_sha256:$hash}' | state_write "$FRESH_STATE"
}

accept_guest() {
    [[ -f $FRESH_STATE ]] || die "Complete a fresh disk-only boot first"
    [[ -n $EVIDENCE_FILE && -f $EVIDENCE_FILE && -r $EVIDENCE_FILE ]] || die "Missing evidence JSON"
    single_json "$EVIDENCE_FILE"
    local challenge source_hash hash os_id os_version architecture ssm_version='' ena_digest='' nitro_required=false cli_version=$GUEST_AWSCLI_VERSION
    challenge=$(jq -er .challenge "$FRESH_STATE")
    source_hash=$(jq -er .disk_sha256 "$FRESH_STATE")
    hash=$(sha256_file "$RUN_DIR/install.qcow2")
    [[ $hash == "$source_hash" ]] || die "Disk changed after the fresh disk-only boot"
    os_id=$(jq -r '.guest.identity_id // empty' "$PROFILE")
    os_version=$(jq -r '.guest.identity_version // empty' "$PROFILE")
    architecture=$(jq -r '.target.architecture' "$PROFILE")
    if [[ -n $GUEST_SSM_DIR || $REPOSITORY_UPDATES == true ]]; then ssm_version=$(jq -er '.guest.ssm_agent.version' "$PROFILE"); fi
    if [[ $REPOSITORY_UPDATES == true ]]; then cli_version=; fi
    if [[ -n $ENA_SCRIPT ]]; then ena_digest=$(jq -er '.guest.source_archive.sha256' "$PROFILE"); fi
    if [[ -n $NITRO_SCRIPT ]]; then nitro_required=true; fi
    jq -e --arg challenge "$challenge" --arg profile "$PROFILE_ID" --arg os_id "$os_id" \
        --arg os_version "$os_version" --arg arch "$architecture" --arg boot "$BOOT_MODE" \
        --arg ssm_version "$ssm_version" --arg ena_digest "$ena_digest" \
        --arg cli_version "$cli_version" --argjson nitro "$nitro_required" '
        type == "object" and .schema == 1 and .challenge == $challenge
        and .profile_id == $profile and .architecture == $arch
        and .boot_mode == $boot and (.esp_fallback | type == "boolean")
        and ($boot != "uefi" or .esp_fallback == true)
        and (.os_id | type == "string" and length > 0)
        and (.os_version | type == "string" and length > 0)
        and ($os_id == "" or .os_id == $os_id)
        and ($os_version == "" or .os_version == $os_version)
        and (.kernel_release | type == "string" and length > 0)
        and (.root_uuid | type == "string" and test("^[[:alnum:]-]+$"))
        and (.selinux_mode == null or (.selinux_mode | IN("Enforcing","Permissive","Disabled","Unknown")))
        and (.selinux_autorelabel_pending == null or .selinux_autorelabel_pending == false)
        and ([.ena_ready,.nvme_ready,.cloud_init_ready] | all(type == "boolean"))
        and ($nitro == false or (.seed_access_clean == true and .dkms_default_key_clean == true
              and .nitro_preflight.schema == 1 and .nitro_preflight.ready == true
              and .nitro_preflight.checks.boot.running_cmdline_checked == true
              and .nitro_preflight.kernel_release == .kernel_release))
        and ($ena_digest == "" or (.ena_ready == true and .ena_abi.schema == 1
              and .ena_abi.source_sha256 == $ena_digest and .ena_abi.kernel_release == .kernel_release
              and (.ena_abi.module_sha256 | type == "string" and test("^[0-9a-f]{64}$"))
              and (.ena_abi.matched_symbol_crcs | type == "number" and floor == . and . > 0)))
        and ($ssm_version == "" or (.ssm_service.enabled == true and .ssm_service.active == true
              and .ssm_service.installed_version == $ssm_version))
        and ($cli_version == "" or .aws_cli_version == $cli_version)
    ' "$EVIDENCE_FILE" >/dev/null || die "Guest evidence does not satisfy boot, identity, SELinux relabel, Nitro, ENA ABI, tool version or challenge checks"
    verify_profile_guest_evidence "$EVIDENCE_FILE"
    jq --arg hash "$hash" '. + {disk_sha256:$hash}' "$EVIDENCE_FILE" | state_write "$GUEST_EVIDENCE"
    jq '{profile_id,os_id,os_version,boot_mode,ena_ready,nvme_ready,cloud_init_ready,nitro_preflight,ssm_service,aws_cli_version}' "$GUEST_EVIDENCE"
}

verify_guest_binding() {
    [[ -f $GUEST_EVIDENCE && -f $RUN_DIR/install.qcow2 ]] || die "Accept fresh guest boot evidence before export"
    [[ $(sha256_file "$RUN_DIR/install.qcow2") == "$(jq -er .disk_sha256 "$GUEST_EVIDENCE")" ]] ||
        die "Disk changed after guest evidence was accepted"
}

seal_guest_evidence() {
    local digest recorded
    digest=$(sha256_file "$GUEST_EVIDENCE")
    recorded=$(jq -r '.guest_evidence_sha256 // empty' "$MANIFEST")
    if [[ -n $recorded ]]; then
        [[ $recorded == "$digest" ]] || die "Guest evidence changed after export"
    else
        jq --arg digest "$digest" '. + {guest_evidence_sha256:$digest}' "$MANIFEST" | state_write "$MANIFEST"
    fi
}

verify_publish_gate() {
    [[ -f $MANIFEST && -f $GUEST_EVIDENCE ]] || die "Validated artifact and guest evidence are required"
    local evidence_digest
    evidence_digest=$(jq -r '.guest_evidence_sha256 // empty' "$MANIFEST")
    if [[ -n $evidence_digest ]]; then
        verify_file_hash "$GUEST_EVIDENCE" "$evidence_digest"
    elif [[ $BOOT_EVIDENCE_REQUIRED == true ]]; then
        die "Export the artifact with current guest evidence before publishing"
    fi
    verify_guest_readiness "$GUEST_EVIDENCE"
}

verify_profile_guest_evidence() {
    local evidence=$1 oci_expected
    if [[ $GUEST_SELINUX_REQUIRED == true ]]; then
        jq -e '.selinux_mode == "Enforcing" and .selinux_autorelabel_pending == false' "$evidence" >/dev/null ||
            die "Guest evidence must show SELinux Enforcing and a completed relabel"
    fi
    if [[ $GUEST_ENA_PROVIDER == kernel ]]; then
        jq -e --slurpfile profile "$PROFILE" '
            .ena_ready == true and .ena_provider == "kernel"
            and .root_on_nvme == true and .seed_access_clean == true and .dkms_default_key_clean == true
            and .ena_kernel.schema == 1 and (.kernel_release | type == "string" and length > 0)
            and .ena_kernel.kernel_release == .kernel_release
            and .ena_kernel.packaged_release == .kernel_release
            and (.ena_kernel.module_owner as $owner | ($profile[0].guest.ena_kernel_packages | index($owner)) != null)
            and (
                (.ena_kernel.kind == "module"
                 and (.ena_kernel.module_sha256 | type == "string" and test("^[0-9a-f]{64}$")))
                or (.ena_kernel.kind == "builtin" and (.ena_kernel | has("module_sha256")) and .ena_kernel.module_sha256 == null)
            )
        ' "$evidence" >/dev/null || die "Guest evidence must show stock kernel ENA for the running release, an NVMe root, and clean preparation state"
    fi
    if jq -e '.guest.require_ena_load == true' "$PROFILE" >/dev/null; then
        jq -e '.ena_load == {schema:1,kernel_release:.kernel_release,loaded:true}' "$evidence" >/dev/null ||
            die "Guest evidence must show a successful ENA load on the running kernel"
    fi
    if [[ $REPOSITORY_UPDATES == true ]]; then
        jq -e --slurpfile profile "$PROFILE" --slurpfile awscli "$AWSCLI_ZIP_LOCK" '
            $profile[0].guest as $guest
            | .serial_console_ready == true and .root_on_nvme == true
            and .repository_install.schema == 1 and .repository_install.kernel_release == .kernel_release
            and ((.repository_install.repos | sort) == ($guest.repository_ids | sort))
            and (.repository_install.rpm_manifest_sha256 | type == "string" and test("^[0-9a-f]{64}$"))
            and ($guest.kernel_release_pattern == null or (.kernel_release | test($guest.kernel_release_pattern)))
            and ($guest.kernel_update_package == null or .repository_install.kernel_update_policy ==
                 {default_kernel_package:$guest.kernel_update_package,update_default:true})
            and .ena_ready == true and .ena_provider == $guest.ena_provider
            and .ena_abi.schema == 1 and .ena_abi.build_method == $guest.ena_provider
            and .ena_abi.kernel_release == .kernel_release
            and .ena_abi.source_sha256 == $guest.source_archive.sha256
            and (.ena_abi.module_sha256 | type == "string" and test("^[0-9a-f]{64}$"))
            and .ena_abi.initramfs_module_sha256 == .ena_abi.module_sha256
            and (.ena_abi.matched_symbol_crcs | type == "number" and floor == . and . > 0)
            and (.aws_cli_version | type == "string" and test("^2[.][0-9]+[.][0-9]+$"))
            and (.aws_cli_provider == "rpm" or
                 (.aws_cli_provider == "aws-zip" and .aws_cli_version == $awscli[0].version))
        ' "$evidence" >/dev/null ||
            die "Guest evidence must show official repositories, serial console, built ENA, NVMe and verified AWS CLI v2"
        oci_expected=$(bash "$TOOL_ROOT/guest/oci-rpm-policy.sh" plan "$PROFILE_DIR/oci-rpm-policy.json" \
            "$PROFILE_DIR/oci-rpms.tsv" "$PROFILE_ID" | jq -ce '
                {schema,profile_id,image,inventory_sha256,policy_sha256,
                 counts:{inventory:(.decisions | length),
                         include:([.decisions[] | select(.action == "include")] | length),
                         map:([.decisions[] | select(.action == "map")] | length),
                         exclude:([.decisions[] | select(.action == "exclude")] | length),
                         installed:(.requests | length)}}
            ') || die "Cannot validate the official OCI RPM inputs"
        jq -e --argjson expected "$oci_expected" '
            .repository_install.oci_rpm
            | (.resolved_sha256 | type == "string" and test("^[0-9a-f]{64}$"))
            and del(.resolved_sha256) == $expected
        ' "$evidence" >/dev/null || die "Guest evidence must show the complete approved OCI RPM installation"
    fi
}

verify_guest_readiness() {
    local evidence=$1 cloud_required ena_required ssm_version='' nitro_required=false cli_version=$GUEST_AWSCLI_VERSION
    cloud_required=$(jq -r '.guest.require_cloud_init' "$PROFILE")
    ena_required=$(jq -r '.target.ena_required' "$PROFILE")
    if [[ -n $GUEST_SSM_DIR || $REPOSITORY_UPDATES == true ]]; then ssm_version=$(jq -er '.guest.ssm_agent.version' "$PROFILE"); fi
    if [[ $REPOSITORY_UPDATES == true ]]; then cli_version=; fi
    if [[ -n $NITRO_SCRIPT ]]; then nitro_required=true; fi
    jq -e --argjson cloud "$cloud_required" --argjson ena "$ena_required" --arg ssm "$ssm_version" \
        --arg cli_version "$cli_version" --argjson nitro "$nitro_required" --arg boot "$BOOT_MODE" '
        .boot_mode == $boot and ($boot != "uefi" or .esp_fallback == true) and .nvme_ready == true
        and ($ena == false or .ena_ready == true)
        and ($cloud == false or .cloud_init_ready == true)
        and ($nitro == false or (.seed_access_clean == true and .dkms_default_key_clean == true
              and .nitro_preflight.schema == 1 and .nitro_preflight.ready == true
              and .nitro_preflight.checks.boot.running_cmdline_checked == true
              and .nitro_preflight.kernel_release == .kernel_release))
        and ($cli_version == "" or .aws_cli_version == $cli_version)
        and ($ssm == "" or (.ssm_service.enabled == true and .ssm_service.active == true
              and .ssm_service.installed_version == $ssm))
    ' "$evidence" >/dev/null || die "Guest evidence must show the expected boot mode, NVMe readiness, and profile-specific checks"
    verify_profile_guest_evidence "$evidence"
}

status_run() {
    local resources
    resources=$(aws_resource_inventory) || die "Cannot read recorded AWS resources."
    jq -n --arg path "$RUN_DIR" \
        --argjson run "$(read_state "$RUN_DIR/run.json")" \
        --argjson automation "$(read_state "$RUN_DIR/automation-run.json")" \
        --argjson fresh "$(read_state "$FRESH_STATE")" \
        --argjson build_host "$(read_state "$HOST_EVIDENCE")" \
        --argjson host_at_build "$(read_state "$RUN_DIR/build-host.json")" \
        --argjson ec2_host "$(read_state "$RUN_DIR/ec2-host.json")" \
        --argjson media "$(read_state "$RUN_DIR/media-evidence.json")" \
        --argjson result "$(read_state "$RUN_DIR/result.json")" \
        --argjson guest "$(read_state "$GUEST_EVIDENCE")" \
        --argjson artifact "$(read_state "$MANIFEST")" \
        --argjson aws "$(read_state "$AWS_STATE")" \
        --argjson resources "$resources" \
        '{run_dir:$path,run:$run,automation:$automation,build_host:$build_host,fresh_boot:$fresh,
          guest_evidence:$guest,artifact:$artifact,aws:$aws,aws_resources:$resources,
          basis:"local-journal",last_result:$result,ec2_host:$ec2_host,media:$media,host_at_build:$host_at_build}'
}

read_state() {
    if [[ -f $1 ]]; then jq -c . "$1"; else printf 'null\n'; fi
}

main() {
    COMMAND=${1:-help}
    if (( $# > 0 )); then shift; fi
    CONFIG_ARG=
    HOST_PROFILE_ARG=
    HOST_PROFILE=
    HOST_PROFILE_ID=
    EVIDENCE_FILE=
    APPLY=false
    BUILD_ONLY=false
    FETCH_ISO=false
    WITH_SMOKE=false
    RESULT_ACTIVE=false
    ALLOW_SELINUX_PERMISSIVE=false
    VERIFY_NESTED_KVM=false
    FRESH=false
    RESUME=false
    BOOT_FLAGS=()
    if [[ $COMMAND == build ]]; then
        local arg
        for arg in "$@"; do
            if [[ $arg == --help || $arg == -h ]]; then usage; exit 0; fi
        done
        for arg in "$@"; do
            if [[ $arg == --preset ]]; then
                need jq; need realpath
                # shellcheck source=lib/build-presets.sh
                source "$TOOL_ROOT/lib/build-presets.sh"
                build_preset_config "$@"
                set --
                break
            fi
        done
    fi
    while (( $# > 0 )); do
        case "$1" in
            --host-profile) [[ $# -ge 2 && -z $HOST_PROFILE_ARG ]] || die "Pass --host-profile once with a value"; HOST_PROFILE_ARG=$2; shift 2 ;;
            --allow-selinux-permissive)
                [[ $ALLOW_SELINUX_PERMISSIVE == false ]] || die "Pass --allow-selinux-permissive once"
                ALLOW_SELINUX_PERMISSIVE=true
                shift ;;
            --verify-nested-kvm)
                [[ $VERIFY_NESTED_KVM == false ]] || die "Pass --verify-nested-kvm once"
                VERIFY_NESTED_KVM=true
                shift ;;
            --config) [[ $# -ge 2 && -z $CONFIG_ARG ]] || die "Pass --config once with a value"; CONFIG_ARG=$2; shift 2 ;;
            --evidence) [[ $# -ge 2 && -z $EVIDENCE_FILE ]] || die "Pass --evidence once with a value"; EVIDENCE_FILE=$2; shift 2 ;;
            --apply) APPLY=true; shift ;;
            --build-only) BUILD_ONLY=true; shift ;;
            --fetch-iso) [[ $FETCH_ISO == false ]] || die "Pass --fetch-iso once"; FETCH_ISO=true; shift ;;
            --smoke) [[ $WITH_SMOKE == false ]] || die "Pass --smoke once"; WITH_SMOKE=true; shift ;;
            --fresh) FRESH=true; shift ;;
            --resume) RESUME=true; shift ;;
            --nvme) BOOT_FLAGS+=(--nvme); shift ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option: $1" ;;
        esac
    done
    [[ $BUILD_ONLY == false || $COMMAND == build ]] || die "--build-only is only for build"
    [[ $VERIFY_NESTED_KVM == false || $COMMAND == host-check ]] || die "--verify-nested-kvm is only for host-check"
    [[ $FETCH_ISO == false || $COMMAND == build ]] || die "--fetch-iso is only for build"
    [[ $WITH_SMOKE == false || ( $COMMAND == build && $BUILD_ONLY == false ) ]] ||
        die "--smoke requires build with publication"
    [[ $ALLOW_SELINUX_PERMISSIVE == false || $COMMAND == host-plan || $COMMAND == host-check ]] ||
        die "--allow-selinux-permissive is only for host-plan or host-check; use .allow_selinux_permissive in build configuration"
    case "$COMMAND" in
        help|-h|--help) usage; exit 0 ;;
        --version|version) printf '%s\n' "$TOOL_VERSION"; exit 0 ;;
        presets)
            [[ -z $CONFIG_ARG && -z $HOST_PROFILE_ARG && $APPLY == false && $FRESH == false &&
                $RESUME == false && -z $EVIDENCE_FILE && ${#BOOT_FLAGS[@]} == 0 ]] || die "presets takes no options"
            need jq
            jq -e '.presets' "$TOOL_ROOT/config/build-presets.json"
            exit ;;
        profiles|host-profiles)
            need jq
            local profile_filename=guest.json profile_file
            if [[ $COMMAND == host-profiles ]]; then profile_filename=host.json; fi
            for profile_file in "$TOOL_ROOT"/profiles/*/"$profile_filename"; do
                [[ -f $profile_file && ! -L $profile_file ]] || continue
                jq -r .id "$profile_file"
            done
            exit 0 ;;
        host-plan|host-check|plan|build|guest-kit|install|boot|challenge|accept-guest|export|publish|abort-upload|smoke|status) ;;
        *) die "Unknown command: $COMMAND" ;;
    esac
    [[ $APPLY == false || $COMMAND == build || $COMMAND == publish || $COMMAND == smoke || $COMMAND == abort-upload ]] ||
        die "--apply is only for build, publish, abort-upload or smoke"
    [[ $FRESH == false || $COMMAND == boot ]] || die "--fresh is only for boot"
    [[ $RESUME == false || $COMMAND == install ]] || die "--resume is only for install"
    [[ ${#BOOT_FLAGS[@]} -eq 0 || $COMMAND == boot ]] || die "--nvme is only for boot"
    [[ -z $EVIDENCE_FILE || $COMMAND == accept-guest ]] || die "--evidence is only for accept-guest"
    if [[ $COMMAND == build || $COMMAND == publish || $COMMAND == smoke || $COMMAND == abort-upload ]]; then
        [[ $APPLY == true ]] || die "$COMMAND requires --apply"
    fi
    need jq
    need realpath
    need sha256sum

    # Trusted paths are adjacent to this script. JSON profiles are never sourced.
    # shellcheck source=lib/host.sh
    source "$TOOL_ROOT/lib/host.sh"
    # shellcheck source=lib/kvm-runtime.sh
    source "$TOOL_ROOT/lib/kvm-runtime.sh"
    if [[ $COMMAND == host-plan || $COMMAND == host-check ]]; then
        [[ -z $CONFIG_ARG && -n $HOST_PROFILE_ARG ]] ||
            die "$COMMAND requires --host-profile ID"
        load_host_profile "$HOST_PROFILE_ARG"
        VM_FIRMWARE=uefi
        # Standalone checks always exercise the selected profile and its repository network.
        unset OVMF_CODE OVMF_VARS
        EC2_PRESET=false REPOSITORY_UPDATES=true
        if [[ $COMMAND == host-plan ]]; then host_plan "$ALLOW_SELINUX_PERMISSIVE"; else check_build_host; fi
        exit
    fi
    [[ -z $HOST_PROFILE_ARG ]] || die "--host-profile is only for host-plan or host-check; use .host_profile"
    # shellcheck source=lib/build-result.sh
    source "$TOOL_ROOT/lib/build-result.sh"
    load_config

    # shellcheck source=lib/disk.sh
    source "$TOOL_ROOT/lib/disk.sh"
    # shellcheck source=lib/aws.sh
    source "$TOOL_ROOT/lib/aws.sh"

    case "$COMMAND" in
        plan) plan ;;
        build)
            # shellcheck source=lib/build.sh
            source "$TOOL_ROOT/lib/build.sh"
            build_run ;;
        status) status_run ;;
        challenge)
            [[ -f $FRESH_STATE ]] || die "No completed fresh-boot challenge"
            jq -er .challenge "$FRESH_STATE" ;;
        guest-kit)
            open_operation; ensure_unsealed; build_guest_kit ;;
        install)
            open_operation; ensure_unsealed
            verify_iso_input
            if [[ $RESUME == true ]]; then
                invalidate_guest
                disk_install --resume
            else
                [[ ! -e $RUN_DIR/install.qcow2 ]] || die "Install disk exists. Choose --resume or a new run_id."
                disk_install
            fi
            log "Installer VM exited. Boot the disk to prepare the guest, then run boot --fresh." ;;
        boot)
            open_operation; ensure_unsealed
            if [[ $FRESH == true ]]; then
                fresh_boot
            else
                invalidate_guest
                disk_boot "${BOOT_FLAGS[@]}"
            fi ;;
        accept-guest)
            open_operation; ensure_unsealed; accept_guest ;;
        export)
            open_operation
            verify_guest_binding
            if [[ $BOOT_EVIDENCE_REQUIRED == true ]]; then verify_guest_readiness "$GUEST_EVIDENCE"; fi
            # The export backend accepts no arguments and reads inputs from the run.
            # shellcheck disable=SC2119
            disk_export
            seal_guest_evidence ;;
        publish)
            open_operation; verify_publish_gate; check_ec2_origin
            record_phase publish
            aws_publish
            published_result ;;
        abort-upload)
            open_operation publish; aws_abort_upload ;;
        smoke)
            open_operation; verify_publish_gate; check_ec2_origin
            record_phase smoke
            aws_smoke
            published_result ;;
    esac
}

trap finish_main EXIT
main "$@"
