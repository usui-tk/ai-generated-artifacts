#!/usr/bin/env bash

# Purpose: Stage the pinned Photon 5.0 GA ISO and its unattended Kickstart seed.
# Prerequisites: Verified Photon 5.0 GA x86_64 optical media, Bash, and xorriso.
# Usage examples: Select profile photon-os/5.0 for the build action.
# Known limitations: Uses the Photon 5.0 GA installer optical medium layout.
# AI generation info: OpenAI Codex, 2026-12-08.

# shellcheck shell=bash

profile_auto_preflight() {
    local asset
    need xorriso
    [[ -f $KICKSTART_FILE && -r $KICKSTART_FILE && -s $KICKSTART_FILE && ! -L $KICKSTART_FILE ]] ||
        die 'Photon needs its packaged Kickstart configuration.'
    for asset in install-pre.sh install-post.sh auto-prepare.sh auto-prepare.service; do
        [[ -f $PROFILE_DIR/$asset && -r $PROFILE_DIR/$asset && -s $PROFILE_DIR/$asset && ! -L $PROFILE_DIR/$asset ]] ||
            die "Missing Photon automation asset: $asset"
    done
}

profile_auto_media() {
    local stage=$1 nonce=$2 seed="$1/seed" pvd volume input
    local label_pattern='^PHOTON_[0-9]{8}$'
    [[ -d $stage && ! -L $stage && $nonce =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] ||
        die 'Invalid Photon installation stage or challenge.'
    profile_auto_preflight
    mkdir -- "$seed" || die 'Cannot create Photon Kickstart seed directory.'

    pvd=$(LC_ALL=C xorriso -abort_on FAILURE -indev "$ISO" -pvd_info 2>&1) ||
        die 'Cannot inspect the verified Photon ISO.'
    volume=$(sed -n 's/^Volume Id[[:space:]]*:[[:space:]]*//p' <<< "$pvd")
    [[ $volume =~ $label_pattern ]] || die 'Invalid Photon ISO volume label.'

    # These outputs are consumed by the shared QEMU installer.
    # shellcheck disable=SC2034
    AUTO_INSTALL_MEDIA=$ISO
    AUTO_INSTALL_KERNEL="$stage/install-vmlinuz"
    AUTO_INSTALL_INITRD="$stage/install-initrd"
    AUTO_INSTALL_SEED="$stage/install-seed.iso"
    xorriso -abort_on FAILURE -osirrox on -indev "$ISO" \
        -extract /isolinux/vmlinuz "$AUTO_INSTALL_KERNEL" \
        -extract /isolinux/initrd.img "$AUTO_INSTALL_INITRD" \
        -extract /RPMS/repodata/repomd.xml "$stage/repository.xml" ||
        die 'Cannot extract the Photon ISO boot files and repository metadata.'
    for input in "$AUTO_INSTALL_KERNEL" "$AUTO_INSTALL_INITRD" "$stage/repository.xml"; do
        [[ -f $input && -s $input && ! -L $input ]] || die 'Incomplete Photon ISO boot or repository assets.'
    done

    install -m 0644 -- "$KICKSTART_FILE" "$seed/ks.cfg" ||
        die 'Cannot stage the Photon Kickstart configuration.'
    install -m 0755 -- "$PROFILE_DIR/install-pre.sh" "$PROFILE_DIR/install-post.sh" "$seed/" ||
        die 'Cannot stage Photon Kickstart hooks.'
    install -m 0644 -- "$PROFILE_DIR/auto-prepare.sh" "$PROFILE_DIR/auto-prepare.service" "$seed/" ||
        die 'Cannot stage Photon first-boot preparation.'
    printf '%s\n' "$nonce" > "$seed/INSTALL_NONCE" || die 'Cannot write the Photon install challenge.'
    printf '%s\n' "$volume" > "$seed/INSTALL_LABEL" || die 'Cannot record the Photon ISO volume label.'
    (cd -- "$seed" && sha256sum -- ks.cfg install-pre.sh install-post.sh auto-prepare.sh \
        auto-prepare.service INSTALL_NONCE INSTALL_LABEL > SHA256SUMS) || die 'Cannot seal the Photon Kickstart seed.'
    xorriso -as mkisofs -quiet -R -V ISOAMI_KS -o "$AUTO_INSTALL_SEED" "$seed" ||
        die 'Cannot create the Photon Kickstart seed image.'
    # shellcheck disable=SC2034
    AUTO_INSTALL_SEED_SHA=$(sha256_file "$AUTO_INSTALL_SEED") || die 'Cannot seal the Photon Kickstart seed image.'

    # The installer launches on the active console and expects exactly one.
    # shellcheck disable=SC2034
    AUTO_INSTALL_APPEND='root=/dev/ram0 loglevel=3 photon.media=/dev/sr0 ks=/dev/sr1:/ks.cfg console=ttyS0,115200n8'
}
