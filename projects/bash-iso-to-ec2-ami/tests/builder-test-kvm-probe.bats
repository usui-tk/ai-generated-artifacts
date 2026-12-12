#!/usr/bin/env bats
# Purpose: Exercise the worker and QMP state machine against a local protocol peer.
# Prerequisites: Bats-core 1.14.0, Python 3.9+, GNU coreutils and jq.
# Usage examples: bats tests/builder-test-kvm-probe.bats
# Known limitations: No actual KVM, firmware boot or AWS access is exercised.
# AI generation info: OpenAI Codex, 2026-12-12.

setup() {
    bats_require_minimum_version 1.14.0
    status=0 output='' stderr=''
    WORKER="$BATS_TEST_DIRNAME/../lib/kvm_probe.py"
    FIXTURE="$BATS_TEST_TMPDIR/mock devices"
    mkdir "$FIXTURE"
    cp "$BATS_TEST_DIRNAME/builder_mock_kvm.py" "$FIXTURE/qemu"
    chmod 700 "$FIXTURE/qemu"
    printf 'fixture firmware' > "$FIXTURE/code.fd"
    printf 'fixture vars' > "$FIXTURE/vars.fd"
}

run_probe() {
    printf '%s\n' "$1" > "$FIXTURE/scenario"
    run --separate-stderr timeout --kill-after=1s 6s python3 -I "$WORKER" \
        --qemu "$FIXTURE/qemu" --code "$FIXTURE/code.fd" --vars "$FIXTURE/vars.fd" --timeout 1
}

check_cleanup() {
    local cwd pid
    cwd=$(jq -er '.cwd' "$FIXTURE/process.json")
    pid=$(jq -er '.pid' "$FIXTURE/process.json")
    [[ -n $cwd && ! -e $cwd && ! -d /proc/$pid ]]
    [[ $(< "$FIXTURE/vars.fd") == 'fixture vars' && $(< "$FIXTURE/code.fd") == 'fixture firmware' ]]
}

expect_failure() {
    run_probe "$1"
    [[ $status -eq 1 ]]
    jq -se --arg blocker "$2" --arg phase "$3" '
        length == 1 and (.[0] | .passed == false and .blocker==$blocker and .phase==$phase)
    ' <<< "$output"
    check_cleanup
}

function test_kvm_probe_observes_real_delta_on_disposable_nvme { #@test
    run_probe normal
    [[ $status -eq 0 ]]
    jq -se 'length == 1 and (.[0] | .passed==true and .kvm_enabled==true and .nvme_read_bytes==4096
        and .vcpus==2 and .phase=="complete" and .firmware=="uefi" and .blocker==null)' <<< "$output"
    jq -e '
        def option($flag): .[index($flag)+1];
        .private and (.argv | index("-S")!=null and index("-nodefaults")!=null
          and option("-accel")=="kvm" and option("-cpu")=="host" and option("-machine")=="q35"
          and option("-smp")=="2" and option("-m")=="512" and option("-qmp")=="stdio"
          and option("-display")=="none" and option("-monitor")=="none" and option("-nic")=="none"
          and option("-serial")=="none" and (option("-device")|startswith("nvme,drive=probe_disk,"))
          and index("-cdrom")==null and index("-netdev")==null)
    ' "$FIXTURE/process.json"
    [[ $(head -n 1 "$FIXTURE/commands") == qmp_capabilities ]]
    [[ $(tail -n 1 "$FIXTURE/commands") == quit ]]
    grep -Fxq query-blockstats "$FIXTURE/commands"
    check_cleanup
}

function test_kvm_probe_accepts_paused_initial_state_and_async_events { #@test
    run_probe paused
    [[ $status -eq 0 ]]
    jq -e '.passed and .kvm_enabled and .nvme_read_bytes>0' <<< "$output"
    check_cleanup
}

function test_kvm_probe_blocks_present_but_disabled_kvm { #@test
    expect_failure disabled kvm-not-enabled accelerator
    ! grep -Fxq cont "$FIXTURE/commands"
}

function test_kvm_probe_rejects_wrong_reply_id { #@test
    expect_failure stale kvm-qmp-id accelerator
    ! grep -Fxq cont "$FIXTURE/commands"
}

function test_kvm_probe_rejects_previous_integer_reply_id { #@test
    expect_failure previous-id kvm-qmp-id accelerator
    [[ $(tail -n 1 "$FIXTURE/commands") == query-kvm ]]
}

function test_kvm_probe_rejects_malformed_greeting { #@test
    expect_failure malformed kvm-qmp-invalid greeting
}

function test_kvm_probe_rejects_qmp_error { #@test
    expect_failure qmp-error kvm-qmp-command accelerator
    ! grep -Fxq cont "$FIXTURE/commands"
}

function test_kvm_probe_requires_two_distinct_cpu_indices { #@test
    expect_failure duplicate-cpu kvm-vcpu-mismatch prelaunch
}

function test_kvm_probe_rejects_running_initial_state { #@test
    local scenario
    for scenario in already-running running-flag running-status; do
        expect_failure "$scenario" kvm-not-paused prelaunch
        [[ $(tail -n 1 "$FIXTURE/commands") == query-status ]]
        ! grep -Fxq cont "$FIXTURE/commands"
    done
}

function test_kvm_probe_rejects_paused_guest_after_continue { #@test
    expect_failure stuck kvm-not-running firmware
    grep -Fxq cont "$FIXTURE/commands"
}

function test_kvm_probe_rejects_shutdown_before_quit { #@test
    expect_failure premature-shutdown kvm-guest-stopped firmware
    grep -Fxq cont "$FIXTURE/commands"
    ! grep -Fxq quit "$FIXTURE/commands"
}

function test_kvm_probe_ignores_prior_reads_and_other_disk_activity { #@test
    expect_failure no-io kvm-probe-timeout firmware
    grep -Fxq cont "$FIXTURE/commands"
}

function test_kvm_probe_reports_early_emulator_exit { #@test
    expect_failure dead kvm-qemu-exited greeting
}

function test_kvm_probe_rejects_nonzero_exit_after_quit { #@test
    expect_failure failed-exit kvm-qemu-failed shutdown
    jq -e '.kvm_enabled and .vcpus==2 and .nvme_read_bytes>0' <<< "$output"
    [[ $(tail -n 1 "$FIXTURE/commands") == quit ]]
}

function test_kvm_probe_reaps_hung_emulator_and_removes_scratch_data { #@test
    expect_failure hang kvm-probe-timeout greeting
}
