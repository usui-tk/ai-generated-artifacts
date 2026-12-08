#!/usr/bin/env bats

# Purpose: Verify the package-manager and vendor fallback decision for guest AWS tools.
# Prerequisites: Bash, Bats 1.14, jq, and a local Bubblewrap user namespace.
# Usage examples: bats tests/aws-test-guest-tools.bats
# Known limitations: Repository and signed installer boundaries are simulated here. OCI cases check vendor components.
# AI generation info: OpenAI Codex, 2026-12-08.

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    if ! command -v bwrap >/dev/null || ! command -v unshare >/dev/null; then skip 'requires an isolated user namespace'; fi
    PROJECT=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd)
    TEST_ROOT="$BATS_TEST_TMPDIR/fixture"
    KIT="$TEST_ROOT/kit"
    mkdir -p -- "$KIT/aws-cli" "$KIT/ssm" "$TEST_ROOT/"{run,local,bin,repos}
    export TEST_INVOCATIONS="$TEST_ROOT/invocations" MOCK_REPO_MODE=native
    cp -- "$PROJECT/guest/"{install-aws-tools.sh,aws-cli-proof.sh} "$KIT/"
    cp -- "$PROJECT/config/"{aws-cli-zip.lock.json,aws-cli-signing-key.asc,aws-ssm-agent-signing-key.asc} "$KIT/"
    printf '%s\n' 'synthetic SSM RPM' > "$KIT/ssm/amazon-ssm-agent.rpm"
    printf '%s\n' 'synthetic SSM signature' > "$KIT/ssm/amazon-ssm-agent.rpm.sig"
    write_ssm_fixture_profile oracle-linux-10

    cat > "$TEST_ROOT/bin/dnf" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'dnf %s\n' "$*" >> "$TEST_INVOCATIONS"
[[ " $* " == *" --repo=official-appstream "* &&
   " $* " == *" --setopt=official-appstream.skip_if_unavailable=False "* ]]
if [[ " $* " == *" repoquery "* ]]; then
    [[ " $* " == *" --refresh "* && " $* " == *" awscli2-2.* "* ]]
    case "$MOCK_REPO_MODE" in
        native|install-failure) printf 'awscli2 0 2.40.0 1.el10_3 noarch\n' ;;
        no-candidate) ;;
        repo-failure) exit 1 ;;
        invalid-metadata) printf 'repository refresh failed silently\n' ;;
    esac
else
    [[ " $* " == *" install awscli2-0:2.40.0-1.el10_3.noarch "* ]]
    [[ $MOCK_REPO_MODE == native ]]
fi
MOCK
    cp -- "$TEST_ROOT/bin/dnf" "$TEST_ROOT/bin/dnf5"
    cat > "$TEST_ROOT/bin/curl" <<'MOCK'
#!/usr/bin/env bash
printf 'unexpected curl\n' >> "$TEST_INVOCATIONS"
exit 44
MOCK
    for tool in rpm rpmkeys; do cp -- "$TEST_ROOT/bin/curl" "$TEST_ROOT/bin/$tool"; done
    chmod 755 -- "$TEST_ROOT/bin/"*
    cat > "$KIT/aws-cli.sh" <<'MOCK'
aws_cli_native_probe() {
    printf 'rpm probe %s\n' "$1" >> "$TEST_INVOCATIONS"
    jq -cn '{ready:true,package_nevra:"awscli2-0:2.40.0-1.el10_3.noarch",package:"awscli2",package_version:"2.40.0"}'
}
MOCK
    cat > "$KIT/install-awscli-zip.sh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'zip %s\n' "$*" >> "$TEST_INVOCATIONS"
jq -cn '{ready:true,version_id:"2.43.3"}'
MOCK
    cat > "$KIT/install-ssm-agent.sh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == --oracle-linux10 ]]; then
    printf 'ssm --oracle-linux10\n' >> "$TEST_INVOCATIONS"
    shift
fi
[[ $# == 5 && $1 == */amazon-ssm-agent.rpm && $2 == */amazon-ssm-agent.rpm.sig &&
   $3 == */aws-ssm-agent-signing-key.asc && $4 == 3.3.5828.0 ]]
printf 'ssm installed and enabled for next boot\n' >> "$TEST_INVOCATIONS"
MOCK
}

write_ssm_fixture_profile() {
    local profile=$1 rpm_sha sig_sha
    rpm_sha=$(sha256sum < "$KIT/ssm/amazon-ssm-agent.rpm")
    sig_sha=$(sha256sum < "$KIT/ssm/amazon-ssm-agent.rpm.sig")
    jq -e --arg rpm "${rpm_sha%% *}" --arg sig "${sig_sha%% *}" \
        '.guest.ssm_agent.rpm_sha256 = $rpm | .guest.ssm_agent.signature_sha256 = $sig
         | if .guest.repository_package_manager != "tdnf"
           then .guest.repository_ids = ["official-appstream"] else . end' \
        "$PROJECT/profiles/$profile/guest.json" > "$KIT/profile.json"
}

simulate_ssm_downloads() {
    export TEST_SSM_PAYLOADS="$TEST_ROOT/vendor-ssm"
    mv -- "$KIT/ssm" "$TEST_SSM_PAYLOADS"
    cat > "$TEST_ROOT/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
destination=''
while (( $# )); do
    case $1 in
        --output) destination=$2; shift 2 ;;
        --) shift; break ;;
        *) shift ;;
    esac
done
[[ $# -eq 1 && -n $destination ]]
printf 'curl %s\n' "$1" >> "$TEST_INVOCATIONS"
case "${1##*/}" in
    amazon-ssm-agent.rpm|amazon-ssm-agent.rpm.sig)
        cp -- "$TEST_SSM_PAYLOADS/${1##*/}" "$destination" ;;
    *) exit 44 ;;
esac
MOCK
}

run_guest_tools() {
    local manager=${1:-dnf}
    local reposdir=$TEST_ROOT/repos
    local -a repos=(--repo official-appstream)
    local -a scope=(unshare -Urn -- bwrap --die-with-parent --ro-bind / / --dev /dev --proc /proc
        --tmpfs /tmp --bind "$TEST_ROOT" "$TEST_ROOT" --bind "$TEST_ROOT/local" /usr/local
        --bind "$TEST_ROOT/run" /run --setenv PATH "$TEST_ROOT/bin:$PATH")
    if [[ $manager == tdnf ]]; then
        scope+=(--tmpfs /etc --ro-bind-try /etc/alternatives /etc/alternatives
            --ro-bind "$TEST_ROOT/iso-ami" /etc/iso-ami)
        reposdir=/etc/iso-ami/repos
        repos=(--repo photon-release --repo photon-updates)
    fi
    if ! "${scope[@]}" id -u >/dev/null 2>&1; then skip 'Bubblewrap user namespaces unavailable'; fi
    run --separate-stderr "${scope[@]}" bash "$KIT/install-aws-tools.sh" --kit "$KIT" \
        --package-manager "$manager" --reposdir "$reposdir" "${repos[@]}" --apply
}

photon_tdnf_fixture() {
    write_ssm_fixture_profile photon-os-5.0
    mkdir -p -- "$TEST_ROOT/iso-ami/repos"
    printf '[main]\nrepodir=/etc/iso-ami/repos\n' > "$TEST_ROOT/iso-ami/tdnf.conf"
    cat > "$TEST_ROOT/bin/tdnf" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'tdnf %s\n' "$*" >> "$TEST_INVOCATIONS"
[[ " $* " == *" -c /etc/iso-ami/tdnf.conf --noplugins --repoid=photon-release,photon-updates "* ]]
for repo in photon-release photon-updates; do
    [[ " $* " == *" --setopt=$repo.gpgcheck=1 "* &&
        " $* " == *" --setopt=$repo.sslverify=1 "* &&
        " $* " == *" --setopt=$repo.skip_if_unavailable=0 "* ]]
done
case " $* " in
    *" --assumeyes --refresh makecache "*) [[ $MOCK_REPO_MODE != repo-failure ]] ;;
    *" --cacheonly --json list --available awscli2 awscli-2 aws-cli-v2 aws-cli awscli "*)
        case "$MOCK_REPO_MODE" in
            no-candidate) printf '[]\n' ;;
            native) printf '[{"Name":"awscli2","Evr":"2.40.0-1.el10_3","Arch":"noarch","Repo":"photon-updates"}]\n' ;;
            foreign-repo) printf '[{"Name":"awscli2","Evr":"2.40.0-1.el10_3","Arch":"noarch","Repo":"outside"}]\n' ;;
            query-warning) printf 'metadata could not be loaded\n' >&2; printf '[]\n' ;;
            *) exit 62 ;;
        esac ;;
    *" install awscli2=0:2.40.0-1.el10_3 "*) [[ $MOCK_REPO_MODE == native ]] ;;
    *) exit 63 ;;
esac
MOCK
    chmod 755 -- "$TEST_ROOT/bin/tdnf"
}

assert_official_ssm_downloads() {
    local rpm_url='https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent/3.3.5828.0/linux_amd64/amazon-ssm-agent.rpm'
    [[ $status -eq 0 ]]
    [[ $(awk '$1 == "curl" {print $2}' "$TEST_INVOCATIONS") == "$rpm_url"$'\n'"$rpm_url.sig" ]]
    grep -Fq 'ssm installed and enabled for next boot' "$TEST_INVOCATIONS"
}

function test_guest_aws_promotes_latest_native_cli { #@test
    run_guest_tools
    [[ $status -eq 0 ]]
    jq -e '.provider == "rpm" and .version == "2.40.0" and .package_nevra == "awscli2-0:2.40.0-1.el10_3.noarch"' <<< "$output"
    grep -Fq 'ssm installed and enabled for next boot' "$TEST_INVOCATIONS"
    ! grep -Eq '^(zip|unexpected curl)' "$TEST_INVOCATIONS"
    [[ ! -e $TEST_ROOT/local/bin/aws && ! -L $TEST_ROOT/local/bin/aws ]]
}

function test_guest_aws_falls_back_after_verified_repo_absence { #@test
    export MOCK_REPO_MODE=no-candidate
    run_guest_tools
    [[ $status -eq 0 ]]
    jq -e '.provider == "aws-zip" and .version == "2.43.3"' <<< "$output"
    grep -Eq '^zip .* --apply$' "$TEST_INVOCATIONS"
    grep -Fq 'ssm installed and enabled for next boot' "$TEST_INVOCATIONS"
    [[ $(readlink -- "$TEST_ROOT/local/bin/aws") == /opt/iso-ami/aws-cli/2.43.3/bin/aws ]]
    ! grep -Eq '^(dnf .* install |unexpected curl)' "$TEST_INVOCATIONS"
}

function test_guest_aws_blocks_fallback_on_repo_failure { #@test
    export MOCK_REPO_MODE=repo-failure
    run_guest_tools
    [[ $status -ne 0 && $stderr == *'package availability is unknown'* ]]
    ! grep -Eq '^(zip|ssm|unexpected curl)' "$TEST_INVOCATIONS"
}

function test_guest_aws_blocks_fallback_on_failed_native_install { #@test
    export MOCK_REPO_MODE=install-failure
    run_guest_tools
    [[ $status -ne 0 && $stderr == *'package transaction failed'* ]]
    ! grep -Eq '^(zip|ssm|unexpected curl)' "$TEST_INVOCATIONS"
}

function test_guest_aws_blocks_fallback_on_invalid_metadata { #@test
    export MOCK_REPO_MODE=invalid-metadata
    run_guest_tools
    [[ $status -ne 0 && $stderr == *'unexpected AWS CLI package query result'* ]]
    ! grep -Eq '^(zip|ssm|unexpected curl)' "$TEST_INVOCATIONS"
}

function test_guest_aws_rejects_tampered_ssm_signature { #@test
    printf '%s\n' 'tampered' > "$KIT/ssm/amazon-ssm-agent.rpm.sig"
    run_guest_tools
    [[ $status -ne 0 && $stderr == *'SSM Agent signature SHA-256 mismatch'* ]]
    ! grep -Eq '^(zip|ssm|unexpected curl)' "$TEST_INVOCATIONS"
    [[ ! -f $TEST_ROOT/local/libexec/iso-ami/aws-cli-proof.json ]]
}

function test_guest_aws_downloads_pinned_oracle_linux_ssm_package_and_signature { #@test
    jq -e '.guest.ssm_agent.distribution == "oracle-linux"' "$KIT/profile.json" >/dev/null
    simulate_ssm_downloads
    run_guest_tools
    assert_official_ssm_downloads
    grep -Fxq 'ssm --oracle-linux10' "$TEST_INVOCATIONS"
}

function test_guest_aws_downloads_pinned_amazon_linux_ssm_package_and_signature { #@test
    write_ssm_fixture_profile azure-linux-4.0
    jq -e '.guest.ssm_agent.distribution == "amazon-linux"' "$KIT/profile.json" >/dev/null
    simulate_ssm_downloads
    export MOCK_REPO_MODE=no-candidate
    run_guest_tools dnf5
    assert_official_ssm_downloads
    ! grep -Fxq 'ssm --oracle-linux10' "$TEST_INVOCATIONS"
}

function test_guest_aws_rejects_mismatched_ssm_distribution_before_any_transaction { #@test
    jq '.guest.ssm_agent.distribution = "amazon-linux"' "$KIT/profile.json" > "$KIT/mismatched-profile.json"
    mv -- "$KIT/mismatched-profile.json" "$KIT/profile.json"
    simulate_ssm_downloads
    run_guest_tools
    [[ $status -ne 0 && $stderr == *'invalid SSM Agent source policy or lock'* ]]
    [[ ! -e $TEST_INVOCATIONS ]]
}

function test_guest_aws_uses_profile_policy_without_a_known_profile_id { #@test
    jq '.id = "independent/9"' "$KIT/profile.json" > "$KIT/independent-profile.json"
    mv -- "$KIT/independent-profile.json" "$KIT/profile.json"
    run_guest_tools
    [[ $status -eq 0 ]]
    grep -Fxq 'ssm --oracle-linux10' "$TEST_INVOCATIONS"
    jq -e '.provider == "rpm"' <<< "$output"
}

function test_guest_aws_rejects_repo_outside_profile_before_any_transaction { #@test
    jq '.guest.repository_ids = ["another-repo"]' "$KIT/profile.json" > "$KIT/alternate-repos.json"
    mv -- "$KIT/alternate-repos.json" "$KIT/profile.json"
    run_guest_tools
    [[ $status -ne 0 && $stderr == *'repositories differ from the profile'* ]]
    [[ ! -e $TEST_INVOCATIONS ]]
}

function test_photon_tdnf_uses_zip_and_pinned_ssm_after_verified_repo_absence { #@test
    photon_tdnf_fixture
    simulate_ssm_downloads
    export MOCK_REPO_MODE=no-candidate
    run_guest_tools tdnf
    assert_official_ssm_downloads
    jq -e '.provider=="aws-zip" and .version=="2.43.3"' <<< "$output"
    grep -Eq '^zip .* --apply$' "$TEST_INVOCATIONS"
    ! grep -Eq '^ssm --oracle-linux10|^tdnf .* install ' "$TEST_INVOCATIONS"
}

function test_photon_tdnf_repo_failure_or_unapproved_candidates_block_aws_fallback { #@test
    photon_tdnf_fixture
    local mode
    for mode in repo-failure query-failure query-warning foreign-repo; do
        export MOCK_REPO_MODE=$mode
        run_guest_tools tdnf
        [[ $status -ne 0 && $stderr == *'TDNF'* ]]
        ! grep -Eq '^(zip|ssm|unexpected curl|tdnf .* install )' "$TEST_INVOCATIONS"
    done
}

function test_photon_tdnf_prefers_verified_native_aws_cli_v2 { #@test
    photon_tdnf_fixture
    run_guest_tools tdnf
    [[ $status -eq 0 ]]
    jq -e '.provider=="rpm" and .version=="2.40.0" and .package_nevra=="awscli2-0:2.40.0-1.el10_3.noarch"' <<< "$output"
    grep -Eq '^tdnf .* install awscli2=0:2.40.0-1.el10_3$' "$TEST_INVOCATIONS"
    ! grep -Eq '^(zip|unexpected curl|ssm --oracle-linux10)' "$TEST_INVOCATIONS"
}
