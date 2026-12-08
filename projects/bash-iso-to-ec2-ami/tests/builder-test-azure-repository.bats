#!/usr/bin/env bats
# Purpose: Verify Azure Linux repository selection and matching kernel package inputs.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq and bubblewrap.
# Usage examples: bats tests/builder-test-azure-repository.bats
# Known limitations: Package-manager operations are recorded without installing packages.
# AI generation info: OpenAI Codex, 2026-12-08.

# shellcheck source=lib/oci-lib-rpm-fixture.sh
source "$BATS_TEST_DIRNAME/lib/oci-lib-rpm-fixture.sh"

setup() {
    bats_require_minimum_version 1.14.0
    status=255 stderr=''
    root="$BATS_TEST_TMPDIR/fixture"
    project=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    profile="$project/profiles/azure-linux-4.0"
    release=6.18.64-1.1.azl4.x86_64
    mkdir -p -- "$root/bin" "$root/assets" "$root/native-lib" "$root/usr-lib/modules/$release" "$root/src/kernels/$release" "$root/results"
    local item
    for item in /usr/lib/*; do
        [[ ${item##*/} != modules && ${item##*/} != src ]] || continue
        ln -s -- "$root/native-lib/${item##*/}" "$root/usr-lib/${item##*/}"
    done
    printf 'fixture kernel\n' > "$root/usr-lib/modules/$release/vmlinuz"
    printf 'ID=azurelinux\nVERSION_ID=4.0\n' > "$root/os-release"
    oci_fixture_rpm_data "$project" azure-linux/4.0 "$root" isoami-azurelinux-base
    cp -- "$profile"/{install-repository-packages.sh,oci-rpm-policy.json,oci-rpms.tsv,azure-linux-base.repo,azure-linux-4-signing-key.asc,packages.txt} "$root/assets/"
    cp -- "$project"/guest/{oci-rpm-policy.sh,oci-rpm-install.sh} "$root/assets/"
    cp -- "$BATS_TEST_DIRNAME/lib/oci-mock-rpm-version.sh" "$root/bin/"
    cat > "$root/bin/dnf5" <<'MOCK'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$MOCK_CALLS"
case " $* " in
    *' repoquery '*)
        if [[ $* == *'%{repoid}'* || $* == *'%{repo_id}'* ]]; then
            cat "$MOCK_OCI/oci-candidates.tsv"
        else
            printf '%s\n' "$MOCK_KERNEL"
        fi
        ;;
    *' upgrade '*)
        exit "${MOCK_UPGRADE_STATUS:-0}"
        ;;
esac
MOCK
    cat > "$root/bin/rpm" <<'MOCK'
#!/usr/bin/env bash
set -eu
case $1 in
    --eval) exec "$MOCK_OCI/bin/oci-mock-rpm-version.sh" "$@" ;;
    -qa)
        if [[ $* == *'\t'* || $* == *$'\t'* ]]; then
            cat "$MOCK_OCI/oci-installed.tsv"
        else
            printf '%s\n' 'kernel-devel-0:6.18.64-1.1.azl4.x86_64' 'kernel-core-0:6.18.64-1.1.azl4.x86_64'
        fi
        ;;
esac
MOCK
    cat > "$root/bin/rpmkeys" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ $# == 2 && $1 == --import && -r $2 ]]
MOCK
    chmod 0755 -- "$root"/bin/*
}

azure_packages() {
    unshare -Urn -- bwrap --die-with-parent --ro-bind / / --dev /dev --proc /proc \
        --tmpfs /etc --ro-bind "$root/os-release" /etc/os-release --tmpfs /var --tmpfs /tmp \
        --bind "$root/results" /var/lib/iso-ami --bind "$root" "$root" \
        --ro-bind /usr/lib "$root/native-lib" --ro-bind "$root/usr-lib" /usr/lib \
        --ro-bind "$root/src" /usr/src \
        --setenv PATH "$root/bin:$PATH" --setenv MOCK_CALLS "$root/dnf.calls" --setenv MOCK_OCI "$root" \
        --setenv MOCK_KERNEL "$1" --setenv MOCK_UPGRADE_STATUS "${2:-0}" \
        bash "$root/assets/install-repository-packages.sh" --packages-only
}

# bats test_tags=regression,builder,azure-linux,repository
function test_azure_repository_resolves_exact_running_kernel_and_devel { #@test
    command -v bwrap >/dev/null || skip 'requires bubblewrap'
    run --separate-stderr azure_packages "$release"
    [[ $status -eq 0 ]]
    grep -q -- "--repo=isoami-azurelinux-base .*repoquery" "$root/dnf.calls"
    grep -q -- "--repo=isoami-azurelinux-base .*upgrade" "$root/dnf.calls"
    grep -q -- "install kernel-$release kernel-core-$release kernel-modules-$release kernel-modules-core-$release kernel-devel-$release kernel-devel-matched-$release" "$root/dnf.calls"
    grep -Fq -- ' cloud-utils-growpart e2fsprogs lvm2 ' "$root/dnf.calls"
    local digest
    digest=$(sha256sum < "$root/results/repository-install.rpms")
    jq -e --arg release "$release" --arg sha "${digest%% *}" \
        '.schema == 1 and .kernel_release == $release and .repos == ["isoami-azurelinux-base"] and .rpm_manifest_sha256 == $sha' \
        "$root/results/repository-install.json"
    grep -Fq -- ' azurelinux-release-0:9.9-99.vmfixture.noarch' "$root/dnf.calls"
    ! grep -Fq -- ' azurelinux-release-container.noarch' "$root/dnf.calls"
    jq -e '.counts == {inventory:81,include:78,map:3,exclude:0,installed:81}' "$root/results/oci-rpm-install.json"
}

# bats test_tags=regression,builder,azure-linux,repository
function test_azure_repository_refuses_ambiguous_or_failed_resolution { #@test
    command -v bwrap >/dev/null || skip 'requires bubblewrap'
    run --separate-stderr azure_packages "$release"$'\n'"$release"
    [[ $status -eq 1 && $stderr == *'did not resolve exactly one'* ]]
    [[ $(wc -l < "$root/dnf.calls") -eq 1 && ! -e $root/results/repository-install.json ]]

    rm -- "$root/dnf.calls"
    run --separate-stderr azure_packages "$release" 42
    [[ $status -ne 0 && ! -e $root/results/repository-install.json && ! -e $root/results/oci-rpm-install.json ]]
    grep -q -- ' upgrade' "$root/dnf.calls"
    ! grep -q -- ' install ' "$root/dnf.calls"
}

# bats test_tags=regression,builder,azure-linux,repository,oci
function test_azure_repository_rejects_missing_oci_candidate_before_install { #@test
    command -v bwrap >/dev/null || skip 'requires bubblewrap'
    sed -i '/^bash\t/d' "$root/oci-candidates.tsv"
    run --separate-stderr azure_packages "$release"
    [[ $status -ne 0 && ! -e $root/results/repository-install.json && ! -e $root/results/oci-rpm-install.json ]]
    ! grep -q -- ' install ' "$root/dnf.calls"
}
