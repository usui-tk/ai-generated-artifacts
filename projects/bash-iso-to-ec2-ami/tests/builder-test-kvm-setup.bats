#!/usr/bin/env bats
# Purpose: Check local KVM setup with simulated accounts, CPU flags and device access.
# Prerequisites: Bash 4.4+, jq and Bats-core 1.14.0.
# Usage examples: bats tests/builder-test-kvm-setup.bats
# Known limitations: Synthetic inputs, no privilege changes, real KVM or EC2.
# AI generation info: OpenAI Codex, 2026-12-12.

setup() {
    bats_require_minimum_version 1.14.0
    status=255 output='' stderr=''
    PROJECT=$(cd -- "$BATS_TEST_DIRNAME/.." && pwd -P)
    CALLS="$BATS_TEST_TMPDIR/calls"
    : > "$CALLS"
}

# Bats invokes the fixture in a subprocess. Mock every privilege boundary.
# shellcheck disable=SC2329
kvm_fixture() (
    set -euo pipefail
    local scenario=$1 requested=cloud-user
    # shellcheck source=lib/kvm-setup.sh
    source "$PROJECT/lib/kvm-setup.sh"
    die() { printf '%s\n' "$*" >&2; exit 1; }
    setup_is_root() { [[ $scenario != not-root ]]; }
    id() {
        case $1 in
            -u) if [[ $scenario == nss ]]; then echo 2; else echo 1001; fi ;;
            -G) if [[ $scenario == member ]]; then echo '1001 36'; else echo 1001; fi ;;
            *) exit 91 ;;
        esac
    }
    getent() {
        case "$*" in
            '-s files passwd cloud-user')
                if [[ $scenario == uid-zero ]]; then echo 'cloud-user:x:0:0:Admin:/root:/bin/bash'
                else echo 'cloud-user:x:1001:1001:User:/home/cloud-user:/bin/bash'; fi ;;
            '-s files group kvm'|'group kvm')
                [[ $scenario != no-group ]] || return 1
                if [[ $scenario == nss-group && $* == 'group kvm' ]]; then
                    echo 'kvm:x:36:other-user'
                else
                    echo 'kvm:x:36:'
                fi ;;
            *) return 1 ;;
        esac
    }
    kvm_setup_cpuinfo() {
        case $scenario in
            amd) echo 'flags : hypervisor svm fpu' ;;
            no-virt) echo 'flags : hypervisor svm_lock vmx_ept' ;;
            ambiguous) echo 'flags : vmx svm' ;;
            *) echo 'flags : hypervisor vmx' ;;
        esac
    }
    kvm_setup_module_loaded() {
        [[ $scenario != load && $scenario != load-fails ]] || grep -qx 'modprobe kvm_intel' "$CALLS"
    }
    modprobe() {
        printf 'modprobe %s\n' "$*" >> "$CALLS"
        [[ $scenario != load-fails ]]
    }
    kvm_setup_device_number() { echo 10:232; }
    kvm_setup_device_stat() {
        [[ $# == 1 && $1 == /dev/kvm ]] || return 1
        case $scenario in
            wrong-device) echo '10:200 0 36 660' ;;
            missing) return 1 ;;
            wait) if ! grep -qx wait "$CALLS"; then return 1; fi; echo '10:232 0 36 660' ;;
            wrong-owner) echo '10:232 5 36 660' ;;
            wrong-group) echo '10:232 0 19 660' ;;
            root-group) echo '10:232 0 0 660' ;;
            group-ro) echo '10:232 0 36 640' ;;
            *) echo '10:232 0 36 660' ;;
        esac
    }
    sleep() { echo wait >> "$CALLS"; }
    usermod() {
        printf 'usermod %s\n' "$*" >> "$CALLS"
        [[ $scenario != usermod-fails && $* == '-aG kvm -- cloud-user' ]]
    }
    runuser() {
        [[ $PWD == / && $1 == -u && $2 == cloud-user && $3 == -- && $4 == /usr/bin/env && $5 == -i ]] || return 92
        [[ $* == *'AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null'* &&
            $* != *'AWS_EC2_METADATA_DISABLED=true'* && $* != *'test-credential'* ]] || return 93
        if [[ $scenario == check-command ]]; then
            [[ $* == *'/tmp/path with spaces/build.sh host-check --verify-nested-kvm' ]] || return 94
            echo delegated
            return
        fi
        [[ $* == *'/usr/bin/bash --noprofile --norc -c '* && ${!#} == 1001 ]] || return 95
        echo access >> "$CALLS"
        case $scenario in
            access-error) return 96 ;;
            grant|grant-repeat|load|wait|nss-group)
                if grep -q '^usermod ' "$CALLS"; then echo accessible; else echo denied; fi ;;
            allowed|amd) echo accessible ;;
            *) echo denied ;;
        esac
    }
    case $scenario in
        validate) kvm_setup_validate_user "$2" ;;
        check-command)
            export AWS_SECRET_ACCESS_KEY=test-credential
            kvm_as_user "$requested" "$2" host-check --verify-nested-kvm ;;
        *) kvm_setup_prepare "$requested" ;;
    esac
)

function test_kvm_setup_rejects_invalid_user_before_mutation { #@test
    local user scenario
    for user in '' root 0 --admin 'a b' 'user;other' missing; do
        run --separate-stderr kvm_fixture validate "$user"
        [[ $status -ne 0 && -z $output ]]
    done
    for scenario in not-root nss uid-zero; do
        run --separate-stderr kvm_fixture "$scenario"
        [[ $status -ne 0 && -z $output ]]
    done
    [[ ! -s $CALLS ]]
}

function test_kvm_setup_refuses_missing_or_ambiguous_cpu_flags { #@test
    local scenario
    for scenario in no-virt ambiguous; do
        run --separate-stderr kvm_fixture "$scenario"
        [[ $status -ne 0 && $stderr == *'VMX/SVM'* ]]
    done
    [[ ! -s $CALLS ]]
}

function test_kvm_setup_preserves_existing_device_access { #@test
    local scenario
    for scenario in allowed amd; do
        run --separate-stderr kvm_fixture "$scenario"
        [[ $status -eq 0 && -z $stderr ]]
        jq -se --arg s "$scenario" 'length==1 and (.[0] |
            .user=="cloud-user" and .uid==1001 and .device_access==true and
            .module==(if $s=="amd" then "kvm_amd" else "kvm_intel" end) and
            .module_loaded_by_setup==false and .group_added==false and .relogin_required==false)' <<< "$output"
    done
    [[ $(cat "$CALLS") == $'access\naccess' ]]
}

function test_kvm_setup_loads_module_and_grants_only_kvm_once { #@test
    run --separate-stderr kvm_fixture load
    [[ $status -eq 0 && $stderr == *'new login'* ]]
    jq -e '.module=="kvm_intel" and .module_loaded_by_setup and .group_added and
        .relogin_required and .device_access' <<< "$output"
    [[ $(cat "$CALLS") == $'modprobe kvm_intel\naccess\nusermod -aG kvm -- cloud-user\naccess' ]]
    run --separate-stderr kvm_fixture grant-repeat
    [[ $status -eq 0 && -z $stderr ]]
    jq -e '.group_added==false and .relogin_required==false' <<< "$output"
    [[ $(grep -c '^usermod ' "$CALLS") == 1 ]]
}

function test_kvm_setup_waits_for_udev_and_rejects_invalid_devices { #@test
    local scenario
    run --separate-stderr kvm_fixture wait
    [[ $status -eq 0 && $(head -1 "$CALLS") == wait ]]
    for scenario in missing wrong-device wrong-owner; do
        : > "$CALLS"
        run --separate-stderr kvm_fixture "$scenario"
        [[ $status -ne 0 && -z $output && $stderr == *'invalid /dev/kvm'* ]]
        [[ $(grep -cx wait "$CALLS") == 25 && $(wc -l < "$CALLS") == 25 ]]
    done
}

function test_kvm_setup_never_grants_other_groups_or_bypasses_denial { #@test
    local scenario
    for scenario in wrong-group root-group group-ro no-group member access-error load-fails; do
        run --separate-stderr kvm_fixture "$scenario"
        [[ $status -ne 0 && -z $output && -n $stderr ]]
    done
    ! grep -q '^usermod ' "$CALLS"
}

function test_kvm_setup_rejects_conflicting_nss_group_before_grant { #@test
    # Same name and GID, different member list. A grant would otherwise work.
    run --separate-stderr kvm_fixture nss-group
    [[ $status -eq 1 && -z $output && $stderr == *'local kvm group'* ]]
    [[ $(cat "$CALLS") == access ]]
}

function test_kvm_setup_reports_failed_grant_and_rechecks_access { #@test
    run --separate-stderr kvm_fixture usermod-fails
    [[ $status -ne 0 && -z $output && $stderr == *'Cannot grant'* ]]
    : > "$CALLS"
    run --separate-stderr kvm_fixture still-denied
    [[ $status -ne 0 && -z $output && $stderr == *'fresh session'* ]]
    [[ $(grep -cx access "$CALLS") == 2 ]]
}

function test_kvm_setup_delegates_host_check_in_clean_environment { #@test
    run --separate-stderr kvm_fixture check-command '/tmp/path with spaces/build.sh'
    [[ $status -eq 0 && $output == delegated && -z $stderr ]]
    run --separate-stderr kvm_fixture check-command 'build.sh'
    [[ $status -ne 0 && $stderr == *'absolute executable path'* ]]
}

# Use a harmless Linux character device for the real stat format. Do not open it.
function test_kvm_setup_reads_character_device_with_portable_stat { #@test
    # shellcheck source=lib/kvm-setup.sh
    source "$PROJECT/lib/kvm-setup.sh"
    run -0 --separate-stderr kvm_setup_device_stat /dev/null
    [[ $output == "1:3 $(stat -c '%u %g %a' -- /dev/null)" && -z $stderr ]]
    ln -s /dev/null "$BATS_TEST_TMPDIR/link"
    run '!' kvm_setup_device_stat "$BATS_TEST_TMPDIR/link"
    [[ -z $output ]]
    run '!' kvm_setup_device_stat "$CALLS"
    [[ -z $output ]]
}

# Exercise the production formatter with a controlled stat implementation.
# shellcheck disable=SC2329
kvm_stat_fixture() (
    local value=$1 rc=${2:-0}
    # shellcheck source=lib/kvm-setup.sh
    source "$PROJECT/lib/kvm-setup.sh"
    stat() {
        [[ $# == 4 && $1 == -c && $2 == '%t:%T %u %g %a' && $3 == -- && $4 == /dev/null ]] || return 91
        printf '%s\n' "$value"
        return "$rc"
    }
    kvm_setup_device_stat /dev/null
)

function test_kvm_setup_converts_hex_device_numbers_for_sysfs { #@test
    run -0 kvm_stat_fixture 'a:e8 0 36 660'
    [[ $output == '10:232 0 36 660' ]]
    run -0 kvm_stat_fixture '00A:00E8 0 987 600'
    [[ $output == '10:232 0 987 600' ]]
    run -0 kvm_stat_fixture '10:08 123 456 640'
    [[ $output == '16:8 123 456 640' ]]
}

function test_kvm_setup_rejects_bad_stat_even_with_success_exit { #@test
    local row
    for row in '?r:?r 0 36 660' 'a:gg 0 36 660' '-1:e8 0 36 660' '10000000a:e8 0 36 660' \
            'a:e8 0 36' 'a:e8 0 36 668' 'a:e8 0 36 660 more' $'a:e8 0 36 660\nb:2 0 36 660'; do
        run '!' kvm_stat_fixture "$row"
        [[ -z $output ]]
    done
    run '!' kvm_stat_fixture 'a:e8 0 36 660' 1
    [[ -z $output ]]
}
