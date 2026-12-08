#!/usr/bin/env bash

# Purpose: Install the signed AWS CLI v2 RPM and locked dependencies offline.
# Prerequisites: Root on Amazon Linux 2023 x86_64 and a signed local RPM fixture set.
# Usage examples: tools/install-host-awscli.sh --fixtures DIRECTORY --apply
# Known limitations: The package set and its manifest must be staged in advance.
# AI generation info: OpenAI Codex, 2026-12-07.

set -Eeuo pipefail
umask 077
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin

usage() {
    printf '%s\n' 'Usage: install-host-awscli.sh --fixtures DIR --apply' \
        'DIR must contain manifest.sha256 and the signed AL2023 awscli-2 RPM plus its local dependency RPMs.' \
        'The installer runs as root on Amazon Linux 2023 x86_64 and installs all RPMs listed in the manifest.'
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

fixtures=''
apply=false
while (( $# > 0 )); do
    case "$1" in
        --fixtures) (( $# >= 2 )) || die 'Missing --fixtures directory.'; fixtures=$2; shift ;;
        --apply) apply=true ;;
        -h|--help) usage; exit ;;
        *) die "Unsupported option: $1" ;;
    esac
    shift
done
if [[ -z $fixtures || $apply != true ]]; then usage >&2; exit 2; fi
(( EUID == 0 )) || die 'Run the opt-in offline installer as root.'

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/host.sh
source "$root/lib/host.sh"
[[ $(host_os_value ID) == amzn && $(host_os_value VERSION_ID) == 2023 && $(uname -m) == x86_64 ]] ||
    die 'The offline installer requires Amazon Linux 2023 x86_64.'
for tool in dnf gpg jq rpm rpmkeys realpath sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || die "Required tool unavailable: $tool"
done

fixtures=$(realpath -e -- "$fixtures") || die 'Cannot resolve the fixture directory.'
manifest=$fixtures/manifest.sha256
[[ -d $fixtures && -f $manifest && ! -L $manifest ]] || die 'A regular manifest.sha256 is required.'
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
mkdir -m 700 -- "$stage/gnupg" "$stage/rpmdb"

# Official AL2023 core key. See the AWS AL2023 repository signing documentation.
key=/etc/pki/rpm-gpg/RPM-GPG-KEY-amazon-linux-2023
fingerprint=B21C50FA44A99720EAA72F7FE951904AD832C631
[[ -f $key && -r $key ]] || die 'AL2023 core RPM signing key is unavailable.'
cp -- "$key" "$stage/vendor-key.asc"
actual_fingerprints=$(gpg --batch --no-options --homedir "$stage/gnupg" --with-colons \
    --with-fingerprint --show-keys -- "$stage/vendor-key.asc" 2>/dev/null |
    awk -F: '$1 == "pub" { primary = 1; next } $1 == "fpr" && primary { print $10; primary = 0 }') ||
    die 'Cannot inspect the AL2023 signing key.'
[[ $actual_fingerprints == "$fingerprint" ]] || die 'Unexpected AL2023 signing key fingerprint.'
rpm --dbpath "$stage/rpmdb" --initdb
rpmkeys --dbpath "$stage/rpmdb" --import -- "$stage/vendor-key.asc"

declare -A filenames=() package_names=()
declare -a packages=()
manifest_entry='^([0-9a-f]{64})  ([A-Za-z0-9][A-Za-z0-9._+~-]*\.rpm)$'
verified_signature='Signature, key ID ([[:xdigit:]]{8})?d832c631: OK'
target_record=''
cp -- "$manifest" "$stage/manifest.sha256"
while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ $manifest_entry ]] || die 'Invalid entry in manifest.sha256.'
    hash=${BASH_REMATCH[1]} filename=${BASH_REMATCH[2]}
    [[ ! -v 'filenames[$filename]' ]] || die "Duplicate manifest entry: $filename"
    filenames[$filename]=1
    source_rpm=$fixtures/$filename
    [[ -f $source_rpm && ! -L $source_rpm ]] || die "Fixture is missing or is a symlink: $filename"
    package_rpm=$stage/$filename
    cp -- "$source_rpm" "$package_rpm"
    digest=$(sha256sum < "$package_rpm")
    [[ ${digest%% *} == "$hash" ]] || die "SHA-256 mismatch: $filename"
    signature=$(rpmkeys --dbpath "$stage/rpmdb" --checksig --verbose -- "$package_rpm" 2>&1) ||
        die "RPM verification failed: $filename"
    [[ $signature =~ $verified_signature ]] || die "AL2023 signature missing: $filename"
    record=$(aws_cli_rpm_identity -qp "$package_rpm") || die "Cannot inspect RPM identity: $filename"
    mapfile -t fields <<< "$record"
    (( ${#fields[@]} == 5 )) || die "Invalid RPM identity: $filename"
    name=${fields[0]}
    [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && ${fields[3]} == *.amzn2023* &&
       ( ${fields[4]} == x86_64 || ${fields[4]} == noarch ) ]] || die "Unexpected AL2023 RPM identity: $filename"
    [[ ! -v 'package_names[$name]' ]] || die "Duplicate package in manifest: $name"
    package_names[$name]=1
    if [[ $name == awscli-2 ]]; then
        [[ ${fields[2]} =~ ^2\.[0-9]+\.[0-9]+$ ]] || die 'The requested AWS CLI package must be version 2.'
        target_record=$record
    fi
    packages+=("$package_rpm")
done < "$stage/manifest.sha256"
[[ -n $target_record ]] || die 'manifest.sha256 must include one awscli-2 RPM.'

printf 'Installing these verified AL2023 packages with repositories disabled:\n' >&2
printf '  %s\n' "${!filenames[@]}" >&2
rpmkeys --import -- "$stage/vendor-key.asc"
dnf -y --noplugins --disablerepo='*' --setopt=gpgcheck=1 --setopt=localpkg_gpgcheck=1 \
    --setopt=install_weak_deps=0 install "${packages[@]}" >&2
[[ $(aws_cli_rpm_identity -q awscli-2) == "$target_record" ]] || die 'Installed awscli-2 differs from the validated fixture.'
probe=$(aws_cli_native_probe awscli-2)
printf '%s\n' "$probe"
jq -e '.ready' <<< "$probe" >/dev/null || die 'Installed awscli-2 failed native provenance checks.'
