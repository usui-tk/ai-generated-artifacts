#!/usr/bin/env bash

# Purpose: Build the Azure Linux installer Kickstart seed ISO.
# Prerequisites: Bash, jq, xorriso, and the selected local SSH public key.
# Usage examples: tools/build-azure-kickstart-seed.sh --ssh-public-key FILE --output FILE
# Known limitations: The seed targets the pinned stock Azure Linux 4 x86_64 installer.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail
export LC_ALL=C
umask 077

usage() {
    printf '%s\n' 'Usage: tools/build-azure-kickstart-seed.sh --ssh-public-key FILE --output FILE' \
        'Build a read-only ISOAMI_KS seed for local installation from the pinned Azure Linux 4 installer.' \
        'The specified public key authorizes the locked isoami-build administrator until removed.'
}

fail() { printf 'build-azure-kickstart-seed: %s\n' "$*" >&2; exit 1; }

key_file='' output=''
while (( $# )); do
    case "$1" in
        --ssh-public-key|--output)
            (( $# >= 2 )) || fail "$1 requires a value"
            [[ -n $2 ]] || fail "$1 requires a value"
            case "$1" in
                --ssh-public-key) [[ -z $key_file ]] || fail 'duplicate --ssh-public-key'; key_file=$2 ;;
                --output) [[ -z $output ]] || fail 'duplicate --output'; output=$2 ;;
            esac
            shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) fail "unknown argument: $1" ;;
    esac
done
[[ -f $key_file && -r $key_file && ! -L $key_file ]] || fail 'supply a regular OpenSSH public-key file'
[[ -n $output && $output != *$'\n'* && $output != *$'\r'* ]] || fail 'supply a regular output path'
for command in jq realpath ssh-keygen xorriso; do
    command -v "$command" >/dev/null || fail "$command is required"
done

[[ $(stat -c %s -- "$key_file") -le 8192 ]] || fail 'SSH public-key file is too large'
mapfile -t key_lines < "$key_file"
(( ${#key_lines[@]} == 1 )) || fail 'expected one OpenSSH public key'
read -r key_type key_data _ <<< "${key_lines[0]}"
[[ $key_type =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))$ &&
   $key_data =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || fail 'invalid or unsupported OpenSSH public key'

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
files="$root/profiles/azure-linux-4.0"
output_dir=$(realpath -e -- "$(dirname -- "$output")") || fail 'create the output directory first'
output="$output_dir/$(basename -- "$output")"
[[ -d $output_dir && ! -e $output && ! -L $output ]] || fail 'output ISO already exists or its directory is invalid'
stage=$(mktemp -d "$output_dir/.isoami-kickstart.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -- "$stage/iso"
printf '%s %s\n' "$key_type" "$key_data" > "$stage/build.pub"
fingerprint=$(ssh-keygen -l -f "$stage/build.pub") || fail 'OpenSSH could not parse the public key'
read -r _ fingerprint _ <<< "$fingerprint"
installer_sha=$(jq -er '.media.sha256 | select(test("^[0-9a-f]{64}$"))' "$files/guest.json") || fail 'missing installer pin'

# The key's algorithm and base64 payload are validated above. Comments and key options are ignored.
awk -v key="$key_type $key_data" '
    { print }
    /^rootpw / {
        print "user --name=isoami-build --lock"
        print "sshkey --username=isoami-build \"" key "\""
    }
    /^openssh-server$/ { print "sudo" }
    /^test -s .*\/EFI\/BOOT\/BOOTX64\.EFI$/ {
        print "install -d -m 0750 /mnt/sysroot/etc/sudoers.d"
        print "printf \047%s\\n\047 \047isoami-build ALL=(root) NOPASSWD: ALL\047 > /mnt/sysroot/etc/sudoers.d/90-isoami-build"
        print "chmod 0440 /mnt/sysroot/etc/sudoers.d/90-isoami-build"
        print "chroot /mnt/sysroot /usr/sbin/visudo -cf /etc/sudoers.d/90-isoami-build"
    }
' "$files/azure-linux-4.ks" > "$stage/iso/azure-linux-4.ks"
grep -Fqx 'user --name=isoami-build --lock' "$stage/iso/azure-linux-4.ks" || fail 'Kickstart user anchor is missing'
grep -Fqx 'sudo' "$stage/iso/azure-linux-4.ks" || fail 'Kickstart package anchor is missing'
grep -Fq 'visudo -cf /etc/sudoers.d/90-isoami-build' "$stage/iso/azure-linux-4.ks" || fail 'Kickstart post-install anchor is missing'
install -m 0755 -- "$files/run-kickstart.sh" "$stage/iso/run-kickstart.sh"
printf '%s\n' "$installer_sha" > "$stage/iso/INSTALLER.sha256"
(cd -- "$stage/iso" && sha256sum azure-linux-4.ks run-kickstart.sh INSTALLER.sha256 > SHA256SUMS)
xorriso -as mkisofs -quiet -r -J -V ISOAMI_KS -o "$stage/seed.iso" "$stage/iso"
digest=$(sha256sum < "$stage/seed.iso") || fail 'could not hash the seed ISO'
ln -T -- "$stage/seed.iso" "$output" || fail 'output appeared while staging the seed'
jq -n --arg path "$output" --arg sha "${digest%% *}" --arg installer "$installer_sha" \
    --arg fingerprint "$fingerprint" '
    {schema_version:1, seed_iso:$path, seed_sha256:$sha, installer_sha256:$installer,
     ssh_user:"isoami-build", public_key_fingerprint:$fingerprint, operator_launch_required:true}'
