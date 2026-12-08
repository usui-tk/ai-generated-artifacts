#!/usr/bin/env bats
# Purpose: Exercise static guest readiness and boot transition behavior.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, Python 3.9+, and jq.
# Usage examples: bats tests/nitro-test-preflight.bats
# Known limitations: Fixtures and intercepted calls leave host boot files untouched.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    guest="$BATS_TEST_TMPDIR/guest"
    previous=6.18.62-1.1.azl4.x86_64
    target=6.18.64-1.1.azl4.x86_64
    grub="$guest/boot/grub2/grub.cfg"
    module_config="$guest/usr/lib/modules/$previous/config"
    preflight="$BATS_TEST_DIRNAME/../guest/nitro_preflight.py"
    probe="$BATS_TEST_DIRNAME/fixtures/nitro_fixture_probe.py"
    status=255 output=''

    mkdir -p -- "$guest/etc" "$guest/boot/grub2" "$guest/boot/efi/EFI/BOOT" "${module_config%/*}"
    printf '%s\n' 'UUID=1abc-ef01 / ext4 defaults 0 1' 'UUID=2aaa-bbbb /boot ext4 defaults 0 2' > "$guest/etc/fstab"
    cat > "$grub" <<GRUB
set default=0
set timeout=2
serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1
terminal_output console serial
terminal_input console serial

menuentry "Azure Linux" {
    search --no-floppy --fs-uuid --set=root 2aaa-bbbb
    linux /vmlinuz-$previous root=UUID=1abc-ef01 console=ttyS0,115200 console=tty0 ro
    initrd /initramfs-$previous.img
}

menuentry "Azure Linux (rescue)" {
    search --no-floppy --fs-uuid --set=root 2aaa-bbbb
    linux /vmlinuz-$previous root=UUID=1abc-ef01 console=ttyS0,115200 console=tty0 ro systemd.unit=rescue.target
    initrd /initramfs-$previous.img
}

menuentry "UEFI Firmware Settings" --id "uefi-firmware" {
    fwsetup
}
GRUB
    cat > "$guest/boot/efi/EFI/BOOT/grub.cfg" <<'GRUB'
search --no-floppy --root-dev-only --fs-uuid --set=dev 2aaa-bbbb
set prefix=($dev)/grub2
export $prefix
configfile $prefix/grub.cfg
GRUB
    printf '%s' 'EFI fixture' > "$guest/boot/efi/EFI/BOOT/BOOTX64.EFI"
    printf '%s' 'kernel fixture' > "$guest/boot/vmlinuz-$previous"
    printf '%s' 'initramfs fixture' > "$guest/boot/initramfs-$previous.img"
    printf '%s\n' 'CONFIG_BLK_DEV_NVME=y' 'CONFIG_NVME_CORE=y' > "$module_config"
}

assess() {
    run --separate-stderr python3 "$preflight" --root "$guest" --kernel-release "$previous"
}

assess_error() {
    local expected=$1
    assess
    [[ $status == 1 ]]
    jq -e --arg expected "$expected" '.errors[0] | contains($expected)' <<< "$output"
}

initramfs_stub() {
    local bin="$BATS_TEST_TMPDIR/bin"
    mkdir -- "$bin"
    export NITRO_MODULES="$BATS_TEST_TMPDIR/modules.txt"
    export NITRO_ENA="$BATS_TEST_TMPDIR/ena.bin"
    export PATH="$bin:$PATH"
    cat > "$bin/lsinitrd" <<'BASH'
#!/usr/bin/env bash
set -eu
case $# in
    1) cat "$NITRO_MODULES" ;;
    3)
        [[ $1 == -f ]]
        cat "$NITRO_ENA"
        ;;
    *) exit 2 ;;
esac
BASH
    chmod +x -- "$bin/lsinitrd"
}

function test_factory_grub_and_builtin_nvme_ready { #@test
    assess
    [[ $status == 0 ]]
    jq -e '.ready == true and .checks.nvme == {controller:"built-in",core:"built-in"}
          and .checks.boot.running_cmdline_checked == false' <<< "$output"
}

function test_fstab_rejects_unstable_secondary_disk_even_if_root_matches { #@test
    local source
    for source in /dev/nvme0n1p1 /dev/vdb /dev/sdb /dev/disk/by-id/old-volume; do
        printf '%s\n' 'UUID=1abc-ef01 / ext4 defaults 0 1' "$source /data ext4 defaults 0 2" > "$guest/etc/fstab"
        assess_error 'non-portable fstab'
    done
}

function test_root_and_serial_checks_fail_closed { #@test
    local options expected
    cp -- "$grub" "$grub.original"
    while IFS='|' read -r options expected; do
        sed "s|root=UUID=1abc-ef01 console=ttyS0,115200 console=tty0|$options|g" "$grub.original" > "$grub"
        assess_error "$expected"
    done <<'CASES'
root=/dev/xvda1 console=ttyS0,115200|stable root=
root=UUID=1abc-ef01 root=UUID=2aaa-bbbb console=ttyS0|exactly one
root=UUID=1abc-ef01 console=tty0|serial console
root=UUID=ffff-0000 console=ttyS0|different roots
CASES
}

function test_rejects_dynamic_boot_default_or_disagreeing_esp { #@test
    cp -- "$grub" "$grub.original"
    sed "s/set default=0/set default=\${saved_entry}/" "$grub.original" > "$grub"
    assess_error 'unsupported GRUB'
    cp -- "$grub.original" "$grub"
    mkdir -- "$guest/boot/efi/EFI/azurelinux"
    printf '%s\n' 'set default=0' > "$guest/boot/efi/EFI/azurelinux/grub.cfg"
    assess_error disagrees
}

function test_modular_nvme_only_uses_the_target_release { #@test
    initramfs_stub
    local modules="usr/lib/modules/$previous/kernel/drivers/nvme/host"
    printf '%s\n' 'CONFIG_BLK_DEV_NVME=m' 'CONFIG_NVME_CORE=m' > "$module_config"
    printf '%s\n' "$modules/nvme.ko.xz" "$modules/nvme-core.ko.xz" > "$NITRO_MODULES"
    assess
    [[ $status == 0 ]]
    jq -e '.ready == true' <<< "$output"
    printf '%s\n' "$modules/nvme.ko.xz" "usr/lib/modules/$target/kernel/drivers/nvme/host/nvme-core.ko.xz" > "$NITRO_MODULES"
    assess_error 'target NVMe core'
}

function test_initramfs_ena_must_match_effective_bytes { #@test
    initramfs_stub
    local digest request
    printf '%s\n' "usr/lib/modules/$previous/extra/ena.ko.xz" > "$NITRO_MODULES"
    printf '%s' 'verified ena.ko' > "$NITRO_ENA"
    digest=$(sha256sum "$NITRO_ENA")
    request=$(jq -n --arg root "$guest" --arg release "$previous" --arg digest "${digest%% *}" \
        '{root:$root,kernel_release:$release,ena:$digest}')
    run --separate-stderr python3 "$probe" assess <<< "$request"
    [[ $status == 0 ]]
    jq -e '.ready == true' <<< "$output"
    printf '%s' 'old ena.ko' > "$NITRO_ENA"
    run --separate-stderr python3 "$probe" assess <<< "$request"
    [[ $status == 0 ]]
    jq -e '.ready == false' <<< "$output"
}

function test_offline_cli_requires_explicit_release_and_reports_exit_status { #@test
    run --separate-stderr python3 "$preflight" --root "$guest"
    [[ $status == 2 ]]
    assess
    [[ $status == 0 ]]
    jq -e '.ready == true' <<< "$output"
}

candidate() {
    local request
    request=$(jq -n --rawfile config "$grub" --arg release "$target" '{config:$config,kernel_release:$release}')
    run --separate-stderr python3 "$probe" candidate <<< "$request"
    [[ $status == 0 ]]
}

transition_fixture() {
    candidate
    candidate_config=$(jq -ec '.candidate' <<< "$output")
    original_config=$(jq -Rsc . "$grub")
    old='{"kernel_sha256":"old"}'
    new='{"kernel_sha256":"new","ena_sha256":"selected"}'
    arguments=$(jq -n --arg target "$target" '{kernel_release:$target,ena_version:"2.18.0",ena_sha256:("d" * 64)}')
    staged=$(jq -n --arg previous "$previous" --arg target "$target" \
        --argjson config "$original_config" --argjson after "$candidate_config" \
        --argjson old "$old" --argjson new "$new" --argjson args "$arguments" '
        {schema:1,status:"staged",previous_release:$previous,target_release:$target,
         previous_config:$config,target_config:$after,previous_evidence:$old,target_evidence:$new,
         ena_version:$args.ena_version,ena_sha256:$args.ena_sha256}')
    checkpoint=$(jq -ec 'del(.target_release,.target_config,.target_evidence) | .status = "checkpointed"' <<< "$staged")
}

transition() {
    local action=$1 selected_state=$2 replies=$3 running_release=${4:-$previous} request
    request=$(jq -n --arg release "$running_release" --argjson state "$selected_state" \
        --argjson responses "$replies" --argjson args "$arguments" \
        '{running_release:$release,state:$state,responses:$responses,arguments:$args}')
    run --separate-stderr python3 "$probe" "$action" <<< "$request"
}

function test_candidate_preserves_old_serial_entry_and_sets_exact_target { #@test
    candidate
    jq -e --arg previous "$previous" --arg target "$target" '
        ([.entries[].release] == [$target,$target,$previous])
        and .entries[2].cmdline == .previous_entries[0].cmdline
    ' <<< "$output"
}

function test_stage_without_valid_target_does_not_change_grub_or_record_state { #@test
    transition_fixture
    local replies
    replies=$(jq -n --argjson config "$original_config" --argjson old "$old" '
        {read_boot_config:[{value:$config}],verify_files:[{value:$old}],
         run:[{value:null}],stage_kernel_image:[{value:null}],build_target:[{error:"bad ENA"}]}')
    transition stage "$checkpoint" "$replies"
    [[ $status == 1 ]]
    jq -e '
        .error.type == "ValueError" and (.error.message | contains("bad ENA"))
        and ([.calls[] | select(.name == "atomic_text" or .name == "write_state")] | length == 0)
    ' <<< "$output"
}

function test_staging_requires_checkpoint_and_refuses_external_boot_edits { #@test
    transition_fixture
    local replies
    replies=$(jq -n --argjson config "$candidate_config" '{read_boot_config:[{value:$config}]}')
    transition stage null "$replies"
    [[ $status == 1 ]]
    jq -e '
        .error.type == "ValueError" and (.error.message | contains("take a checkpoint"))
        and ([.calls[] | select(.name == "run")] | length == 0)
    ' <<< "$output"
    transition stage "$checkpoint" "$replies"
    [[ $status == 1 ]]
    jq -e '
        .error.type == "ValueError" and (.error.message | contains("differs from the checkpoint"))
        and ([.calls[] | select(.name == "run")] | length == 0)
    ' <<< "$output"
}

function test_checkpoint_records_existing_choice_without_boot_mutation { #@test
    transition_fixture
    local replies
    replies=$(jq -n --argjson config "$original_config" --argjson old "$old" \
        '{read_boot_config:[{value:$config}],verify_files:[{value:$old}]}')
    transition checkpoint null "$replies"
    [[ $status == 0 ]]
    jq -e --argjson checkpoint "$checkpoint" '
        .result == $checkpoint and
        ([.calls[] | select(.name == "atomic_text")] | length == 0)
        and [.calls[] | select(.name == "write_state") | .args] == [[$checkpoint]]
    ' <<< "$output"
}

function test_verify_targets_again_before_commit_or_rollback { #@test
    transition_fixture
    local action active selected files replies
    for action in commit rollback; do
        if [[ $action == commit ]]; then
            active=$original_config
            selected=$candidate_config
            files=$(jq -n --argjson old "$old" --argjson new "$new" '[{value:$new},{value:$old}]')
        else
            active=$candidate_config
            selected=$original_config
            files=$(jq -n --argjson old "$old" '[{value:$old}]')
        fi
        replies=$(jq -n --argjson active "$active" --argjson selected "$selected" --argjson files "$files" '
            {read_boot_config:([$active,$active,$active,$selected] | map({value:.})),verify_files:$files}')
        transition "$action" "$staged" "$replies"
        [[ $status == 0 ]]
        jq -e --argjson expected "$selected" '
            [.calls[] | select(.name == "atomic_text") | .args] == [["/boot/grub2/grub.cfg",$expected]]
            and ([.calls[] | select(.name == "write_state")] | length == 1)
        ' <<< "$output"
    done
}

function test_commit_fails_if_kernel_or_old_fallback_was_modified { #@test
    transition_fixture
    local files replies mismatch='{"value":{"kernel_sha256":"different"}}' target_evidence
    target_evidence=$(jq -cn --argjson new "$new" --argjson bad "$mismatch" '[{value:$new},$bad]')
    for files in "[$mismatch]" "$target_evidence"; do
        replies=$(jq -n --argjson config "$original_config" --argjson files "$files" '
            {read_boot_config:[{value:$config},{value:$config}],verify_files:$files}')
        transition commit "$staged" "$replies"
        [[ $status == 1 ]]
        jq -e '
            .error.type == "ValueError"
            and ([.calls[] | select(.name == "atomic_text")] | length == 0)
        ' <<< "$output"
    done
}

function test_confirm_requires_actual_selected_kernel_and_refreshes_evidence { #@test
    transition_fixture
    local replies committed
    committed=$(jq -ec '.status = "committed"' <<< "$staged")
    replies=$(jq -n --argjson config "$candidate_config" --argjson new "$new" '
        {read_boot_config:[{value:$config}],verify_files:[{value:$new}],
         assess:[{value:{ready:true}}],verify_ena:[{value:{module_sha256:"selected"}}]}')
    transition confirm "$committed" "$replies" "$previous"
    [[ $status == 1 ]]
    jq -e --argjson committed "$committed" '
        .error.type == "ValueError" and (.error.message | contains("running kernel"))
        and .state == $committed and ([.calls[] | select(.name == "atomic_text")] | length == 0)
    ' <<< "$output"
    transition confirm "$committed" "$replies" "$target"
    [[ $status == 0 ]]
    jq -e --arg target "$target" '
        ([.calls[] | select(.name == "atomic_text")] | length == 1)
        and .state.confirmed_release == $target
    ' <<< "$output"
}

function test_kernel_transition_uses_python_39_apis_for_os_identity_and_digest { #@test
    local module="$BATS_TEST_DIRNAME/../profiles/azure-linux-4.0/kernel_transition.py"
    run --separate-stderr python3 - "$module" "$BATS_TEST_TMPDIR" <<'PY'
import hashlib
from pathlib import Path
import platform
import runpy
import sys

for obj, name in ((platform, "freedesktop_os_release"), (hashlib, "file_digest")):
    if hasattr(obj, name):
        delattr(obj, name)
module = runpy.run_path(sys.argv[1])
root = Path(sys.argv[2])
primary = root / "primary-os-release"
fallback = root / "fallback-os-release"
fallback.write_text('ID=azurelinux\nVERSION_ID="4.0"\nIGNORED=x\n', encoding="utf-8")
assert module["os_identity"]((primary, fallback)) == {"ID": "azurelinux", "VERSION_ID": "4.0"}
primary.write_text("ID=other\nVERSION_ID=1\n", encoding="utf-8")
assert module["os_identity"]((primary, fallback)) == {"ID": "other", "VERSION_ID": "1"}
data = root / "data"
payload = b"x" * (1024 * 1024 + 1)
data.write_bytes(payload)
# The mock bypasses only the production root-ownership guard.
module["digest"].__globals__["regular"] = lambda candidate: candidate.stat()
assert module["digest"](data) == hashlib.sha256(payload).hexdigest()
PY
    [[ $status == 0 ]]
}
