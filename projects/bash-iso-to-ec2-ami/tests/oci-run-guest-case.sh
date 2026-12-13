#!/usr/bin/env bash
# Purpose: Exercise official package resolution and guest tool installation in the selected vendor container.
# Prerequisites: The pinned x86_64 vendor container and the /project and /out mounts.
# Usage examples: Started by tests/oci-run-guest.sh.
# Known limitations: The container cannot execute a guest UEFI boot or establish AWS connectivity.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
umask 077
export LC_ALL=C HOME=/tmp/isoami-oci-home AWS_EC2_METADATA_DISABLED=true
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_PAGER=''
mkdir -p -- "$HOME"

profile_id=${1:?missing guest profile ID}
mode=${2:?missing test mode}
[[ $mode == metadata || $mode == components ]]
project=/project
results=/out
profile=$project/profiles/${profile_id/\//-}
reposdir=/etc/iso-ami/repos
blocked() { printf 'fixture or network unavailable: %s\n' "$*" >&2; exit 3; }
failed() { printf 'guest component check failed: %s\n' "$*" >&2; exit 1; }
[[ $(id -u) == 0 && $(uname -m) == x86_64 && -w $results ]] ||
    blocked 'requires x86_64 root inside a disposable container with writable evidence storage'
# shellcheck disable=SC1091
source /etc/os-release
printf 'Vendor userland %s %s, host kernel seen by the container %s\n' "$ID" "$VERSION_ID" "$(uname -r)"
case "$profile_id" in
    azure-linux/4.0)
        [[ $ID == azurelinux && $VERSION_ID == 4.0 ]] || failed 'unexpected Azure Linux image identity'
        manager=dnf5
        package_manager=("$manager" --disable-plugin='*' --repo=isoami-azurelinux-base)
        repo_ids=(isoami-azurelinux-base)
        repo_file=azure-linux-base.repo
        core=kernel-core
        devel=kernel-devel
        modules=kernel-modules-core
        build_method=dkms
        repository_install=(bash "$profile/install-repository-packages.sh" --packages-only)
        ;;
    oracle-linux/10)
        [[ $ID == ol && $VERSION_ID =~ ^10(\.[0-9]+)?$ ]] || failed 'unexpected Oracle Linux image identity'
        manager=dnf
        package_manager=("$manager" --noplugins --disablerepo='*')
        repo_ids=(isoami-ol10-baseos isoami-ol10-appstream isoami-ol10-uekr8)
        repo_file=oracle-linux-10.repo
        package_manager+=(--releasever=10)
        for repo in "${repo_ids[@]}"; do package_manager+=(--enablerepo="$repo"); done
        core=kernel-uek-core
        devel=kernel-uek-devel
        modules=kernel-uek-modules-core
        build_method=kbuild
        repository_install=(bash "$profile/install-uek.sh" --apply --packages-only)
        ;;
    *) failed "unknown guest profile: $profile_id" ;;
esac
command -v "$manager" >/dev/null || blocked "$manager missing from vendor image"
LC_ALL=C rpm -qa --qf '%{NAME}\t%{EPOCHNUM}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\n' | LC_ALL=C sort > "$results/oci-source-rpms.tsv"
observed_inventory=$(sha256sum < "$results/oci-source-rpms.tsv")
expected_inventory=$(sha256sum < "$profile/oci-rpms.tsv")
[[ $observed_inventory == "$expected_inventory" ]] || failed 'source OCI RPM inventory differs from the profile lock'
if [[ $profile_id == azure-linux/4.0 ]]; then
    install -D -m 0644 -- "$profile/azure-linux-4-signing-key.asc" /etc/pki/rpm-gpg/ISOAMI-azure-linux-4.asc
    rpmkeys --import /etc/pki/rpm-gpg/ISOAMI-azure-linux-4.asc
fi
install -D -m 0644 -- "$profile/$repo_file" "$reposdir/$repo_file"
package_manager+=(--setopt="reposdir=$reposdir" --setopt=gpgcheck=1 --setopt=localpkg_gpgcheck=1)
repo_options=()
for repo in "${repo_ids[@]}"; do
    repo_options+=(--repo "$repo")
done
"${package_manager[@]}" -y --refresh makecache || blocked 'official repository metadata unavailable'
"${package_manager[@]}" repolist > "$results/repositories.txt"
query() {
    "${package_manager[@]}" -q repoquery --available --arch=x86_64 --latest-limit=1 \
        --queryformat='%{version}-%{release}.%{arch}\n' "$1"
}
release=$(query "$core") || failed 'could not resolve newest official kernel'
[[ $release =~ ^[0-9][a-zA-Z0-9._-]*\.x86_64$ ]] || failed "unexpected newest kernel release: $release"
[[ $(query "$devel") == "$release" && $(query "$modules") == "$release" ]] ||
    failed 'newest kernel, development files and modules have different releases'
printf '%s\t%s\n' profile "$profile_id" image_version "$VERSION_ID" target_kernel "$release" \
    core_package "$core" devel_package "$devel" modules_package "$modules" > "$results/packages.tsv"
"${package_manager[@]}" -q repoquery --available --latest-limit=1 --queryformat='%{name}-%{version}-%{release}.%{arch}\n' \
    awscli2 awscli-2 awscli aws-cli > "$results/cli-candidates.txt"
[[ $mode == metadata ]] && exit 0

"${package_manager[@]}" -y --setopt=install_weak_deps=False install \
    bc curl diffutils findutils gnupg2 jq kmod systemd tar unzip
transaction_assets=$(mktemp -d /tmp/isoami-oci-transaction.XXXXXXXX)
kit=''
trap 'rm -rf -- "$transaction_assets"; if [[ -n $kit ]]; then rm -rf -- "$kit"; fi' EXIT
install -m 0644 -- "$profile/"* "$project/guest/oci-rpm-policy.sh" "$project/guest/oci-rpm-install.sh" "$transaction_assets/"
if [[ $profile_id == azure-linux/4.0 ]]; then
    # Prepare all VM equivalents, including full utilities and libraries.
    # The container identity requires the container release package, so swap
    # the identity first, independent of the order in the resolved policy.
    # shellcheck source=../guest/oci-rpm-install.sh
    source "$project/guest/oci-rpm-install.sh"
    oci_rpm_resolve "$transaction_assets" "$profile_id" "$transaction_assets" "${package_manager[@]}"
    mapped_sources=$(jq -er '
        [.decisions[] | select(.action == "map") | .source.identity]
        | sort_by(. != "azurelinux-release-identity-container.noarch") | .[]
    ' "$transaction_assets/oci-rpm-resolved.json") || failed 'missing Azure Linux VM package mappings'
    while IFS= read -r original; do
        replacement=$(jq -er --arg original "$original" '
            first(.decisions[] | select(.source.identity == $original and .action == "map") | .target) as $target
            | .packages[] | select(.identity == $target) | .nevra
        ' "$transaction_assets/oci-rpm-resolved.json") || failed "missing VM equivalent for $original"
        "${package_manager[@]}" -y --best swap "$original" "$replacement" ||
            failed "cannot prepare the disposable OCI for VM package provisioning: $original"
    done <<< "$mapped_sources"
fi
transaction_script=${repository_install[1]##*/}
"${repository_install[0]}" "$transaction_assets/$transaction_script" "${repository_install[@]:2}"
install -m 0644 -- /var/lib/iso-ami/repository-install.json "$results/repository-install.json"
install -m 0644 -- /var/lib/iso-ami/repository-install.rpms "$results/repository-install.rpms"
install -m 0644 -- /var/lib/iso-ami/oci-rpm-install.json "$results/oci-rpm-install.json"
install -m 0644 -- /var/lib/iso-ami/oci-rpm-resolved.json "$results/oci-rpm-resolved.json"
release=$(jq -er '.kernel_release' "$results/repository-install.json") || failed 'repository install omitted the exact kernel release'
[[ $release =~ ^[0-9][a-zA-Z0-9._-]*\.x86_64$ ]] || failed "invalid installed kernel release: $release"
rpm_digest=$(sha256sum < "$results/repository-install.rpms")
jq -e --arg digest "${rpm_digest%% *}" '.rpm_manifest_sha256 == $digest' "$results/repository-install.json" >/dev/null ||
    failed 'package manifest integrity mismatch'
rpm -q "$devel-$release" "$modules-$release" > "$results/kernel-rpms.txt"
if [[ $build_method == dkms ]]; then
    install -d -- /etc/dkms/framework.conf.d
    printf 'modprobe_on_install=""\npost_transaction=""\n' > /etc/dkms/framework.conf.d/90-iso-ami-oci.conf
fi
kit=$(mktemp -d /tmp/isoami-oci-kit.XXXXXXXX)
for source in guest/install-aws-tools.sh lib/aws-cli.sh guest/aws-cli-proof.sh tools/install-awscli-zip.sh \
    config/aws-cli-zip.lock.json config/aws-cli-signing-key.asc guest/install-ssm-agent.sh; do
    install -m 0644 -- "$project/$source" "$kit/${source##*/}"
done
install -m 0644 -- "$project/config/aws-ssm-agent-signing-key.asc" "$kit/aws-ssm-agent-signing-key.asc"
install -m 0644 -- "$profile/guest.json" "$kit/profile.json"
pin=$(jq -er '.guest.source_archive | [.filename,.version,.sha256] | @tsv' "$kit/profile.json")
IFS=$'\t' read -r ena_archive ena_version ena_sha <<< "$pin"
ena_url=$(jq -er --arg version "$ena_version" --arg sha "$ena_sha" \
    'select(.schema_version == 1 and .version == $version and .sha256 == $sha) | .url' \
    "$project/config/ena-source.lock.json") || failed 'ENA source lock does not match the profile pin'
[[ $ena_archive =~ ^ena-[0-9.]+\.tar\.gz$ && $ena_sha =~ ^[a-f0-9]{64}$ && $ena_url =~ ^https://[^[:space:]]+$ ]] ||
    failed 'profile ENA source pin is missing'
curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --max-time 180 --max-filesize 104857600 --output "$kit/$ena_archive" -- "$ena_url" ||
    blocked 'could not fetch the approved ENA source'
bash "$project/guest/ena.sh" --install --build-method "$build_method" --kernel-release "$release" \
    --source "$kit/$ena_archive" --version "$ena_version" --sha256 "$ena_sha" --evidence "$results/ena.json"
jq -e --arg release "$release" --arg sha "$ena_sha" \
    '.kernel_release == $release and .source_sha256 == $sha and .matched_symbol_crcs > 0 and
     (.module_sha256 | test("^[a-f0-9]{64}$"))' "$results/ena.json" >/dev/null
bash "$kit/install-aws-tools.sh" --kit "$kit" --package-manager "$manager" \
    --reposdir "$reposdir" "${repo_options[@]}" --apply
aws --version > "$results/aws-cli.txt" 2>&1 || failed 'AWS CLI cannot run'
grep -q '^aws-cli/2\.' "$results/aws-cli.txt" || failed 'AWS CLI v2 was not installed'
amazon-ssm-agent -version > "$results/ssm-version.txt"
[[ $(systemctl --root=/ is-enabled amazon-ssm-agent.service) == enabled ]] ||
    failed 'SSM Agent unit was not enabled'
rpm -qa --queryformat '%{NAME}\t%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$results/installed-rpms.tsv"
