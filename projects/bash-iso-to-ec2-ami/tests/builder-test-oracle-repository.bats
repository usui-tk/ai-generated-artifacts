#!/usr/bin/env bats
# Purpose: Verify the Oracle Linux 10 repository transaction and UEK selection contract.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq and a working bubblewrap user namespace.
# Usage examples: bats tests/builder-test-oracle-repository.bats
# Known limitations: Runs the actual package helper with isolated package and boot command doubles.
# AI generation info: OpenAI Codex, 2026-12-08.

# shellcheck source=lib/oci-lib-rpm-fixture.sh
source "$BATS_TEST_DIRNAME/lib/oci-lib-rpm-fixture.sh"

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    command -v bwrap >/dev/null || skip 'bubblewrap is required for the Oracle package transaction fixture'
    ORACLE_FIXTURE="$BATS_TEST_TMPDIR/oracle"
    ORACLE_ROOT="$ORACLE_FIXTURE/root"
    ORACLE_STATE="$ORACLE_FIXTURE/state"
    project=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    profile="$project/profiles/oracle-linux-10"
    ORACLE_REPO="$profile/oracle-linux-10.repo"
    ORACLE_RELEASE=6.12.0-209.119.7.el10uek.x86_64
    mkdir -p "$ORACLE_ROOT"/{boot,dev,proc,tmp,usr,native-lib,fixture,mock,etc/pki/rpm-gpg,etc/iso-ami/repos,etc/sysconfig,var/lib/iso-ami}
    mkdir -p "$ORACLE_FIXTURE/lib/modules/$ORACLE_RELEASE/build" "$ORACLE_STATE"
    cp -- "$profile"/{install-uek.sh,oci-rpm-policy.json,oci-rpms.tsv} "$ORACLE_ROOT/fixture/"
    cp -- "$project"/guest/{oci-rpm-policy.sh,oci-rpm-install.sh} "$ORACLE_ROOT/fixture/"
    cp -- "$BATS_TEST_DIRNAME/lib/oci-mock-rpm-version.sh" "$ORACLE_ROOT/mock/"
    oci_fixture_rpm_data "$project" oracle-linux/10 "$ORACLE_ROOT/fixture" isoami-ol10-baseos
    local entry
    for entry in /usr/lib/*; do
        [[ ${entry##*/} == modules ]] || ln -s "/native-lib/${entry##*/}" "$ORACLE_FIXTURE/lib/${entry##*/}"
    done
    for entry in bin lib lib64; do ln -s "usr/$entry" "$ORACLE_ROOT/$entry"; done
    printf 'ID=ol\nVERSION_ID="10.3"\n' > "$ORACLE_ROOT/etc/os-release"
    printf 'synthetic fixture key location\n' > "$ORACLE_ROOT/etc/pki/rpm-gpg/RPM-GPG-KEY-oracle"
    cp -- "$ORACLE_REPO" "$ORACLE_ROOT/etc/iso-ami/repos/oracle-linux-10.repo"
    printf '%s\n' '# generated fixture' 'DEFAULTKERNEL=kernel' 'UPDATEDEFAULT=no' \
        'export DEFAULTKERNEL=another-kernel' 'OTHER_POLICY=keep' > "$ORACLE_ROOT/etc/sysconfig/kernel"
    printf 'synthetic image\n' > "$ORACLE_ROOT/boot/vmlinuz-$ORACLE_RELEASE"
    touch -- "$ORACLE_FIXTURE/lib/modules/$ORACLE_RELEASE/build/Makefile"
    printf 'synthetic symbol index\n' > "$ORACLE_FIXTURE/lib/modules/$ORACLE_RELEASE/build/Module.symvers"
    cat > "$ORACLE_ROOT/mock/oracle-command" <<'MOCK'
#!/usr/bin/env bash
set -eu
name=${0##*/}
printf '%s %s\n' "$name" "$*" >> /var/lib/iso-ami/commands
case $name in
    dnf)
        [[ "$*" == *'--setopt=reposdir=/etc/iso-ami/repos'* ]]
        if [[ "$*" == *' makecache'* ]]; then
            [[ "${ORACLE_SCENARIO:-}" != unavailable ]]
        elif [[ "$*" == *' repoquery '* ]]; then
            if [[ $* == *'%{repoid}'* || $* == *'%{repo_id}'* ]]; then
                cat /fixture/oci-candidates.tsv
            elif [[ "${ORACLE_SCENARIO:-}" == mismatch ]]; then
                printf '%s\n' 6.12.0-264.14.1.el10_3.x86_64
            else
                printf '%s\n' "$ORACLE_RELEASE"
            fi
        fi
        ;;
    rpm)
        if [[ $1 == --eval ]]; then
            exec /mock/oci-mock-rpm-version.sh "$@"
        elif [[ $1 == -qa ]]; then
            if [[ $* == *'\t'* || $* == *$'\t'* ]]; then
                cat /fixture/oci-installed.tsv
            else
                printf '%s\n' "kernel-uek-0:$ORACLE_RELEASE" "ca-certificates-0:1.0-1.noarch"
            fi
        elif [[ "${ORACLE_SCENARIO:-}" == missing-devel && "${!#}" == "kernel-uek-devel-$ORACLE_RELEASE" ]]; then
            exit 1
        fi
        ;;
    grubby)
        if [[ $1 == --set-default ]]; then
            printf '%s\n' "$2" > /var/lib/iso-ami/default-kernel
        elif [[ $1 == --default-kernel ]]; then
            cat /var/lib/iso-ami/default-kernel
        fi
        ;;
    systemctl) [[ $* == 'enable serial-getty@ttyS0.service' ]] ;;
esac
MOCK
    chmod 755 "$ORACLE_ROOT/mock/oracle-command"
    for entry in dnf rpm grubby systemctl; do ln -s oracle-command "$ORACLE_ROOT/mock/$entry"; done
    # shellcheck disable=SC2016
    if ! oracle_uek_namespace /bin/bash -c '[[ $EUID == 0 ]]'; then
        skip 'bubblewrap user namespace cannot run the isolated fixture'
    fi
}

oracle_uek_namespace() {
    bwrap --unshare-user --uid 0 --gid 0 --die-with-parent --ro-bind "$ORACLE_ROOT" / \
        --ro-bind /usr /usr --ro-bind /usr/lib /native-lib \
        --ro-bind "$ORACLE_FIXTURE/lib" /usr/lib \
        --bind "$ORACLE_STATE" /var/lib/iso-ami --bind "$ORACLE_ROOT/etc/sysconfig" /etc/sysconfig \
        --tmpfs /tmp --dev /dev --proc /proc \
        --setenv PATH /mock:/usr/bin --setenv ORACLE_RELEASE "$ORACLE_RELEASE" \
        --setenv ORACLE_SCENARIO "${ORACLE_SCENARIO:-}" "$@"
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_repositories_select_matching_uek_and_exact_efi_default { #@test
    mkdir -p "$ORACLE_ROOT/sys/firmware/efi"
    run --separate-stderr oracle_uek_namespace /bin/bash /fixture/install-uek.sh --apply
    [[ $status == 0 && $output == *"$ORACLE_RELEASE"* ]]
    local name digest
    for name in kernel-uek kernel-uek-core kernel-uek-modules-core kernel-uek-modules kernel-uek-devel; do
        grep -Fq -- " $name-$ORACLE_RELEASE " "$ORACLE_STATE/commands"
    done
    grep -Fxq "grubby --set-default /boot/vmlinuz-$ORACLE_RELEASE" "$ORACLE_STATE/commands"
    grep -Fxq "grubby --update-kernel /boot/vmlinuz-$ORACLE_RELEASE --args console=tty0 console=ttyS0,115200n8" "$ORACLE_STATE/commands"
    grep -Fxq 'systemctl enable serial-getty@ttyS0.service' "$ORACLE_STATE/commands"
    grep -Fq -- ' cloud-utils-growpart' "$ORACLE_STATE/commands"
    [[ $(cat "$ORACLE_ROOT/etc/sysconfig/kernel") == \
        $'# generated fixture\nOTHER_POLICY=keep\nUPDATEDEFAULT=yes\nDEFAULTKERNEL=kernel-uek-core' ]]
    digest=$(sha256sum < "$ORACLE_STATE/repository-install.rpms")
    jq -e --arg release "$ORACLE_RELEASE" --arg digest "${digest%% *}" '
        .schema == 1 and .kernel_release == $release and .rpm_manifest_sha256 == $digest and
        .repos == ["isoami-ol10-baseos","isoami-ol10-appstream","isoami-ol10-uekr8"] and
        .kernel_update_policy == {default_kernel_package:"kernel-uek-core",update_default:true}
    ' "$ORACLE_STATE/repository-install.json"
    grep -Fq -- ' bash-0:5.2.26-6.el10.x86_64' "$ORACLE_STATE/commands"
    jq -e '.counts == {inventory:167,include:165,map:0,exclude:2,installed:165}' "$ORACLE_STATE/oci-rpm-install.json"
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_repositories_stop_before_install_if_metadata_unavailable { #@test
    ORACLE_SCENARIO=unavailable run --separate-stderr oracle_uek_namespace /bin/bash /fixture/install-uek.sh --apply --packages-only
    [[ $status != 0 && $stderr == *'cannot refresh all required Oracle production repositories'* ]]
    [[ ! -e $ORACLE_STATE/repository-install.json ]]
    ! grep -Eq ' repoquery | upgrade$| install ' "$ORACLE_STATE/commands"
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_repositories_reject_rhck_candidate_or_missing_uek_devel { #@test
    ORACLE_SCENARIO=mismatch run --separate-stderr oracle_uek_namespace /bin/bash /fixture/install-uek.sh --apply --packages-only
    [[ $status != 0 && $stderr == *'did not return one supported UEK Release 8 build'* ]]
    ! grep -Eq ' upgrade$| install ' "$ORACLE_STATE/commands"
    ORACLE_SCENARIO=missing-devel run --separate-stderr oracle_uek_namespace /bin/bash /fixture/install-uek.sh --apply --packages-only
    [[ $status != 0 && $stderr == *"selected UEK RPM was not installed: kernel-uek-devel-$ORACLE_RELEASE"* ]]
    [[ ! -e $ORACLE_STATE/repository-install.json ]]
}

# bats test_tags=regression,builder,oracle-linux,uefi
function test_oracle_packages_only_preserves_container_boot_namespace { #@test
    run --separate-stderr oracle_uek_namespace /bin/bash /fixture/install-uek.sh --apply
    [[ $status != 0 && $stderr == *'UEFI installation is required'* && ! -e $ORACLE_STATE/commands ]]
    run --separate-stderr oracle_uek_namespace /bin/bash /fixture/install-uek.sh --apply --packages-only
    [[ $status == 0 && -s $ORACLE_STATE/repository-install.json ]]
    ! grep -Eq '^(grubby|systemctl) ' "$ORACLE_STATE/commands"
    grep -Fxq 'DEFAULTKERNEL=kernel' "$ORACLE_ROOT/etc/sysconfig/kernel"
}

# bats test_tags=regression,builder,oracle-linux,repository,oci
function test_oracle_repositories_refuse_missing_oci_install_proof { #@test
    sed -i '/^bash\t/d' "$ORACLE_ROOT/fixture/oci-installed.tsv"
    run --separate-stderr oracle_uek_namespace /bin/bash /fixture/install-uek.sh --apply --packages-only
    [[ $status -ne 0 && ! -e $ORACLE_STATE/repository-install.json && ! -e $ORACLE_STATE/oci-rpm-install.json ]]
    grep -Fq -- ' bash-0:5.2.26-6.el10.x86_64' "$ORACLE_STATE/commands"
}
