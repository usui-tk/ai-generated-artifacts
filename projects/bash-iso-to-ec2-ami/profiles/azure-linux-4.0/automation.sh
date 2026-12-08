#!/usr/bin/env bash

# Purpose: Supply the Azure Linux 4.0 unattended installation adapter.
# Prerequisites: The builder, pinned Microsoft original ISO, and xorriso.
# Usage examples: Select profile azure-linux/4.0 with the build action.
# Known limitations: Installer paths and kernel arguments are bound to the pinned ISO.
# AI generation info: OpenAI Codex, 2026-12-07.

# shellcheck shell=bash

# The stock Azure Linux 4 Try entry supplies the live root. The two paths and
# its kernel arguments belong to the ISO SHA-256 pinned in guest.json.
profile_auto_preflight() {
    local asset
    need xorriso
    [[ -r $KICKSTART_FILE && -f $KICKSTART_FILE && -s $KICKSTART_FILE && ! -L $KICKSTART_FILE ]] ||
        die 'The Azure Linux automated installer needs its packaged Kickstart.'
    for asset in auto-install.sh auto-install-post.ks auto-prepare.sh auto-prepare.service \
        run-kickstart.sh install-repository-packages.sh azure-linux-base.repo \
        azure-linux-4-signing-key.asc packages.txt oci-rpm-policy.json oci-rpms.tsv; do
        [[ -r $PROFILE_DIR/$asset && -f $PROFILE_DIR/$asset && -s $PROFILE_DIR/$asset && ! -L $PROFILE_DIR/$asset ]] ||
            die "Missing Azure Linux automation asset: $asset"
    done
    [[ -r $TOOL_ROOT/guest/oci-rpm-install.sh && ! -L $TOOL_ROOT/guest/oci-rpm-install.sh &&
       -f $TOOL_ROOT/guest/oci-rpm-policy.sh && ! -L $TOOL_ROOT/guest/oci-rpm-policy.sh ]] ||
        die 'Missing OCI RPM transaction helpers.'
    bash "$TOOL_ROOT/guest/oci-rpm-policy.sh" plan "$PROFILE_DIR/oci-rpm-policy.json" \
        "$PROFILE_DIR/oci-rpms.tsv" azure-linux/4.0 >/dev/null || die 'Invalid official OCI RPM inputs.'
}

profile_auto_media() {
    local stage=$1 nonce=$2 seed="$1/seed"
    [[ -d $stage && ! -L $stage && $nonce =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] ||
        die 'Invalid Azure Linux installation staging directory or nonce.'
    profile_auto_preflight
    mkdir -- "$seed" || die 'Cannot create the Azure Linux installer seed directory.'

    # The caller passes these two results to the shared disk launcher.
    # shellcheck disable=SC2034
    AUTO_INSTALL_MEDIA=$ISO
    AUTO_INSTALL_KERNEL="$stage/install-vmlinuz"
    AUTO_INSTALL_INITRD="$stage/install-initrd"
    AUTO_INSTALL_SEED="$stage/install-seed.iso"
    xorriso -abort_on FAILURE -osirrox on -indev "$ISO" \
        -extract /boot/x86_64/loader/linux "$AUTO_INSTALL_KERNEL" \
        -extract /boot/x86_64/loader/initrd "$AUTO_INSTALL_INITRD" ||
        die 'Cannot extract the boot files from the pinned Azure Linux ISO.'
    [[ -s $AUTO_INSTALL_KERNEL && ! -L $AUTO_INSTALL_KERNEL &&
       -s $AUTO_INSTALL_INITRD && ! -L $AUTO_INSTALL_INITRD ]] ||
        die 'The pinned Azure Linux ISO did not yield regular boot files.'

    # The Azure cloud-init package creates azureuser from instance metadata and expects sudo.
    sed -e 's/^text$/cmdline/' -e '/^openssh-server$/a sudo' \
        -e '/^selinux-policy-targeted$/a libselinux-utils\npolicycoreutils\nutil-linux' \
        -e 's/^network --hostname=azurelinux$/network --bootproto=dhcp --device=link --activate --onboot=yes --hostname=azurelinux/' \
        "$KICKSTART_FILE" > "$seed/azure-linux-4.ks" ||
        die 'Cannot stage the automated Kickstart.'
    grep -Fxq cmdline "$seed/azure-linux-4.ks" || die 'Cannot select unattended Kickstart mode.'
    printf '\n' >> "$seed/azure-linux-4.ks" || die 'Cannot extend the automated Kickstart.'
    cat -- "$PROFILE_DIR/auto-install-post.ks" >> "$seed/azure-linux-4.ks" ||
        die 'Cannot add the Azure Linux installation post script.'
    install -m 0644 -- "$PROFILE_DIR/auto-install.sh" "$PROFILE_DIR/run-kickstart.sh" \
        "$PROFILE_DIR/auto-prepare.sh" "$PROFILE_DIR/auto-prepare.service" \
        "$PROFILE_DIR/install-repository-packages.sh" "$PROFILE_DIR/azure-linux-base.repo" \
        "$PROFILE_DIR/azure-linux-4-signing-key.asc" "$PROFILE_DIR/packages.txt" "$seed/" ||
        die 'Cannot stage the Azure Linux helpers.'
    install -m 0644 -- "$PROFILE_DIR/oci-rpm-policy.json" "$PROFILE_DIR/oci-rpms.tsv" \
        "$TOOL_ROOT/guest/oci-rpm-policy.sh" "$TOOL_ROOT/guest/oci-rpm-install.sh" "$seed/" ||
        die 'Cannot stage the official OCI RPM inputs.'
    install -m 0644 -- "$KERNEL_SCRIPT" "$seed/kernel-transition.py" ||
        die 'Cannot stage the Azure Linux kernel staging helper.'
    install -m 0644 -- "$TOOL_ROOT/guest/nitro_preflight.py" "$seed/nitro-preflight.py" ||
        die 'Cannot stage the Azure Linux boot validation helpers.'
    printf '%s\n' "$nonce" > "$seed/INSTALL_NONCE" || die 'Cannot write the installation nonce.'
    (cd -- "$seed" && sha256sum -- azure-linux-4.ks auto-install.sh run-kickstart.sh auto-prepare.sh \
        auto-prepare.service install-repository-packages.sh azure-linux-base.repo \
        azure-linux-4-signing-key.asc packages.txt kernel-transition.py nitro-preflight.py \
        oci-rpm-policy.json oci-rpms.tsv oci-rpm-policy.sh oci-rpm-install.sh INSTALL_NONCE > SHA256SUMS) ||
        die 'Cannot seal the installation seed contents.'
    xorriso -as mkisofs -quiet -R -V ISOAMI_KS -o "$AUTO_INSTALL_SEED" "$seed" ||
        die 'Cannot build the installation seed ISO.'
    # Disk boot checks this seal again immediately before attaching the seed.
    # shellcheck disable=SC2034
    AUTO_INSTALL_SEED_SHA=$(sha256_file "$AUTO_INSTALL_SEED") || die 'Cannot seal the installation seed ISO.'

    # The generator runs in the ISO live system. None of the fixed command
    # contents come from an operator path or ISO filename.
    AUTO_INSTALL_APPEND='console=ttyS0,115200 console=tty0 enforcing=0 audit=0 inst.cmdline inst.lang=en_US.UTF-8 inst.nokill root=live:CDLABEL=CDROM rd.live.image inst.nosave=all_ks'
    AUTO_INSTALL_APPEND+=' systemd.run="/bin/bash -c '\''mkdir -p /run/isoami-ks && mount -o ro,nosuid,nodev,noexec /dev/disk/by-label/ISOAMI_KS /run/isoami-ks && exec /bin/bash /run/isoami-ks/auto-install.sh'\''"'
    AUTO_INSTALL_APPEND+=' systemd.run_success_action=poweroff systemd.run_failure_action=poweroff'
}
