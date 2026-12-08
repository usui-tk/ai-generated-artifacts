#!/usr/bin/env bash

# Purpose: Stage the pinned Oracle Linux 10 DVD kernel and a separate Kickstart ISO.
# Prerequisites: A verified full Oracle Linux 10 x86_64 DVD, Bash, and xorriso.
# Usage examples: The builder calls profile_auto_media with its own staging path.
# Known limitations: The pinned full DVD bootstraps the installer. Guest package installation requires outbound HTTPS.
# AI generation info: OpenAI Codex, 2026-12-08.

profile_auto_preflight() {
    local asset
    need xorriso
    [[ -r $KICKSTART_FILE && -f $KICKSTART_FILE && -s $KICKSTART_FILE && ! -L $KICKSTART_FILE ]] ||
        die 'The Oracle Linux automated installer needs its packaged Kickstart.'
    for asset in install-stage.sh install-uek.sh oracle-linux-10.repo auto-prepare.sh auto-prepare.service \
        oci-rpm-policy.json oci-rpms.tsv; do
        [[ -r $PROFILE_DIR/$asset && -f $PROFILE_DIR/$asset && -s $PROFILE_DIR/$asset && ! -L $PROFILE_DIR/$asset ]] ||
            die "Missing Oracle Linux automation asset: $asset"
    done
    [[ -r $TOOL_ROOT/guest/oci-rpm-install.sh && ! -L $TOOL_ROOT/guest/oci-rpm-install.sh &&
       -f $TOOL_ROOT/guest/oci-rpm-policy.sh && ! -L $TOOL_ROOT/guest/oci-rpm-policy.sh ]] ||
        die 'Missing OCI RPM transaction helpers.'
    bash "$TOOL_ROOT/guest/oci-rpm-policy.sh" plan "$PROFILE_DIR/oci-rpm-policy.json" \
        "$PROFILE_DIR/oci-rpms.tsv" oracle-linux/10 >/dev/null || die 'Invalid official OCI RPM inputs.'
}

profile_auto_media() {
    local stage=$1 nonce=$2 seed="$1/seed" pvd volume boot_label file
    local label_pattern='^[A-Za-z0-9][A-Za-z0-9._ -]{0,31}$'
    [[ -d $stage && ! -L $stage && $nonce =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] ||
        die 'Invalid Oracle Linux installation staging directory or nonce.'
    profile_auto_preflight
    mkdir -- "$seed" || die 'Cannot create the Oracle Linux installer seed directory.'

    pvd=$(xorriso -abort_on FAILURE -indev "$ISO" -pvd_info 2>&1) ||
        die 'Cannot read the Oracle Linux DVD volume label.'
    volume=$(sed -n 's/^Volume Id[[:space:]]*:[[:space:]]*//p' <<< "$pvd")
    [[ $volume =~ $label_pattern && $volume != ISOAMI_KS && $volume != ISOAMI_GUEST ]] ||
        die 'The Oracle Linux DVD has an invalid or ambiguous volume label.'
    boot_label=${volume// /\\x20}

    # These outputs are consumed by the shared QEMU installer backend.
    # shellcheck disable=SC2034
    AUTO_INSTALL_MEDIA=$ISO
    AUTO_INSTALL_KERNEL="$stage/install-vmlinuz"
    AUTO_INSTALL_INITRD="$stage/install-initrd"
    AUTO_INSTALL_SEED="$stage/install-seed.iso"
    xorriso -abort_on FAILURE -osirrox on -indev "$ISO" \
        -extract /images/pxeboot/vmlinuz "$AUTO_INSTALL_KERNEL" \
        -extract /images/pxeboot/initrd.img "$AUTO_INSTALL_INITRD" \
        -extract /.treeinfo "$stage/dvd-treeinfo" \
        -extract /BaseOS/repodata/repomd.xml "$stage/baseos-repomd.xml" \
        -extract /AppStream/repodata/repomd.xml "$stage/appstream-repomd.xml" ||
        die 'Cannot read the Oracle Linux full DVD inputs. Supply the verified x86_64 full DVD.'
    for file in "$AUTO_INSTALL_KERNEL" "$AUTO_INSTALL_INITRD" "$stage/dvd-treeinfo" \
            "$stage/baseos-repomd.xml" "$stage/appstream-repomd.xml"; do
        [[ -f $file && -s $file && ! -L $file ]] ||
            die 'The Oracle Linux DVD has an invalid boot file or offline repository index.'
    done

    install -m 0644 -- "$KICKSTART_FILE" "$seed/ks.cfg" ||
        die 'Cannot stage the Oracle Linux Kickstart.'
    install -m 0644 -- "$PROFILE_DIR/install-stage.sh" "$PROFILE_DIR/install-uek.sh" \
        "$PROFILE_DIR/oracle-linux-10.repo" "$PROFILE_DIR/auto-prepare.sh" \
        "$PROFILE_DIR/auto-prepare.service" "$seed/" ||
        die 'Cannot stage the Oracle Linux Kickstart assets.'
    install -m 0644 -- "$PROFILE_DIR/oci-rpm-policy.json" "$PROFILE_DIR/oci-rpms.tsv" \
        "$TOOL_ROOT/guest/oci-rpm-policy.sh" "$TOOL_ROOT/guest/oci-rpm-install.sh" "$seed/" ||
        die 'Cannot stage the official OCI RPM inputs.'
    printf '%s\n' "$nonce" > "$seed/INSTALL_NONCE" || die 'Cannot write the installation nonce.'
    printf '%s\n' "$volume" > "$seed/INSTALL_LABEL" || die 'Cannot record the DVD volume label.'
    (cd -- "$seed" && sha256sum -- ks.cfg install-stage.sh install-uek.sh oracle-linux-10.repo \
        auto-prepare.sh auto-prepare.service oci-rpm-policy.json oci-rpms.tsv \
        oci-rpm-policy.sh oci-rpm-install.sh INSTALL_NONCE INSTALL_LABEL > SHA256SUMS) ||
        die 'Cannot seal the Oracle Linux seed contents.'
    xorriso -as mkisofs -quiet -R -V ISOAMI_KS -o "$AUTO_INSTALL_SEED" "$seed" ||
        die 'Cannot build the Oracle Linux seed ISO.'
    # shellcheck disable=SC2034
    AUTO_INSTALL_SEED_SHA=$(sha256_file "$AUTO_INSTALL_SEED") || die 'Cannot seal the Oracle Linux seed ISO.'
    # The DVD alone contains a valid installation tree. The seed contains only Kickstart assets.
    # shellcheck disable=SC2034
    AUTO_INSTALL_APPEND="inst.stage2=hd:LABEL=$boot_label inst.repo=cdrom inst.ks=hd:LABEL=ISOAMI_KS:/ks.cfg inst.cmdline inst.nosave=all_ks rd.neednet=1 ip=dhcp console=tty0 console=ttyS0,115200n8"
}
