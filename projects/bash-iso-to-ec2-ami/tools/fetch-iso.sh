#!/usr/bin/env bash

# Purpose: Fetch the approved ISO using a signed vendor checksum or a pinned publisher SHA-512.
# Prerequisites: Bash, jq and profile trust data. Signed metadata needs gpg. Network retrieval needs curl, and Metalink needs Python 3.9+.
# Usage examples: tools/fetch-iso.sh --profile azure-linux/4.0 --check-source
# Known limitations: A publisher checksum pin identifies exact bytes without proving a detached signature.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C
umask 077

usage() {
    printf '%s\n' 'Usage: tools/fetch-iso.sh --profile OS/VERSION (--check-source | --output FILE)' \
        '                          [--variant NAME] [--checksum FILE [--signature FILE]]' \
        'Use --signature with detached signatures and --checksum alone with clear-signed metadata.' \
        'Publisher SHA-512 profiles verify both pinned checksums without accepting local checksum inputs.' \
        'Try the configured or vendor-advertised Metalink before downloading from the direct URL.'
}

fail() { printf 'fetch-iso: %s\n' "$*" >&2; exit 1; }

profile='' variant='' output='' checksum_file='' signature_file=''
check_source=false
while (( $# )); do
    case "$1" in
        --profile|--variant|--output|--checksum|--signature)
            (( $# >= 2 )) || fail "$1 requires a value"
            [[ -n $2 ]] || fail "$1 requires a value"
            case "$1" in
                --profile) [[ -z $profile ]] || fail 'duplicate --profile'; profile=$2 ;;
                --variant) [[ -z $variant ]] || fail 'duplicate --variant'; variant=$2 ;;
                --output) [[ -z $output ]] || fail 'duplicate --output'; output=$2 ;;
                --checksum) [[ -z $checksum_file ]] || fail 'duplicate --checksum'; checksum_file=$2 ;;
                --signature) [[ -z $signature_file ]] || fail 'duplicate --signature'; signature_file=$2 ;;
            esac
            shift 2 ;;
        --check-source) [[ $check_source == false ]] || fail 'duplicate --check-source'; check_source=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "unknown argument: $1" ;;
    esac
done
[[ $profile =~ ^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9._-]*$ ]] || fail 'supply --profile OS/VERSION'
[[ -z $variant || $variant =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail 'invalid ISO variant name'
if [[ $check_source == true ]]; then
    [[ -z $output ]] || fail 'select either --check-source or --output'
else
    [[ -n $output && $output != *$'\n'* && $output != *$'\r'* ]] || fail 'supply a regular output path'
fi
for command in jq realpath stat sha256sum; do
    command -v "$command" >/dev/null || fail "$command is required"
done
project=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
expected_dir="$project/profiles/${profile/\//-}"
dir=$(realpath -e -- "$expected_dir") || fail 'profile does not exist'
document="$dir/guest.json"
[[ $dir == "$expected_dir" && -f $document && -r $document && ! -L $document ]] || fail 'invalid profile path'
[[ $(jq -er '.id' "$document") == "$profile" ]] || fail 'profile identifier mismatch'
media=$(jq -cer --arg variant "$variant" '
    .media
    | if $variant == "" or .variant == $variant then .
      else .alternates[$variant] | select(.variant == $variant) end
    | select(type == "object")
' "$document") || fail 'profile does not declare the selected ISO variant'
field() { jq -er "$1" <<< "$media" || fail 'profile does not declare ISO acquisition data'; }
variant=$(field '.variant // "" | strings')
expected=$(field '.sha256 | strings')
source_url=$(field '.source_url | strings')
checksum_url=$(field '.verification.checksum_url | strings')
format=$(field '.verification.format // "detached" | select(IN("detached","clearsigned","publisher-sha512"))')
filename=$(field '.verification.filename | strings')
size=$(field '.verification.size_bytes // 0 | numbers | select(. == floor)')
max_size=$(field '.verification.max_size_bytes // .verification.size_bytes | numbers | select(. == floor)')
metalink_url=$(field '.verification.metalink_url // "" | strings')
metalink_hosts=$(field '.verification.metalink_mirror_hosts // [] | select(type == "array" and length <= 32 and all(.[]; type == "string"))')
[[ $expected =~ ^[0-9a-f]{64}$ &&
   $filename =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*\.iso$ && $size =~ ^(0|[1-9][0-9]{0,12})$ &&
   $max_size =~ ^[1-9][0-9]{0,12}$ ]] || fail 'invalid profile ISO verification data'
(( size <= max_size )) || fail 'invalid profile ISO size limit'
urls=("$source_url" "$checksum_url")
expected_sha512='' fingerprint='' signature_source=''
if [[ $format == publisher-sha512 ]]; then
    expected_sha512=$(field '.sha512 | strings')
    [[ $expected_sha512 =~ ^[0-9a-f]{128}$ && $size != 0 ]] || fail 'invalid publisher SHA-512 or ISO size'
    [[ -z $checksum_file && -z $signature_file ]] || fail 'publisher SHA-512 does not take --checksum or --signature'
    command -v sha512sum >/dev/null || fail 'sha512sum is required'
else
    command -v gpg >/dev/null || fail 'gpg is required'
    key_file=$(field '.verification.key_file | strings')
    fingerprint=$(field '.verification.key_fingerprint | strings')
    [[ $fingerprint =~ ^[0-9A-F]{40}$ ]] || fail 'invalid profile signing key fingerprint'
    [[ $key_file != /* ]] || fail 'signing key path must be relative to the profile'
    key_path=$(realpath -e -- "$dir/$key_file") || fail 'signing key is missing'
    [[ $key_path == "$dir/"* && -f $key_path && -r $key_path ]] || fail 'invalid signing key path'
    if [[ $format == detached ]]; then
        signature_url=$(field '.verification.signature_url | strings')
        urls+=("$signature_url")
        if [[ -n $checksum_file || -n $signature_file ]]; then
            [[ -f $checksum_file && -r $checksum_file && ! -L $checksum_file &&
               -f $signature_file && -r $signature_file && ! -L $signature_file ]] ||
                fail 'supply both readable local --checksum and --signature files'
        fi
    else
        [[ -z $signature_file ]] || fail 'clear-signed checksum does not take --signature'
        if [[ -n $checksum_file ]]; then
            [[ -f $checksum_file && -r $checksum_file && ! -L $checksum_file ]] ||
                fail 'supply a readable local clear-signed --checksum file'
        fi
    fi
fi
for url in "${urls[@]}"; do
    [[ $url =~ ^https://[^[:space:]@]+$ ]] || fail 'profile URLs must use HTTPS'
done

fetch() {
    local url=$1 destination=$2 max_size=$3 max_seconds=$4 redirects=${5:-8} retries=${6:-2}
    command -v curl >/dev/null || fail 'curl is required for network acquisition'
    curl -q --globoff --fail --silent --show-error --location --max-redirs "$redirects" \
        --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 20 \
        --retry "$retries" --max-time "$max_seconds" --max-filesize "$max_size" \
        --output "$destination" --write-out '%{url_effective}' -- "$url"
}

work=$(mktemp -d)
stage=''
cleanup() {
    rm -rf -- "$work"
    [[ -z $stage ]] || rm -rf -- "$stage"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ $format == publisher-sha512 ]]; then
    result=publisher-checksum-pinned
    checksum_source=$checksum_url
else
    result=signed-source-verified
    mkdir -m 0700 -- "$work/gpg"
    gpg_args=(--no-options --batch --no-tty --homedir "$work/gpg" --no-autostart --no-auto-key-retrieve --no-auto-key-import)
    key_list=$(gpg "${gpg_args[@]}" --with-colons --show-keys -- "$key_path") || fail 'unable to inspect signing key'
    awk -F: -v fingerprint="$fingerprint" '
        $1 == "pub" { pubs++; primary=1; next }
        $1 == "fpr" && primary { matching += ($10 == fingerprint); primary=0 }
        END { exit !(pubs == 1 && matching == 1) }
    ' <<< "$key_list" || fail 'signing key does not match the single pinned primary fingerprint'
    gpg "${gpg_args[@]}" --dearmor --output "$work/vendor.gpg" -- "$key_path" || fail 'unable to prepare signing keyring'

    check_metadata_size() {
        local bytes
        bytes=$(stat -c %s -- "$1") || fail 'unable to read verification files'
        (( bytes > 0 && bytes <= 65536 )) || fail 'invalid verification file size'
    }

    if [[ -n $checksum_file ]]; then
        check_metadata_size "$checksum_file"
        cp -- "$checksum_file" "$work/checksum"
        checksum_source=local
    else
        checksum_source=$(fetch "$checksum_url" "$work/checksum" 65536 120) || fail 'unable to obtain vendor checksum'
    fi
    check_metadata_size "$work/checksum"
    verify_args=(--no-default-keyring --keyring "$work/vendor.gpg" --status-fd 1)
    if [[ $format == clearsigned ]]; then
        IFS= read -r first < "$work/checksum" || fail 'unable to read clear-signed checksum'
        [[ ${first%$'\r'} == '-----BEGIN PGP SIGNED MESSAGE-----' ]] ||
            fail 'expected a clear-signed vendor checksum'
        plain_checksum="$work/checksum.txt"
        signature_source=$checksum_source
        status=$(gpg "${gpg_args[@]}" "${verify_args[@]}" --output "$plain_checksum" \
            --decrypt -- "$work/checksum") || fail 'vendor checksum signature is invalid'
        check_metadata_size "$plain_checksum"
    else
        if [[ -n $signature_file ]]; then
            check_metadata_size "$signature_file"
            cp -- "$signature_file" "$work/signature"
            signature_source=local
        else
            signature_source=$(fetch "$signature_url" "$work/signature" 65536 120) ||
                fail 'unable to obtain vendor signature'
        fi
        check_metadata_size "$work/signature"
        plain_checksum="$work/checksum"
        status=$(gpg "${gpg_args[@]}" "${verify_args[@]}" --verify -- "$work/signature" "$plain_checksum") ||
            fail 'vendor checksum signature is invalid'
    fi
    awk -v fingerprint="$fingerprint" '
        $1 == "[GNUPG:]" && $2 == "VALIDSIG" { instances++; matching += ($3 == fingerprint || (NF >= 12 && $NF == fingerprint)) }
        $1 == "[GNUPG:]" && $2 ~ /^(EXPKEYSIG|EXPSIG|REVKEYSIG|KEYEXPIRED|SIGEXPIRED|BADSIG|ERRSIG|NO_PUBKEY)$/ { invalid=1 }
        END { exit !(instances == 1 && matching == 1 && !invalid) }
    ' <<< "$status" || fail 'vendor checksum signature does not match the approved key'
    vendor_pin=$(awk -v filename="$filename" -v format="$format" '
        { sub(/\r$/, ""); if ($0 == "") next }
        length($1) == 64 && $1 ~ /^[[:xdigit:]]+$/ && NF == 2 {
            name=$2
            sub(/^\*/, "", name)
            if (name == filename) {
                matching++; digest=tolower($1); next
            }
            if (format == "clearsigned" && name ~ /^[a-zA-Z0-9][a-zA-Z0-9._-]*\.iso$/) next
        }
        { invalid=1 }
        END { if (matching != 1 || invalid) exit 1; print digest }
    ' "$plain_checksum") || fail 'signed checksum must contain one digest for the pinned ISO filename'
    [[ $vendor_pin == "$expected" ]] || fail 'vendor ISO pin changed; review the new media and update the profile first'
fi

verify_iso() {
    local input=$1 expected_size=${2:-$size} bytes hash
    [[ -f $input && -r $input && ! -L $input ]] || fail 'ISO must be a readable regular file, without symlinks'
    bytes=$(stat -c %s -- "$input") || fail 'unable to read the ISO size'
    if (( expected_size > 0 )); then
        [[ $bytes == "$expected_size" ]] || fail "ISO size mismatch (expected $expected_size bytes)"
    fi
    (( bytes > 0 && bytes <= max_size )) || fail 'ISO exceeds the configured size limit or is empty'
    hash=$(sha256sum < "$input") || fail 'unable to hash the ISO'
    [[ ${hash%% *} == "$expected" ]] || fail 'ISO SHA-256 mismatch'
    if [[ -n $expected_sha512 ]]; then
        hash=$(sha512sum < "$input") || fail 'unable to hash the ISO with SHA-512'
        [[ ${hash%% *} == "$expected_sha512" ]] || fail 'ISO SHA-512 mismatch'
    fi
}

fetch_metalink() {
    local parser="$project/tools/iso-metalink.py" transfer_limit=$1 descriptor_url="$metalink_url"
    local origin='' descriptor candidates mirror mirror_size mirror_limit
    local -a digests=(--sha256 "$expected")
    if [[ -n $expected_sha512 ]]; then digests+=(--sha512 "$expected_sha512"); fi
    command -v python3 >/dev/null && [[ -f $parser ]] || return 1
    if [[ -z $descriptor_url ]]; then
        origin=$(curl -q --globoff --fail --silent --head --location --max-redirs 8 \
            --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 15 \
            --dump-header "$work/iso-headers" --output /dev/null --write-out '%{url_effective}' -- "$source_url") ||
            return 1
        candidates=$(python3 "$parser" discover "$work/iso-headers" --origin "$source_url" \
            --effective-url "$origin" --hosts "$metalink_hosts") || return 1
        descriptor_url=$(jq -er '.[0] // empty' <<< "$candidates") || return 1
    fi

    metalink_source=$descriptor_url
    [[ $descriptor_url =~ ^https://[^[:space:]@]+$ ]] || return 1
    # Descriptor and mirror URLs have no redirect allowance. The vendor's
    # direct URL and its HTTPS redirect chain remain the fallback.
    descriptor=$(fetch "$descriptor_url" "$work/iso-metalink.xml" 2097152 30 0 0) || return 1
    candidates=$(python3 "$parser" extract "$work/iso-metalink.xml" --origin "$source_url" \
        --metadata-url "$descriptor" --effective-url "$origin" --hosts "$metalink_hosts" \
        --filename "$filename" "${digests[@]}" --size "$size" --limit "$transfer_limit") || return 1
    mirror_size=$(jq -er '.size_bytes // 0' <<< "$candidates") || return 1
    if (( mirror_size == 0 )); then mirror_size=$size; fi
    jq -er '.urls[]' <<< "$candidates" > "$work/iso-mirrors" || return 1
    mirror_limit=$transfer_limit
    if (( mirror_size > 0 )); then mirror_limit=$mirror_size; fi
    while IFS= read -r mirror; do
        if effective_source=$(fetch "$mirror" "$stage/install.iso" "$mirror_limit" 3600 0 0) &&
           (verify_iso "$stage/install.iso" "$mirror_size"); then
            return 0
        fi
        rm -f -- "$stage/install.iso" || fail 'unable to clear a failed mirror download'
    done < "$work/iso-mirrors"
    return 1
}

effective_source=''
download_transport=''
metalink_source=''
verified_size=$size
if [[ $check_source == false ]]; then
    output_dir=$(realpath -e -- "$(dirname -- "$output")") || fail 'create the output directory first'
    [[ -d $output_dir ]] || fail 'output parent must be a directory'
    output_name=$(basename -- "$output")
    [[ $output_name != '.' && $output_name != '..' && $output_name != '/' ]] || fail 'invalid output basename'
    output="$output_dir/$output_name"
    if [[ -e $output || -L $output ]]; then
        verify_iso "$output"
        result=existing-verified
    else
        free=$(df -B1 --output=avail -- "$output_dir" | awk 'NR == 2 {print $1}') || fail 'unable to check free space'
        [[ $free =~ ^[0-9]{1,18}$ ]] || fail 'unable to check free space'
        (( free > 0 && free >= size )) || fail 'insufficient free space for ISO download'
        limit=$max_size
        if (( free < limit )); then limit=$free; fi
        stage=$(mktemp -d "$output_dir/.isoami-download.XXXXXXXX")
        if fetch_metalink "$limit"; then
            download_transport=metalink
        else
            if [[ -n $metalink_source ]]; then
                printf '%s\n' 'fetch-iso: Metalink unavailable; trying the vendor direct URL' >&2
            fi
            download_transport=direct
            effective_source=$(fetch "$source_url" "$stage/install.iso" "$limit" 3600) ||
                fail 'unable to obtain the pinned ISO'
            verify_iso "$stage/install.iso"
        fi
        if ln -T -- "$stage/install.iso" "$output"; then
            result=downloaded
        else
            verify_iso "$output"
            result=existing-verified
        fi
    fi
    verified_size=$(stat -c %s -- "$output") || fail 'unable to record the verified ISO size'
fi
jq -n --arg profile "$profile" --arg result "$result" --arg path "$output" \
    --arg source "$source_url" --arg effective_source "$effective_source" --arg checksum_source "$checksum_source" \
    --arg download_transport "$download_transport" --arg metalink_source "$metalink_source" \
    --arg signature_source "$signature_source" --arg hash "$expected" --arg signer "$fingerprint" \
    --arg sha512 "$expected_sha512" --arg variant "$variant" --arg format "$format" \
    --argjson size "$verified_size" '
    {schema_version:1, profile_id:$profile, status:$result, path:($path | select(. != "") // null),
     source_url:$source, effective_source_url:($effective_source | select(. != "") // null),
     download_transport:($download_transport | select(. != "") // null),
     metalink_source_url:($metalink_source | select(. != "") // null),
     checksum_source:$checksum_source, signature_source:$signature_source,
     size_bytes:($size | select(. > 0) // null), sha256:$hash, signer_fingerprint:$signer}
    + if $format == "publisher-sha512" then
        {sha512:$sha512, media_variant:($variant | select(. != "") // null),
         verification_method:"publisher-checksum-pin", signature_source:null, signer_fingerprint:null}
      else {} end'
