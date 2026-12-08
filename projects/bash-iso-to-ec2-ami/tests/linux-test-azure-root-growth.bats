#!/usr/bin/env bats
# Purpose: Check Azure root disk expansion, device selection and retries.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq and bubblewrap.
# Usage examples: bats tests/linux-test-azure-root-growth.bats
# Known limitations: Uses authored storage command fixtures without real block devices.
# AI generation info: OpenAI Codex, 2026-12-08.

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    command -v bwrap >/dev/null || skip 'bubblewrap is required for isolated storage tests'
    fixture="$BATS_TEST_TMPDIR/storage"
    project=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    mkdir -p -- "$fixture"/{bin,dev/mapper,dev/vg_azl,run/lock,sys/class/block/nvme0n1p3,sys/class/dmi/id,state}
    mkdir -p -- "$fixture/root"/{dev,etc,fixture,proc,run,sys,usr,var/lib/iso-ami}
    local name
    for name in bin lib lib64; do
        ln -s -- "usr/$name" "$fixture/root/$name"
    done
    cp -- "$project/profiles/azure-linux-4.0/grow-root.sh" "$fixture/"
    touch -- "$fixture/dev/dm-0" "$fixture/dev/dm-1" "$fixture/calls"
    ln -s -- ../dm-0 "$fixture/dev/vg_azl/lv_root"
    ln -s -- ../dm-0 "$fixture/dev/mapper/vg_azl-lv_root"
    printf '3\n' > "$fixture/sys/class/block/nvme0n1p3/partition"
    printf '3221225472\n' > "$fixture/partition-size"
    printf '1200\n' > "$fixture/extents"
    cat > "$fixture/layout.json" <<'JSON'
{"blockdevices":[
  {"path":"/dev/nvme0n1","type":"disk","pkname":null,"start":null,"ro":false,"pttype":"gpt"},
  {"path":"/dev/nvme0n1p1","type":"part","pkname":"nvme0n1","start":2048,"ro":false,"pttype":"gpt"},
  {"path":"/dev/nvme0n1p2","type":"part","pkname":"nvme0n1","start":4096,"ro":false,"pttype":"gpt"},
  {"path":"/dev/nvme0n1p3","type":"part","pkname":"nvme0n1","start":8192,"ro":false,"pttype":"gpt","partuuid":"12345678-abcd-1234-abcd-123456789abc"},
  {"path":"/dev/dm-0","type":"lvm","pkname":"nvme0n1p3","start":null,"ro":false,"pttype":null},
  {"path":"/dev/dm-1","type":"lvm","pkname":"nvme0n1p3","start":null,"ro":false,"pttype":null}
]}
JSON
    cat > "$fixture/pvs.json" <<'JSON'
{"report":[{"pv":[{"pv_name":"/dev/nvme0n1p3","vg_name":"vg_azl"}]}]}
JSON
    cat > "$fixture/bin/storage-command" <<'MOCK'
#!/usr/bin/env bash
set -eu
command=${0##*/}
case "$command" in
    findmnt) printf '%s\n' "${ROOT_SOURCE:-/dev/mapper/vg_azl-lv_root} ext4 rw,relatime" ;;
    lvs) printf '  linear\n  linear\n' ;;
    pvs) cat "$STORAGE_FIXTURE/pvs.json" ;;
    lsblk)
        if [[ $1 == -dnro ]]; then printf 'nvme0n1\n'; else cat "$STORAGE_FIXTURE/layout.json"; fi
        ;;
    blockdev) cat "$STORAGE_FIXTURE/partition-size" ;;
    vgs) cat "$STORAGE_FIXTURE/extents" ;;
    growpart|pvresize|lvextend|resize2fs)
        printf '%s %s\n' "$command" "$*" >> "$STORAGE_FIXTURE/calls"
        case "$command" in
            growpart)
                if [[ $1 == --dry-run ]]; then
                    if [[ $GROW_SCENARIO == no-space ]]; then printf 'NOCHANGE: reached disk boundary\n'; exit 1; fi
                    printf 'CHANGE: synthetic available space\n'
                    exit 0
                fi
                if [[ $GROW_SCENARIO == error ]]; then printf 'FAILED: synthetic I/O failure\n'; exit 2; fi
                printf 'CHANGED: grew partition on EBS device fixture\n'
                if [[ $GROW_SCENARIO != stale-size ]]; then
                    printf '6442450944\n' > "$STORAGE_FIXTURE/partition-size"
                fi
                ;;
            lvextend) printf '0\n' > "$STORAGE_FIXTURE/extents" ;;
            resize2fs) [[ $GROW_SCENARIO != interrupted ]] ;;
        esac
        ;;
esac
MOCK
    chmod 0755 -- "$fixture/bin/storage-command"
    for name in findmnt lvs pvs lsblk blockdev vgs growpart pvresize lvextend resize2fs; do
        ln -s -- storage-command "$fixture/bin/$name"
    done
    # shellcheck disable=SC2016
    storage_namespace bash -c '[[ $EUID == 0 ]]' || skip 'bubblewrap user namespace is unavailable'
}

storage_namespace() {
    bwrap --unshare-user --uid 0 --gid 0 --die-with-parent --ro-bind "$fixture/root" / \
        --ro-bind /usr /usr --ro-bind /etc /etc --proc /proc --dev /dev \
        --ro-bind "$fixture/dev/mapper" /dev/mapper --ro-bind "$fixture/dev/vg_azl" /dev/vg_azl \
        --ro-bind "$fixture/dev/dm-0" /dev/dm-0 --ro-bind "$fixture/dev/dm-1" /dev/dm-1 \
        --ro-bind "$fixture/sys" /sys --bind "$fixture/run" /run \
        --bind "$fixture/state" /var/lib/iso-ami \
        --bind "$fixture" /fixture --setenv PATH /fixture/bin:/usr/bin --setenv STORAGE_FIXTURE /fixture \
        --setenv GROW_SCENARIO "${GROW_SCENARIO:-success}" --setenv ROOT_SOURCE "${ROOT_SOURCE:-}" "$@"
}

grow_root() {
    storage_namespace bash /fixture/grow-root.sh
}

# bats test_tags=regression,linux,azure-linux,root-growth
function test_azure_root_grows_gpt_pv_lv_and_ext4_in_order { #@test
    run --separate-stderr grow_root
    [[ $status == 0 ]]
    [[ $(cat "$fixture/calls") == $'growpart --dry-run /dev/nvme0n1 3\ngrowpart /dev/nvme0n1 3\npvresize -- /dev/nvme0n1p3\nlvextend --yes --extents +100%FREE -- /dev/vg_azl/lv_root\nresize2fs /dev/vg_azl/lv_root' ]]
    [[ $(< "$fixture/extents") == 0 && ! -e $fixture/state/azure-root-growth.pending ]]
}

# bats test_tags=regression,linux,azure-linux,root-growth
function test_azure_root_retries_ext4_after_partition_and_lv_already_grew { #@test
    GROW_SCENARIO=interrupted run --separate-stderr grow_root
    [[ $status != 0 && $stderr == *'could not resize the root filesystem'* && $(< "$fixture/extents") == 0 ]]
    [[ $(< "$fixture/state/azure-root-growth.pending") == '12345678-abcd-1234-abcd-123456789abc 3221225472' ]]
    : > "$fixture/calls"
    GROW_SCENARIO=no-space run --separate-stderr grow_root
    [[ $status == 0 && ! -e $fixture/state/azure-root-growth.pending ]]
    [[ $(cat "$fixture/calls") == $'pvresize -- /dev/nvme0n1p3\nresize2fs /dev/vg_azl/lv_root' ]]

    # Later normal boots preserve spare LVM extents, even if space was freed.
    : > "$fixture/calls"
    printf '42\n' > "$fixture/extents"
    GROW_SCENARIO=no-space run --separate-stderr grow_root
    [[ $status == 0 && $output == NOCHANGE:* && $(< "$fixture/extents") == 42 ]]
    [[ $(cat "$fixture/calls") == 'growpart --dry-run /dev/nvme0n1 3' ]]
}

# bats test_tags=regression,linux,azure-linux,root-growth
function test_azure_root_rejects_different_root_multiple_pvs_and_nonfinal_partition { #@test
    ROOT_SOURCE=/dev/dm-1 run --separate-stderr grow_root
    [[ $status != 0 && $stderr == *'not the writable Azure ext4 logical volume'* && ! -s $fixture/calls ]]
    cp -- "$fixture/pvs.json" "$fixture/pvs-original.json"
    jq '.report[0].pv += [{pv_name:"/dev/nvme1n1p1",vg_name:"vg_azl"}]' \
        "$fixture/pvs-original.json" > "$fixture/pvs.json"
    run --separate-stderr grow_root
    [[ $status != 0 && $stderr == *'exactly one direct physical volume'* && ! -s $fixture/calls ]]
    mv -- "$fixture/pvs-original.json" "$fixture/pvs.json"
    mv -- "$fixture/layout.json" "$fixture/layout-original.json"
    jq '.blockdevices[1].start = 10240' "$fixture/layout-original.json" > "$fixture/layout.json"
    run --separate-stderr grow_root
    [[ $status != 0 && $stderr == *'not the final writable GPT partition'* && ! -s $fixture/calls ]]
}

# bats test_tags=regression,linux,azure-linux,root-growth
function test_azure_root_refuses_lvm_changes_if_partition_growth_fails { #@test
    GROW_SCENARIO=error run --separate-stderr grow_root
    [[ $status != 0 && $stderr == *'could not grow the root partition'* ]]
    [[ $(cat "$fixture/calls") == $'growpart --dry-run /dev/nvme0n1 3\ngrowpart /dev/nvme0n1 3' ]]
    : > "$fixture/calls"
    GROW_SCENARIO=stale-size run --separate-stderr grow_root
    [[ $status != 0 && $stderr == *'kernel did not observe the grown root partition'* ]]
    [[ $(cat "$fixture/calls") == 'growpart /dev/nvme0n1 3' ]]
}

# bats test_tags=regression,linux,azure-linux,root-growth
function test_azure_root_skips_validation_and_preparation_boots { #@test
    local phase
    for phase in validation prepare; do
        printf 'isoami-%s-00000000-0000-0000-0000-000000000000\n' "$phase" > "$fixture/sys/class/dmi/id/product_serial"
        run --separate-stderr grow_root
        [[ $status == 0 && ! -e $fixture/run/lock/iso-ami-grow-root.lock && ! -s $fixture/calls ]]
    done
}
