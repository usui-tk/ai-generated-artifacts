#!/usr/bin/env bats
# Purpose: Verify profile-driven build-host setup, package routing, and SELinux state.
# Prerequisites: Bats-core 1.14.0, Bash 4.4+, jq, and GNU coreutils.
# Usage examples: bats tests/builder-test-host-setup.bats
# Known limitations: Host identity, package operations, and live SELinux are simulated.
# AI generation info: OpenAI Codex, 2026-12-08.

setup() {
    bats_require_minimum_version 1.14.0
    set -o pipefail
    status=255 output='' stderr=''
    # shellcheck source=lib/harness-lib-mock.sh
    source "$BATS_TEST_DIRNAME/lib/harness-lib-mock.sh"
    mock_setup "$BATS_TEST_TMPDIR"
    export SETUP_TEST_PROJECT SETUP_TEST_ROOT SETUP_TEST_OS SETUP_TEST_VERSION SETUP_TEST_ARCH
    export SETUP_TEST_MODE SETUP_TEST_CMDLINE SETUP_TEST_ROOT_USER SETUP_TEST_NEEDS_JQ
    export SETUP_TEST_PACKAGE_FAIL SETUP_TEST_CATALOG SETUP_TEST_NATIVE_FAIL
    export SETUP_TEST_KVM=success
    SETUP_TEST_PROJECT=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    SETUP_TEST_ROOT=$BATS_TEST_TMPDIR
    SETUP_TEST_OS=amzn
    SETUP_TEST_VERSION=2023.12.20261204
    SETUP_TEST_ARCH=x86_64
    SETUP_TEST_MODE=Permissive
    SETUP_TEST_CMDLINE=''
    SETUP_TEST_ROOT_USER=true
    SETUP_TEST_NEEDS_JQ=false
    SETUP_TEST_PACKAGE_FAIL=false
    SETUP_TEST_CATALOG=present
    SETUP_TEST_NATIVE_FAIL=false
    SELINUX_CONFIG=$SETUP_TEST_ROOT/selinux-config
    AWS_FIXTURES="$SETUP_TEST_ROOT/aws fixtures"
    mkdir -- "$AWS_FIXTURES"
    cat > "$SELINUX_CONFIG" <<'CONFIG'
# Build host test policy
SELINUX=permissive
SELINUXTYPE=targeted
CONFIG
    chmod 640 "$SELINUX_CONFIG"
    : > "$SETUP_TEST_ROOT/installed-packages"

    create_package_manager_mock dnf
    create_package_manager_mock dnf5
    # The RPM spy looks up its final argument in the fake package database.
    # shellcheck disable=SC2016
    mock_cmd rpm '
        if [[ $1 == -qf ]]; then
            printf "%s\n" "${SETUP_TEST_CORE_OWNER:-coreutils-single}"
            exit 0
        fi
        package=${!#}
        grep -qxF -- "$package" "$SETUP_TEST_ROOT/installed-packages"
    '
    local tool
    for tool in sudo reboot shutdown systemctl setenforce curl aws runuser usermod modprobe; do
        mock_cmd "$tool" 'exit 97'
    done
    cat > "$SETUP_TEST_ROOT/fixture-driver.sh" <<'DRIVER'
#!/usr/bin/env bash
set -euo pipefail
test_path=$PATH
# shellcheck source=../tools/setup-build-host.sh
source "$SETUP_TEST_PROJECT/tools/setup-build-host.sh"
export PATH=$test_path

setup_os_value() {
    case "$1" in
        ID) printf '%s\n' "$SETUP_TEST_OS" ;;
        VERSION_ID) printf '%s\n' "$SETUP_TEST_VERSION" ;;
        *) return 1 ;;
    esac
}
setup_arch() { printf '%s\n' "$SETUP_TEST_ARCH"; }
setup_is_root() { [[ $SETUP_TEST_ROOT_USER == true ]]; }
setup_lock_host() { :; }
setup_selinux_config() { printf '%s\n' "$SETUP_TEST_ROOT/selinux-config"; }
setup_kernel_cmdline() { printf '%s\n' "$SETUP_TEST_CMDLINE"; }
setup_selinux_runtime() { printf '%s\n' "$SETUP_TEST_MODE"; }
setup_restore_selinux_context() { printf 'restorecon %s\n' "$*" >> "$MOCK_LOG"; }

# The module's own suite covers the system calls. Here the setup entry point
# must delegate to the selected user and propagate the real host-check verdict.
kvm_setup_validate_user() {
    printf 'validate-kvm %s\n' "$*" >> "$MOCK_LOG"
    [[ $# == 1 && ( $1 == cloud-user || $1 == ec2-user ) ]] || die 'Invalid simulated KVM user.'
}
kvm_setup_prepare() {
    printf 'provision-kvm %s\n' "$*" >> "$MOCK_LOG"
    grep -qxF qemu-kvm "$SETUP_TEST_ROOT/installed-packages" || die 'KVM provisioned before the required RPMs.'
    [[ $SETUP_TEST_KVM != provision-failed ]] || return 1
    jq -cn --arg user "$1" '{user:$user,uid:1001,module:"kvm_intel",module_loaded_by_setup:true,
        group_added:true,relogin_required:true,device_access:true}'
}
kvm_as_user() {
    printf 'delegate-kvm %s\n' "$*" >> "$MOCK_LOG"
    [[ $2 == "$SETUP_TEST_PROJECT/build-iso-to-ec2-ami.sh" && $3 == host-check && $4 == --host-profile ]] || return 94
    local report
    report=$(jq -cn --arg profile "$5" '{profile_id:$profile,ready:true,blockers:[],
        nested_kvm:{passed:true,uid:1001,runtime:{passed:true,kvm_enabled:true,nvme_read_bytes:4096},
        ec2:{verified:true,nested_virtualization:"enabled"}}}')
    case "$SETUP_TEST_KVM" in
        success) printf '%s\n' "$report" ;;
        failed) jq '.ready=false | .blockers=["kvm-device-unavailable"] | .nested_kvm.passed=false' <<< "$report"; return 1 ;;
        malformed) echo 'not-json' ;;
        duplicate) printf '%s\n' "$report" "$report" ;;
        wrong-uid) jq '.nested_kvm.uid=1002' <<< "$report" ;;
        wrong-profile) jq '.profile_id="rhel/10"' <<< "$report" ;;
        no-nvme) jq '.nested_kvm.runtime.nvme_read_bytes=0' <<< "$report" ;;
        no-kvm) jq '.nested_kvm.runtime.kvm_enabled=false' <<< "$report" ;;
        no-ec2) jq 'del(.nested_kvm.ec2)' <<< "$report" ;;
        nonzero) printf '%s\n' "$report"; return 97 ;;
        *) return 95 ;;
    esac
}

command() {
    if [[ $# -eq 2 && $1 == -v && $2 == jq && $SETUP_TEST_NEEDS_JQ == true ]] &&
       ! grep -qxF jq "$SETUP_TEST_ROOT/installed-packages"; then
        return 1
    fi
    builtin command "$@"
}

aws_cli_native_probe() {
    local ready=false
    if [[ $SETUP_TEST_NATIVE_FAIL == false ]] && grep -qxF -- "$1" "$SETUP_TEST_ROOT/installed-packages"; then
        ready=true
    fi
    jq -cn --argjson ready "$ready" --arg path "$SETUP_TEST_ROOT/native-cli" \
        '{ready:$ready,resolved_path:$path}'
}
aws_cli_zip_probe() {
    [[ -f $SETUP_TEST_ROOT/zip-verified ]] || return 1
    jq -cn --arg path "$SETUP_TEST_ROOT/zip-cli" '{ready:true,resolved_path:$path}'
}
setup_install_zip() {
    printf 'signed-zip %s\n' "$*" >> "$MOCK_LOG"
    [[ $# -eq 1 && $1 == "$SETUP_TEST_ROOT/aws fixtures" ]] || return 96
    : > "$SETUP_TEST_ROOT/zip-verified"
}

setup_main "$@"
DRIVER
}

teardown() {
    local tool
    for tool in sudo reboot shutdown systemctl setenforce curl aws runuser usermod modprobe; do
        if grep -Eq "^${tool}([[:space:]]|$)" "$MOCK_LOG"; then
            printf 'Unexpected host action: %s\n' "$tool" >&2
            return 1
        fi
    done
}

create_package_manager_mock() {
    # The generated command expands the positional parameters when invoked.
    # shellcheck disable=SC2016
    mock_cmd "$1" '
        while (( $# )); do
            case "$1" in
                install)
                    shift
                    [[ $1 == -- ]] && shift
                    [[ $SETUP_TEST_PACKAGE_FAIL == false ]] || exit 93
                    printf "%s\n" "$@" >> "$SETUP_TEST_ROOT/installed-packages"
                    printf "%s\n" "Simulated DNF transaction"
                    exit 0
                    ;;
                upgrade)
                    [[ $SETUP_TEST_PACKAGE_FAIL == false ]] || exit 93
                    [[ $# == 3 && $2 == -- && ( $3 == awscli2 || $3 == awscli-2 ) ]] || exit 95
                    if [[ -f $SETUP_TEST_ROOT/upgraded.json ]]; then
                        cp -- "$SETUP_TEST_ROOT/upgraded.json" "$SETUP_TEST_ROOT/native-cli.json"
                    fi
                    printf "%s\n" "Simulated targeted upgrade"
                    exit 0
                    ;;
                repoquery)
                    case "$SETUP_TEST_CATALOG" in
                        present)
                            while (( $# > 2 )); do shift; done
                            printf "%s\n" "$@" ;;
                        absent) printf "%s\n" "${!#}" ;;
                        empty) exit 0 ;;
                        warning)
                            printf "%s\n" "${!#}"
                            printf "%s\n" "Skipped repository" >&2 ;;
                        unavailable) exit 94 ;;
                    esac
                    exit 0
                    ;;
            esac
            shift
        done
        exit 95
    '
}

run_setup() {
    run --separate-stderr bash "$SETUP_TEST_ROOT/fixture-driver.sh" "$@"
}

select_rhel_host() {
    SETUP_TEST_OS=rhel
    SETUP_TEST_VERSION=10.1
    SETUP_TEST_MODE=Enforcing
    sed -i 's/SELINUX=permissive/SELINUX=enforcing/' "$SELINUX_CONFIG"
}

assert_no_package_changes() {
    assert_no_mock_calls '^(dnf|dnf5).* (install|repoquery|upgrade) |^signed-zip |^restorecon ' || return 1
    [[ ! -s $SETUP_TEST_ROOT/installed-packages ]]
}

assert_no_mock_calls() {
    if grep -E -- "$1" "$MOCK_LOG"; then
        printf '%s\n' 'Unexpected commands were recorded.' >&2
        return 1
    fi
}

function test_setup_plan_read_only { #@test
    local original
    original=$(cat -- "$SELINUX_CONFIG")
    SETUP_TEST_ROOT_USER=false
    for SETUP_TEST_NEEDS_JQ in false true; do
        run_setup --host-profile amazon-linux/2023 --plan
        [[ $status -eq 0 ]]
        jq -e -s 'length == 1 and (.[0] |
            .operation == "plan" and .profile_id == "amazon-linux/2023" and
            .package_manager == "dnf" and (.packages | index("qemu-kvm")) != null and
            .selinux.runtime_mode == "Permissive" and .selinux.configured_mode == "permissive" and
            .selinux.permissive_allowed == false and .selinux.permissive_used == false and
            .selinux.reboot_required == true and .warnings == [])' <<< "$output"
    done
    assert_no_package_changes
    [[ $(cat -- "$SELINUX_CONFIG") == "$original" ]]
}

function test_setup_explicit_permissive_plan_is_read_only { #@test
    local original
    original=$(cat -- "$SELINUX_CONFIG")
    SETUP_TEST_ROOT_USER=false
    SETUP_TEST_NEEDS_JQ=true
    run_setup --host-profile amazon-linux/2023 --plan --allow-selinux-permissive
    [[ $status -eq 0 && $stderr == *'warning: SELinux Permissive'* ]]
    jq -e -s 'length == 1 and (.[0] |
        .operation == "plan" and .status == "planned" and
        .selinux.runtime_mode == "Permissive" and .selinux.configured_mode == "permissive" and
        .selinux.permissive_allowed == true and .selinux.permissive_used == true and
        .selinux.configuration_change_required == false and
        .selinux.configuration_changed == false and .selinux.reboot_required == false and
        .warnings == ["selinux-permissive-allowed"])' <<< "$output"
    assert_no_package_changes
    [[ $(cat -- "$SELINUX_CONFIG") == "$original" ]]
}

function test_setup_explicit_permissive_installs_packages_and_preserves_selinux { #@test
    local configured original config_identity attempt rpm_inventory mutation_calls
    local mutation_pattern='^(dnf|dnf5|signed-zip|restorecon)( |$)'
    SETUP_TEST_NEEDS_JQ=true
    for configured in permissive enforcing; do
        printf 'SELINUX=%s\nSELINUXTYPE=targeted\n' "$configured" > "$SELINUX_CONFIG"
        original=$(cat -- "$SELINUX_CONFIG")
        config_identity=$(stat -c '%i:%a:%u:%g:%s:%y:%z' -- "$SELINUX_CONFIG")
        for attempt in first repeat; do
            run_setup --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
            [[ $status -eq 0 && $stderr == *'warning: SELinux Permissive'* ]]
            jq -e -s --arg configured "$configured" 'length == 1 and (.[0] |
                .operation == "apply" and .status == "ready" and
                .aws_cli.verified_source == "native-rpm-verified" and
                .selinux.runtime_mode == "Permissive" and .selinux.configured_mode == $configured and
                .selinux.permissive_allowed == true and .selinux.permissive_used == true and
                .selinux.configuration_change_required == false and .selinux.configuration_changed == false and
                .selinux.reboot_required == false and .warnings == ["selinux-permissive-allowed"])' <<< "$output"
            [[ $(cat -- "$SELINUX_CONFIG") == "$original" ]]
            [[ $(stat -c '%i:%a:%u:%g:%s:%y:%z' -- "$SELINUX_CONFIG") == "$config_identity" ]]
            if [[ $attempt == first ]]; then
                rpm_inventory=$(cat -- "$SETUP_TEST_ROOT/installed-packages")
                mutation_calls=$(grep -E -- "$mutation_pattern" "$MOCK_LOG")
            else
                [[ $(cat -- "$SETUP_TEST_ROOT/installed-packages") == "$rpm_inventory" ]]
                [[ $(grep -E -- "$mutation_pattern" "$MOCK_LOG") == "$mutation_calls" ]]
            fi
        done
    done
    grep -qx 'dnf -y install -- jq' "$MOCK_LOG"
    grep -qxF 'qemu-kvm' "$SETUP_TEST_ROOT/installed-packages"
    grep -qxF 'awscli-2' "$SETUP_TEST_ROOT/installed-packages"
    assert_no_mock_calls '^restorecon '
}

function test_setup_permissive_option_keeps_enforcing_host_enforcing { #@test
    SETUP_TEST_MODE=Enforcing
    sed -i 's/SELINUX=permissive/SELINUX=enforcing/' "$SELINUX_CONFIG"
    local config_identity
    config_identity=$(stat -c '%i:%a:%s' -- "$SELINUX_CONFIG")
    run_setup --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
    [[ $status -eq 0 && $stderr != *'warning: SELinux Permissive'* ]]
    jq -e '.status == "ready" and
        .selinux.runtime_mode == "Enforcing" and .selinux.configured_mode == "enforcing" and
        .selinux.permissive_allowed == true and .selinux.permissive_used == false and
        .selinux.configuration_changed == false and .selinux.reboot_required == false and
        .warnings == []' <<< "$output"
    grep -qxF 'SELINUX=enforcing' "$SELINUX_CONFIG"
    [[ $(stat -c '%i:%a:%s' -- "$SELINUX_CONFIG") == "$config_identity" ]]
    assert_no_mock_calls '^restorecon '
}

function test_setup_permissive_option_refuses_inactive_or_overridden_selinux { #@test
    SETUP_TEST_MODE=Disabled
    run_setup --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
    [[ $status -ne 0 && $stderr == *'SELinux is not active'* ]]
    SETUP_TEST_MODE=Permissive
    for SETUP_TEST_CMDLINE in 'ro console=ttyS0 enforcing=0' 'selinux=0' $'enforcing=0\tquiet' $'quiet\tselinux=0'; do
        run_setup --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
        [[ $status -ne 0 && $stderr == *'SELinux is overridden by kernel boot arguments'* ]]
    done
    SETUP_TEST_CMDLINE=''
    sed -i 's/SELINUX=permissive/SELINUX=disabled/' "$SELINUX_CONFIG"
    run_setup --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
    [[ $status -ne 0 && $stderr == *'SELINUX=disabled'* ]]
    assert_no_package_changes
    grep -qxF 'SELINUX=disabled' "$SELINUX_CONFIG"
}

function test_setup_profile_validation_agrees_with_and_without_jq { #@test
    local profile os version jq_plan name filter original expected_error
    local fixture=$SETUP_TEST_ROOT/staged-project
    local shipped=$SETUP_TEST_PROJECT/profiles/amazon-linux-2023/host.json
    local invalid=$fixture/profiles/amazon-linux-2023/host.json
    original=$(cat -- "$SELINUX_CONFIG")

    while read -r profile os version; do
        SETUP_TEST_OS=$os
        SETUP_TEST_VERSION=$version
        SETUP_TEST_NEEDS_JQ=false
        run_setup --host-profile "$profile" --plan
        [[ $status -eq 0 && -z $stderr ]]
        jq_plan=$(jq -cS --arg id "$profile" -e 'select(.profile_id == $id)' <<< "$output")
        SETUP_TEST_NEEDS_JQ=true
        run_setup --host-profile "$profile" --plan
        [[ $status -eq 0 && -z $stderr ]]
        [[ $(jq -cS . <<< "$output") == "$jq_plan" ]]
    done <<'PROFILES'
almalinux/10 almalinux 10.1
amazon-linux/2023 amzn 2023.12.20261204
amazon-linux/2027 amzn 2027.0.20261204
oracle-linux/10 ol 10.1
rhel/10 rhel 10.1
rocky/10 rocky 10.1
PROFILES

    mkdir -p -- "$(dirname -- "$invalid")"
    cp -a -- "$SETUP_TEST_PROJECT/lib" "$SETUP_TEST_PROJECT/tools" "$fixture/"
    SETUP_TEST_PROJECT=$fixture
    SETUP_TEST_OS=amzn
    SETUP_TEST_VERSION=2023.12.20261204
    while IFS='|' read -r name filter; do
        jq -c "$filter" "$shipped" > "$invalid"
        for SETUP_TEST_NEEDS_JQ in false true; do
            run_setup --host-profile amazon-linux/2023 --apply
            if [[ $status -eq 0 || -z $stderr ]]; then
                printf 'Expected rejection of %s (jq needs installation: %s)\n' "$name" "$SETUP_TEST_NEEDS_JQ" >&2
                return 1
            fi
            if [[ $name == *-trailing-lf || $name == coreutils-* || $name == vendor-* ]]; then
                expected_error='Invalid build-host profile:'
                if [[ $SETUP_TEST_NEEDS_JQ == true ]]; then expected_error='Invalid host setup profile'; fi
                if [[ $stderr != *"$expected_error"* ]]; then
                    printf 'Expected profile parser to reject %s (jq needs installation: %s): %s\n' \
                        "$name" "$SETUP_TEST_NEEDS_JQ" "$stderr" >&2
                    return 1
                fi
            fi
            if ! assert_no_package_changes; then
                printf 'Host setup acted on invalid %s (jq needs installation: %s)\n' "$name" "$SETUP_TEST_NEEDS_JQ" >&2
                return 1
            fi
            [[ $(cat -- "$SELINUX_CONFIG") == "$original" ]]
        done
    done <<'MUTATIONS'
schema-boolean|.schema=true
unsafe-id|.id+="\n"
unsafe-package-manager|.package_manager="rpm"
malformed-version|.os.version_major=["2023"]
missing-packages|.packages=[]
coreutils-null|.coreutils_alternate=null
coreutils-any|.coreutils_alternate="bash"
coreutils-array|.coreutils_alternate=["coreutils-single"]
coreutils-trailing-lf|.coreutils_alternate="coreutils-single\n"
coreutils-not-required|.packages-=["coreutils"]
coreutils-both-required|.packages+=["coreutils-single"]
coreutils-aws|.aws_cli.package="coreutils-single"
unsafe-package|.packages[0]="--setopt=x"
package-trailing-lf|.packages[0]+="\n"
unsafe-optional-package|.optional_packages=["bad\nname"]
os-id-trailing-lf|.os.id+="\n"
malformed-paths|.paths=1
relative-qemu-path|.paths.qemu_system=["relative"]
control-in-ovmf-path|.paths.ovmf_code[0]+="\n"
unpaired-ovmf|.paths.ovmf_vars=[]
incompatible-selinux-policy|.selinux.required_mode="permissive"
missing-native-package|del(.aws_cli.package)
aws-cli-package-trailing-lf|.aws_cli.package+="\n"
empty-aws-alternate|.aws_cli.alternate={}
boolean-aws-alternate|.aws_cli.alternate=false
vendor-missing-id|.nested_vendor_warning=false
vendor-missing-warning|.nested_vendor_support="test-vendor"
vendor-invalid-flag|.nested_vendor_support="test-vendor" | .nested_vendor_warning="false"
vendor-numeric-flag|.nested_vendor_support="test-vendor" | .nested_vendor_warning=1
vendor-null-id|.nested_vendor_support=null | .nested_vendor_warning=true
vendor-type|.nested_vendor_support=["test-vendor"] | .nested_vendor_warning=true
vendor-empty|.nested_vendor_support="" | .nested_vendor_warning=true
vendor-id-trailing-lf|.nested_vendor_support="test-vendor\n" | .nested_vendor_warning=true
multiple-json-values|., .
MUTATIONS
}

function test_setup_refuses_invalid_invocations_without_side_effects { #@test
    run --separate-stderr bash "$SETUP_TEST_PROJECT/tools/setup-build-host.sh" --help
    [[ $status -eq 0 && $output == *'--host-profile ID'* && -z $stderr ]]

    run_setup --host-profile ../amazon-linux/2023 --apply
    [[ $status -ne 0 && -n $stderr ]]
    run_setup --host-profile amazon-linux/2023 --plan --apply
    [[ $status -ne 0 && -n $stderr ]]
    run_setup --host-profile amazon-linux/2023 --plan --allow-selinux-permissive --allow-selinux-permissive
    [[ $status -ne 0 && $stderr == *'Pass --allow-selinux-permissive once.'* ]]
    SETUP_TEST_ROOT_USER=false
    run_setup --host-profile amazon-linux/2023 --apply
    [[ $status -ne 0 && -n $stderr ]]
    assert_no_package_changes
}

function test_setup_rejects_wrong_host_before_bootstrapping { #@test
    SETUP_TEST_NEEDS_JQ=true
    SETUP_TEST_ARCH=aarch64
    run_setup --host-profile amazon-linux/2023 --apply
    [[ $status -ne 0 && -n $stderr ]]
    SETUP_TEST_ARCH=x86_64
    SETUP_TEST_VERSION=2027.0.20261204
    run_setup --host-profile amazon-linux/2023 --apply
    [[ $status -ne 0 && -n $stderr ]]
    assert_no_package_changes
}

function test_setup_bootstraps_jq_and_persists_enforcing { #@test
    SETUP_TEST_NEEDS_JQ=true
    run_setup --host-profile amazon-linux/2023 --apply
    [[ $status -eq 0 ]]
    jq -e -s 'length == 1 and (.[0] |
        .operation == "apply" and .status == "reboot-required" and
        .aws_cli.verified_source == "native-rpm-verified" and
        .selinux.runtime_mode == "Permissive" and .selinux.configured_mode == "enforcing" and
        .selinux.reboot_required == true)' <<< "$output"
    grep -qx 'dnf -y install -- jq' "$MOCK_LOG"
    grep -qxF 'SELINUX=enforcing' "$SELINUX_CONFIG"
    grep -qxF '# Build host test policy' "$SELINUX_CONFIG"
    grep -qxF 'SELINUXTYPE=targeted' "$SELINUX_CONFIG"
    [[ $(stat -c '%a' -- "$SELINUX_CONFIG") == 640 ]]
    grep -qxF 'qemu-kvm' "$SETUP_TEST_ROOT/installed-packages"
    grep -qxF 'awscli-2' "$SETUP_TEST_ROOT/installed-packages"
    assert_no_mock_calls '^signed-zip '
}

function test_setup_already_configured_is_idempotent { #@test
    run_setup --host-profile amazon-linux/2023 --apply
    [[ $status -eq 0 ]]
    local config_identity
    config_identity=$(stat -c '%i:%a:%s' -- "$SELINUX_CONFIG")
    : > "$MOCK_LOG"
    run_setup --host-profile amazon-linux/2023 --apply
    [[ $status -eq 0 ]]
    jq -e '.status == "reboot-required" and .selinux.reboot_required == true' <<< "$output"
    [[ $(stat -c '%i:%a:%s' -- "$SELINUX_CONFIG") == "$config_identity" ]]
    assert_no_mock_calls '^(dnf|dnf5).* install |^restorecon '

    SETUP_TEST_MODE=Enforcing
    run_setup --host-profile amazon-linux/2023 --apply
    [[ $status -eq 0 ]]
    jq -e '.status == "ready" and .selinux.reboot_required == false' <<< "$output"
    [[ $(stat -c '%i:%a:%s' -- "$SELINUX_CONFIG") == "$config_identity" ]]
    assert_no_mock_calls '^(dnf|dnf5).* install |^restorecon '
}

function test_setup_refuses_disabled_or_forced_permissive_host { #@test
    SETUP_TEST_MODE=Disabled
    run_setup --host-profile amazon-linux/2023 --apply
    [[ $status -ne 0 && -n $stderr ]]
    SETUP_TEST_MODE=Permissive
    for SETUP_TEST_CMDLINE in 'ro console=ttyS0 enforcing=0' 'selinux=0' $'enforcing=0\tquiet' $'quiet\tselinux=0'; do
        run_setup --host-profile amazon-linux/2023 --apply
        [[ $status -ne 0 && -n $stderr ]]
    done
    assert_no_package_changes
    grep -qxF 'SELINUX=permissive' "$SELINUX_CONFIG"
}

function test_setup_dnf_failure_preserves_selinux_configuration { #@test
    SETUP_TEST_PACKAGE_FAIL=true
    run_setup --host-profile amazon-linux/2023 --apply
    [[ $status -ne 0 && -n $stderr ]]
    grep -qxF 'SELINUX=permissive' "$SELINUX_CONFIG"
    assert_no_mock_calls '^signed-zip '
}

function test_setup_selects_dnf5_for_al2027 { #@test
    SETUP_TEST_VERSION=2027.0.20261204
    SETUP_TEST_MODE=Enforcing
    sed -i 's/SELINUX=permissive/SELINUX=enforcing/' "$SELINUX_CONFIG"
    run_setup --host-profile amazon-linux/2027 --apply
    [[ $status -eq 0 ]]
    jq -e '.profile_id == "amazon-linux/2027" and .package_manager == "dnf5"' <<< "$output"
    grep -Eq '^dnf5.* install ' "$MOCK_LOG"
    assert_no_mock_calls '^dnf '
}

function test_setup_uses_signed_zip_only_if_catalog_lacks_native_package { #@test
    select_rhel_host
    SETUP_TEST_CATALOG=absent
    run_setup --host-profile rhel/10 --apply --aws-cli-fixtures "$AWS_FIXTURES"
    [[ $status -eq 0 ]]
    grep -q '^signed-zip ' "$MOCK_LOG"
    [[ $(grep -cxF 'awscli2' "$SETUP_TEST_ROOT/installed-packages" || :) == 0 ]]
    grep -qxF 'qemu-kvm' "$SETUP_TEST_ROOT/installed-packages"
    jq -e '.profile_id == "rhel/10" and .status == "ready" and
        .aws_cli.verified_source == "official-zip-verified" and
        .selinux.runtime_mode == "Enforcing" and .selinux.configured_mode == "enforcing" and
        .selinux.permissive_allowed == false and .selinux.permissive_used == false and
        .selinux.configuration_changed == false and .selinux.reboot_required == false and
        .warnings == []' <<< "$output"
}

function test_setup_hard_fails_catalog_or_native_verification_failure { #@test
    select_rhel_host
    for SETUP_TEST_CATALOG in unavailable empty warning; do
        run_setup --host-profile rhel/10 --apply --aws-cli-fixtures "$AWS_FIXTURES"
        [[ $status -ne 0 && -n $stderr ]]
        assert_no_mock_calls '^signed-zip '
    done

    SETUP_TEST_CATALOG=present
    SETUP_TEST_NATIVE_FAIL=true
    run_setup --host-profile rhel/10 --apply --aws-cli-fixtures "$AWS_FIXTURES"
    [[ $status -ne 0 && -n $stderr ]]
    assert_no_mock_calls '^signed-zip '
}

# Synthetic skeletons exercise offline argument handling, not actual EC2 calls.
setup_model_fixtures() {
    select_rhel_host
    SETUP_TEST_OS=ol
    SETUP_TEST_VERSION=10.3
    local cli
    for cli in "$SETUP_TEST_ROOT"/{native,zip}-cli; do
        cat > "$cli" <<'MODEL'
#!/usr/bin/env bash
set -euo pipefail
[[ $AWS_EC2_METADATA_DISABLED == true && $AWS_SHARED_CREDENTIALS_FILE == /dev/null ]]
[[ $AWS_CONFIG_FILE == /dev/null && -z ${AWS_ACCESS_KEY_ID:-} && -z ${AWS_PROFILE:-} ]]
if [[ $1 == --version ]]; then echo 'aws-cli/2.38.0 Python/3.9'; exit 0; fi
if [[ ${5:-} == s3api ]]; then
    [[ "$*" == "--no-cli-pager --no-sign-request --region us-east-1 s3api $6 --generate-cli-skeleton input" ]]
    echo "${0##*/} s3api $6" >> "${0%/*}/calls"
    if [[ -e $0.$6 ]]; then cat -- "$0.$6"; exit 0; fi
    echo '{"Bucket":"","Key":"","ExpectedBucketOwner":"","Body":"","ChecksumMode":"","IfNoneMatch":"",
        "ChecksumAlgorithm":"","ChecksumSHA256":"","ChecksumType":"","Metadata":{},"MpuObjectSize":0,
        "MultipartUpload":{"Parts":[{"ETag":"","PartNumber":1,"ChecksumSHA256":""}]},
        "UploadId":"","PartNumber":1,"Prefix":"","MaxUploads":0}'
    exit 0
fi
[[ "$*" == '--no-cli-pager --no-sign-request --region us-east-1 ec2 run-instances --generate-cli-skeleton input' ]]
printf '%s\n' "${0##*/}" >> "${0%/*}/calls"
cat -- "$0.json"
MODEL
        chmod +x "$cli"
    done
    printf '%s\n' '{"ImageId":"","CpuOptions":{"CoreCount":0}}' > "$SETUP_TEST_ROOT/native-cli.json"
    printf '%s\n' '{"ImageId":"","CpuOptions":{"CoreCount":0,"NestedVirtualization":"enabled"}}' \
        > "$SETUP_TEST_ROOT/zip-cli.json"
    export AWS_ACCESS_KEY_ID=fixture AWS_PROFILE=fixture
}

run_nested_setup() {
    run_setup --apply --host-profile oracle-linux/10 --require-nested-cli --aws-cli-fixtures "$AWS_FIXTURES"
}

function test_setup_nested_model_opt_in_and_read_only_plan { #@test
    setup_model_fixtures
    SETUP_TEST_NEEDS_JQ=true
    run_setup --host-profile oracle-linux/10 --plan --require-nested-cli
    [[ $status -eq 0 ]]
    jq -e '.aws_cli.require_nested_cli and .aws_cli.nested_model=="not-checked" and .aws_cli.rpm_upgrade_requested==false' <<< "$output"
    run_setup --host-profile oracle-linux/10 --apply --require-nested-cli --require-nested-cli
    [[ $status -ne 0 && $stderr == *'Pass --require-nested-cli once.'* ]]
    assert_no_package_changes
    run_setup --host-profile oracle-linux/10 --apply
    [[ $status -eq 0 ]]
    jq -e '.aws_cli.require_nested_cli==false and .aws_cli.nested_model=="not-checked" and .aws_cli.rpm_upgrade_requested==false' <<< "$output"
    assert_no_mock_calls '^(native-cli|zip-cli|signed-zip)| upgrade '
}

function test_setup_privileged_grub_check_rejects_wrong_default_before_packages_and_rechecks_after { #@test
    setup_model_fixtures
    local -a args=(--host-profile oracle-linux/10 --verify-default-kernel)
    # shellcheck disable=SC2016
    mock_cmd grubby '
        [[ $* == --default-kernel ]] || exit 1
        printf "%s\n" "/boot/vmlinuz-$(cat "$SETUP_TEST_ROOT/saved")"
    '
    run_setup --plan "${args[@]}"
    [[ $status -eq 0 ]]
    jq -e '.verify_default_kernel and .default_kernel_verified==null' <<< "$output"
    assert_no_mock_calls '^grubby '
    run_setup --apply "${args[@]}" --verify-default-kernel
    [[ $status -ne 0 && $stderr == *'Pass --verify-default-kernel once.'* ]]
    echo different > "$SETUP_TEST_ROOT/saved"
    run_setup --apply "${args[@]}"
    [[ $status -ne 0 && $stderr == *'does not match the running kernel'* ]]
    assert_no_package_changes
    uname -r > "$SETUP_TEST_ROOT/saved"
    run_setup --apply "${args[@]}"
    [[ $status -eq 0 ]]
    jq -e '.verify_default_kernel and .default_kernel_verified and .status=="ready"' <<< "$output"
    [[ $(grep -cxF 'grubby --default-kernel' "$MOCK_LOG") == 3 ]]
}

function test_setup_nested_model_upgrades_only_cli_and_reuses_capable_rpm { #@test
    setup_model_fixtures
    cp -- "$SETUP_TEST_ROOT/zip-cli.json" "$SETUP_TEST_ROOT/upgraded.json"
    run_nested_setup
    [[ $status -eq 0 ]]
    jq -e '.aws_cli.verified_source=="native-rpm-verified" and
        .aws_cli.rpm_upgrade_requested==true and .aws_cli.nested_model=="native-rpm-verified"' <<< "$output"
    [[ $(grep -cx native-cli "$MOCK_LOG") == 2 ]]
    grep -Eq '^dnf .* upgrade -- awscli2$' "$MOCK_LOG"
    assert_no_mock_calls '^signed-zip |^zip-cli'
    : > "$MOCK_LOG"
    run_nested_setup
    [[ $status -eq 0 ]]
    jq -e '.aws_cli.rpm_upgrade_requested==false' <<< "$output"
    [[ $(grep -cx native-cli "$MOCK_LOG") == 1 ]]
    assert_no_mock_calls '^signed-zip |^zip-cli| upgrade | install '
}

function test_setup_nested_model_keeps_native_rpm_and_installs_side_by_side { #@test
    setup_model_fixtures
    run_nested_setup
    [[ $status -eq 0 ]]
    jq -e '.aws_cli.verified_source=="native-rpm-verified" and
        .aws_cli.rpm_upgrade_requested==true and .aws_cli.nested_model=="official-zip-verified"' <<< "$output"
    grep -xF awscli2 "$SETUP_TEST_ROOT/installed-packages"
    grep -xF "signed-zip $AWS_FIXTURES" "$MOCK_LOG"
    grep -xF zip-cli "$MOCK_LOG"
    : > "$MOCK_LOG"
    run_nested_setup
    [[ $status -eq 0 ]]
    grep -xF zip-cli "$MOCK_LOG"
    assert_no_mock_calls '^signed-zip '
}

function test_setup_nested_model_rejects_bad_probe_and_upgrade_failure { #@test
    setup_model_fixtures
    run_setup --host-profile oracle-linux/10 --apply
    [[ $status -eq 0 ]]
    SETUP_TEST_PACKAGE_FAIL=true
    run_nested_setup
    [[ $status -ne 0 && $stderr == *'upgrade'* && -z $output ]]
    SETUP_TEST_PACKAGE_FAIL=false
    : > "$MOCK_LOG"
    printf '%s\n' '{}' > "$SETUP_TEST_ROOT/native-cli.json"
    run_nested_setup
    [[ $status -ne 0 && $stderr == *'model'* && -z $output ]]
    rm -- "$SETUP_TEST_ROOT/native-cli.json"
    run_nested_setup
    [[ $status -ne 0 && -z $output ]]
    SETUP_TEST_NATIVE_FAIL=true
    run_nested_setup
    [[ $status -ne 0 && $stderr == *'verification'* && -z $output ]]
    assert_no_mock_calls '^signed-zip | upgrade '
}

function test_setup_nested_model_requires_support_from_signed_zip { #@test
    setup_model_fixtures
    SETUP_TEST_CATALOG=absent
    cp -- "$SETUP_TEST_ROOT/native-cli.json" "$SETUP_TEST_ROOT/zip-cli.json"
    run_nested_setup
    [[ $status -ne 0 && $stderr == *'NestedVirtualization'* && -z $output ]]
    grep -xF "signed-zip $AWS_FIXTURES" "$MOCK_LOG"
    assert_no_mock_calls '^native-cli| upgrade '
    : > "$MOCK_LOG"
    printf '%s\n' '{"ImageId":"","CpuOptions":{"NestedVirtualization":"disabled"}}' > "$SETUP_TEST_ROOT/zip-cli.json"
    run_nested_setup
    [[ $status -eq 0 ]]
    jq -e '.aws_cli.verified_source=="official-zip-verified" and
        .aws_cli.nested_model=="official-zip-verified"' <<< "$output"
    assert_no_mock_calls '^native-cli|^signed-zip | upgrade '
}

function test_setup_kvm_user_plan_is_read_only_without_jq { #@test
    SETUP_TEST_ROOT_USER=false
    SETUP_TEST_NEEDS_JQ=true
    run_setup --host-profile amazon-linux/2023 --plan --allow-selinux-permissive --kvm-user ec2-user
    [[ $status -eq 0 ]]
    jq -es 'length==1 and (.[0] | .status=="planned" and .aws_cli.require_nested_cli
        and .nested_kvm.requested and .nested_kvm.user=="ec2-user"
        and .nested_kvm.provisioning==null and .nested_kvm.assessment==null)' <<< "$output"
    grep -qxF 'validate-kvm ec2-user' "$MOCK_LOG"
    assert_no_package_changes
    assert_no_mock_calls '^(provision-kvm|delegate-kvm|native-cli|zip-cli)'
}

function test_setup_kvm_user_rejects_invalid_or_duplicate_before_changes { #@test
    local -a args=(--host-profile amazon-linux/2023 --apply)
    run_setup "${args[@]}" --kvm-user
    [[ $status -ne 0 && -n $stderr ]]
    run_setup "${args[@]}" --kvm-user ec2-user --kvm-user cloud-user
    [[ $status -ne 0 && -n $stderr ]]
    run_setup "${args[@]}" --kvm-user missing-user
    [[ $status -ne 0 && -n $stderr ]]
    grep -qxF 'validate-kvm missing-user' "$MOCK_LOG"
    assert_no_package_changes
    assert_no_mock_calls '^(provision-kvm|delegate-kvm)'
}

function test_setup_kvm_user_is_opt_in_and_waits_for_reboot { #@test
    setup_model_fixtures
    cp -- "$SETUP_TEST_ROOT/zip-cli.json" "$SETUP_TEST_ROOT/native-cli.json"
    run_setup --host-profile oracle-linux/10 --apply --require-nested-cli
    [[ $status -eq 0 ]]
    assert_no_mock_calls '^(validate-kvm|provision-kvm|delegate-kvm)'
    SETUP_TEST_MODE=Permissive
    run_setup --host-profile oracle-linux/10 --apply --kvm-user cloud-user
    [[ $status -eq 0 ]]
    jq -e '.status=="reboot-required" and .selinux.reboot_required
        and .nested_kvm.requested and .nested_kvm.assessment==null' <<< "$output"
    assert_no_mock_calls '^delegate-kvm '
}

function test_setup_kvm_user_delegates_as_each_builder_with_its_selinux_policy { #@test
    setup_model_fixtures
    cp -- "$SETUP_TEST_ROOT/zip-cli.json" "$SETUP_TEST_ROOT/native-cli.json"
    local profile user
    local -a extra=()
    for profile in oracle-linux/10 amazon-linux/2023; do
        if [[ $profile == oracle-linux/10 ]]; then
            user=cloud-user
        else
            SETUP_TEST_MODE=Permissive SETUP_TEST_OS=amzn SETUP_TEST_VERSION=2023
            sed -i 's/SELINUX=enforcing/SELINUX=permissive/' "$SELINUX_CONFIG"
            user=ec2-user
            extra=(--allow-selinux-permissive)
        fi
        : > "$MOCK_LOG"
        run_setup --host-profile "$profile" --apply --kvm-user "$user" "${extra[@]}"
        [[ $status -eq 0 ]]
        jq -es --arg user "$user" 'length==1 and (.[0] | .status=="ready" and .aws_cli.require_nested_cli
            and .aws_cli.nested_model=="native-rpm-verified" and .nested_kvm.requested
            and .nested_kvm.user==$user and .nested_kvm.provisioning.user==$user
            and .nested_kvm.provisioning.relogin_required and .nested_kvm.assessment.passed
            and .nested_kvm.assessment.uid==.nested_kvm.provisioning.uid
            and .nested_kvm.assessment.ec2.verified and .nested_kvm.assessment.runtime.passed)' <<< "$output"
        grep -qxF "provision-kvm $user" "$MOCK_LOG"
        grep -qxF "delegate-kvm $user $SETUP_TEST_PROJECT/build-iso-to-ec2-ami.sh host-check --host-profile $profile --verify-nested-kvm${extra[*]:+ ${extra[*]}}" "$MOCK_LOG"
    done
}

function test_setup_kvm_user_rejects_failed_inconsistent_or_unreadable_checks { #@test
    setup_model_fixtures
    cp -- "$SETUP_TEST_ROOT/zip-cli.json" "$SETUP_TEST_ROOT/native-cli.json"
    SETUP_TEST_KVM=provision-failed
    run_setup --host-profile oracle-linux/10 --apply --kvm-user cloud-user
    [[ $status -ne 0 ]]
    jq -e '.status=="kvm-failed" and .nested_kvm.blockers==["kvm-provisioning-failed"]' <<< "$output"
    assert_no_mock_calls '^delegate-kvm '
    for SETUP_TEST_KVM in failed malformed duplicate wrong-uid wrong-profile nonzero no-nvme no-kvm no-ec2; do
        run_setup --host-profile oracle-linux/10 --apply --kvm-user cloud-user
        if [[ $status -eq 0 ]] || ! jq -es 'length==1 and .[0].status=="kvm-failed"' <<< "$output"; then
            printf 'Expected kvm-failed for %s, rc=%d, stdout=%s, stderr=%s\n' \
                "$SETUP_TEST_KVM" "$status" "$output" "$stderr" >&2
            return 1
        fi
    done
    [[ $(grep -c '^delegate-kvm ' "$MOCK_LOG") == 9 ]]
}

function test_setup_honors_verified_single_provider_with_and_without_jq { #@test
    printf '%s\n' coreutils-single > "$SETUP_TEST_ROOT/installed-packages"
    local operation
    for operation in --plan --apply; do
        SETUP_TEST_NEEDS_JQ=true
        run_setup --host-profile amazon-linux/2023 "$operation" --allow-selinux-permissive
        [[ $status -eq 0 ]]
        jq -e '.coreutils_provider=="coreutils-single"' <<< "$output"
        if [[ $operation == --plan ]]; then assert_no_mock_calls '^dnf '; fi
    done
    grep -qxF qemu-kvm "$SETUP_TEST_ROOT/installed-packages"
    grep -qxF awscli-2 "$SETUP_TEST_ROOT/installed-packages"
    assert_no_mock_calls '^dnf .* (coreutils|coreutils-single)( |$)|swap|allowerasing'
    [[ $(grep -c '^rpm -qf .*[/]stat$' "$MOCK_LOG") -ge 3 ]]
}

function test_setup_rejects_wrong_single_owner_before_install { #@test
    printf '%s\n' coreutils-single > "$SETUP_TEST_ROOT/installed-packages"
    export SETUP_TEST_CORE_OWNER=unexpected
    SETUP_TEST_NEEDS_JQ=true
    run_setup --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
    [[ $status -ne 0 && $stderr == *'coreutils-single is unusable'* ]]
    assert_no_mock_calls '^dnf |^restorecon |^provision-kvm '
}

function test_setup_installs_missing_full_provider_and_prefers_it { #@test
    run_setup --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
    [[ $status -eq 0 ]]
    jq -e '.coreutils_provider=="coreutils"' <<< "$output"
    grep -qxF coreutils "$SETUP_TEST_ROOT/installed-packages"
    printf '%s\n' coreutils-single >> "$SETUP_TEST_ROOT/installed-packages"
    : > "$MOCK_LOG"
    run_setup --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
    [[ $status -eq 0 ]]
    jq -e '.coreutils_provider=="coreutils"' <<< "$output"
    assert_no_mock_calls '^dnf .*install |^rpm -qf |^rpm .*coreutils-single$'
}

function test_setup_does_not_substitute_without_profile_opt_in { #@test
    select_rhel_host
    printf '%s\n' coreutils-single > "$SETUP_TEST_ROOT/installed-packages"
    run_setup --host-profile rhel/10 --apply
    [[ $status -eq 0 ]]
    grep -qxF coreutils "$SETUP_TEST_ROOT/installed-packages"
    assert_no_mock_calls '^rpm -qf |^rpm .*coreutils-single$'
}

function test_setup_kvm_checks_primary_s3_model_before_companion_can_hide_legacy_rpm { #@test
    setup_model_fixtures
    echo '{}' > "$SETUP_TEST_ROOT/native-cli.complete-multipart-upload"
    run_setup --host-profile oracle-linux/10 --apply --kvm-user cloud-user --aws-cli-fixtures "$AWS_FIXTURES"
    [[ $status -ne 0 && $stderr == *'Publishing CLI failed offline S3'* && $stderr == *'MpuObjectSize'* ]]
    grep -qxF 'zip-cli' "$MOCK_LOG"
    grep -qxF 'native-cli s3api complete-multipart-upload' "$MOCK_LOG"
    assert_no_mock_calls '^(provision-kvm|delegate-kvm|zip-cli s3api)'
}

function test_setup_kvm_s3_checks_fail_closed_on_duplicate_skeleton { #@test
    setup_model_fixtures
    cp -- "$SETUP_TEST_ROOT/zip-cli.json" "$SETUP_TEST_ROOT/native-cli.json"
    printf '{}\n{}\n' > "$SETUP_TEST_ROOT/native-cli.put-object"
    run_setup --host-profile oracle-linux/10 --apply --kvm-user cloud-user
    [[ $status -ne 0 && $stderr == *'put-object'* && $stderr == *'Publishing CLI failed offline S3'* ]]
    assert_no_mock_calls '^(provision-kvm|delegate-kvm)'
}

function test_setup_kvm_checks_signed_zip_s3_model_when_no_rpm_is_available { #@test
    setup_model_fixtures
    SETUP_TEST_CATALOG=absent
    run_setup --host-profile oracle-linux/10 --apply --kvm-user cloud-user --aws-cli-fixtures "$AWS_FIXTURES"
    [[ $status -eq 0 ]]
    jq -e '.aws_cli.verified_source=="official-zip-verified" and .status=="ready"' <<< "$output"
    grep -qxF 'zip-cli s3api complete-multipart-upload' "$MOCK_LOG"
    assert_no_mock_calls '^native-cli'
}
