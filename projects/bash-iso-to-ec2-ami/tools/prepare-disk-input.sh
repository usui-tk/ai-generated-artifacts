#!/usr/bin/env bash
# Purpose: Verify and normalize an approved installed-system archive for local diagnostics.
# Prerequisites: Bash 4.4+, GNU coreutils, jq, Python 3.9+, and qemu-img.
# Usage examples: tools/prepare-disk-input.sh --profile photon-os/5.0 --source FILE --out NEW_DIR
# Known limitations: Uses a publisher checksum pin and produces no AMI publication artifacts.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C
umask 077

usage() {
    printf '%s\n' 'Usage: tools/prepare-disk-input.sh --profile OS/VERSION --source FILE --out NEW_DIR' \
        'Verifies the local archive and writes a standalone disk.qcow2 and source-receipt.json.' \
        'The receipt is for diagnostics. Boot, guest preparation, and AWS publication are separate.'
}

fail() { printf 'prepare-disk-input: %s\n' "$*" >&2; exit 1; }

profile='' source='' output=''
while (( $# )); do
    case "$1" in
        --profile|--source|--out)
            [[ -n ${2:-} ]] || fail "$1 requires a value"
            case "$1" in
                --profile) [[ -z $profile ]] || fail 'duplicate --profile'; profile=$2 ;;
                --source) [[ -z $source ]] || fail 'duplicate --source'; source=$2 ;;
                --out) [[ -z $output ]] || fail 'duplicate --out'; output=$2 ;;
            esac
            shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) fail "unknown argument: $1" ;;
    esac
done
[[ $profile =~ ^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9._-]*$ ]] || fail 'supply --profile OS/VERSION'
[[ -n $source && -n $output ]] || fail 'supply --source and --out'
for value in "$source" "$output"; do
    [[ $value != *$'\n'* && $value != *$'\r'* ]] || fail 'paths must not contain line breaks'
done
for tool in jq python3 qemu-img sha256sum realpath mktemp timeout; do
    command -v "$tool" >/dev/null || fail "$tool is required"
done

project=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
profile_dir="$project/profiles/${profile/\//-}"
document="$profile_dir/disk.json"
[[ $(realpath -e -- "$profile_dir") == "$profile_dir" &&
   -f $document && ! -L $document ]] || fail 'profile does not declare an approved disk archive'
fields=$(jq -ers --arg profile "$profile" '
    select(length == 1) | .[0] |
    select(.schema == 1 and .id == $profile and .architecture == "x86_64") |
    .source | select(.role == "installed-system" and .format == "tar.gz") |
    select([.url, .checksum_url] | all(.[]; type == "string" and test("^https://[^[:space:]@]+$"))) |
    select(.sha512 | type == "string" and test("^[a-f0-9]{128}$")) |
    select(.member.format == "raw" and
           (.member.name | type == "string" and test("^[a-zA-Z0-9][a-zA-Z0-9._-]*\\.raw$"))) |
    select([.size_bytes, .member.size_bytes] |
           all(.[]; type == "number" and . > 0 and . <= 68719476736 and . == floor)) |
    [.url, .checksum_url, .sha512, .size_bytes, .member.name, .member.size_bytes] | @tsv
' "$document") || fail 'invalid disk archive profile'
IFS=$'\t' read -r source_url checksum_url archive_sha archive_bytes raw_member disk_bytes <<< "$fields"

parent=$(realpath -e -- "$(dirname -- "$output")") || fail 'create the output parent directory first'
[[ -d $parent ]] || fail 'output parent must be a directory'
name=$(basename -- "$output")
[[ $name != . && $name != .. && $name != / ]] || fail 'supply a new output directory name'
output="${parent%/}/$name"
[[ $output != "$project" && $output != "$project/"* ]] || fail 'keep disk outputs outside the project'
[[ ! -e $output && ! -L $output ]] || fail 'output directory already exists'
stage=$(mktemp -d "${parent%/}/.disk-intake.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

raw_sha=$(timeout --kill-after=10 1800 python3 -I "$project/tools/disk_input_unpack.py" \
    "$source" "$stage" "$archive_bytes" "$archive_sha" "$raw_member" "$disk_bytes") ||
    fail 'archive verification or extraction failed'
[[ $raw_sha =~ ^[0-9a-f]{64}$ ]] || fail 'invalid extracted disk digest'
timeout --kill-after=10 1800 qemu-img convert -f raw -O qcow2 -S 4k \
    "$stage/source.raw" "$stage/disk.qcow2" || fail 'could not normalize the RAW disk'
info=$(timeout --kill-after=10 120 qemu-img info -f qcow2 --output=json "$stage/disk.qcow2") ||
    fail 'could not read the normalized disk metadata'
jq -e --argjson bytes "$disk_bytes" '
    .format == "qcow2" and ."virtual-size" == $bytes and
    (has("backing-filename") | not) and (has("full-backing-filename") | not) and
    ((."format-specific".data // {}) | (has("data-file") or has("encrypt")) | not)
' <<< "$info" >/dev/null || fail 'normalized disk is not a standalone QCOW2 of the pinned size'
timeout --kill-after=10 1800 qemu-img check -q -f qcow2 "$stage/disk.qcow2" ||
    fail 'QCOW2 integrity check failed'
timeout --kill-after=10 1800 qemu-img compare -q -f raw -F qcow2 "$stage/source.raw" "$stage/disk.qcow2" ||
    fail 'normalized disk does not match the RAW bytes'
qcow_sha=$(timeout --kill-after=10 1800 sha256sum < "$stage/disk.qcow2")
[[ $qcow_sha =~ ^[0-9a-f]{64}[[:space:]] ]] || fail 'could not hash the normalized disk'
qemu_version=$(timeout --kill-after=10 120 qemu-img --version)
rm -f -- "$stage/source.raw"
jq -n --arg profile "$profile" --arg url "$source_url" --arg checksum_url "$checksum_url" \
    --arg archive_sha "$archive_sha" --arg raw_member "$raw_member" --arg raw_sha "$raw_sha" \
    --arg qcow_sha "${qcow_sha%% *}" --arg version "${qemu_version%%$'\n'*}" \
    --argjson archive_bytes "$archive_bytes" --argjson disk_bytes "$disk_bytes" '
    {
        schema: 1, status: "normalized-for-diagnostics", ami_publication_authorized: false,
        profile_id: $profile, architecture: "x86_64",
        source: {role: "installed-system", format: "tar.gz", url: $url,
                 authentication: "publisher-checksum-pin", checksum_url: $checksum_url,
                 size_bytes: $archive_bytes, sha512: $archive_sha},
        member: {name: $raw_member, format: "raw", virtual_size_bytes: $disk_bytes, sha256: $raw_sha},
        disk: {file: "disk.qcow2", format: "qcow2", virtual_size_bytes: $disk_bytes,
               sha256: $qcow_sha, qcow2_check: "passed", raw_content_compare: "equal",
               qemu_img_version: $version}
    }
' > "$stage/source-receipt.json"
chmod 0400 -- "$stage/disk.qcow2" "$stage/source-receipt.json"
mv -T --no-clobber -- "$stage" "$output" || fail 'could not publish the diagnostic output directory'
[[ ! -e $stage ]] || fail 'output directory already exists'
cat -- "$output/source-receipt.json"
