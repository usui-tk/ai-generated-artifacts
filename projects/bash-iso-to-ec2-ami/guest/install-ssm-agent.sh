#!/usr/bin/env bash

# Purpose: Verify an SSM Agent RPM and install or replace it in a managed Linux guest.
# Prerequisites: Bash, rpm, gpg, and the locked package, detached signature, and AWS key.
# Usage examples: bash install-ssm-agent.sh --verify-only RPM SIGNATURE AWS_PUBLIC_KEY VERSION SHA256
# Known limitations: Targets x86_64. Oracle Linux 10 uses the pinned AWS detached signature and RPM digests.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail
export LC_ALL=C
umask 077

readonly signer_fingerprint=1C5B395CBE5E74E2F1CA21592784DBF388D19D46
readonly package_name=amazon-ssm-agent
readonly service=amazon-ssm-agent.service
readonly metadata_format='%{NAME} %{VERSION} %{RELEASE} %{ARCH} %{SHA256HEADER}\n'

usage() {
    printf 'Usage: %s [--oracle-linux10] [--verify-only] RPM SIGNATURE AWS_PUBLIC_KEY VERSION SHA256\n' "${0##*/}"
    printf '       %s [--oracle-linux10] --replace-from CURRENT_RPM CURRENT_SIG CURRENT_KEY CURRENT_VERSION CURRENT_SHA256 RPM SIGNATURE AWS_PUBLIC_KEY VERSION SHA256\n' "${0##*/}"
    printf 'Install and enable SSM for the next boot. Replacement requires the verified RPM matching the currently installed package.\n'
}

fail() {
    printf 'install-ssm-agent: %s\n' "$*" >&2
    exit 1
}

require_commands() {
    local command
    for command in "$@"; do
        command -v "$command" >/dev/null || fail "required command missing: $command"
    done
}

check_unregistered() {
    local path current_state
    for path in /var/lib/amazon/ssm/{registration,credentials,InstanceData} \
        /lib/amazon/ssm/{registration,credentials,InstanceData}; do
        if [[ -e $path || -L $path ]]; then
            printf 'An existing SSM registration must be kept out of the image: %s\n' "$path" >&2
            return 1
        fi
    done
    if [[ -d /run/systemd/system ]]; then
        current_state=$(systemctl show --property ActiveState --value "$service") || return 1
        case "$current_state" in
            inactive|failed) ;;
            *) printf 'The SSM Agent must be inactive before image provisioning.\n' >&2; return 1 ;;
        esac
    fi
}

stage_verified() {
    local dir=$1 version=$5 digest=$6 checksum key_listing fingerprints status input
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'invalid pinned version'
    [[ $digest =~ ^[a-f0-9]{64}$ ]] || fail 'invalid pinned SHA-256'
    for input in "$2" "$3" "$4"; do
        [[ -f $input && -r $input ]] || fail "missing or unreadable local input: $input"
    done
    mkdir -p -- "$dir/gpg"
    # Only this private copy is later passed to RPM.
    cp -- "$2" "$dir/agent.rpm"
    cp -- "$3" "$dir/agent.rpm.sig"
    cp -- "$4" "$dir/agent.asc"
    checksum=$(sha256sum < "$dir/agent.rpm")
    [[ ${checksum%% *} == "$digest" ]] || fail 'RPM SHA-256 mismatch'

    local -a gpg_args=(--no-options --batch --no-tty --homedir "$dir/gpg" --no-autostart --no-auto-key-retrieve --no-auto-key-import)
    key_listing=$(gpg "${gpg_args[@]}" --with-colons --show-keys "$dir/agent.asc") || fail 'cannot inspect the AWS public key'
    fingerprints=$(awk -F: '
        $1 == "pub" { primary = 1; next }
        primary && $1 == "fpr" { print $10; primary = 0 }
    ' <<< "$key_listing") || fail 'cannot parse the AWS public key fingerprint'
    [[ $fingerprints == "$signer_fingerprint" ]] || fail 'unexpected AWS signing key fingerprint'
    gpg "${gpg_args[@]}" --dearmor --output "$dir/gpg/aws.gpg" "$dir/agent.asc" || fail 'cannot prepare the temporary AWS keyring'
    status=$(gpg "${gpg_args[@]}" --no-default-keyring --keyring "$dir/gpg/aws.gpg" --trust-model always \
        --status-fd=1 --verify "$dir/agent.rpm.sig" "$dir/agent.rpm") || fail 'AWS detached signature check failed'
    awk -v expected="$signer_fingerprint" -v require_sha2="$oracle_linux10" '
        $1 == "[GNUPG:]" && $2 == "VALIDSIG" && $12 == expected &&
            (require_sha2 != "true" || $10 ~ /^(8|9|10)$/) { valid++ }
        $1 == "[GNUPG:]" && $2 ~ /^(BADSIG|ERRSIG|EXPSIG|EXPKEYSIG|REVKEYSIG|KEYEXPIRED|KEYREVOKED|SIGEXPIRED)$/ { invalid++ }
        END { exit !(valid == 1 && invalid == 0) }
    ' <<< "$status" || fail 'detached signature is not from the current pinned AWS key'
    printf 'AWS detached signature and RPM SHA-256 verified.\n'
}

rpm_metadata() {
    local file=$1 version=$2 metadata name rpm_version release arch header_digest
    rpmkeys "${rpm_trust[@]}" --checksig -- "$file" >&2 || fail 'RPM artifact verification failed'
    metadata=$(rpm "${rpm_trust[@]}" -qp --qf "$metadata_format" -- "$file") || fail 'cannot query the verified RPM'
    read -r name rpm_version release arch header_digest <<< "$metadata"
    [[ $name == "$package_name" && $rpm_version == "$version" && -n $release && $arch == x86_64
        && $header_digest =~ ^[a-f0-9]{64}$ && $metadata != *$'\n'* ]] ||
        fail 'RPM metadata does not match the pinned SSM Agent package'
    printf '%s\n' "$metadata"
}

verify_installed() {
    local expected=$1 version=$2 current agent_version enabled
    current=$(rpm -q --qf "$metadata_format" -- "$package_name") || return 1
    [[ $current == "$expected" ]] || return 1
    rpm -V --noscripts -- "$package_name" || return 1
    [[ -x /usr/bin/amazon-ssm-agent && -x /usr/bin/ssm-cli ]] || return 1
    agent_version=$(/usr/bin/amazon-ssm-agent -version) || return 1
    [[ $agent_version == "SSM Agent version: $version" ]] || return 1
    /usr/bin/ssm-cli help >/dev/null || return 1
    systemctl --root=/ enable "$service" || return 1
    enabled=$(systemctl --root=/ is-enabled "$service") || return 1
    [[ $enabled == enabled ]] || return 1
    check_unregistered
}

verify_only=false
oracle_linux10=false
fallback_inputs=()
if [[ ${1:-} == --oracle-linux10 ]]; then oracle_linux10=true; shift; fi
case ${1:-} in
    --help|-h) usage; exit 0 ;;
    --verify-only) verify_only=true; shift ;;
    --replace-from)
        if (( $# != 11 )); then usage >&2; exit 2; fi
        fallback_inputs=("$2" "$3" "$4" "$5" "$6")
        shift 6
        ;;
esac
if (( $# != 5 )); then usage >&2; exit 2; fi
version=$4
require_commands awk cp gpg mkdir mktemp rm sha256sum
if [[ $verify_only == false ]]; then
    (( EUID == 0 )) || fail 'install requires root inside the target guest or container'
    require_commands flock rpm rpmkeys systemctl uname
    [[ $(uname -m) == x86_64 ]] || fail 'this package requires an x86_64 target'
    if [[ $oracle_linux10 == true ]]; then
        require_commands grep
        if ! grep -Fxq -e 'ID=ol' -e 'ID="ol"' /etc/os-release ||
            ! grep -Eq '^VERSION_ID="?10([.][0-9]+)?"?$' /etc/os-release; then
            fail '--oracle-linux10 requires an Oracle Linux 10 target'
        fi
    fi
fi

work_dir=$(mktemp -d /tmp/iso-ami-ssm.XXXXXXXX)
trap 'rm -rf -- "$work_dir"' EXIT
stage_verified "$work_dir/target" "$@"
[[ $verify_only == false ]] || exit 0
if (( ${#fallback_inputs[@]} )); then stage_verified "$work_dir/fallback" "${fallback_inputs[@]}"; fi

mkdir -p -- /run/lock
exec {ssm_lock}>/run/lock/iso-ami-install-ssm-agent.lock
flock -n "$ssm_lock" || fail 'another SSM Agent install is in progress'
check_unregistered || fail 'existing SSM state must be kept out of the image'

if [[ $oracle_linux10 == true ]]; then
    # stage_verified authenticated each private copy with the AWS SHA-2
    # detached signature. Oracle RPM policy rejects the key certification.
    rpm_trust=(--define '_pkgverify_level digest' --nosignature)
else
    # Temporary RPM keyring avoids adding AWS package trust to the guest.
    mkdir -m 700 -- "$work_dir/rpm-keys"
    rpm_trust=(--define '_keyring fs' --define "_keyringpath $work_dir/rpm-keys" --define '_pkgverify_level all')
    rpmkeys "${rpm_trust[@]}" --import "$work_dir/target/agent.asc" || fail 'cannot initialize the isolated RPM keyring'
fi
target_rpm="$work_dir/target/agent.rpm"
package_info=$(rpm_metadata "$target_rpm" "$version") || exit 1
installed_info=$(rpm -q --qf "$metadata_format" -- "$package_name" 2>/dev/null) || installed_info=''
if [[ $installed_info == "$package_info" ]]; then
    verify_installed "$package_info" "$version" || fail 'installed SSM Agent failed verification'
elif (( ${#fallback_inputs[@]} )); then
    [[ -n $installed_info ]] || fail 'there is no installed SSM Agent to replace'
    fallback_rpm="$work_dir/fallback/agent.rpm"
    fallback_version=${fallback_inputs[3]}
    fallback_info=$(rpm_metadata "$fallback_rpm" "$fallback_version") || exit 1
    [[ $installed_info == "$fallback_info" ]] || fail 'the verified backup RPM does not match the installed package'
    rpm -V --noscripts -- "$package_name" || fail 'the current SSM Agent files do not match the verified backup'
    [[ $(systemctl --root=/ is-enabled "$service" 2>/dev/null) == enabled ]] ||
        fail 'the installed SSM Agent unit must be enabled before replacement'
    # System service state is managed explicitly. Avoid vendor and generic RPM
    # triggers from starting either version or changing service state in-bake.
    replace=(--upgrade --noscripts --notriggers --oldpackage)
    rpm "${rpm_trust[@]}" "${replace[@]}" --test -- "$target_rpm" || fail 'replacement RPM transaction preflight failed'
    if ! rpm "${rpm_trust[@]}" "${replace[@]}" -- "$target_rpm" || ! verify_installed "$package_info" "$version"; then
        check_unregistered || fail 'the replacement could not be verified; inspect the guest before recovery'
        if rpm "${rpm_trust[@]}" "${replace[@]}" --replacepkgs -- "$fallback_rpm" && verify_installed "$fallback_info" "$fallback_version"; then
            fail 'the replacement failed and the previous verified SSM Agent was restored'
        fi
        fail 'replacement and automatic recovery failed; do not use this image'
    fi
else
    [[ -z $installed_info ]] || fail 'a different SSM Agent build is installed; supply --replace-from with its verified RPM'
    # The approved initial RPM starts/enables the service in %posttrans.
    # Only that scriptlet is skipped; enable the unit on disk below.
    rpm "${rpm_trust[@]}" --install --noposttrans -- "$target_rpm" || fail 'offline SSM Agent RPM install failed'
    verify_installed "$package_info" "$version" || fail 'installed SSM Agent failed verification'
fi
printf 'SSM Agent %s installed and enabled for the next boot.\n' "$version"
