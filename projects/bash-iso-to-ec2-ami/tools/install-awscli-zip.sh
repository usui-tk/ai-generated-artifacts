#!/usr/bin/env bash

# Purpose: Verify and install a pinned AWS CLI v2 ZIP into the managed prefix.
# Prerequisites: An x86_64 Linux environment and the ZIP, signature, and pinned AWS key.
# Usage examples: tools/install-awscli-zip.sh --fixtures DIRECTORY --verify-only
# Known limitations: Installation requires root and manages /opt/iso-ami/aws-cli.
# AI generation info: OpenAI Codex, 2026-12-07.

set -Eeuo pipefail
umask 077
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin

usage() {
    printf '%s\n' 'Usage: install-awscli-zip.sh --fixtures DIR (--apply|--verify-only)' \
        '       install-awscli-zip.sh --check' \
        'Offline x86_64 installer. DIR contains the ZIP and signature in aws-cli-zip.lock.json.' \
        'The managed executable is installed under /opt/iso-ami/aws-cli without replacing system commands.'
}

die() { printf 'AWS CLI ZIP: %s\n' "$*" >&2; exit 1; }

fixtures='' mode=''
while (( $# > 0 )); do
    case "$1" in
        --fixtures)
            [[ $# -ge 2 && -z $fixtures ]] || die 'Supply one fixture directory.'
            fixtures=$2; shift ;;
        --apply|--verify-only|--check)
            [[ -z $mode ]] || die 'Supply exactly one operation.'
            mode=$1 ;;
        -h|--help) usage; exit ;;
        *) die "Unsupported option: $1" ;;
    esac
    shift
done
case "$mode" in
    --check) [[ -z $fixtures ]] || die '--check does not accept fixtures.' ;;
    --apply|--verify-only) [[ -n $fixtures ]] || die 'Supply --fixtures DIR.' ;;
    *) usage >&2; exit 2 ;;
esac

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
lock=$script_dir/aws-cli-zip.lock.json
[[ -f $lock ]] || lock=$script_dir/../config/aws-cli-zip.lock.json
[[ -f $lock && ! -L $lock ]] || die 'The release lock is unavailable.'
command -v jq >/dev/null || die 'jq is required.'
fingerprint=FB5DB77FD5C118B80511ADA8A6310ACC4672475C
mapfile -t pin < <(jq -ser --arg fpr "$fingerprint" '
  select(length == 1) | .[0] | select(
    .schema == 1 and .architecture == "x86_64" and .signing_key.fingerprint == $fpr
    and (.version | type == "string" and test("^2\\.[0-9]+\\.[0-9]+$"))
    and .archive.filename == ("awscli-exe-linux-x86_64-" + .version + ".zip")
    and .signature.filename == (.archive.filename + ".sig")
    and .signing_key.filename == "aws-cli-signing-key.asc"
    and ([.archive.sha256, .signature.sha256] | all(type == "string" and test("^[a-f0-9]{64}$")))
  ) | .version, .archive.filename, .archive.sha256, .signature.filename, .signature.sha256, .signing_key.filename
' "$lock")
[[ ${#pin[@]} == 6 ]] || die 'The release lock is invalid.'
version=${pin[0]} archive=${pin[1]} archive_sha=${pin[2]}
signature=${pin[3]} signature_sha=${pin[4]} key=${pin[5]}
[[ $(uname -m) == x86_64 ]] || die 'The pinned artifact requires x86_64.'
install_root=/opt/iso-ami/aws-cli
destination=$install_root/$version
receipt="iso-ami/aws-cli/v1 $version $archive_sha $signature_sha $fingerprint"

trusted_entry() {
    local entry=$1 owner mode_bits
    [[ -e $entry && ! -L $entry ]] || return 1
    read -r owner mode_bits < <(stat -c '%u %a' -- "$entry") || return 1
    [[ $owner == 0 && $mode_bits =~ ^[0-7]{3,4}$ ]] || return 1
    (( (8#$mode_bits & 8#022) == 0 ))
}

tree_hashes() (
    cd -- "$1"
    find dist -type f -print0 | sort -z | xargs -0 -r sha256sum --
)

inspect() {
    local directory=$1 unexpected reported entry
    [[ -d $directory && -d $directory/bin && -d $directory/dist ]] || return 1
    for entry in "$directory" "$directory/bin" "$directory/dist" \
                 "$directory/receipt" "$directory/files.sha256"; do
        trusted_entry "$entry" || return 1
    done
    [[ -f $directory/receipt && -f $directory/files.sha256 && -s $directory/files.sha256 ]] || return 1
    [[ $(<"$directory/receipt") == "$receipt" ]] || return 1
    [[ -L $directory/bin/aws && -L $directory/bin/aws_completer && -x $directory/dist/aws ]] || return 1
    [[ $(readlink -- "$directory/bin/aws") == ../dist/aws &&
       $(readlink -- "$directory/bin/aws_completer") == ../dist/aws_completer ]] || return 1
    unexpected=$(find "$directory/dist" ! \( -type f -o -type d \) -o ! -uid 0 -o -perm /022) || return 1
    [[ -z $unexpected ]] || return 1
    tree_hashes "$directory" | cmp -s -- "$directory/files.sha256" - || return 1
    reported=$(env -i PATH="$PATH" LC_ALL=C AWS_EC2_METADATA_DISABLED=true AWS_PAGER='' \
        "$directory/dist/aws" --version 2>&1) || return 1
    [[ $reported == "aws-cli/$version "* ]] || return 1
    jq -n --arg path "$directory/dist/aws" --arg version "$reported" \
        --arg id "$version" --arg archive "$archive_sha" --arg signature "$signature_sha" \
        --arg signer "$fingerprint" '
        {ready:true, available:true, v2:true, version:$version, resolved_path:$path,
         version_id:$id, archive_sha256:$archive, signature_sha256:$signature, signer:$signer}'
}

if [[ $mode == --check ]]; then
    for directory in /opt /opt/iso-ami "$install_root"; do trusted_entry "$directory" || exit 1; done
    inspect "$destination"
    exit
fi

for file in "$archive" "$signature"; do
    [[ -f $fixtures/$file && ! -L $fixtures/$file && -r $fixtures/$file ]] || die "Missing regular fixture: $file"
done
command -v gpg >/dev/null || die 'GnuPG is required for signature verification.'
key_path=$fixtures/$key
if [[ ! -e $key_path && ! -L $key_path ]]; then key_path=$(dirname -- "$lock")/$key; fi
[[ -f $key_path && ! -L $key_path && -r $key_path ]] || die 'The AWS signing key is unavailable.'
stage=$(mktemp -d -- /tmp/iso-ami-awscli.XXXXXX)
pending=''
trap 'rm -rf -- "$stage"; if [[ -n $pending ]]; then rm -rf -- "$pending"; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -m 700 -- "$stage/gnupg"
cp -- "$fixtures/$archive" "$fixtures/$signature" "$key_path" "$stage/"
(
    cd -- "$stage"
    printf '%s  %s\n' "$archive_sha" "$archive" "$signature_sha" "$signature" | sha256sum --status --check -
) || die 'The ZIP or detached signature does not match the release lock.'

gpg_options=(--batch --no-tty --no-options --homedir "$stage/gnupg" --no-autostart --no-auto-key-retrieve --no-auto-key-import)
actual_fingerprint=$(gpg "${gpg_options[@]}" --with-colons --fingerprint --show-keys -- "$stage/$key" |
    awk -F: '$1 == "pub" { primary=1; next } $1 == "fpr" && primary { print $10; primary=0 }') ||
    die 'Cannot inspect the AWS signing key.'
[[ $actual_fingerprint == "$fingerprint" ]] || die 'Unexpected AWS signing key fingerprint.'
gpg "${gpg_options[@]}" --dearmor --output "$stage/gnupg/aws.gpg" -- "$stage/$key" ||
    die 'Cannot import the trusted AWS signing key.'
signature_status=$(gpg "${gpg_options[@]}" --no-default-keyring --keyring "$stage/gnupg/aws.gpg" \
    --status-fd=1 --verify "$stage/$signature" "$stage/$archive") ||
    die 'Detached signature verification failed.'
awk -v signer="$fingerprint" '
    $2 == "VALIDSIG" { valid++; if ($3 == signer || $NF == signer) matched++ }
    $2 ~ /^(BADSIG|ERRSIG|EXPKEYSIG|EXPSIG|REVKEYSIG|KEYREVOKED|KEYEXPIRED|SIGEXPIRED)$/ { invalid++ }
    END { exit !(valid == 1 && matched == 1 && !invalid) }
' <<< "$signature_status" || die 'Detached signature signer or validity does not match the lock.'
if [[ $mode == --verify-only ]]; then
    printf 'Verified AWS CLI v%s ZIP and detached signature\n' "$version"
    exit
fi

(( EUID == 0 )) || die 'Installation requires root.'
for tool in unzip cmp flock; do command -v "$tool" >/dev/null || die "$tool is required for installation."; done
for directory in /opt /opt/iso-ami "$install_root"; do
    if [[ ! -e $directory && ! -L $directory ]]; then
        mkdir -m 755 -- "$directory" || [[ -d $directory ]] || die "Cannot create $directory."
    fi
    if [[ ! -d $directory ]] || ! trusted_entry "$directory"; then
        die "Untrusted installation directory: $directory"
    fi
done
[[ ! -L $install_root/.install.lock ]] || die 'Untrusted installation lock.'
exec 9>>"$install_root/.install.lock"
flock -x 9
if [[ -e $destination || -L $destination ]]; then
    inspect "$destination" || die 'The installed release did not pass integrity checks. Restore it from verified inputs.'
    exit
fi
pending=$(mktemp -d -- "$install_root/.install.XXXXXX")
unzip -q "$stage/$archive" -d "$stage/source" || die 'Cannot extract the signed ZIP.'
(
    umask 022
    env -i PATH="$PATH" LC_ALL=C AWS_CLI_SKIP_INSTALL_JSON=1 AWS_CLI_AGENT_TOOLKIT_HINT_DISABLED=true \
        /bin/sh "$stage/source/aws/install" --install-dir "$pending/vendor" --bin-dir "$pending/links" >&2
) || die 'The verified vendor installer failed.'
installed=$pending/vendor/v2/$version
[[ -d $installed && ! -L $installed ]] || die 'The vendor installer did not produce the pinned version.'
printf '%s\n' "$receipt" > "$installed/receipt"
tree_hashes "$installed" > "$installed/files.sha256"
chmod 644 -- "$installed/receipt" "$installed/files.sha256"
chmod 755 -- "$installed"
inspect "$installed" >/dev/null || die 'The staged CLI failed validation.'
mv -T -- "$installed" "$destination" || die 'Cannot publish the verified version.'
if command -v selinuxenabled >/dev/null && selinuxenabled; then
    if ! command -v restorecon >/dev/null || ! restorecon -- /opt/iso-ami "$install_root" ||
        ! restorecon -R -- "$destination"; then
        mv -T -- "$destination" "$installed" || die 'Relabel failed and the staged version could not be withdrawn.'
        die 'Cannot restore SELinux labels of the managed installation.'
    fi
fi
if ! inspect "$destination"; then
    mv -T -- "$destination" "$installed" || die 'Installed verification failed and the staged version could not be withdrawn.'
    die 'The managed installation did not pass verification.'
fi
