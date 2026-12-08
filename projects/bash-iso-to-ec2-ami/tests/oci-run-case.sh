#!/usr/bin/env bash
# Purpose: Evaluate a single AWS CLI, SSM Agent, or ENA case offline inside a test container.
# Prerequisites: The pinned base image and the /project, /fixtures, and /out mounts.
# Usage examples: /bin/bash /project/tests/oci-run-case.sh azure4-ssm
# Known limitations: Guest boot, driver loading, and AWS service connectivity require integration tests.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail
umask 077

case_name=${1:?missing case name}
fixtures=/fixtures
project=/project
results=/out
azure_profile=$project/profiles/azure-linux-4.0/guest.json
export LC_ALL=C HOME=/tmp/isoami-home AWS_EC2_METADATA_DISABLED=true
export AWS_PAGER='' AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null
mkdir -p -- "$HOME"

blocked() { printf 'fixture setup blocked: %s\n' "$*" >&2; exit 3; }
failed() { printf 'test failed: %s\n' "$*" >&2; exit 1; }

[[ $(id -u) == 0 ]] || blocked 'this case requires root inside the disposable container'
[[ -r $fixtures/SHA256SUMS && -w $results ]] || blocked 'fixture or output mount unavailable'
printf 'Case: %s\nHost kernel seen by the container: %s\n' "$case_name" "$(uname -r)"
cat /etc/os-release
for command_name in rpm rpmkeys; do
    command -v "$command_name" >/dev/null || blocked "$command_name is missing from the base image"
done
case "$case_name" in
    al2023-awscli) package_manager=(dnf --noplugins --disablerepo='*') ;;
    azure4*) package_manager=(dnf5 --disable-plugin='*' --disable-repo='*') ;;
    *) failed "unknown case: $case_name" ;;
esac
command -v "${package_manager[0]}" >/dev/null || blocked "${package_manager[0]} is missing from the base image"

shopt -s nullglob
rpms=("$fixtures"/rpms/*.rpm)
(( ${#rpms[@]} > 0 )) || blocked 'no dependency RPMs'
rpm_db=$(mktemp -d)
trap 'rm -rf -- "$rpm_db"' EXIT
rpm --dbpath "$rpm_db" --initdb
rpmkeys --dbpath "$rpm_db" --import "$fixtures/vendor-rpm-key.asc"
for rpm_file in "${rpms[@]}"; do
    if ! signatures=$(rpmkeys --dbpath "$rpm_db" -Kv "$rpm_file" 2>&1) ||
        ! grep -qiE 'signature.*:[[:space:]]+OK([[:space:]]|$)' <<< "$signatures"; then
        printf '%s\n' "$signatures" >&2
        failed "RPM does not have a valid signature from the pinned vendor key: ${rpm_file##*/}"
    fi
    printf '%s\t' "${rpm_file##*/}"
    rpm -qp --queryformat '%{NAME}\t%{EPOCHNUM}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\n' "$rpm_file"
done > "$results/fixture-rpms.tsv"
rpmkeys --import "$fixtures/vendor-rpm-key.asc"

record_installed_rpms() {
    rpm -qa --queryformat '%{NAME}\t%{EPOCHNUM}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\n' |
        sort > "$results/installed-rpms.tsv"
}

install_dependencies() {
    if (( $# > 0 )); then
        "${package_manager[@]}" -y --setopt=localpkg_gpgcheck=1 --setopt=gpgcheck=1 \
            --setopt=install_weak_deps=0 install "$@" ||
            blocked 'offline dependency transaction failed. Inspect the local RPM closure'
    fi
}

check_digest() {
    local input=$1 expected=$2 observed
    observed=$(sha256sum < "$input")
    [[ ${observed%% *} == "$expected" ]] || failed "fixture does not match the project profile: ${input##*/}"
}
case "$case_name" in
    al2023-awscli)
        # Keep the native CLI RPM for the production install entrypoint.
        if rpm -q awscli-2 >/dev/null 2>&1; then
            blocked 'the base already contains awscli-2, so a fresh installation cannot be tested'
        fi
        dependencies=()
        cli_count=0
        for rpm_file in "${rpms[@]}"; do
            package=$(rpm -qp --queryformat '%{NAME}' "$rpm_file")
            case "$package" in
                awscli-2) (( cli_count += 1 )) ;;
                jq|oniguruma) dependencies+=("$rpm_file") ;;
            esac
        done
        [[ $cli_count == 1 ]] || blocked 'fixture must contain exactly one awscli-2 RPM'
        install_dependencies "${dependencies[@]}"
        if ! command -v jq >/dev/null || ! command -v gpg >/dev/null; then
            blocked 'the RPM closure must provide jq and gpg'
        fi
        if rpm -q awscli-2 >/dev/null 2>&1; then
            failed 'dependency setup installed awscli-2 before the tested installer'
        fi
        bash "$project/tools/install-host-awscli.sh" --fixtures "$fixtures/rpms" --apply
        # shellcheck source=lib/aws-cli.sh
        source "$project/lib/aws-cli.sh"
        aws_cli_native_probe awscli-2 > "$results/awscli-native.json"
        jq -e '.ready and .v2 and .package == "awscli-2"' "$results/awscli-native.json" >/dev/null
        aws --version
        aws configure list > "$results/awscli-configure.txt"
        grep -Eq 'profile|access_key|region' "$results/awscli-configure.txt"
        aws_executable=$(jq -er '.resolved_path' "$results/awscli-native.json")
        bash "$project/tools/check-awscli-model.sh" "$aws_executable" > "$results/aws-cli-model.json"
        ;;
    azure4-ssm)
        install_dependencies "${rpms[@]}"
        command -v jq >/dev/null || blocked 'the RPM closure must provide jq'
        ssm_pin=$(jq -er '.guest.ssm_agent | [.version, .rpm_sha256, .signature_sha256] | @tsv' "$azure_profile")
        IFS=$'\t' read -r ssm_version ssm_rpm_digest ssm_signature_digest <<< "$ssm_pin"
        check_digest "$fixtures/amazon-ssm-agent.rpm.sig" "$ssm_signature_digest"
        if rpm -q amazon-ssm-agent >/dev/null 2>&1; then
            failed 'dependency setup installed amazon-ssm-agent before the tested installer'
        fi
        bash "$project/guest/install-ssm-agent.sh" \
            "$fixtures/amazon-ssm-agent.rpm" "$fixtures/amazon-ssm-agent.rpm.sig" \
            "$fixtures/amazon-ssm-agent.asc" "$ssm_version" "$ssm_rpm_digest"
        rpm -q amazon-ssm-agent
        amazon-ssm-agent -version
        ssm-cli help >/dev/null
        enabled=$(systemctl --root=/ is-enabled amazon-ssm-agent.service)
        [[ $enabled == enabled ]] || failed "expected enabled SSM unit, found $enabled"
        jq -n --arg version "$ssm_version" --arg unit "$enabled" \
            '{version:$version, binary_ran:true, unit_enablement:$unit, service_started:false, managed_node_checked:false}' \
            > "$results/ssm-offline.json"
        ;;
    azure4-ena-6.18.62|azure4-ena-6.18.64)
        install_dependencies "${rpms[@]}"
        command -v jq >/dev/null || blocked 'the RPM closure must provide jq'
        ena_pin=$(jq -er '.guest.source_archive | [.version, .filename, .sha256] | @tsv' "$azure_profile")
        IFS=$'\t' read -r ena_version ena_archive ena_digest <<< "$ena_pin"
        kernel_release=${case_name#azure4-ena-}-1.1.azl4.x86_64
        rpm -q "kernel-devel-$kernel_release" "kernel-modules-core-$kernel_release" \
            || blocked "matching kernel-devel and kernel-modules-core missing for $kernel_release"
        mkdir -p /etc/dkms/framework.conf.d
        # Empty values disable these DKMS hooks, including host module loads.
        printf 'modprobe_on_install=""\npost_transaction=""\n' > /etc/dkms/framework.conf.d/90-iso-ami-oci.conf
        bash "$project/guest/ena.sh" --install --kernel-release "$kernel_release" \
            --source "$fixtures/$ena_archive" --version "$ena_version" --sha256 "$ena_digest" \
            --evidence "$results/ena.json"
        jq -e --arg kernel "$kernel_release" --arg version "$ena_version" --arg source "$ena_digest" \
            '.kernel_release == $kernel and .ena_version == $version and .source_sha256 == $source and
             (.module_sha256 | test("^[a-f0-9]{64}$")) and .matched_symbol_crcs > 0' \
            "$results/ena.json" >/dev/null
        if [[ ${ISO_AMI_RETAIN_ENA_BUNDLE:-false} == true ]]; then
            bash "$project/guest/ena.sh" --verify --kernel-release "$kernel_release" \
                --version "$ena_version" --sha256 "$ena_digest" --bundle "$results/ena-bundle"
            (cd -- "$results/ena-bundle" && sha256sum -c --strict MANIFEST.sha256)
        fi
        ;;
esac
record_installed_rpms
