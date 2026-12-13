#!/usr/bin/env bats
# Purpose: Verify the official OCI RPM baseline, exact package resolution, and installed proof.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, jq, coreutils, and awk.
# Usage examples: bats tests/oci-test-rpm-policy.bats
# Known limitations: Package metadata and RPM version comparison use deterministic command doubles.
# AI generation info: OpenAI Codex, 2026-12-08.

# shellcheck source=lib/oci-lib-rpm-fixture.sh
source "$BATS_TEST_DIRNAME/lib/oci-lib-rpm-fixture.sh"

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    project=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    policy_tool=$project/guest/oci-rpm-policy.sh
    profiles=$project/profiles
    lock=$project/tests/oci-lock-guest-images.json
    work=$BATS_TEST_TMPDIR
    mkdir -- "$work/bin"
    ln -s -- "$BATS_TEST_DIRNAME/lib/oci-mock-rpm-version.sh" "$work/bin/rpm"
    export PATH="$work/bin:$PATH"
}

generate_plan() {
    local profile_id=$1 profile="$profiles/${1/\//-}"
    bash "$policy_tool" plan "$profile/oci-rpm-policy.json" "$profile/oci-rpms.tsv" "$profile_id"
}

generate_azure_fixture() {
    oci_fixture_rpm_data "$project" azure-linux/4.0 "$work" isoami-azurelinux-base
}

generate_azure_resolution() {
    generate_azure_fixture &&
        bash "$policy_tool" resolve "$work/oci-plan.json" "$work/oci-candidates.tsv" > "$work/resolved.json"
}

# bats test_tags=regression,oci,rpm,oracle-linux
function test_oci_rpm_plan_binds_oracle_inventory_to_official_digest { #@test
    run --separate-stderr generate_plan oracle-linux/10
    [[ $status == 0 && -z $stderr ]]
    local digest image
    digest=$(sha256sum < "$profiles/oracle-linux-10/oci-rpms.tsv")
    image=$(jq -er '.images["oracle-linux/10"].image' "$lock")
    jq -e --arg digest "${digest%% *}" --arg image "$image" '
        .schema == 1 and .profile_id == "oracle-linux/10" and .image == $image
        and .inventory_sha256 == $digest and (.policy_sha256 | test("^[a-f0-9]{64}$"))
        and .repositories == ["isoami-ol10-baseos","isoami-ol10-appstream","isoami-ol10-uekr8"]
        and (.decisions | length) == 167 and (.requests | length) == 165
        and (.requests | unique | length) == 165 and (.requests | index("bash.x86_64")) != null
        and ([.decisions[] | select(.action == "exclude")] | length) == 2
        and all(.decisions[] | select(.action == "exclude");
            .source.name == "gpg-pubkey" and .source.arch == "(none)"
            and .target == null and (.reason | length) > 0)
    ' <<< "$output"
}

# bats test_tags=regression,oci,rpm,azure-linux
function test_oci_rpm_plan_maps_azure_container_identity_to_vm_packages { #@test
    run --separate-stderr generate_plan azure-linux/4.0
    [[ $status == 0 && -z $stderr ]]
    local digest image
    digest=$(sha256sum < "$profiles/azure-linux-4.0/oci-rpms.tsv")
    image=$(jq -er '.images["azure-linux/4.0"].image' "$lock")
    jq -e --arg digest "${digest%% *}" --arg image "$image" '
        .profile_id == "azure-linux/4.0" and .image == $image and .inventory_sha256 == $digest
        and .repositories == ["isoami-azurelinux-base"]
        and (.decisions | length) == 81 and (.requests | length) == 81
        and ([.decisions[] | select(.action == "map")] | length) == 5
        and any(.decisions[]; .source.identity == "libcurl-minimal.x86_64"
            and .target == "libcurl.x86_64" and .action == "map" and (.reason | length) > 0)
        and (.requests | index("libcurl-minimal.x86_64") == null)
        and any(.decisions[]; .source.identity == "coreutils-single.x86_64"
            and .target == "coreutils.x86_64" and .action == "map" and (.reason | length) > 0)
        and (.requests | index("coreutils-single.x86_64") == null)
        and (.requests | index("coreutils.x86_64") != null and index("libcurl.x86_64") != null)
        and any(.decisions[]; .source.name == "azurelinux-release-container" and .target == "azurelinux-release.noarch"
            and .action == "map" and (.reason | length) > 0)
        and any(.decisions[]; .source.name == "azurelinux-release-identity-container"
            and .target == "azurelinux-release-identity-basic.noarch" and .action == "map" and (.reason | length) > 0)
        and all(.requests[]; . != "azurelinux-release-container.noarch" and . != "azurelinux-release-identity-container.noarch")
        and any(.decisions[]; .source.name == "systemd-standalone-sysusers"
            and .target == "systemd-sysusers.x86_64" and .action == "map" and (.reason | length) > 0)
        and (.requests | index("systemd-sysusers.x86_64")) != null
        and (.requests | index("systemd-standalone-sysusers.x86_64")) == null
    ' <<< "$output"
}

# bats test_tags=regression,oci,rpm,policy
function test_oci_rpm_plan_rejects_profile_digest_count_or_malformed_rows { #@test
    local profile=$profiles/azure-linux-4.0 policy inventory digest
    policy=$profile/oci-rpm-policy.json
    inventory=$profile/oci-rpms.tsv
    run --separate-stderr bash "$policy_tool" plan "$policy" "$inventory" oracle-linux/10
    [[ $status != 0 && -z $output ]]
    cp -- "$inventory" "$work/inventory.tsv"
    printf 'invalid row\n' >> "$work/inventory.tsv"
    run --separate-stderr bash "$policy_tool" plan "$policy" "$work/inventory.tsv" azure-linux/4.0
    [[ $status != 0 && -z $output ]]
    digest=$(sha256sum < "$work/inventory.tsv")
    jq --arg digest "${digest%% *}" '.inventory_sha256=$digest' "$policy" > "$work/policy.json"
    run --separate-stderr bash "$policy_tool" plan "$work/policy.json" "$work/inventory.tsv" azure-linux/4.0
    [[ $status != 0 && -z $output ]]
    jq --arg digest "${digest%% *}" '.inventory_sha256=$digest | .inventory_rows+=1' \
        "$policy" > "$work/policy.json"
    run --separate-stderr bash "$policy_tool" plan "$work/policy.json" "$work/inventory.tsv" azure-linux/4.0
    [[ $status != 0 && -z $output ]]
}

# bats test_tags=regression,oci,rpm,resolve
function test_oci_rpm_resolves_only_exact_approved_candidates { #@test
    generate_azure_resolution
    jq -e '
        (.packages | length) == 81 and (.requests | length) == 81
        and ([.packages[].identity] | sort) == (.requests | sort)
        and all(.packages[]; .repositories == ["isoami-azurelinux-base"] and (.nevra | length) > 0)
        and any(.packages[]; .identity == "azurelinux-release.noarch" and .nevra == "azurelinux-release-0:9.9-99.vmfixture.noarch")
    ' "$work/resolved.json"
}

# bats test_tags=regression,oci,rpm,resolve
function test_oci_rpm_rejects_missing_candidate_and_unapproved_repo { #@test
    generate_azure_fixture
    sed '/^bash\t/d' "$work/oci-candidates.tsv" > "$work/invalid.tsv"
    run --separate-stderr bash "$policy_tool" resolve "$work/oci-plan.json" "$work/invalid.tsv"
    [[ $status != 0 && -z $output && $stderr == *bash* ]]
    sed '1s/isoami-azurelinux-base$/foreign-repo/' "$work/oci-candidates.tsv" > "$work/invalid.tsv"
    run --separate-stderr bash "$policy_tool" resolve "$work/oci-plan.json" "$work/invalid.tsv"
    [[ $status != 0 && -z $output ]]
}

# bats test_tags=regression,oci,rpm,resolve
function test_oci_rpm_rejects_wrong_name_arch_malformed_and_conflicting_candidates { #@test
    generate_azure_fixture
    local substitution
    for substitution in 's/^bash\t/unrequested\t/' 's/\tx86_64\t/\ti686\t/' 's/\tisoami-azurelinux-base$//'; do
        sed "$substitution" "$work/oci-candidates.tsv" > "$work/invalid.tsv"
        run --separate-stderr bash "$policy_tool" resolve "$work/oci-plan.json" "$work/invalid.tsv"
        [[ $status != 0 && -z $output ]]
    done
    {
        cat "$work/oci-candidates.tsv"
        printf 'bash\t0\t999\t1.azl4\tx86_64\tisoami-azurelinux-base\n'
    } > "$work/invalid.tsv"
    run --separate-stderr bash "$policy_tool" resolve "$work/oci-plan.json" "$work/invalid.tsv"
    [[ $status != 0 && -z $output ]]
}

# bats test_tags=regression,oci,rpm,resolve
function test_oci_rpm_rejects_source_version_downgrade { #@test
    generate_azure_fixture
    awk -F '\t' -v OFS='\t' '$1 == "bash" {$3="1"} {print}' "$work/oci-candidates.tsv" > "$work/invalid.tsv"
    run --separate-stderr bash "$policy_tool" resolve "$work/oci-plan.json" "$work/invalid.tsv"
    [[ $status != 0 && -z $output && $stderr == *bash* ]]
}

# bats test_tags=regression,oci,rpm,proof
function test_oci_rpm_verify_binds_resolved_nevra_and_explains_all_rows { #@test
    generate_azure_resolution
    run --separate-stderr bash "$policy_tool" verify "$work/resolved.json" "$work/oci-installed.tsv"
    [[ $status == 0 && -z $stderr ]]
    local digest
    digest=$(sha256sum < "$work/resolved.json")
    jq -e --arg digest "${digest%% *}" '
        .schema == 1 and .profile_id == "azure-linux/4.0" and .resolved_sha256 == $digest
        and .counts == {inventory:81,include:76,map:5,exclude:0,installed:81}
        and (.decisions | length) == 81 and (.resolved | length) == 81
    ' <<< "$output"
}

# bats test_tags=regression,oci,rpm,proof
function test_oci_rpm_verify_rejects_missing_wrong_version_or_leftover_replaced_package { #@test
    generate_azure_resolution
    local substitution
    for substitution in '/^bash\t/d' 's/^bash\t0\t[^\t]*/bash\t0\t1/'; do
        sed "$substitution" "$work/oci-installed.tsv" > "$work/invalid.tsv"
        run --separate-stderr bash "$policy_tool" verify "$work/resolved.json" "$work/invalid.tsv"
        [[ $status != 0 && -z $output && $stderr == *bash* ]]
    done
    {
        cat "$work/oci-installed.tsv"
        grep '^azurelinux-release-container' "$profiles/azure-linux-4.0/oci-rpms.tsv"
    } > "$work/invalid.tsv"
    run --separate-stderr bash "$policy_tool" verify "$work/resolved.json" "$work/invalid.tsv"
    [[ $status != 0 && -z $output ]]
}
