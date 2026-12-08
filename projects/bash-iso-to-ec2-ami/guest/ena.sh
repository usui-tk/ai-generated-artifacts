#!/usr/bin/env bash

# Purpose: Build and verify a pinned ENA module for a specific kernel.
# Prerequisites: Bash, kmod, exact kernel build files, and a C build toolchain.
# Usage examples: bash ena.sh --verify-bundle DIRECTORY
# Known limitations: Verification inspects files and kernel metadata. Validate the active driver at boot.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C

usage() {
    cat <<'EOF'
Usage: ena.sh --install --kernel-release RELEASE --version VERSION --sha256 DIGEST
              --source FILE [--build-method dkms|kbuild] [--label-mode guest] [--evidence JSON]
       ena.sh --verify --kernel-release RELEASE --version VERSION --sha256 DIGEST
              [--build-method dkms|kbuild] [--check-initramfs] [--root DIR]
              [--evidence JSON] [--bundle NEW_DIRECTORY]
       ena.sh --verify-bundle DIRECTORY
Install defaults to DKMS. Kbuild uses the same pinned source and kernel ABI checks.
A guest install targets its running kernel. A container builds for a different kernel.
Verify checks files in the target root and does not load a kernel module.
The optional audit bundle includes the effective module, reference module, Module.symvers,
verification JSON, and the target initramfs listing when lsinitrd can inspect it.
EOF
}

fail() {
    printf 'ena: %s\n' "$*" >&2
    exit 1
}

need() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null || fail "required command missing: $tool"
    done
}

unpack_source() {
    local checksum
    # Use the same copy for hash verification and extraction.
    cp -- "$archive" "$staging/ena.tar.gz"
    checksum=$(sha256sum < "$staging/ena.tar.gz")
    [[ ${checksum%% *} == "$source_sha256" ]] || fail 'ENA source SHA-256 mismatch'
    mkdir -- "$staging/source"
    tar --extract --gzip --file="$staging/ena.tar.gz" --directory="$staging/source" --strip-components=1 \
        --no-same-owner --no-same-permissions --wildcards -- \
        '*/kernel/linux/ena/*' '*/kernel/linux/common/ena_com/*'
    [[ -f $staging/source/kernel/linux/ena/Makefile &&
        -f $staging/source/kernel/linux/common/ena_com/ena_com.c ]] || fail 'ENA source layout is incomplete'
}

stage_dkms_source() {
    local source_target=$1
    cat > "$staging/source/dkms.conf" <<DKMS_CONFIG
PACKAGE_NAME="ena"
PACKAGE_VERSION="$version"
BUILT_MODULE_NAME[0]="ena"
BUILT_MODULE_LOCATION[0]="kernel/linux/ena"
DEST_MODULE_LOCATION[0]="/updates/dkms"
MAKE[0]="make -C kernel/linux/ena KERNEL_BUILD_DIR=\${kernel_source_dir} BUILD_KERNEL=\${kernelver}"
AUTOINSTALL="yes"
DKMS_CONFIG
    printf '%s\n' "$source_sha256" > "$staging/source/.iso-ami-source-sha256"
    if [[ -e $source_target || -L $source_target ]]; then
        [[ -d $source_target && ! -L $source_target ]] || fail "unexpected existing source path: $source_target"
        diff -qr --no-dereference -- "$staging/source" "$source_target" >/dev/null ||
            fail 'existing ENA source differs from the pinned archive or DKMS definition'
    else
        mv -T -- "$staging/source" "$source_target"
    fi
}

run_unlocked() (
    # A child tool must not pass the install lock to background diagnostics.
    exec {module_lock}>&-
    command "$@"
)

install_kbuild() {
    local target="$module_root/updates/iso-ami" candidate="$staging/source/kernel/linux/ena/ena.ko"
    local record_parent="${native_record%/*}" resolver
    local -a make_args=(SHELL=/bin/bash "KERNEL_BUILD_DIR=$build_dir" "BUILD_KERNEL=$release")

    # The upstream Makefile detects UEK from uname. An OCI build uses the
    # host kernel, so pass the exact target's vendor subversion explicitly.
    if [[ $release == *.el10uek.x86_64 ]]; then
        local index version_parts=''
        local -a versions
        IFS=.- read -ra versions <<< "${release%.el10uek.x86_64}"
        for index in 0 1 2 3 4 5; do
            [[ ${versions[index]:-0} =~ ^[0-9]+$ ]] || fail 'invalid UEK subversion'
            version_parts+=" ENA_KERNEL_SUBVERSION_$((index + 1))=${versions[index]:-0}"
        done
        make_args+=(IS_UEK=1 "ENA_KERNEL_SUBVERSIONS=${version_parts# }")
    fi

    if [[ -e $native_record || -L $native_record ]]; then
        [[ -d $native_record && ! -L $native_record && -f $native_record/ena.ko &&
            ! -L $native_record/ena.ko && -f $native_record/source.sha256 &&
            ! -L $native_record/source.sha256 && $(< "$native_record/source.sha256") == "$source_sha256" ]] ||
            fail 'existing Kbuild record differs from the pinned source'
        inspect_module "$native_record/ena.ko"
    else
        if ! run_unlocked make -C "${candidate%/*}" "${make_args[@]}" > "$staging/kbuild.log" 2>&1; then
            tail -n 60 -- "$staging/kbuild.log" >&2
            fail "Kbuild could not compile ENA for $release"
        fi
        [[ -f $candidate && ! -L $candidate && -s $candidate ]] || fail 'Kbuild did not produce ena.ko'
        inspect_module "$candidate"
        mkdir -p -- "$record_parent"
        native_temp=$(mktemp -d -- "$record_parent/.ena.XXXXXXXX")
        install -m 0644 -- "$candidate" "$native_temp/ena.ko"
        printf '%s\n' "$source_sha256" > "$native_temp/source.sha256"
        mv -T --no-clobber -- "$native_temp" "$native_record" || fail 'cannot publish the Kbuild artifact'
        [[ ! -d $native_temp ]] || fail 'the Kbuild record appeared during installation'
        native_temp=''
    fi
    mkdir -p -- "$target"
    resolver=$(realpath -e -- "$target") || fail 'cannot resolve the Kbuild install directory'
    [[ $resolver == "$target" ]] || fail 'Kbuild install directory escaped the kernel updates directory'
    if [[ -e $target/ena.ko || -L $target/ena.ko ]]; then
        [[ -f $target/ena.ko && ! -L $target/ena.ko ]] || fail 'unsafe Kbuild module destination'
    fi
    module_temp=$(mktemp -- "$target/.ena.XXXXXXXX")
    install -m 0644 -- "$native_record/ena.ko" "$module_temp"
    mv -Tf -- "$module_temp" "$target/ena.ko"
    module_temp=''
    if [[ $guest_selinux == Enforcing || $guest_selinux == Permissive ]]; then
        restorecon -RFx -- "$native_record" || fail 'cannot restore Kbuild record labels'
        find "$native_record" -xdev -exec matchpathcon -V -- {} + >/dev/null ||
            fail 'Kbuild record labels do not match policy'
    fi
}

install_dkms() {
    local source_target="/usr/src/ena-$version" existing status
    stage_dkms_source "$source_target"
    if [[ $guest_selinux == Enforcing || $guest_selinux == Permissive ]]; then
        restorecon -RFx -- "$source_target" || fail 'cannot restore guest ENA source labels'
        find "$source_target" -xdev -exec matchpathcon -V -- {} + >/dev/null ||
            fail 'guest ENA source labels do not match policy'
    fi

    existing=$(run_unlocked dkms status -m ena -v "$version") || fail 'cannot query DKMS state'
    [[ $existing != *broken* ]] || fail 'repair the existing DKMS registration before retrying'
    if [[ -z $existing ]]; then
        run_unlocked dkms add -m ena -v "$version" || fail 'cannot register the pinned ENA source'
    fi
    status=$(run_unlocked dkms status -m ena -v "$version" -k "$release") || fail 'cannot query target DKMS state'
    if ! grep -Fqx -- "ena/$version, $release, x86_64: installed" <<< "$status"; then
        if ! run_unlocked dkms install -m ena -v "$version" -k "$release"; then
            local log="/var/lib/dkms/ena/$version/$release/x86_64/log/make.log"
            if [[ -r $log ]]; then tail -n 40 -- "$log" >&2; fi
            fail "DKMS could not build and install ENA for $release"
        fi
        status=$(run_unlocked dkms status -m ena -v "$version" -k "$release") || fail 'cannot read back target DKMS state'
    fi
    grep -Fqx -- "ena/$version, $release, x86_64: installed" <<< "$status" || fail 'DKMS target state is not installed'
}

install_ena() {
    local module_lock
    need depmod flock tar make gcc uname install
    if [[ $build_method == dkms ]]; then need dkms diff; fi
    (( EUID == 0 )) || fail '--install requires root in the target guest or disposable container'
    [[ $(uname -m) == x86_64 ]] || fail 'this ENA install path requires x86_64'
    [[ -f $archive && -r $archive ]] || fail 'pinned ENA source archive is missing'
    if [[ $label_mode == guest ]]; then
        [[ $release == "$(uname -r)" ]] || fail 'the guest install must target its running kernel'
        [[ ! -e /.autorelabel ]] || fail 'complete the guest SELinux autorelabel before installing ENA'
        need getenforce
        guest_selinux=$(getenforce) || fail 'cannot read the guest SELinux mode'
        case "$guest_selinux" in
            Enforcing|Permissive) need restorecon matchpathcon ;;
            Disabled) ;;
            *) fail "unrecognized guest SELinux mode: $guest_selinux" ;;
        esac
    else
        [[ $release != "$(uname -r)" ]] || fail 'a container install must target a kernel other than the running host kernel'
    fi

    mkdir -p -- /run/lock /usr/src
    exec {module_lock}>/run/lock/iso-ami-ena.lock
    flock -n "$module_lock" || fail 'another ENA installation is running'
    umask 022
    staging=$(mktemp -d /usr/src/.iso-ami-ena.XXXXXXXX)
    unpack_source
    case "$build_method" in
        dkms) install_dkms ;;
        kbuild) install_kbuild ;;
    esac
    depmod -a "$release" || fail "cannot regenerate the module dependency index for $release"
}

compare_symbol_crcs() {
    local reference=$1
    awk '
        function valid_crc(value) {
            return length(value) == 10 && tolower(value) ~ /^0x[[:xdigit:]]+$/
        }
        FILENAME != "-" && NF {
            if (NF < 4 || !valid_crc($1) || ($2 in kernel && kernel[$2] != tolower($1))) {
                print "ena: invalid Module.symvers entry for " $2 > "/dev/stderr"
                invalid = 1
                exit 1
            }
            kernel[$2] = tolower($1)
            next
        }
        FILENAME == "-" && NF {
            if (NF != 2 || !valid_crc($1) || $2 in seen) {
                print "ena: invalid required module CRC entry for " $2 > "/dev/stderr"
                invalid = 1
                exit 1
            }
            seen[$2] = 1
            if (!($2 in kernel) || kernel[$2] != tolower($1)) {
                print "ena: missing or different kernel CRC for " $2 > "/dev/stderr"
                invalid = 1
                exit 1
            }
            matched++
        }
        END {
            if (invalid) exit 1
            if (!matched) {
                print "ena: no required module CRC entries" > "/dev/stderr"
                exit 1
            }
            print matched
        }
    ' "$reference" -
}

write_bundle() {
    local report=$1 parent initramfs resolved_initramfs listing copied_digest
    parent=$(realpath -e -- "$(dirname -- "$bundle")") || fail 'invalid ENA bundle parent'
    [[ -d $parent && ! -e $bundle && ! -L $bundle ]] || fail 'ENA bundle destination must not exist'
    bundle_temp=$(mktemp -d -- "$parent/.ena-bundle.XXXXXXXX")
    mkdir -- "$bundle_temp/effective" "$bundle_temp/reference"
    cp -- "$module" "$bundle_temp/effective/"
    cp -- "$stock_module" "$bundle_temp/reference/"
    cp -- "$build_dir/Module.symvers" "$bundle_temp/Module.symvers"
    copied_digest=$(sha256sum < "$bundle_temp/effective/${module##*/}")
    [[ ${copied_digest%% *} == "$artifact_sha256" ]] || fail 'effective module changed during ENA bundle creation'
    printf '%s\n' "$report" > "$bundle_temp/ena.json"
    initramfs="$root/boot/initramfs-$release.img"
    if [[ -f $initramfs ]] && command -v lsinitrd >/dev/null; then
        resolved_initramfs=$(realpath -e -- "$initramfs") || fail 'cannot resolve target initramfs'
        [[ $resolved_initramfs == "$root/"* ]] || fail 'target initramfs escaped the verification root'
        if listing=$(lsinitrd "$resolved_initramfs" 2>/dev/null) && [[ -n $listing ]]; then
            printf '%s\n' "$listing" > "$bundle_temp/initramfs.list"
        fi
    fi
    if [[ ! -f $bundle_temp/initramfs.list ]]; then
        printf '%s\n' 'Target initramfs listing unavailable.' > "$bundle_temp/initramfs.status"
    fi
    (
        cd -- "$bundle_temp"
        sha256sum -- ena.json effective/* reference/* Module.symvers initramfs.* > MANIFEST.sha256
        sha256sum -c --strict --quiet MANIFEST.sha256
    )
    mv -T --no-clobber -- "$bundle_temp" "$bundle" || fail 'cannot publish the ENA verification bundle'
    [[ ! -d $bundle_temp ]] || fail 'the ENA bundle destination appeared during verification'
    bundle_temp=''
}

verify_bundle() (
    local bundle_path=$1 file bundle_release bundle_version reported_hash archive_hash magic refmagic counts
    local -a effective reference initramfs
    need cmp sha256sum jq modinfo modprobe awk grep
    [[ -d $bundle_path && ! -L $bundle_path ]] || fail 'ENA bundle directory is missing or a symlink'
    cd -- "$bundle_path"
    shopt -s nullglob
    effective=(effective/*) reference=(reference/*) initramfs=(initramfs.*)
    [[ ! -L effective && ! -L reference && ${#effective[@]} == 1 && ${#reference[@]} == 1 && ${#initramfs[@]} == 1 ]] ||
        fail 'unexpected ENA bundle layout'
    [[ ${effective[0]} =~ ^effective/ena\.ko(\.(gz|xz|zst))?$ &&
        ${reference[0]} =~ ^reference/[A-Za-z0-9_+-]+\.ko(\.(gz|xz|zst))?$ &&
        ( ${initramfs[0]} == initramfs.list || ${initramfs[0]} == initramfs.status ) ]] ||
        fail 'unexpected ENA bundle filenames'
    for file in MANIFEST.sha256 ena.json Module.symvers "${effective[0]}" "${reference[0]}" "${initramfs[0]}"; do
        [[ -f $file && ! -L $file && -s $file ]] || fail "unexpected or empty bundle file: $file"
    done
    sha256sum -- ena.json "${effective[0]}" "${reference[0]}" Module.symvers "${initramfs[0]}" |
        cmp -s -- MANIFEST.sha256 - || fail 'ENA bundle manifest mismatch'
    bundle_release=$(jq -er '.kernel_release | strings | select(test("^[0-9][A-Za-z0-9._+-]*\\.x86_64$"))' ena.json) || fail 'invalid kernel release in bundle'
    bundle_version=$(jq -er '.ena_version | strings | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' ena.json) || fail 'invalid ENA version in bundle'
    archive_hash=$(sha256sum < "${effective[0]}")
    reported_hash=$(jq -er '.module_sha256' ena.json) || fail 'module digest missing from bundle'
    [[ ${archive_hash%% *} == "$reported_hash" ]] || fail 'bundled module differs from the reported effective module'
    magic=$(modinfo -F vermagic -- "${effective[0]}") || fail 'cannot read bundled module vermagic'
    refmagic=$(modinfo -F vermagic -- "${reference[0]}") || fail 'cannot read bundled reference vermagic'
    [[ ${magic%% *} == "$bundle_release" && $magic == "$refmagic" ]] || fail 'bundled ENA vermagic differs from the reference'
    local required_crcs actual_version
    required_crcs=$(modprobe --show-modversions "${effective[0]}") || fail 'cannot read bundled ELF CRCs'
    counts=$(compare_symbol_crcs Module.symvers <<< "$required_crcs") || fail 'bundled ENA kernel symbol ABI check failed'
    actual_version=$(modinfo -F version -- "${effective[0]}") || fail 'cannot read bundled ENA version'
    [[ $actual_version == "$bundle_version" || $actual_version == "${bundle_version}g" ]] || fail 'bundled ENA version differs from the pin'
    jq -e --arg version "$actual_version" --arg magic "$magic" --argjson counts "$counts" \
        '.schema == 1 and .module_version == $version and .vermagic == $magic and .matched_symbol_crcs == $counts' ena.json >/dev/null ||
        fail 'bundled ENA verification record differs from reinspection'
    printf 'ENA bundle independently verified for %s (%s kernel symbol CRCs).\n' "$bundle_release" "$counts"
)

inspect_module() {
    local candidate=$1 aliases expected_vermagic required_crc
    module_version=$(modinfo -F version -- "$candidate") || fail 'cannot read the ENA version'
    [[ $module_version == "$version" || $module_version == "${version}g" ]] || fail "wrong effective ENA version: $module_version"
    vermagic=$(modinfo -F vermagic -- "$candidate") || fail 'cannot read ENA vermagic'
    expected_vermagic=$(modinfo -F vermagic -- "$stock_module") || fail 'cannot read the target stock module vermagic'
    [[ ${expected_vermagic%% *} == "$release" && $vermagic == "$expected_vermagic" ]] ||
        fail "ENA vermagic differs from the target stock module: $vermagic != $expected_vermagic"
    aliases=$(modinfo -F alias -- "$candidate") || fail 'cannot read ENA PCI aliases'
    grep -Eiq '^pci:v00001d0fd(00000051|00000ec2|00001ec2|0000ec20|0000ec21)' <<< "$aliases" ||
        fail 'the effective ENA module has no recognized AWS PCI alias'
    required_crc=$(modprobe --show-modversions "$candidate") || fail 'cannot read ENA ELF symbol versions'
    matched=$(compare_symbol_crcs "$build_dir/Module.symvers" <<< "$required_crc") ||
        fail 'ENA kernel symbol ABI verification failed'
    signer=$(modinfo -F signer -- "$candidate") || fail 'cannot read ENA signer metadata'
}

verify_initramfs() {
    local image listing entry digest image_digest_after
    image=$(realpath -e -- "$root/boot/initramfs-$release.img") || fail 'target initramfs is missing'
    [[ $image == "$root/boot/"* && -s $image && -f $image ]] || fail 'invalid target initramfs path'
    initramfs_digest=$(sha256sum < "$image")
    initramfs_digest=${initramfs_digest%% *}
    listing=$(lsinitrd "$image") || fail 'cannot list the target initramfs'
    entry=$(awk -v release="$release" '
        {
            entry=$NF
            sub(/^\.\//, "", entry)
            sub(/^\//, "", entry)
            path=entry
            sub(/^usr\//, "", path)
            if (index(path, "lib/modules/" release "/") == 1 &&
                path ~ /\/ena\.ko(\.(gz|xz|zst))?$/) seen[entry]=1
        }
        END {
            for (entry in seen) { count++; candidate=entry }
            if (count != 1) exit 1
            print candidate
        }
    ' <<< "$listing") || fail 'target initramfs must contain exactly one ENA module for the release'
    digest=$(lsinitrd -f "$entry" "$image" | sha256sum) ||
        fail 'cannot extract the target ENA module from the initramfs'
    initramfs_module_digest=${digest%% *}
    [[ $initramfs_module_digest == "$artifact_sha256" ]] ||
        fail 'target initramfs ENA bytes differ from the effective module'
    image_digest_after=$(sha256sum < "$image")
    [[ ${image_digest_after%% *} == "$initramfs_digest" ]] || fail 'target initramfs changed during verification'
}

verify_ena() {
    local output src_marker artifact artifact_digest artifact_sha256 report
    local signer initramfs_digest='' initramfs_module_digest=''
    output=$(modinfo -b "${root:-/}" -k "$release" -F filename -- ena) || fail 'cannot resolve the effective ENA module'
    [[ $output == /* && $output != *$'\n'* ]] || fail 'modinfo did not return one absolute ENA module path'
    module=$(realpath -e -- "$output") || fail 'cannot resolve the effective ENA path'
    [[ -f $module && ( $module == "$module_root/updates/"* || $module == "$module_root/extra/"* ) &&
        ${module##*/} =~ ^ena\.ko(\.(gz|xz|zst))?$ ]] || fail "unexpected effective ENA module path: $module"

    case "$build_method" in
        dkms)
            src_marker="$root/usr/src/ena-$version/.iso-ami-source-sha256"
            artifact="$root/var/lib/dkms/ena/$version/$release/x86_64/module/${module##*/}"
            [[ -f $src_marker && $(< "$src_marker") == "$source_sha256" ]] || fail 'missing or different DKMS source digest' ;;
        kbuild)
            [[ $module == "$module_root/updates/iso-ami/ena.ko" ]] || fail 'effective ENA module is outside the Kbuild directory'
            src_marker="$native_record/source.sha256"
            artifact="$native_record/ena.ko"
            [[ ! -L $native_record && -f $src_marker && ! -L $src_marker &&
                $(< "$src_marker") == "$source_sha256" ]] || fail 'missing or different Kbuild source digest' ;;
    esac
    if [[ ! -f $artifact || -L $artifact ]] || ! cmp -s -- "$module" "$artifact"; then
        fail "effective ENA module does not match the ${build_method^^} artifact"
    fi
    inspect_module "$module"

    if [[ $guest_selinux == Enforcing || $guest_selinux == Permissive ]]; then
        restorecon -F -- "$module" || fail 'cannot restore the guest ENA module label'
        matchpathcon -V -- "$module" >/dev/null || fail 'guest ENA module label does not match policy'
    fi

    if [[ -n $evidence || -n $bundle || $check_initramfs == true ]]; then
        artifact_digest=$(sha256sum < "$module")
        artifact_sha256=${artifact_digest%% *}
        if [[ $check_initramfs == true ]]; then verify_initramfs; fi
    fi
    if [[ -n $evidence || -n $bundle ]]; then
        report=$(jq -n --arg release "$release" --arg version "$version" --arg module_version "$module_version" \
            --arg module "$module" --arg module_sha256 "$artifact_sha256" --arg source_sha256 "$source_sha256" \
            --arg vermagic "$vermagic" --arg stock "$stock_module" --argjson matched "$matched" --arg signer "$signer" \
            --arg build_method "$build_method" --arg initramfs_digest "$initramfs_digest" \
            --arg initramfs_module_digest "$initramfs_module_digest" \
            '{schema:1, kernel_release:$release, ena_version:$version, module_version:$module_version,
              module_path:$module, module_sha256:$module_sha256, source_sha256:$source_sha256,
              build_method:$build_method, vermagic:$vermagic, reference_module:$stock, matched_symbol_crcs:$matched,
              initramfs_sha256:(if $initramfs_digest == "" then null else $initramfs_digest end),
              initramfs_module_sha256:(if $initramfs_module_digest == "" then null else $initramfs_module_digest end),
              signer:(if $signer == "" then null else $signer end)}')
    fi
    if [[ -n $evidence ]]; then
        evidence_dir=$(dirname -- "$evidence")
        [[ -d $evidence_dir && ! -d $evidence ]] || fail 'evidence path must be a file in an existing directory'
        evidence_temp=$(mktemp -- "$evidence_dir/.ena.XXXXXXXX")
        printf '%s\n' "$report" > "$evidence_temp"
        mv -Tf -- "$evidence_temp" "$evidence"
        evidence_temp=''
    fi
    if [[ -n $bundle ]]; then write_bundle "$report"; fi
    printf 'ENA %s verified for %s (%s kernel symbol CRCs).\n' "$module_version" "$release" "$matched"
}

main() {
    mode='' release='' version='' source_sha256='' archive='' label_mode=oci evidence='' root='' bundle=''
    build_method=dkms check_initramfs=false
    local value build_path link_target
    if [[ ${1:-} == --verify-bundle ]]; then
        [[ $# == 2 && -n $2 ]] || fail '--verify-bundle requires one directory'
        verify_bundle "$2"
        return
    fi
    while (( $# )); do
        case "$1" in
            --install|--verify)
                [[ -z $mode ]] || fail 'choose one install or verify mode'
                mode=${1#--}
                shift
                ;;
            --check-initramfs) check_initramfs=true; shift ;;
            --kernel-release|--version|--sha256|--source|--build-method|--label-mode|--evidence|--root|--bundle)
                if (( $# < 2 )) || [[ -z $2 || $2 == --* ]]; then fail "$1 requires a value"; fi
                value=$2
                case "$1" in
                    --kernel-release) release=$value ;;
                    --version) version=$value ;;
                    --sha256) source_sha256=$value ;;
                    --source) archive=$value ;;
                    --build-method) build_method=$value ;;
                    --label-mode) label_mode=$value ;;
                    --evidence) evidence=$value ;;
                    --root) root=$value ;;
                    --bundle) bundle=$value ;;
                esac
                shift 2
                ;;
            --help|-h) usage; exit 0 ;;
            *) fail "unknown option: $1" ;;
        esac
    done
    [[ -n $mode ]] || fail 'choose --install or --verify'
    [[ $release =~ ^[0-9][A-Za-z0-9._+-]*\.x86_64$ ||
       $release =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+([.][0-9]+)*\.ph5$ ]] || fail 'provide an exact x86_64 kernel release'
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'provide an exact numeric ENA release'
    [[ $source_sha256 =~ ^[0-9a-f]{64}$ ]] || fail 'provide the pinned source SHA-256'
    [[ $label_mode == oci || $label_mode == guest ]] || fail 'unknown label mode'
    [[ $build_method == dkms || $build_method == kbuild ]] || fail 'unknown ENA build method'
    if [[ $mode == install ]]; then
        [[ -n $archive && -z $root && -z $bundle && $check_initramfs == false ]] ||
            fail 'install requires --source, uses the live root and does not take --bundle or --check-initramfs'
    else
        [[ -z $archive && $label_mode == oci ]] || fail 'verify does not take --source or guest labeling options'
    fi

    need realpath readlink modinfo modprobe cmp awk grep find
    if [[ -n $evidence || -n $bundle ]]; then need sha256sum jq mktemp mv; fi
    if [[ -n $bundle ]]; then need cp; fi
    if [[ $mode == install ]]; then need sha256sum mktemp cp mv; fi
    if [[ $check_initramfs == true ]]; then need sha256sum lsinitrd; fi
    if [[ -n $root ]]; then
        root=$(realpath -e -- "$root") || fail 'cannot resolve the verification root'
        [[ -d $root ]] || fail 'verification root is not a directory'
        root=${root%/}
    fi
    native_record="$root/var/lib/iso-ami/ena-build/$release/$version"
    module_root=$(realpath -e -- "$root/lib/modules/$release") || fail "target module directory is absent for $release"
    [[ $module_root == "$root/"* && ${module_root##*/} == "$release" ]] || fail 'target module directory escaped the root'
    build_path="$module_root/build"
    if [[ -n $root && -L $build_path ]]; then
        # The Azure Linux RPM uses an absolute link interpreted inside the image root.
        link_target=$(readlink -- "$build_path") || fail 'cannot read the kernel development link'
        if [[ $link_target == /* ]]; then build_path="$root$link_target"; fi
    fi
    build_dir=$(realpath -e -- "$build_path") || fail 'matching development tree is absent'
    [[ $build_dir == "$root/"* && -r $build_dir/include/config/kernel.release && -s $build_dir/Module.symvers &&
        -f $build_dir/Module.symvers && ! -L $build_dir/Module.symvers ]] ||
        fail 'matching development tree is incomplete or escaped the root'
    [[ $(< "$build_dir/include/config/kernel.release") == "$release" ]] || fail 'kernel development tree release mismatch'
    stock_module=$(find "$module_root/kernel" -type f \( -name '*.ko' -o -name '*.ko.gz' -o -name '*.ko.xz' -o -name '*.ko.zst' \) -print -quit) ||
        fail 'cannot find the target stock modules'
    [[ -n $stock_module ]] || fail 'target stock module needed for full vermagic is absent'

    guest_selinux=Disabled staging='' evidence_temp='' bundle_temp='' native_temp='' module_temp=''
    trap 'if [[ -n $staging ]]; then rm -rf -- "$staging"; fi
          if [[ -n $evidence_temp ]]; then rm -f -- "$evidence_temp"; fi
          if [[ -n $bundle_temp ]]; then rm -rf -- "$bundle_temp"; fi
          if [[ -n $native_temp ]]; then rm -rf -- "$native_temp"; fi
          if [[ -n $module_temp ]]; then rm -f -- "$module_temp"; fi' EXIT
    if [[ $mode == install ]]; then install_ena; fi
    verify_ena
}

main "$@"
