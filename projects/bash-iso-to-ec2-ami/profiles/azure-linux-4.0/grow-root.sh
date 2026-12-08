#!/usr/bin/env bash

# Purpose: Expand the Azure Linux image root partition, PV, LV and ext4 filesystem.
# Prerequisites: A writable root, the Azure profile layout, growpart, LVM2, util-linux, e2fsprogs and jq.
# Usage examples: systemctl start iso-ami-grow-root.service
# Known limitations: Supports only the Azure installer layout with a final GPT partition and one linear root PV.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C

fail() { printf 'grow-root: %s\n' "$*" >&2; exit 1; }
(( $# == 0 && EUID == 0 )) || fail 'run without arguments as root'

# Preparation and proof boots must preserve their input layout.
serial=/sys/class/dmi/id/product_serial
if [[ -r $serial ]]; then
    identity=$(< "$serial")
    case "$identity" in
        isoami-prepare-*|isoami-validation-*) exit 0 ;;
    esac
fi

exec {lock}>/run/lock/iso-ami-grow-root.lock
flock -n "$lock" || fail 'another root growth operation is running'
volume=/dev/vg_azl/lv_root
mounted=$(findmnt -nro SOURCE,FSTYPE,OPTIONS --mountpoint /) || fail 'cannot identify the root filesystem'
read -r root_source filesystem options extra <<< "$mounted"
[[ $mounted != *$'\n'* && -z $extra && $root_source == /dev/* && $filesystem == ext4 &&
    ,$options, == *,rw,* ]] ||
    fail 'the mounted root is not a writable ext4 filesystem'
mounted_device=$(realpath -e -- "$root_source") || fail 'cannot resolve the mounted root device'
expected_device=$(realpath -e -- "$volume") || fail 'cannot resolve the Azure logical volume'
[[ $mounted_device == "$expected_device" ]] ||
    fail 'the mounted root is not the writable Azure ext4 logical volume'

segments=$(lvs --segments --noheadings --options segtype -- "$volume") ||
    fail 'cannot inspect the root logical volume segments'
awk 'NF != 1 || $1 != "linear" { exit 1 } END { if (NR == 0) exit 1 }' <<< "$segments" ||
    fail 'the root logical volume is not linear'

pv_report=$(pvs --reportformat json --options pv_name,vg_name --select 'vg_name=vg_azl') ||
    fail 'cannot identify the root volume group physical volume'
pv=$(jq -er '
    [.report[].pv[]] | select(length == 1 and .[0].vg_name == "vg_azl")
    | .[0].pv_name | select(test("^/dev/[A-Za-z0-9]+$"))
' <<< "$pv_report") || fail 'the root volume group does not have exactly one direct physical volume'

parent=$(lsblk -dnro PKNAME -- "$pv") || fail 'cannot identify the parent of the root physical volume'
[[ $parent =~ ^(nvme[0-9]+n[0-9]+|x?vd[a-z]+|sd[a-z]+)$ ]] || fail 'unsupported root disk device'
disk="/dev/$parent"
layout=$(lsblk --json --list --output PATH,TYPE,PKNAME,START,RO,PTTYPE,PARTUUID -- "$disk") ||
    fail 'cannot inspect the root disk layout'
identity=$(jq -er --arg disk "$disk" --arg parent "$parent" --arg pv "$pv" '
    .blockdevices as $devices
    | select(any($devices[]; .path == $disk and .type == "disk" and .ro == false and .pttype == "gpt"))
    | [$devices[] | select(.type == "part" and .pkname == $parent)]
    | select(length > 0 and all(.[]; (.start | type) == "number"))
    | max_by(.start)
    | select(.path == $pv and .ro == false)
    | .partuuid | select(test("^[A-Fa-f0-9]{8}(-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}$"))
' <<< "$layout") || fail 'the root physical volume is not the final writable GPT partition'
partition_file="/sys/class/block/${pv##*/}/partition"
[[ -r $partition_file ]] || fail 'cannot read the root partition number'
partition=$(< "$partition_file")
[[ $partition =~ ^[1-9][0-9]{0,4}$ ]] || fail 'invalid root partition number'

partition_size() {
    local size
    size=$(blockdev --getsize64 "$pv") || fail 'cannot read the root partition size'
    [[ $size =~ ^[1-9][0-9]{0,15}$ ]] || fail 'invalid root partition size'
    printf '%s\n' "$size"
}

state=/var/lib/iso-ami
pending="$state/azure-root-growth.pending"
[[ -d $state && ! -L $state && ! -L $pending ]] || fail 'unsafe root growth state path'
current_size=$(partition_size)
if [[ -e $pending ]]; then
    [[ -f $pending ]] || fail 'unsafe pending root growth file'
    IFS=' ' read -r saved_identity original_size extra < "$pending"
    [[ $saved_identity == "$identity" && $original_size =~ ^[1-9][0-9]{0,15}$ && -z $extra &&
        $current_size -ge $original_size ]] || fail 'pending growth does not match this root partition'
else
    status=0
    plan=$(growpart --dry-run "$disk" "$partition" 2>&1) || status=$?
    if [[ $status == 1 && $plan == NOCHANGE:* ]]; then
        printf '%s\n' "$plan"
        exit 0
    fi
    if (( status != 0 )); then
        printf '%s\n' "$plan" >&2
        fail 'could not plan root partition growth'
    fi
    # Persist intent before the first partition edit. A later boot can finish
    # an interrupted operation without taking free VG extents on normal boots.
    original_size=$current_size
    temporary=$(mktemp -- "$state/.root-growth.XXXXXXXX")
    trap 'rm -f -- "$temporary"' EXIT
    printf '%s %s\n' "$identity" "$original_size" > "$temporary"
    mv -T -- "$temporary" "$pending"
    sync -f -- "$pending"
fi
if [[ $current_size == "$original_size" ]]; then
    growpart "$disk" "$partition" || fail 'could not grow the root partition'
    current_size=$(partition_size)
    (( current_size > original_size )) || fail 'the kernel did not observe the grown root partition'
fi
pvresize -- "$pv" || fail 'could not resize the root physical volume'
free_extents=$(vgs --noheadings --options vg_free_count -- vg_azl) ||
    fail 'cannot inspect free root volume group extents'
[[ $free_extents =~ ^[[:space:]]*([0-9]+)[[:space:]]*$ ]] || fail 'invalid volume group extent count'
if [[ ${BASH_REMATCH[1]} != 0 ]]; then
    lvextend --yes --extents +100%FREE -- "$volume" || fail 'could not extend the root logical volume'
fi
# A retry may start after the LV grew but before its filesystem did.
resize2fs "$volume" || fail 'could not resize the root filesystem'
rm -- "$pending"
sync -f -- "$state"
