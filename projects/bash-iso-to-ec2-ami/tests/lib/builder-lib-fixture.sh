#!/usr/bin/env bash
# shellcheck shell=bash
# Purpose: Prepare isolated builder regression fixtures and command spies.
# Prerequisites: Bats-core 1.14.0, Bash 4.4+, jq, coreutils, Python 3 for the existing mock tools.
# Usage examples: Load from a builder .bats suite and call builder_setup per case.
# Known limitations: Host sandbox cases require a usable bubblewrap user namespace.
# AI generation info: OpenAI Codex, 2026-12-07.

builder_setup() {
    local checkout host
    checkout=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    ROOT=$BATS_TEST_TMPDIR
    PROJECT=$ROOT/fixture-project
    # Keep the project and the targets of all mock symlinks in the per-case
    # bind mount. A private /tmp may hide the original checkout.
    mkdir -p -- "$PROJECT/tests/lib"
    cp -a -- "$checkout"/{build-iso-to-ec2-ami.sh,config,guest,lib,profiles,tools} "$PROJECT/"
    cp -p -- "$checkout/tests/builder_mock_tools.py" "$PROJECT/tests/"
    cp -p -- "$checkout/tests/lib/builder-mock-automation-qemu.sh" "$PROJECT/tests/lib/"
    # The builder checks absolute profile paths before PATH, even in plans.
    # Pin every private host profile to the same per-case executable.
    unset HOST_QEMU_BIN
    for host in "$PROJECT"/profiles/*/host.json; do
        jq --arg exe "$ROOT/bin/qemu-system-x86_64" '.paths.qemu_system=[$exe]' "$host" > "$host.next"
        mv -- "$host.next" "$host"
    done
    CLI=$PROJECT/build-iso-to-ec2-ami.sh
    CLI_PATH=$CLI
    CONFIG="$ROOT/test configuration.json"
    WORK_ROOT=$ROOT/runs
    RUN_DIR=$WORK_ROOT/test-run
    ISO="$ROOT/test install.iso"
    OVMF_CODE="$ROOT/OVMF CODE.fd"
    OVMF_VARS="$ROOT/OVMF VARS.fd"
    HOST_PROFILE_ID=amazon-linux/2023
    HOST_PROFILE_IDS=(almalinux/10 amazon-linux/2023 amazon-linux/2027 oracle-linux/10 rhel/10 rocky/10)
    ACCOUNT_ID=123456789012
    local tool mock=$PROJECT/tests/builder_mock_tools.py
    mkdir -p -- "$ROOT/bin" "$WORK_ROOT"
    for tool in qemu-img qemu-system-x86_64 dnf dnf5 getenforce rpm selinuxenabled xorriso; do
        ln -s -- "$mock" "$ROOT/bin/$tool"
    done
    cp -p -- "$mock" "$ROOT/bin/aws"
    export PATH="$ROOT/bin:$PATH" MOCK_TEST_DIR=$ROOT MOCK_SCENARIO=''
    unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE
    unset AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI
    export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true
    printf 'fake firmware\n' > "$OVMF_CODE"
    printf 'fake firmware\n' > "$OVMF_VARS"
    truncate -s $((20 * 2048)) -- "$ISO"
    printf '\001CD001\001' | dd of="$ISO" bs=1 seek=$((16 * 2048)) conv=notrunc status=none
    printf '\377CD001\001' | dd of="$ISO" bs=1 seek=$((17 * 2048)) conv=notrunc status=none
    jq -n --arg root "$WORK_ROOT" --arg iso "$ISO" --arg hash "$(builder_digest "$ISO")" \
        --arg code "$OVMF_CODE" --arg vars "$OVMF_VARS" --arg host "$HOST_PROFILE_ID" --arg account "$ACCOUNT_ID" '
        {profile:"generic/1",host_profile:$host,run_id:"test-run",work_root:$root,
         iso:{path:$iso,sha256:$hash},qemu:{ovmf_code:$code,ovmf_vars:$vars},
         aws:{region:"ap-northeast-1",account_id:$account,bucket:"iso-ami-test-fixture",prefix:"test",
              role_name:"vmimport",timeout_seconds:30,smoke:{instance_type:"m7i.large",
              subnet_id:"subnet-00000000000000001",security_group_id:"sg-00000000000000001"}}}' > "$CONFIG"
}

builder_digest() {
    # Read via stdin so filenames do not affect the digest field.
    sha256sum < "$1" | cut -d ' ' -f 1
}

builder_config() {
    jq "$@" "$CONFIG" > "$CONFIG.next" && mv -- "$CONFIG.next" "$CONFIG"
}

builder_execute() (
    cd -- "$ROOT" || exit
    timeout 45 "$@"
)

builder_cli() {
    local command=$1
    shift
    builder_execute bash "$CLI_PATH" "$command" --config "$CONFIG" "$@"
}

builder_calls() {
    local tool=${1:-} file=$ROOT/calls.jsonl
    if [[ -f $file ]]; then
        jq -cs --arg tool "$tool" 'map(select($tool == "" or .[0] == $tool))' "$file"
    else
        printf '[]\n'
    fi
}

builder_backend() {
    local library=$1 target=$2 profile=${BUILDER_PROFILE:-$PROJECT/profiles/generic-1/guest.json}
    shift 2
    # The child Bash reads these positional arguments.
    # shellcheck disable=SC2016
    builder_execute bash -euo pipefail -c '
        RUN_DIR=$1 CONFIG=$2 PROFILE=$3 ISO=$4 RUN_ID=test-run
        MANIFEST=$RUN_DIR/artifact.json AWS_STATE=$RUN_DIR/aws-state.json
        die() { printf "%s\n" "$*" >&2; exit 1; }
        log() { printf "%s\n" "$*" >&2; }
        need() { for arg in "$@"; do command -v "$arg" >/dev/null || die "missing: $arg"; done; }
        source "$5"
        function_name=$6
        shift 6
        "$function_name" "$@"
    ' test-builder "$RUN_DIR" "$CONFIG" "$profile" "$ISO" "$PROJECT/lib/$library" "$target" "$@"
}

builder_write_install_disk() {
    mkdir -p -- "$RUN_DIR"
    printf 'mock standalone qcow2\n' > "$RUN_DIR/install.qcow2"
    printf '{"ena_ready": true}\n' > "$RUN_DIR/guest-evidence.json"
}

builder_profile_override() {
    local mode=${1:-uefi} firmware=${2:-uefi} accelerator=${3:-kvm} cpu=host
    local reason=${4-} has_reason=false file=$ROOT/profile.json
    [[ $accelerator != tcg ]] || cpu=max
    [[ $# -lt 4 ]] || has_reason=true
    jq --arg boot "$mode" --arg firmware "$firmware" --arg acc "$accelerator" --arg cpu "$cpu" \
        --arg reason "$reason" --argjson include "$has_reason" '
        .target.boot_mode=$boot | .vm.firmware=$firmware | .vm.accelerator=$acc | .vm.cpu=$cpu |
        if $include then .target.bios_reason=$reason else . end' \
        "$PROJECT/profiles/generic-1/guest.json" > "$file"
    printf '%s\n' "$file"
}

builder_stage_profile() {
    local profile=$1 staged=$ROOT/staged-project
    mkdir -- "$staged"
    CLI_PATH=$staged/build-iso-to-ec2-ami.sh
    cp -- "$CLI" "$CLI_PATH"
    cp -a -- "$PROJECT/lib" "$PROJECT/profiles" "$staged/"
    cp -- "$profile" "$staged/profiles/generic-1/guest.json"
}

builder_write_manifest() {
    local ena_ready=${1:-true} mode=${2:-uefi} vmdk=$RUN_DIR/image.vmdk
    mkdir -p -- "$RUN_DIR"
    printf 'mock streamOptimized vmdk\n' > "$vmdk"
    jq -n --arg vmdk "$vmdk" --arg sha "$(builder_digest "$vmdk")" --arg boot "$mode" --argjson ena "$ena_ready" '
        {vmdk_path:$vmdk,sha256:$sha,virtual_size_bytes:17179869184,profile_id:"generic/1",
         arch:"x86_64",boot_mode:$boot,ena_ready:$ena}' > "$RUN_DIR/artifact.json"
    printf '%s\n' "$vmdk"
}

builder_sandbox_setup() {
    command -v bwrap >/dev/null || skip 'bubblewrap is needed for the mock /dev/kvm namespace'
    local profile path fixture
    OS_RELEASE=$ROOT/os-release
    FIRMWARE_SHARE=$ROOT/firmware-share
    printf 'ID=amzn\nVERSION_ID="2023"\n' > "$OS_RELEASE"
    printf 'quiet\n' > "$ROOT/cmdline"
    mkdir -- "$FIRMWARE_SHARE"
    for profile in "${HOST_PROFILE_IDS[@]}"; do
        while IFS= read -r path; do
            [[ $path == /usr/share/* ]] || continue
            fixture=$FIRMWARE_SHARE/${path#/usr/share/}
            mkdir -p -- "$(dirname -- "$fixture")"
            printf 'simulated distro firmware package file\n' > "$fixture"
        done < <(jq -r '.paths | .ovmf_code[], .ovmf_vars[]' "$PROJECT/profiles/${profile/\//-}/host.json")
    done
    SANDBOX=(bwrap --unshare-user --ro-bind / / --dev /dev --dev-bind /dev/null /dev/kvm --proc /proc
             --ro-bind "$ROOT/cmdline" /proc/cmdline)
    # Automated builds snapshot the config in /tmp. Mask it before restoring
    # the private fixture and probe the exact namespace the test will use.
    if [[ ${1:-} == automation ]]; then SANDBOX+=(--tmpfs /tmp); fi
    SANDBOX+=(--bind "$ROOT" "$ROOT" --ro-bind "$OS_RELEASE" "$(realpath /etc/os-release)"
              --ro-bind "$FIRMWARE_SHARE" /usr/share)
    if ! builder_execute "${SANDBOX[@]}" /bin/sh -c 'test -c /dev/kvm && test -w /dev/kvm && grep -qx ID=amzn /etc/os-release'; then
        skip 'bubblewrap cannot bind the test-only character device and OS identity'
    fi
    builder_execute "${SANDBOX[@]}" test -x "$ROOT/bin/qemu-system-x86_64"
}

builder_automation_sandbox_setup() {
    builder_sandbox_setup automation
}

builder_sandbox_cli() {
    local command=$1
    shift
    MOCK_SCENARIO=mock-kvm builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" "$command" --config "$CONFIG" "$@"
}

builder_check_host() {
    MOCK_SCENARIO=mock-kvm builder_execute "${SANDBOX[@]}" bash "$CLI_PATH" host-check \
        --host-profile "${1:-$HOST_PROFILE_ID}"
}

builder_accepted_evidence() {
    jq -n --arg challenge "$1" '
        {schema:1,challenge:$challenge,profile_id:"generic/1",os_id:"test-linux",os_version:"1",kernel_release:"test-kernel",
         architecture:"x86_64",boot_mode:"uefi",esp_fallback:true,ena_ready:true,nvme_ready:true,cloud_init_ready:false,
         selinux_mode:"Permissive",selinux_autorelabel_pending:false,root_uuid:"01234567-89ab-cdef-0123-456789abcdef"}'
}
