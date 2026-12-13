#!/usr/bin/env bash
# Purpose: Simulate the three headless guest phases and their serial markers.
# Prerequisites: Bash 4.4+, jq and a private builder test fixture.
# Usage examples: Installed as qemu-system-x86_64 by builder-test-automation.bats.
# Known limitations: Produces guest evidence fixtures without booting a VM.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail

case ${1:-} in
    --version|-version|-help) printf 'QEMU emulator version 9.2.0 (test double)\n'; exit 0 ;;
esac

fail() {
    printf 'Automation VM fixture: %s\n' "$1" >&2
    exit 1
}

if [[ $* == '-netdev help' ]]; then
    printf '%s\n' 'Available netdev backend types:' "${MOCK_AUTOMATION_BACKEND:-user}"
    exit 0
fi

if [[ $* == '-device help' ]]; then
    case ${MOCK_DEVICE_LIST:-normal} in
        limited) printf '%s\n' 'name "nvme-ns", bus nvme-bus' 'name "virtio-blk-pci", bus PCI' ;;
        unknown) exit 1 ;;
        *) printf '%s\n' 'name "nvme", bus PCI' ;;
    esac
    exit 0
fi
if [[ " $* " == *' -qmp stdio '* ]]; then
    exec "${0%/*}/probe-peer" "$@"
fi

jq -cn '$ARGS.positional' --args -- qemu-system-x86_64 "$@" >> "$MOCK_TEST_DIR/calls.jsonl"
serial='' dmi='' media='' seed='' disk='' accelerator='' display='' monitor='' nic='' netdev=''
while (($#)); do
    case $1 in
        -accel) accelerator=$2; shift 2 ;;
        -display) display=$2; shift 2 ;;
        -monitor) monitor=$2; shift 2 ;;
        -nic) nic=$2; shift 2 ;;
        -serial) serial=$2; shift 2 ;;
        -smbios) dmi=$2; shift 2 ;;
        -netdev) netdev=$2; shift 2 ;;
        -vnc) fail "unexpected automatic VM option $1" ;;
        -drive)
            case $2 in
                *,id=installer,*,file=*) media=${2#*,file=} ;;
                *,id=seed,*,file=*) seed=${2#*,file=} ;;
                *,id=guestdisk,*,file=*) disk=${2#*,file=} ;;
            esac
            shift 2
            ;;
        *) shift ;;
    esac
done
[[ $accelerator == kvm && $display == none && $monitor == none ]] || fail 'expected headless KVM'
profile=${MOCK_AUTOMATION_PROFILE:-azure-linux/4.0}
if [[ ${MOCK_REPO_BUILD:-false} == true && $dmi != *isoami-validation-* &&
      ( $profile != photon-os/5.0 || -z $media ) ]]; then
    [[ -z $nic && ( $netdev == user,id=guestnet,ipv6=off || $netdev == stream,id=guestnet,server=off,* ) ]] ||
        fail 'official repository phase needs a user network without forwarded ports'
else
    [[ $nic == none && -z $netdev ]] || fail 'unexpected network in offline phase'
fi
[[ $serial == "file:$MOCK_TEST_DIR/"* && -f $disk ]] || fail 'missing serial log destination or guest disk'
serial=${serial#file:}
scenario=${MOCK_AUTOMATION_SCENARIO:-}
printf 'Mock VM initial console line\r\n' > "$serial"

if [[ -n $media ]]; then
    [[ -s $media && -s $seed ]] || fail 'missing original installation media or nonbootable seed'
    if [[ $profile == oracle-linux/10 || $profile == photon-os/5.0 || ${MOCK_REPO_BUILD:-false} == true ]]; then
        installer_tree=$MOCK_TEST_DIR/fixture-observed-seed
        mkdir -- "$installer_tree"
        "$MOCK_AUTOMATION_XORRISO" -abort_on FAILURE -osirrox on -indev "$seed" \
            -extract / "$installer_tree" >&2
        (cd -- "$installer_tree" && sha256sum --check --strict --status SHA256SUMS) ||
            fail 'installer seed manifest did not verify'
        read -r nonce < "$installer_tree/INSTALL_NONCE"
    else
        read -r nonce < "$seed"
    fi
    printf 'installer wrote to base disk\n' >> "$disk"
    if [[ $scenario == failed-install ]]; then
        # A guest can power off cleanly after the installer aborts.
        printf 'ISO_AMI_INSTALL_FAILED %s\r\n' "$nonce" >> "$serial"
    else
        printf 'ISO_AMI_INSTALL_COMPLETE %s\r\n' "$nonce" >> "$serial"
    fi
elif [[ $dmi == type=1,serial=isoami-prepare-* ]]; then
    [[ $seed == */guest-kit.iso && -s $seed ]] || fail 'missing sealed guest kit'
    if [[ $profile == oracle-linux/10 || $profile == photon-os/5.0 ]]; then
        kit_tree=$MOCK_TEST_DIR/fixture-observed-kit
        mkdir -- "$kit_tree"
        "$MOCK_AUTOMATION_XORRISO" -abort_on FAILURE -osirrox on -indev "$seed" \
            -extract / "$kit_tree" >&2
    fi
    printf 'guest preparation wrote to base disk\n' >> "$disk"
    printf 'ISO_AMI_PREPARE_COMPLETE %s\r\n' "${dmi#type=1,serial=isoami-prepare-}" >> "$serial"
elif [[ $dmi == type=1,serial=isoami-validation-* ]]; then
    [[ -z $seed && $disk == */boot.qcow2 ]] || fail 'expected disposable disk-only verification boot'
    [[ $scenario != missing-evidence ]] || exit 0
    proof=$(jq -cn --arg challenge "${dmi#type=1,serial=isoami-validation-}" --arg ena "${MOCK_ENA_SHA:-}" '
        {schema:1,challenge:$challenge,profile_id:"azure-linux/4.0",os_id:"azurelinux",os_version:"4.0",
         kernel_release:"test-kernel",architecture:"x86_64",boot_mode:"uefi",esp_fallback:true,ena_ready:true,
         nvme_ready:true,cloud_init_ready:true,selinux_mode:"Enforcing",selinux_autorelabel_pending:false,
         root_uuid:"01234567-89ab-cdef-0123-456789abcdef",seed_access_clean:true,dkms_default_key_clean:true,
         nitro_preflight:{schema:1,ready:true,checks:{boot:{running_cmdline_checked:true}},kernel_release:"test-kernel"},
         ena_abi:{schema:1,source_sha256:$ena,kernel_release:"test-kernel",module_sha256:("a"*64),matched_symbol_crcs:1}}
    ')
    if [[ $profile == oracle-linux/10 ]]; then
        proof=$(jq -c --arg profile "$profile" '
            .profile_id=$profile | .os_id="ol" | .os_version="10.3" |
            .kernel_release="6.12.0-1.test.el10.x86_64" |
            .ena_abi=null | .nitro_preflight=null | .root_on_nvme=true | .ena_provider="kernel" |
            .ena_kernel={schema:1,kind:"module",kernel_release:.kernel_release,
                         module_owner:"kernel-modules-core",packaged_release:.kernel_release,module_sha256:("a"*64)}
        ' <<< "$proof")
    fi
    if [[ ${MOCK_REPO_BUILD:-false} == true ]]; then
        installer_tree=$MOCK_TEST_DIR/fixture-observed-seed
        if [[ $profile == photon-os/5.0 ]]; then
            installer_tree=$MOCK_TEST_DIR/fixture-observed-kit
        fi
        oci_summary=$(bash "$installer_tree/oci-rpm-policy.sh" plan "$installer_tree/oci-rpm-policy.json" \
            "$installer_tree/oci-rpms.tsv" "$profile" | jq -c '
                {schema,profile_id,image,inventory_sha256,policy_sha256,resolved_sha256:("d"*64),
                 counts:{inventory:(.decisions | length),installed:(.requests | length),
                         include:([.decisions[] | select(.action == "include")] | length),
                         map:([.decisions[] | select(.action == "map")] | length),
                         exclude:([.decisions[] | select(.action == "exclude")] | length)}}
            ')
        release=6.12.0-209.119.7.el10uek.x86_64
        repos='["isoami-ol10-baseos","isoami-ol10-appstream","isoami-ol10-uekr8"]'
        cli_provider=rpm
        cli_version=2.40.0
        provider=kbuild
        if [[ $profile == azure-linux/4.0 ]]; then
            release=6.18.64-1.1.azl4.x86_64
            cli_version=2.33.0
            repos='["isoami-azurelinux-base"]'
            provider=dkms
            proof=$(jq -c --arg release "$release" '
                .root_on_nvme=true | .nitro_preflight.kernel_release=$release
            ' <<< "$proof")
        fi
        if [[ $profile == photon-os/5.0 ]]; then
            release=6.1.10-11.ph5
            repos='["photon-release","photon-updates"]'
            cli_provider=aws-zip
            cli_version=2.43.3
            proof=$(jq -c --arg profile "$profile" '
                .profile_id=$profile | .os_id="photon" | .os_version="5.0"
                | .selinux_mode="Disabled" | .root_on_nvme=true | .nitro_preflight=null
            ' <<< "$proof")
        fi
        proof=$(jq -c --arg source "$MOCK_ENA_SHA" --argjson oci "$oci_summary" \
            --arg release "$release" --argjson repos "$repos" \
            --arg cli_provider "$cli_provider" --arg cli_version "$cli_version" --arg provider "$provider" '
          .kernel_release=$release | .ena_provider=$provider | .ena_kernel=null
          | .ena_abi={schema:1,build_method:$provider,source_sha256:$source,kernel_release:.kernel_release,
                      module_sha256:("a"*64),initramfs_module_sha256:("a"*64),matched_symbol_crcs:4}
          | .serial_console_ready=true
          | .repository_install={schema:1,kernel_release:.kernel_release,
              repos:$repos,
              rpm_manifest_sha256:("b"*64),oci_rpm:$oci}
          | .aws_cli_version=$cli_version | .aws_cli_provider=$cli_provider
          | .ssm_service={enabled:true,active:true,installed_version:"3.3.5828.0"}
        ' <<< "$proof")
        if [[ $profile == photon-os/5.0 ]]; then
            proof=$(jq -c '.ena_load={schema:1,kernel_release:.kernel_release,loaded:true}' <<< "$proof")
        elif [[ $profile == oracle-linux/10 ]]; then
            proof=$(jq -c '.repository_install.kernel_update_policy={default_kernel_package:"kernel-uek-core",update_default:true}' <<< "$proof")
        fi
    fi
    if [[ $scenario == guest-not-ready ]]; then
        proof=$(jq -c '.nvme_ready=false | .cloud_init_ready=false' <<< "$proof")
    fi
    case $scenario in
        oracle-rhck) proof=$(jq -c '.kernel_release="6.12.0-264.14.1.el10_3.x86_64" | .repository_install.kernel_release=.kernel_release | .ena_abi.kernel_release=.kernel_release' <<< "$proof") ;;
        oracle-missing-ssm) proof=$(jq -c '.ssm_service.active=false' <<< "$proof") ;;
        oracle-repo-mismatch) proof=$(jq -c '.repository_install.repos+=["unknown"]' <<< "$proof") ;;
        oracle-missing-oci) proof=$(jq -c 'del(.repository_install.oci_rpm)' <<< "$proof") ;;
        oracle-wrong-oci-digest) proof=$(jq -c '.repository_install.oci_rpm.inventory_sha256=("a"*64)' <<< "$proof") ;;
        oracle-wrong-oci-count) proof=$(jq -c '.repository_install.oci_rpm.counts.installed-=1' <<< "$proof") ;;
        oracle-wrong-release) proof=$(jq -c '.os_version="10.2"' <<< "$proof") ;;
        oracle-missing-packaged-ena) proof=$(jq -c 'del(.ena_kernel)' <<< "$proof") ;;
        oracle-unowned-ena) proof=$(jq -c '.ena_kernel.module_owner="unowned-driver"' <<< "$proof") ;;
        oracle-nvme-root-missing) proof=$(jq -c '.root_on_nvme=false' <<< "$proof") ;;
        oracle-permissive-selinux) proof=$(jq -c '.selinux_mode="Permissive"' <<< "$proof") ;;
        photon-wrong-oci-digest) proof=$(jq -c '.repository_install.oci_rpm.inventory_sha256=("a"*64)' <<< "$proof") ;;
        photon-missing-ena-load) proof=$(jq -c '.ena_load.loaded=false' <<< "$proof") ;;
    esac
    printf 'ISO_AMI_GUEST_EVIDENCE %s\r\n' "$proof" >> "$serial"
    if [[ $scenario == duplicate-evidence ]]; then
        printf 'ISO_AMI_GUEST_EVIDENCE %s\r\n' "$proof" >> "$serial"
    fi
else
    fail 'guest phase was not selected'
fi
