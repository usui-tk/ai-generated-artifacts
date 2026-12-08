#!/usr/bin/env bash

# Purpose: Resolve and record OCI-derived RPMs within guest repository provisioning.
# Prerequisites: Source this library from an RPM guest installer with Bash, jq, rpm and DNF.
# Usage examples: oci_rpm_resolve "$assets" oracle-linux/10 "$work" dnf "${dnf_opts[@]}"
# Known limitations: Use only with the profile's enabled official repositories.
# AI generation info: OpenAI Codex, 2026-12-08.

oci_rpm_resolve() {
    local assets=$1 profile_id=$2 work=$3
    shift 3
    local query_format=$'%{name}\t%{epoch}\t%{version}\t%{release}\t%{arch}\t%{repoid}'
    local -a requests
    # DNF 4 terminates each formatted result itself.
    if [[ $1 == dnf5 ]]; then query_format+=$'\n'; fi
    bash "$assets/oci-rpm-policy.sh" plan "$assets/oci-rpm-policy.json" "$assets/oci-rpms.tsv" "$profile_id" > "$work/oci-plan.json" ||
        return 1
    jq -er '.requests[]' "$work/oci-plan.json" > "$work/oci-requests" || return 1
    mapfile -t requests < "$work/oci-requests"
    "$@" -q repoquery --available --latest-limit=1 "--queryformat=$query_format" "${requests[@]}" > "$work/oci-candidates.tsv" ||
        return 1
    bash "$assets/oci-rpm-policy.sh" resolve "$work/oci-plan.json" "$work/oci-candidates.tsv" > "$work/oci-rpm-resolved.json" ||
        return 1
    jq -er '.packages[].nevra' "$work/oci-rpm-resolved.json" > "$work/oci-nevras"
}

oci_rpm_record() {
    local assets=$1 work=$2 state=$3
    LC_ALL=C rpm -qa --qf '%{NAME}\t%{EPOCHNUM}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\n' > "$work/oci-installed.tsv" ||
        return 1
    bash "$assets/oci-rpm-policy.sh" verify "$work/oci-rpm-resolved.json" "$work/oci-installed.tsv" > "$work/oci-rpm-install.json" ||
        return 1
    install -m 0644 -- "$assets/oci-rpm-policy.sh" "$state/oci-rpm-policy.sh" || return 1
    mv -fT -- "$work/oci-rpm-resolved.json" "$state/oci-rpm-resolved.json" &&
        mv -fT -- "$work/oci-rpm-install.json" "$state/oci-rpm-install.json"
}
