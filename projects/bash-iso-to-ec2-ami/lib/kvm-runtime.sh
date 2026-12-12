#!/usr/bin/env bash
# Purpose: Run the same bounded UEFI/NVMe KVM test for host qualification and EC2 builds.
# Prerequisites: Source after lib/host.sh. Full host qualification also uses lib/ec2-host.sh.
# Usage examples: ./build-iso-to-ec2-ami.sh host-check --host-profile ID --verify-nested-kvm
# Known limitations: The probe stops after firmware disk access, before OS installation.
# AI generation info: OpenAI Codex, 2026-12-12.

kvm_runtime_report() {
    local host=$1 exe code vars report rc=0
    exe=$(jq -er '.qemu_system | select(startswith("/"))' <<< "$host") || return 1
    code=$(jq -er '.firmware.ovmf_code | select(startswith("/"))' <<< "$host") || return 1
    vars=$(jq -er '.firmware.ovmf_vars | select(startswith("/"))' <<< "$host") || return 1
    report=$(python3 -I "$TOOL_ROOT/lib/kvm_probe.py" --qemu "$exe" --code "$code" --vars "$vars") || rc=$?
    if (( rc == 0 )) && jq -se 'length==1 and (.[0] | .passed==true and .phase=="complete"
        and .machine=="q35" and .firmware=="uefi" and .kvm_enabled==true and .vcpus==2
        and (.nvme_read_bytes|type=="number" and .>0))' <<< "$report" >/dev/null; then
        printf '%s\n' "$report"
        return 0
    fi
    if ! jq -se 'length==1 and (.[0] | .passed==false and (.blocker|test("\\Akvm-[a-z0-9-]+\\z")))' \
        <<< "$report" >/dev/null 2>&1; then
        report='{"passed":false,"phase":"worker","blocker":"kvm-worker-failed"}'
    fi
    printf 'Nested KVM probe failed: %s\n' "$report" >&2
    printf '%s\n' "$report"
    return 1
}

kvm_session_uid() { printf '%s\n' "$EUID"; }

kvm_session_extension() {
    awk '$1=="flags" {
        for (i=3;i<=NF;i++) {if ($i=="vmx") vmx=1; if ($i=="svm") svm=1}
    }
    END {if (vmx==svm) print "unavailable"; else print vmx ? "vmx" : "svm"}' /proc/cpuinfo
}

kvm_assess_host() {
    local evidence=$1 uid extension args vendor vendor_warning runtime=null ec2=null failure='' cloud_failure=''
    # The caller has already checked the user-visible host profile. The live tests
    # are independent so an AWS read failure cannot conceal working local KVM.
    local verified_cli
    uid=$(kvm_session_uid)
    extension=$(kvm_session_extension)
    args=$(ec2_host_kernel_args) || die "Cannot inspect the host kernel arguments."
    vendor=$(jq -r '.nested_vendor_support // "not-assessed"' "$HOST_PROFILE")
    vendor_warning=$(jq -r '.nested_vendor_warning // false' "$HOST_PROFILE")
    verified_cli=$(jq -r '.aws_cli.executable' <<< "$evidence")
    if [[ $uid == 0 ]]; then
        failure=kvm-nonroot-user-required
    elif host_selinux_boot_override "$args"; then
        failure=kvm-selinux-boot-override
    elif [[ $extension != vmx && $extension != svm ]]; then
        failure=kvm-cpu-extension-unavailable
    elif ! jq -e '.kvm_device_access==true' <<< "$evidence" >/dev/null; then
        if [[ -c /dev/kvm ]]; then failure=kvm-device-access-denied; else failure=kvm-device-missing; fi
    elif ! jq -e '.ready==true' <<< "$evidence" >/dev/null; then
        failure=kvm-prerequisites-failed
    else
        if ! runtime=$(kvm_runtime_report "$evidence"); then
            failure=$(jq -er '.blocker' <<< "$runtime") || failure=kvm-worker-failed
            if [[ -z $runtime ]]; then runtime=null; fi
        fi
        if ! ec2=$(HOST_EVIDENCE_JSON="$evidence" HOST_AWS_CLI="$verified_cli" ec2_host_nested_report); then
            cloud_failure=kvm-ec2-check-failed
            ec2=null
        fi
    fi
    if [[ $vendor_warning == true ]]; then
        warn "Nested KVM vendor advisory: $vendor. Reporting observed capability separately."
    fi
    jq --argjson uid "$uid" --arg ext "$extension" --arg vendor "$vendor" --argjson vendor_warning "$vendor_warning" \
        --argjson runtime "$runtime" --argjson ec2 "$ec2" --arg first "$failure" --arg second "$cloud_failure" '
        .blockers += ([$first,$second] | map(select(length>0)))
        | .ready=(.ready==true and .blockers==[] and $runtime.passed==true and $ec2.verified==true
            and $ec2.nested_virtualization=="enabled")
        | .nested_kvm={requested:true,passed:.ready,uid:$uid,cpu_extension:$ext,
            vendor_support:$vendor,runtime:$runtime,ec2:$ec2}
        | if $vendor_warning then .warnings+=[$vendor] else . end' <<< "$evidence"
}
