#!/usr/bin/env bash
# Purpose: Build deterministic repository and RPM database doubles for OCI RPM policy tests.
# Prerequisites: Bash, jq, awk, and the shipped OCI RPM profile assets.
# Usage examples: Load from an OCI or builder Bats suite and call oci_fixture_rpm_data.
# Known limitations: Package rows simulate repository metadata and installed package identities.
# AI generation info: OpenAI Codex, 2026-12-08.

oci_fixture_rpm_data() {
    local project=$1 profile_id=$2 fixture_dir=$3 repo=$4 profile
    profile="$project/profiles/${profile_id/\//-}"
    mkdir -p -- "$fixture_dir"
    bash "$project/guest/oci-rpm-policy.sh" plan "$profile/oci-rpm-policy.json" \
        "$profile/oci-rpms.tsv" "$profile_id" > "$fixture_dir/oci-plan.json" || return
    jq -er '.requests[]' "$fixture_dir/oci-plan.json" > "$fixture_dir/oci-requests.txt" || return
    # Retain the exact OCI EVR for equal-name cases. Target-only VM replacements
    # get a distinct value so the tests can observe their own NEVRA after install.
    LC_ALL=C awk -F '\t' -v OFS='\t' '
        NR == FNR { entries[$1 "." $5] = $0; next }
        $0 in entries { print entries[$0]; next }
        {
            arch = $0
            sub(/^.*[.]/, "", arch)
            name = substr($0, 1, length($0) - length(arch) - 1)
            print name, 0, "9.9", "99.vmfixture", arch
        }
    ' "$profile/oci-rpms.tsv" "$fixture_dir/oci-requests.txt" > "$fixture_dir/oci-installed.tsv" || return
    LC_ALL=C awk -v repo="$repo" '{ print $0 "\t" repo }' "$fixture_dir/oci-installed.tsv" \
        > "$fixture_dir/oci-candidates.tsv"
}
