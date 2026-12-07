#!/usr/bin/env bash
#
# install-ena-driver.sh
#
# Build and install a pinned Amazon ENA Linux kernel driver, so an OL image/
# instance is AWS-optimized (Nitro v4+ / ENAv3 capable). It is SELF-CONTAINED:
# it sets up the repos (EPEL) and installs every build dependency itself (gcc,
# make, dkms, and the matching kernel-uek-devel headers), so it can be run two
# ways:
#   1. Standalone, directly on a stock OL6/OL7 EC2 instance, to iterate on and
#      validate the driver build before any end-to-end image build.
#   2. From oracle-linux-image-tools provisioning, via a hook the wrapper
#      (build-ol-aws-ami.sh, Phase 3) appends to cloud/aws/provision.sh. It runs
#      by default; the wrapper's --skip-ena-driver switch removes the hook to
#      produce a pure (unmodified) OL AMI.
#
# Why a pinned version (not "latest"):
#   The ENA driver is a kernel module; newer releases progressively assume newer
#   kernels/toolchains. We pin the newest release that BUILDS on each target OS:
#     - OL6 -> ena_linux_2.9.1  (newest that builds on OL6/UEK4; >= 2.2.9 so
#              ENAv3 capable. The buildable window on the updated UEK4 kernel
#              4.1.12-124.48.6.el6uek is roughly [2.8.6, 2.9.1], validated on a
#              real Nitro instance: below ~2.8.6 the driver's kcompat redefines
#              page_ref_count (Oracle backported it into UEK4 >= 124.43.1; the
#              driver's guard is conditional on UEK detection -- see "Target
#              kernel"); at
#              2.10.0 the driver gained the ECC build-time API autodetect, which
#              false-positives on this old kernel + EL6 gcc 4.4.7 and pulls in
#              newer-kernel symbols absent here (pci_dev_id, irq_update_affinity_
#              hint, ethtool_puts, netif_napi_add_config), so 2.10.0+ fail to
#              compile. 2.9.1 is the last pre-ECC release -> the ceiling.)
#     - OL7 -> ena_linux_2.17.2 (newest release supporting RHEL7; confirmed
#              building on UEK6 5.4.17-2136.338.4.2.el7uek in the 2026-07-11
#              container-matrix run; RHEL7 remains in the driver's
#              supported-distros list)
#     - OL8 -> amzn-drivers LATEST resolved at runtime. Target kernel is
#              UEKR7 (5.15) -- what real OL8.10 AMIs from this pipeline run --
#              which requires BOTH the gcc-toolset-11 PATH block and the UEK
#              detection retarget below (2.17.2 confirmed building in a
#              container FT, 2026-07-12). OL8/UEKR6 (5.4) needs neither.
#              PRODUCTION: build-ol-aws-ami.sh injects the self-build hook on
#              OL6-OL10 by default (ENA Express generation). Real AMI boot on
#              OL8 self-build is not yet E2E-verified (container compile +
#              DKMS-install proof only; the SSM-integration precedent).
#     - OL9  -> amzn-drivers LATEST resolved at runtime. Confirmed building
#                against UEKR8 (6.12) in the container matrix (2026-07-03),
#                incl. the gcc-toolset-14 PATH requirement. OL9's in-distro
#                ENA already ships LLQ, but has no exposed driver version
#                string (in-tree, not amzn-drivers-tagged). PRODUCTION, same
#                real-AMI-boot caveat as OL8.
#     - OL10 -> amzn-drivers LATEST resolved at runtime. Confirmed building
#                against UEKR8 in the container matrix (2026-07-03; OL10's
#                in-distro ena.ko moved to kernel-uek-modules-core as of
#                UEKR8, confirmed via kernel-uek.spec %changelog). PRODUCTION,
#                same real-AMI-boot caveat as OL8.
#   Override per run with ENA_DRIVER_VERSION (single pin) for evaluation -- this
#   is how tests/ena/run-ena-buildtest-matrix.sh drives ENA_BUILDTEST=1 across
#   the release list without editing this file per version.
#
# Target kernel:
#   Standalone on a running instance -> the LIVE kernel (its /lib/modules dir
#   exists). Under a libguestfs appliance (provisioning) `uname -r` is the
#   APPLIANCE kernel with no modules dir in the guest, so we fall back to the
#   highest UEK under /lib/modules. The build always targets a specific kernel
#   via `dkms ... -k <kver>`. If the stock kernel's kernel-uek-devel has been
#   pruned from the repos, we install the latest kernel-uek + matching headers
#   and retarget to it (a guaranteed buildable pair).
#   The amzn-drivers Makefile ALSO derives IS_UEK / ENA_KERNEL_SUBVERSION_* from
#   `uname -r`; under the appliance that is the non-UEK appliance kernel, which
#   mis-fires the kcompat.h page_ref_count guard against a backported UEK4 kernel
#   (>= 124.43.1). For OL6 we patch that detection to read BUILD_KERNEL (the
#   DKMS target) -- see patch_ena_uek_detection() below.
#
# DKMS:
#   The driver is installed via DKMS (REMAKE_INITRD/AUTOINSTALL) so it is rebuilt
#   automatically across kernel upgrades. DKMS comes from EPEL:
#     - OL7 -> Oracle-provided EPEL (ol7_developer_EPEL)
#     - OL6 -> Fedora EPEL 6 archive (Oracle does not provide EPEL 6)
#   If DKMS is unavailable, fall back to a plain `make` build + depmod.
#
# Source: amzn/amzn-drivers (kernel/linux/ena). Apache-2.0 build instructions
# adapted; this script is original.
#
set -euo pipefail

# ---- pinned versions (overridable) -----------------------------------------
# OL5 (legacy PoC target; UEK R2 2.6.39-400/el5uek only): pinned to 2.12.3 --
# the highest buildable release measured by the FULL 71-version sweep
# (2026-07-18, kernel-uek-devel 2.6.39-400.297.3.el5uek, gcc 4.1.2; ledger
# `tests/ena/buildtest-ledger.json`, report `tests/ena/RESULTS-ol5.md`):
# 56/71 ok, and every 2.13.0+ release fails (the build produces no ena.ko),
# so the buildable boundary lands exactly at 2.12.3 / 2.13.0. Every ok build
# requires the el5uek shim set below (apply_el5uek_shims); vanilla source
# built 0/20 in the initial investigation. OL5 support is build-test / PoC
# scoped: DKMS is not used, the toolchain + kernel headers + driver source
# must be pre-provisioned from the host (EL5's openssl 0.9.8e tops out at
# TLS 1.0 and cannot reach the TLS-1.2-only yum.oracle.com / github.com
# in-OS), and a compile success does NOT prove Nitro load/traffic.
ENA_VERSION_OL5="${ENA_VERSION_OL5:-2.12.3}"
ENA_VERSION_OL6="${ENA_VERSION_OL6:-2.9.1}"
ENA_VERSION_OL7="${ENA_VERSION_OL7:-2.17.2}"
# OL8/OL9/OL10 resolve to the amzn-drivers LATEST tag at runtime (see
# _ena_resolve_latest below) unless explicitly pinned here or via
# ENA_DRIVER_VERSION. Left empty by default = "resolve latest"; set a concrete
# x.y.z to pin (e.g. if tests/ena/run-ena-buildtest-matrix.sh identifies a
# buildable ceiling for one of these OSes, mirroring how OL6's [2.8.6, 2.9.1]
# window was established). In the AMI pipeline, build-ol-aws-ami.sh resolves
# latest HOST-SIDE ([OLAWS-ENA02]) and passes the concrete version in via
# ENA_DRIVER_VERSION, so the AMI identity and the built module always agree;
# the runtime resolution below is the standalone / container-test path.
ENA_VERSION_OL8="${ENA_VERSION_OL8:-}"
ENA_VERSION_OL9="${ENA_VERSION_OL9:-}"
ENA_VERSION_OL10="${ENA_VERSION_OL10:-}"
# Last-known-good fallback pin if _ena_resolve_latest cannot reach GitHub (no
# network / rate-limited) -- keeps OL8/9/10 buildable rather than hard-failing.
ENA_LATEST_FALLBACK_PIN="${ENA_LATEST_FALLBACK_PIN:-2.17.2}"
EPEL6_ARCHIVE_BASEURL="${EPEL6_ARCHIVE_BASEURL:-https://archives.fedoraproject.org/pub/archive/epel/6/x86_64/}"

# ---- execution-environment switch (default = production) -------------------
# ENA_BUILDTEST=1 selects the container compile-test environment (kernel-less;
# dkms build only -- no install/boot). Default 0 = the production path (VM-build
# provisioning, or a standalone live OL instance), unchanged. The test-mode
# branches are added incrementally; see SPEC A.7 / handoff B.1.9 Part 3.
ENA_BUILDTEST="${ENA_BUILDTEST:-0}"
# el5uek shim record: the exact-string transforms apply_el5uek_shims applied
# (OL5 only; empty on every other OS). Carried in the buildtest result JSON.
EL5UEK_SHIMS=""
# INSECURE_TLS=1 drops TLS peer verification for the test-mode network commands
# only (MITM dev proxy / EL6 NSS trust gaps). Default 0 = verification on.
# Production never reads this beyond the default; it is consulted only inside the
# ENA_BUILDTEST branches.
INSECURE_TLS="${INSECURE_TLS:-0}"
# ENA_BOOT_DEFAULT_RECORD: optional file that the boot-default guard (below)
# also writes its lines to. The AMI pipeline (OL8-OL10) points it into
# upstream's /.build-info, which build-image.sh copies out to the host VM
# directory after provisioning and then deletes from the image. A SUCCESSFUL
# build shows no guest output on the host console (virt-customize sends it to
# the guest's /tmp/builder.log, which upstream copies to the VM directory as
# builder.log -- SPEC D.35), so the wrapper's Phase-5 build evidence report
# prints this record ([OLAWS-ENA03]; D.36).
# Empty (default; standalone use) = log lines only, nothing written.
ENA_BOOT_DEFAULT_RECORD="${ENA_BOOT_DEFAULT_RECORD:-}"
# /etc/sysconfig/kernel, overridable for the t026 fixtures only (DEFAULTKERNEL
# is read for the diagnostic lines; the guard never writes it).
BOOT_DEFAULT_SYSCONFIG="${BOOT_DEFAULT_SYSCONFIG:-/etc/sysconfig/kernel}"
# Read-only context sources of the guard's "context:" lines (SPEC D.36),
# overridable for the t026 fixtures only: the kickstart %post log (upstream's
# common::ks_log replays and deletes it AFTER this hook, which runs when
# cloud/aws/provision.sh is sourced) and anaconda's logs in the installed system.
BOOT_DEFAULT_KSPOST="${BOOT_DEFAULT_KSPOST:-/root/ks-post.log}"
BOOT_DEFAULT_ANACONDA_DIR="${BOOT_DEFAULT_ANACONDA_DIR:-/var/log/anaconda}"
BOOT_DEFAULT_BEFORE=""
BOOT_DEFAULT_KVER0=""

# Execution-environment segment, computed once from the switch and injected by
# every [ena-driver] emitter below, so output is tagged by environment WITHOUT
# changing call sites. Production (ENA_BUILDTEST=0) -> empty -> the historical
# tags are emitted unchanged; the container compile-test (=1) inserts a
# [buildtest] segment after the script tag. The environment segment is
# orthogonal to the message-kind segment ([stage]/[ERROR]).
_env_tag() { if [[ "${ENA_BUILDTEST}" == "1" ]]; then printf '[buildtest]'; fi; }
log() { echo "[ena-driver]$(_env_tag) $*"; }
# Greppable build-stage breadcrumb. Distinct from log() so the host wrapper (and
# a human reading a failed build) can pick out the phase boundaries. NOTE: on a
# SUCCESSFUL build the guest provisioning output never reaches the host console
# (see dump_build_diag); it lands in the guest's /tmp/builder.log, which
# upstream copies to the VM directory as builder.log (SPEC D.35). So these
# breadcrumbs surface on the failure path (where they pin which sub-step broke)
# and in that builder.log afterwards, not as a live host signal. Live host-side
# progress comes from the wrapper heartbeat.
stage() { echo "[ena-driver]$(_env_tag)[stage] $*"; }
die() {
  echo "[ena-driver]$(_env_tag)[ERROR] $*" >&2
  if [[ "${ENA_BUILDTEST}" == "1" ]]; then
    # structured fail result for the test harness (reason JSON-escaped). The exit
    # code (non-zero, below) agrees with status=fail. Test mode only.
    printf '[ena-driver][buildtest][result] {"status":"fail","osmajor":"%s","ena_version":"%s","kver":"%s","ena_express":"%s","shims":"%s","reason":"%s"}\n' \
      "${osmajor:-}" "${ena_version:-}" "${kver:-}" \
      "$(ena_express_verdict "${ena_version:-}" 2>/dev/null || printf 'unknown')" \
      "${EL5UEK_SHIMS:-}" \
      "$(printf '%s' "$*" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  fi
  exit 1
}

# Resolve the amzn-drivers "latest" ENA tag via `git ls-remote --tags` -- the
# same ground-truth method tests/ena/list-ena-releases.sh uses (git protocol,
# not the GitHub REST API, which is unauthenticated-rate-limited on shared-IP
# CI runners / sandboxes -- see that script's header for the full rationale).
# Ensures `git` is present (installs it if missing; every target OS ships it in
# its base/AppStream repos, so this never needs EPEL). Verifies the resolved
# tag's source tarball is actually fetchable (a HEAD) before returning it, so a
# tag that exists but has no published archive yet is never selected. Echoes
# the concrete version (e.g. 2.17.0), or "" on any failure -- the caller then
# falls back to ENA_LATEST_FALLBACK_PIN rather than hard-failing the build.
_ena_resolve_latest() {
  local repo="https://github.com/amzn/amzn-drivers.git"
  if ! command -v git >/dev/null 2>&1; then
    (command -v dnf >/dev/null 2>&1 && dnf -y install git >/dev/null 2>&1) \
      || (command -v yum >/dev/null 2>&1 && yum -y install git >/dev/null 2>&1) \
      || true
  fi
  command -v git >/dev/null 2>&1 || return 0
  local ver
  ver="$(git ls-remote --tags "${repo}" 'ena_linux_*' 2>/dev/null \
           | sed -E 's#.*refs/tags/ena_linux_##; s/\^\{\}$//' \
           | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+$' \
           | sort -t. -k1,1n -k2,2n -k3,3n -u | tail -1)"
  [[ -n "${ver}" ]] || return 0
  if command -v curl >/dev/null 2>&1 && curl -fsIL --max-time 15 \
       "https://github.com/amzn/amzn-drivers/archive/refs/tags/ena_linux_${ver}.tar.gz" \
       >/dev/null 2>&1; then
    printf '%s' "${ver}"
  fi
}

# _ena_ver_ge <a> <b> : dotted version compare (a >= b). Support helper for
# ena_express_verdict below; the matrix/lister carry their own copies
# (reuse-by-copy, ADR 0003) -- tests/t021_enaexpress.sh guards against drift.
_ena_ver_ge() {
  # Pure-bash dotted-numeric compare: EL5's coreutils 5.97 has no `sort -V`
  # (silently mis-ordered every verdict on the OL5 guest -- caught by the
  # first OL5 container FT), and every caller passes plain x.y.z versions,
  # for which a per-field numeric compare is exact. Behaviour-identical to
  # the old sort -V form for all such inputs (t021 boundary set).
  local a b i x y
  IFS=. read -r -a a <<< "$1"
  IFS=. read -r -a b <<< "$2"
  for i in 0 1 2 3; do
    x="${a[i]:-0}"; y="${b[i]:-0}"
    [[ "${x}" =~ ^[0-9]+$ ]] || x=0
    [[ "${y}" =~ ^[0-9]+$ ]] || y=0
    if (( x > y )); then return 0; fi
    if (( x < y )); then return 1; fi
  done
  return 0
}

# ena_express_verdict <version> : AWS ENA Express driver-version floor
# classification (ena-express.html: >= 2.2.9 full bandwidth, >= 2.8.0 ena_srd_*
# metrics). This is the project's SOURCE OF TRUTH copy; the lister and the
# matrix report duplicate it (reuse-by-copy) and tests/t021_enaexpress.sh keeps
# the copies identical. Pure function of the version only -- NOT an eligibility
# check: ENA Express itself is enabled via the AWS API EnaSrdEnabled
# ENI-attachment attribute and gated by instance type; meeting the floor is
# necessary, not sufficient (a build "ok" already carries the same caveat).
ena_express_verdict() {
  local v="${1:-}"
  [ -n "${v}" ] || { printf 'unknown'; return 0; }
  if _ena_ver_ge "${v}" "2.8.0"; then printf 'express-ready'; return 0; fi
  if _ena_ver_ge "${v}" "2.2.9"; then printf 'bandwidth-only'; return 0; fi
  printf 'not-ready'
}

# compiler error is captured in the parent build log. This matters because
# oracle-linux-image-tools (libguestfs virt-customize) only echoes a guest
# provisioning script's output to the host when the script FAILS; on success it
# is silent. Without this, a DKMS module-build failure leaves only the opaque
# "Bad return status for module build" line and an in-guest make.log path that
# the operator (or a downstream user filing a report) never gets to see. Emits
# `dkms status` and every make.log found under the module's DKMS tree, each line
# prefixed so it stays greppable. Best-effort: never the cause of a new failure.
dump_build_diag() {
  local ml pfx; pfx="[ena-driver]$(_env_tag)[ERROR]"
  echo "${pfx} ---- build diagnostics (ENA ${ena_version:-?}, kernel ${kver:-?}) ----" >&2
  if command -v dkms >/dev/null 2>&1; then
    echo "${pfx} dkms status:" >&2
    dkms status 2>&1 | sed "s/^/${pfx}   /" >&2 || true
  fi
  while IFS= read -r ml; do
    [[ -n "${ml}" ]] || continue
    echo "${pfx} ---- ${ml} ----" >&2
    sed "s/^/${pfx}   /" "${ml}" >&2 || true
  done < <(find "/var/lib/dkms/amzn-drivers/${ena_version:-}" -name 'make.log' 2>/dev/null || true)
  echo "${pfx} ---- end build diagnostics ----" >&2
}

# Verdict for the self-build verify: decide whether the requested ENA version was
# ACTUALLY built, from the versions of every ena.ko found under the module tree.
# This is the guard against a silent false success: `dkms build`/`dkms install`
# on the EL6 dkms (2.4.0) return exit 0 even when the in-guest compile FAILS, so
# `set -e` does not catch it; the kernel-uek package also ships a stock in-tree
# ena.ko (e.g. 1.1.2), so a naive "is any ena.ko present?" check passes on the
# stock module and reports success for a build that never produced the pinned
# version. The robust signal is therefore the installed MODULE VERSION, not the
# command exit code or mere file presence: the build succeeded iff some installed
# ena.ko reports the requested version (the pinned version is known-good in
# production and installs as e.g. `2.9.1g`, so a prefix match on the request is
# the success shape). Pure (args only) so it is unit-testable in isolation.
#   ena_buildtest_verdict <requested_version> [found_version ...]
# On success: prints the matching version and returns 0.
# On failure: prints a human/LLM-readable reason and returns 1.
ena_buildtest_verdict() {
  local want="$1"; shift
  local found="$*" v
  if [[ -z "${found// /}" ]]; then
    printf 'no ena.ko found under the module tree after install -- the dkms build produced no module'
    return 1
  fi
  for v in ${found}; do
    if [[ "${v}" == "${want}"* ]]; then printf '%s' "${v}"; return 0; fi
  done
  printf 'no installed ena.ko matches the requested ENA version %s (found only: %s) -- the dkms build did not produce a module matching the request (the installed module version, not the build exit status, is authoritative) and only the stock in-tree module remains' \
    "${want}" "${found}"
  return 1
}

# _ena_first_make_error : the FIRST compiler error line from the DKMS make.log
# (e.g. "implicit declaration of function 'from_timer'"), truncated to 200
# chars, or "" when no make.log / no error line exists. Ported from the RHEL
# sibling (r61): embedding the specific kernel-API error in the failure reason
# lets the matrix report's fail-pattern analysis group failures by ROOT CAUSE
# instead of a generic "build failed" message. Best-effort, read-only.
_ena_first_make_error() {
  local ml
  ml="$(find "/var/lib/dkms/amzn-drivers/${ena_version:-}" -name 'make.log' 2>/dev/null | head -1 || true)"
  [[ -n "${ml}" && -f "${ml}" ]] || return 0
  grep -m1 ' error:' "${ml}" 2>/dev/null | sed 's/^.*error: //' | head -c 200 || true
}

# On a SUCCESSFUL build, name where the DKMS make.log -- the record of what the
# compile actually did -- can be read post-hoc on a launched instance. dkms
# itself keeps it in the module's tree (dkms 3.x: /var/lib/dkms/amzn-drivers/
# <ver>/<kver>/<arch>/log/make.log), and that tree ships in the AMI: none of
# virt-sysprep's default operations touches /var/lib/dkms. No copy is made: an
# earlier copy into /var/log never shipped, because virt-sysprep's default
# "logfiles" operation deletes /var/log/*.log* (SPEC D.35). Log only; never the
# cause of a new failure. (On a FAILED build, dump_build_diag already surfaces
# the same make.log to the host log.)
record_make_log() {
  local ml
  ml="$(find "/var/lib/dkms/amzn-drivers/${ena_version:-}" -name 'make.log' 2>/dev/null | head -1 || true)"
  if [[ -n "${ml}" && -f "${ml}" ]]; then
    stage "DKMS make.log kept at ${ml} (ships in the AMI for post-hoc inspection)"
  else
    log "[make.log] no DKMS make.log under /var/lib/dkms/amzn-drivers/${ena_version:-}"
  fi
}

# Highest /lib/modules entry matching a shell glob (by version sort), or "".
highest_modules_dir() {
  local pattern="$1" best="" d bn
  for d in ${pattern}; do
    [[ -d "${d}" ]] || continue
    bn="$(basename "${d}")"
    if [[ -z "${best}" || "$(printf '%s\n%s\n' "${best}" "${bn}" | sort -V | tail -n1)" == "${bn}" ]]; then
      best="${bn}"
    fi
  done
  printf '%s' "${best}"
}

# ---- boot-default guard (OL8-OL10; SPEC D.34) --------------------------------
# The package transactions below can install a KERNEL: on OL8+ the EPEL dkms
# carries "Requires: (kernel-devel-matched if kernel-core)", so on a guest that
# still holds the ISO's RHCK it drags in the repos' latest RHCK kernel-core
# whenever that is newer than the ISO's -- the normal state some time after an
# ISO release. That kernel's posttrans `kernel-install add` makes it the BLS
# default when /etc/sysconfig/kernel says DEFAULTKERNEL=kernel-core (grub2's
# 20-grub.install + 95-set-boot-entry.install; reproduced with Oracle's real
# packages). Upstream's distr::kernel_config takes its target kernel from
# `grubby --default-kernel` (it asserts the default IS the kickstart-selected
# kernel), so a moved default made it keep the RHCK and remove every UEK -- the
# 2026-12-06 OL9.9 failure "Package kernel-uek-core is not installed".
# The installer therefore leaves the boot default where it found it: captured
# right after target-kernel detection, re-asserted after the last package
# transaction, and FAIL-CLOSED when it cannot be restored (stopping here beats
# upstream deleting the selected kernel). If the installer itself retargets to
# a newer UEK (ensure_kernel_devel's pruned-headers path) and the captured
# default was the original target, the expected default follows the retarget.
# OL8-OL10 only (dnf + BLS + grubby; upstream's kernel_config is grubby-based
# there); inactive in the container compile-test and when grubby or a default
# entry is missing. Each line also goes to ENA_BOOT_DEFAULT_RECORD when set.
_bd_emit() {
  log "[boot-default] $*"
  if [[ -n "${ENA_BOOT_DEFAULT_RECORD}" ]]; then
    { mkdir -p "$(dirname "${ENA_BOOT_DEFAULT_RECORD}")" \
        && printf '%s\n' "$*" >> "${ENA_BOOT_DEFAULT_RECORD}"; } 2>/dev/null || true
  fi
}

# Current BLS default kernel path (/boot/vmlinuz-<kver>), "" when undeterminable.
boot_default_kernel() {
  command -v grubby >/dev/null 2>&1 || return 0
  grubby --default-kernel 2>/dev/null | head -1 || true
}

# DEFAULTKERNEL from /etc/sysconfig/kernel (diagnostic only), "" when absent.
boot_default_type() {
  sed -n 's/^DEFAULTKERNEL=//p' "${BOOT_DEFAULT_SYSCONFIG}" 2>/dev/null | head -1 || true
}

boot_default_capture() {
  BOOT_DEFAULT_BEFORE=""
  BOOT_DEFAULT_KVER0="${kver}"
  case "${osmajor}" in 8|9|10) ;; *) return 0 ;; esac
  [[ "${ENA_BUILDTEST}" == "1" ]] && return 0
  if [[ -n "${ENA_BOOT_DEFAULT_RECORD}" ]]; then
    { mkdir -p "$(dirname "${ENA_BOOT_DEFAULT_RECORD}")" \
        && : > "${ENA_BOOT_DEFAULT_RECORD}"; } 2>/dev/null || true
  fi
  BOOT_DEFAULT_BEFORE="$(boot_default_kernel)"
  if [[ -z "${BOOT_DEFAULT_BEFORE}" ]]; then
    _bd_emit "inactive: no grubby or no default boot entry (ENA target ${kver}; DEFAULTKERNEL=$(boot_default_type))"
  else
    _bd_emit "before: ${BOOT_DEFAULT_BEFORE} (ENA target ${kver}; DEFAULTKERNEL=$(boot_default_type))"
  fi
  boot_default_context
}

# _bd_mtime <file>: "YYYY-MM-DD HH:MM:SS" of the file, or "absent".
_bd_mtime() {
  if [[ -e "$1" ]]; then
    date -r "$1" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "unknown"
  else
    echo "absent"
  fi
}

# Read-only "context:" lines for the record (SPEC D.36), so the next build
# shows WHO set DEFAULTKERNEL (D.34's open question): /etc/sysconfig/kernel
# with its mtime against the kickstart %post log's, the installed core kernels
# newest-first with their install times, grub2's saved_entry, and anaconda's
# log lines that mention the file or the key. Bounded; never fails.
boot_default_context() {
  local cfg line n=0
  if [[ -r "${BOOT_DEFAULT_SYSCONFIG}" ]]; then
    cfg="$(grep -v -E '^[[:space:]]*(#|$)' "${BOOT_DEFAULT_SYSCONFIG}" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//' || true)"
    _bd_emit "context: ${BOOT_DEFAULT_SYSCONFIG}: ${cfg:-(no settings)} (modified $(_bd_mtime "${BOOT_DEFAULT_SYSCONFIG}"))"
  else
    _bd_emit "context: ${BOOT_DEFAULT_SYSCONFIG}: absent"
  fi
  _bd_emit "context: kickstart %post log ${BOOT_DEFAULT_KSPOST}: modified $(_bd_mtime "${BOOT_DEFAULT_KSPOST}")"
  if command -v rpm >/dev/null 2>&1; then
    while IFS= read -r line; do
      [[ -n "${line}" ]] || continue
      _bd_emit "context: installed ${line}"
    done < <(rpm -qa --last 2>/dev/null | grep -E '^kernel(-uek)?-core-[0-9]' | head -n 8 | tr -s ' ' || true)
  fi
  if command -v grub2-editenv >/dev/null 2>&1; then
    line="$(grub2-editenv list 2>/dev/null | grep '^saved_entry=' | head -n 1 || true)"
    _bd_emit "context: grubenv ${line:-saved_entry unset}"
  fi
  if [[ -d "${BOOT_DEFAULT_ANACONDA_DIR}" ]]; then
    while IFS= read -r line; do
      [[ -n "${line}" ]] || continue
      _bd_emit "context: anaconda ${line:0:220}"
      n=$((n + 1))
    done < <(grep -H -n -i -E 'sysconfig/kernel|DEFAULTKERNEL' "${BOOT_DEFAULT_ANACONDA_DIR}"/*.log 2>/dev/null | head -n 8 || true)
    [[ "${n}" -gt 0 ]] || _bd_emit "context: anaconda logs in ${BOOT_DEFAULT_ANACONDA_DIR} mention neither sysconfig/kernel nor DEFAULTKERNEL"
  else
    _bd_emit "context: anaconda logs: ${BOOT_DEFAULT_ANACONDA_DIR} absent"
  fi
}

boot_default_restore() {
  [[ -n "${BOOT_DEFAULT_BEFORE}" ]] || return 0
  local want="${BOOT_DEFAULT_BEFORE}" now
  if [[ "${kver}" != "${BOOT_DEFAULT_KVER0}" \
        && "${BOOT_DEFAULT_BEFORE}" == "/boot/vmlinuz-${BOOT_DEFAULT_KVER0}" ]]; then
    want="/boot/vmlinuz-${kver}"
  fi
  now="$(boot_default_kernel)"
  if [[ "${now}" == "${want}" ]]; then
    _bd_emit "after: ${now} -- as expected (DEFAULTKERNEL=$(boot_default_type))"
    return 0
  fi
  _bd_emit "after: the package transactions moved the default to ${now:-<none>} (DEFAULTKERNEL=$(boot_default_type)); restoring ${want}"
  grubby --set-default="${want}" >/dev/null 2>&1 || true
  now="$(boot_default_kernel)"
  if [[ "${now}" != "${want}" ]]; then
    _bd_emit "FAILED: the default is ${now:-<none>}, expected ${want}"
    die "boot default kernel could not be restored to ${want} (now ${now:-<none>}): upstream's kernel_config takes its target kernel from the boot default and would remove the selected kernel (SPEC D.34)"
  fi
  _bd_emit "restored: ${now}"
}

# ---- detect Oracle Linux major version -------------------------------------
osmajor=""
if [[ -r /etc/oracle-release ]]; then
  osmajor="$(grep -oE 'release [0-9]+' /etc/oracle-release 2>/dev/null | grep -oE '[0-9]+' | head -1 || true)"
fi
if [[ -z "${osmajor}" && -r /etc/os-release ]]; then
  # /etc/os-release exists only at runtime on the target host; treat as empty
  # for the static lint (deterministic regardless of the lint host).
  # shellcheck source=/dev/null
  osmajor="$(. /etc/os-release 2>/dev/null; echo "${VERSION_ID%%.*}")"
fi
[[ -n "${osmajor}" ]] || die "cannot determine Oracle Linux major version"
log "Oracle Linux major version: ${osmajor}"

# ---- detect Oracle Linux minor (update) version -----------------------------
# Consumed only by the OL10 developer-EPEL discovery below (the self-minor
# candidate). Best-effort: empty when undeterminable, in which case only the
# shipped-repo-file candidates are considered.
osminor=""
if [[ -r /etc/oracle-release ]]; then
  osminor="$(grep -oE 'release [0-9]+\.[0-9]+' /etc/oracle-release 2>/dev/null | grep -oE '[0-9]+$' | head -1 || true)"
fi
if [[ -z "${osminor}" && -r /etc/os-release ]]; then
  # shellcheck source=/dev/null
  osminor="$(. /etc/os-release 2>/dev/null; v="${VERSION_ID#*.}"; if [[ "${v}" != "${VERSION_ID}" ]]; then echo "${v%%.*}"; fi)"
fi
[[ -n "${osminor}" ]] && log "Oracle Linux minor (update) version: ${osminor}"

case "${osmajor}" in
  5)  ena_version="${ENA_DRIVER_VERSION:-${ENA_VERSION_OL5}}" ;;
  6)  ena_version="${ENA_DRIVER_VERSION:-${ENA_VERSION_OL6}}" ;;
  7)  ena_version="${ENA_DRIVER_VERSION:-${ENA_VERSION_OL7}}" ;;
  8|9|10)
    if [[ -n "${ENA_DRIVER_VERSION:-}" ]]; then
      ena_version="${ENA_DRIVER_VERSION}"
    else
      case "${osmajor}" in
        8)  ena_version="${ENA_VERSION_OL8}" ;;
        9)  ena_version="${ENA_VERSION_OL9}" ;;
        10) ena_version="${ENA_VERSION_OL10}" ;;
      esac
      if [[ -z "${ena_version}" ]]; then
        stage "resolving amzn-drivers latest ENA tag for OL${osmajor}"
        ena_version="$(_ena_resolve_latest)"
        if [[ -z "${ena_version}" ]]; then
          log "could not resolve amzn-drivers latest tag (no network / rate-limited); falling back to ${ENA_LATEST_FALLBACK_PIN}"
          ena_version="${ENA_LATEST_FALLBACK_PIN}"
        else
          log "resolved amzn-drivers latest ENA tag: ${ena_version}"
        fi
      fi
    fi
    ;;
  *) log "OL${osmajor} ships a current in-distro ENA driver; no rebuild needed. Skipping."; exit 0 ;;
esac
log "Target ENA driver version: ${ena_version}"

# ---- OL10 developer-EPEL: discover -> verify (live repo + dkms) -> finalize -
# OL10's developer/EPEL repo is versioned per update release (baseurl
# .../OL10/<N>/developer/EPEL/..., section [ol10_u<N>_developer_EPEL]) and the
# shipped oracle-epel-ol10.repo can LAG the running minor -- measured
# 2026-07-16: oracle-epel-release-el10 1.0-2 shipped [ol10_u0_...] -> /OL10/0/,
# 1.0-5..1.0-6 (latest) ship [ol10_u1_...] -> /OL10/1/, and a 10.2 system still
# carries the u1 section because /OL10/2/developer/EPEL/ was not yet published
# (HTTP 404) -- or LEAD it once Oracle publishes u2 and ships the rename.
# Re-measured 2026-12-06 (OL10.3 ISO current): /OL10/2/ and /OL10/3/
# developer/EPEL are both live and both offer dkms (u3: dkms-3.4.4-1.el10_3),
# so a 10.3 guest resolves its own self-minor u3; the 10.2 lag above is kept
# as the dated record of the publication window that can open again at any
# update release (which is exactly what this mechanism makes harmless). A
# hard-coded section name therefore breaks SILENTLY on every OL10 update (the
# exact failure mode that produced "No match for argument: dkms" at the
# u0 -> u1 rename). OL10 ONLY: OL6-9 keep their proven fixed-name paths
# (unversioned EPEL paths; no churn) per the OS-isolation principle.
#
# Mechanism (user adjudications D1/D2/D3, 2026-07-16):
#   1. Candidates from BOTH sources: every [ol10(_u<N>)?_developer_EPEL]
#      section of the shipped repo file (best-effort installing
#      oracle-epel-release-el10 first when the file is absent), PLUS a
#      CONSTRUCTED .../OL10/<osminor>/... URL for the running minor even when
#      no shipped section mentions it (follows a lagging repo file forward).
#   2. Verify each candidate against the LIVE yum server through the same dnf
#      stack the install itself uses (core-dnf --repofrompath; no plugins):
#      the repo must be reachable AND must actually offer the dkms package --
#      repomd reachability alone is not sufficient (D1).
#   3. Select: the self-minor candidate first, else the highest verified u<N>
#      (an unversioned section ranks lowest).
#   4. Finalize: a live shipped section is enabled in place, and DEAD shipped
#      developer-EPEL sections are explicitly disabled so later transactions
#      cannot trip on an unreachable repo (D2); a constructed-only winner is
#      materialized as a DISPOSABLE repo file (marker header; gpgcheck=1 with
#      the Oracle key) which is removed right after the dkms provisioning
#      step (D2).
# Every candidate and its verdict is logged -- no silent no-match failures.
#
# AWS-scope assumption (documented in SPEC): the Oracle repo-file variables
# expand as $ociregion="" / $ocidomain="oracle.com" (the public yum server);
# OCI-internal mirror regions are out of scope for this AWS AMI pipeline.

OL10_EPEL_REPO_FILE="${OL10_EPEL_REPO_FILE:-/etc/yum.repos.d/oracle-epel-ol10.repo}"
OL10_EPEL_DISPOSABLE=""   # set when a disposable repo file is materialized

_ol10_epel_expand_url() {
  # Expand the Oracle repo-file baseurl variables for live probing.
  local url="$1"
  url="${url//\$ociregion/}"
  url="${url//\$ocidomain/oracle.com}"
  url="${url//\$basearch/$(uname -m)}"
  printf '%s' "${url}"
}

_ol10_epel_file_candidates() {
  # Emit "section<TAB>expanded-baseurl" for every developer-EPEL section in
  # the shipped repo file; emits nothing when the file is absent/unreadable.
  # Pure bash line parsing (no pipefail-exposed pipes).
  [[ -r "${OL10_EPEL_REPO_FILE}" ]] || return 0
  local sec="" line
  while IFS= read -r line; do
    if [[ "${line}" =~ ^\[(ol10(_u[0-9]+)?_developer_EPEL)\]$ ]]; then
      sec="${BASH_REMATCH[1]}"
      continue
    fi
    [[ "${line}" =~ ^\[ ]] && sec=""
    if [[ -n "${sec}" && "${line}" =~ ^baseurl= ]]; then
      printf '%s\t%s\n' "${sec}" "$(_ol10_epel_expand_url "${line#baseurl=}")"
      sec=""
    fi
  done < "${OL10_EPEL_REPO_FILE}"
  return 0
}

_ol10_epel_probe() {
  # $1 = expanded baseurl. rc 0 iff the LIVE repo is reachable AND offers the
  # dkms package. Core-dnf only (`list`, --repofrompath -- no plugin commands)
  # so it rides the exact network stack (proxy/TLS) of the eventual install.
  # skip_if_unavailable=0 forces an error (not a silent skip) on a dead repo.
  local url="$1" out rc=0
  command -v dnf >/dev/null 2>&1 || return 1
  local -a df=(-q --disablerepo='*' "--repofrompath=olawsprobe,${url}"
               --enablerepo=olawsprobe --setopt=olawsprobe.gpgcheck=0
               --setopt=olawsprobe.skip_if_unavailable=0)
  if [[ "${ENA_BUILDTEST}" == "1" && "${INSECURE_TLS}" == "1" ]]; then
    df+=(--setopt=sslverify=false)
  fi
  out="$(dnf "${df[@]}" list available dkms 2>/dev/null)" || rc=1
  [[ ${rc} -eq 0 ]] || return 1
  grep -q '^dkms\.' <<<"${out}"
}

_ol10_epel_select() {
  # stdin:  "<section-name>\t<1|0>" per candidate (1 = verified live + dkms).
  # stdout: the selected section name. Selection order: the running minor's
  # own section first (D1), else the highest verified u<N> (an unversioned
  # ol10_developer_EPEL ranks below any versioned one). rc 1 when nothing
  # verified.
  # best_n starts at -2 so an unversioned section (rank -1) can still win as
  # the sole survivor (caught by the fixture FT, 2026-07-16).
  local name ok best="" best_n=-2 n
  while IFS=$'\t' read -r name ok; do
    [[ "${ok}" == "1" ]] || continue
    n=-1
    [[ "${name}" =~ ^ol10_u([0-9]+)_developer_EPEL$ ]] && n="${BASH_REMATCH[1]}"
    if [[ -n "${osminor:-}" && "${n}" == "${osminor}" ]]; then
      printf '%s' "${name}"
      return 0
    fi
    if (( n > best_n )); then best_n="${n}"; best="${name}"; fi
  done
  printf '%s' "${best}"
  [[ -n "${best}" ]]
}

_ol10_epel_set_enabled() {
  # $1 = section name, $2 = 0|1. Exact-span sed on the shipped repo file
  # (plugin-free; deterministic -- the section name came from this same file).
  local sec="$1" en="$2"
  [[ -w "${OL10_EPEL_REPO_FILE}" ]] || return 0
  if [[ "${en}" == "1" ]]; then
    sed -i "/^\[${sec}\]/,/^\[/ s/^enabled=0/enabled=1/" "${OL10_EPEL_REPO_FILE}"
  else
    sed -i "/^\[${sec}\]/,/^\[/ s/^enabled=1/enabled=0/" "${OL10_EPEL_REPO_FILE}"
  fi
}

setup_epel_ol10() {
  # Orchestrator: discover -> verify -> finalize. rc 0 leaves exactly one
  # verified, dkms-carrying developer-EPEL repo enabled (shipped section or
  # disposable file); rc 1 = no candidate verified (callers decide: production
  # degrades to the plain-make fallback, ENA_BUILDTEST dies).
  local pm="yum"
  command -v dnf >/dev/null 2>&1 && pm="dnf"
  if [[ ! -r "${OL10_EPEL_REPO_FILE}" ]]; then
    log "OL10 EPEL: ${OL10_EPEL_REPO_FILE} absent; best-effort installing oracle-epel-release-el10"
    "${pm}" install -y oracle-epel-release-el10 >/dev/null 2>&1 || true
  fi
  local -a cand_names=() cand_urls=() cand_origin=() cand_ok=()
  local sec url i
  while IFS=$'\t' read -r sec url; do
    [[ -n "${sec}" ]] || continue
    cand_names+=("${sec}"); cand_urls+=("${url}"); cand_origin+=("file")
  done < <(_ol10_epel_file_candidates)
  if [[ -n "${osminor:-}" ]]; then
    url="https://yum.oracle.com/repo/OracleLinux/OL10/${osminor}/developer/EPEL/$(uname -m)/"
    local have=0
    for i in "${!cand_urls[@]}"; do
      [[ "${cand_urls[$i]}" == "${url}" ]] && have=1
    done
    if [[ ${have} -eq 0 ]]; then
      cand_names+=("ol10_u${osminor}_developer_EPEL")
      cand_urls+=("${url}")
      cand_origin+=("constructed")
    fi
  fi
  if [[ ${#cand_names[@]} -eq 0 ]]; then
    log "OL10 EPEL: no candidates (repo file absent/empty AND minor undetectable) -- cannot locate a developer-EPEL repo"
    return 1
  fi
  local verdicts=""
  for i in "${!cand_names[@]}"; do
    if _ol10_epel_probe "${cand_urls[$i]}"; then
      cand_ok+=("1")
      log "OL10 EPEL: candidate ${cand_names[$i]} (${cand_origin[$i]}) ${cand_urls[$i]} -- LIVE, dkms available"
    else
      cand_ok+=("0")
      log "OL10 EPEL: candidate ${cand_names[$i]} (${cand_origin[$i]}) ${cand_urls[$i]} -- dead or no dkms"
    fi
    verdicts+="${cand_names[$i]}"$'\t'"${cand_ok[$i]}"$'\n'
  done
  local selected
  selected="$(_ol10_epel_select <<<"${verdicts}")" || {
    log "OL10 EPEL: NO candidate verified (all dead or missing dkms) -- diagnostics above"
    return 1
  }
  # D2: dead shipped sections are explicitly disabled either way.
  local sel_origin="" sel_url=""
  for i in "${!cand_names[@]}"; do
    if [[ "${cand_names[$i]}" == "${selected}" ]]; then
      sel_origin="${cand_origin[$i]}"; sel_url="${cand_urls[$i]}"
    fi
    if [[ "${cand_origin[$i]}" == "file" && "${cand_ok[$i]}" == "0" ]]; then
      _ol10_epel_set_enabled "${cand_names[$i]}" 0
      log "OL10 EPEL: disabled dead shipped section ${cand_names[$i]}"
    fi
  done
  if [[ "${sel_origin}" == "file" ]]; then
    _ol10_epel_set_enabled "${selected}" 1
    log "OL10 EPEL: selected shipped section ${selected} (enabled in ${OL10_EPEL_REPO_FILE})"
  else
    # Constructed-only winner: materialize a DISPOSABLE repo file (D2).
    # assert-all-then-write: the full content is composed before the single
    # write; the caller removes the file right after dkms provisioning.
    OL10_EPEL_DISPOSABLE="$(dirname "${OL10_EPEL_REPO_FILE}")/olaws-ol10-epel-disposable.repo"
    local content
    content="# DISPOSABLE -- generated by install-ena-driver.sh (OL10 developer-EPEL
# discovery: the shipped ${OL10_EPEL_REPO_FILE} carries no live developer-EPEL
# section for this system, so the verified self-minor repo is materialized
# here). Removed automatically right after the dkms provisioning step; safe
# to delete if ever found lingering.
[${selected}]
name=Oracle Linux 10 EPEL Packages for Development (olaws disposable)
baseurl=${sel_url}
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-oracle
gpgcheck=1
enabled=1
"
    printf '%s' "${content}" > "${OL10_EPEL_DISPOSABLE}" \
      || { log "OL10 EPEL: failed to write ${OL10_EPEL_DISPOSABLE}"; OL10_EPEL_DISPOSABLE=""; return 1; }
    log "OL10 EPEL: selected constructed ${selected} -- materialized disposable ${OL10_EPEL_DISPOSABLE}"
  fi
  return 0
}

cleanup_ol10_epel_disposable() {
  [[ -n "${OL10_EPEL_DISPOSABLE}" && -e "${OL10_EPEL_DISPOSABLE}" ]] || return 0
  rm -f "${OL10_EPEL_DISPOSABLE}"
  log "OL10 EPEL: removed disposable repo file ${OL10_EPEL_DISPOSABLE}"
  OL10_EPEL_DISPOSABLE=""
}

# ---- ENA_BUILDTEST: provision a kernel into the disposable container -------
# A container is kernel-less (no running kernel, no /lib/modules tree), so the
# production kernel detection below cannot work. The test container is throwaway,
# so install a full kernel-uek + its headers up front: that creates
# /lib/modules/<kver>/ (+ the build symlink), after which the production path
# (kver detection, header check, dkms build/install, verify) runs unchanged.
# Plain test commands; sslverify is dropped only at INSECURE_TLS=1 (e.g. a MITM
# dev proxy). Production never enters this block.
# OL5: no in-OS provisioning path EXISTS -- EL5's openssl 0.9.8e speaks TLS 1.0
# at most, and yum.oracle.com is TLS-1.2-only, so the handshake itself fails
# (sslverify=false cannot help: it is a protocol-level, not a certificate-level,
# incompatibility -- live-measured 2026-06/2026-07). The build toolchain
# (gcc/make/tar/findutils) and the el5uek kernel-uek-devel tree must therefore
# be pre-provisioned from the HOST (rpm -Uvh of host-fetched RPMs -- the matrix
# does this in its OL5 branch; a standalone operator must do the same). This
# helper only VERIFIES that contract and wires /lib/modules/<kver>/build (a
# devel-only provision has no kernel package to create the symlink).
ol5_verify_preprovisioned() {
  local t d kv
  for t in gcc make tar find depmod modinfo; do
    command -v "${t}" >/dev/null 2>&1 \
      || die "OL5: '${t}' not found -- the build toolchain must be pre-provisioned from the host (no in-OS TLS 1.2 path exists on EL5); see the matrix's OL5 host-side provisioning"
  done
  # EL5-safe: coreutils 5.97 has no `sort -V`. UEK R2 is the terminal el5uek
  # kernel line (frozen repos), so a single devel tree is the practical case
  # and a plain lexicographic pick is sufficient.
  d="$(find /usr/src/kernels -maxdepth 1 -mindepth 1 -type d -name '*el5uek*' 2>/dev/null | sort | tail -1 || true)"
  [[ -n "${d}" ]] \
    || die "OL5: no el5uek kernel-uek-devel tree under /usr/src/kernels -- pre-provision kernel-uek-devel (UEK R2) from the host"
  kv="$(basename "${d}")"
  mkdir -p "/lib/modules/${kv}"
  [[ -e "/lib/modules/${kv}/build" ]] || ln -sfn "${d}" "/lib/modules/${kv}/build"
  log "OL5: pre-provisioned toolchain verified (kernel-uek-devel ${kv})"
}

if [[ "${ENA_BUILDTEST}" == "1" ]]; then
  log "provisioning kernel-uek + build deps into the container (disposable)"
  # Per-OS: enable the shipped (disabled) EPEL persistently so the production
  # setup_epel below finds it already enabled and early-returns (no second repo),
  # and select the UEK repo for kernel-uek. Plain test commands.
  case "${osmajor}" in
    5)
      # OL5: verify-only (host pre-provisioned; see ol5_verify_preprovisioned).
      bt_uek_repo="" ;;
    6)
      sed -i '/^\[epel\]/,/^\[/ s/^enabled=0/enabled=1/' /etc/yum.repos.d/epel.repo
      bt_uek_repo="ol6_UEKR4" ;;
    7)
      sed -i '/^\[ol7_developer_EPEL\]/,/^\[/ s/^enabled=0/enabled=1/' /etc/yum.repos.d/oracle-epel-ol7.repo
      bt_uek_repo="ol7_UEKR6" ;;
    8)
      sed -i '/^\[ol8_developer_EPEL\]/,/^\[/ s/^enabled=0/enabled=1/' /etc/yum.repos.d/oracle-epel-ol8.repo
      # OL8 slim ships dnf only; bootstrap the yum compat so the production yum
      # calls (here and below) resolve. A real OL8 VM already has it.
      if [[ "${INSECURE_TLS}" == "1" ]]; then
        dnf -y --setopt=sslverify=false install yum >/dev/null || die "ENA_BUILDTEST: failed to bootstrap yum on OL8"
      else
        dnf -y install yum >/dev/null || die "ENA_BUILDTEST: failed to bootstrap yum on OL8"
      fi
      # OL8 ships two UEK tracks (verified against yum.oracle.com repomd.xml,
      # 2026-07-11): ol8_UEKR6 (5.4) and ol8_UEKR7 (5.15). UEKR7 is the target
      # here -- it is what real OL8.10 AMIs from this pipeline actually run
      # (boot-E2E evidence: 5.15.0-32x.el8uek on every booted/built guest),
      # so testing UEKR6 by default no longer informs the product. The old
      # hardcoded ol8_UEKR6 default meant the matrix validated a kernel the
      # AMIs do not ship (caught by the first real OL8 build vs matrix
      # divergence, 2026-07-11). Override with BT_UEK_REPO_OVERRIDE=ol8_UEKR6
      # only for a UEKR6-specific regression check.
      bt_uek_repo="${BT_UEK_REPO_OVERRIDE:-ol8_UEKR7}" ;;
    9)
      sed -i '/^\[ol9_developer_EPEL\]/,/^\[/ s/^enabled=0/enabled=1/' /etc/yum.repos.d/oracle-epel-ol9.repo
      # Same dnf-only bootstrap as OL8; a real OL9 VM already has yum.
      if [[ "${INSECURE_TLS}" == "1" ]]; then
        dnf -y --setopt=sslverify=false install yum >/dev/null || die "ENA_BUILDTEST: failed to bootstrap yum on OL9"
      else
        dnf -y install yum >/dev/null || die "ENA_BUILDTEST: failed to bootstrap yum on OL9"
      fi
      # OL9 ships two UEK tracks in its default repo config (verified from a real
      # clean-core image's uek-ol9.repo): ol9_UEKR7 (5.15, enabled=1 by default)
      # and ol9_UEKR8 (6.12, enabled=0 by default). UEKR8 is the target here --
      # UEKR7 is the older/legacy track and there is no reason to keep testing
      # against it now that UEKR8 is available. Override with
      # BT_UEK_REPO_OVERRIDE=ol9_UEKR7 only if a UEKR7-specific regression check
      # is ever needed.
      bt_uek_repo="${BT_UEK_REPO_OVERRIDE:-ol9_UEKR8}" ;;
    10)
      # OL10's developer-EPEL section name is update-versioned and churns on
      # every OL10 point release (u0 -> u1 measured; u2 next) -- see the
      # discover/verify/finalize block above. The old hard-coded
      # [ol10_u1_developer_EPEL] sed matched nothing after any rename
      # (the silent "No match for argument: dkms" failure mode), so the
      # container path now runs the same live-verified discovery as
      # production. yum is bootstrapped first (clean-core ships dnf only).
      if [[ "${INSECURE_TLS}" == "1" ]]; then
        dnf -y --setopt=sslverify=false install yum >/dev/null || die "ENA_BUILDTEST: failed to bootstrap yum on OL10"
      else
        dnf -y install yum >/dev/null || die "ENA_BUILDTEST: failed to bootstrap yum on OL10"
      fi
      setup_epel_ol10 || die "ENA_BUILDTEST: no live OL10 developer-EPEL repo verified (all candidates dead or missing dkms; per-candidate verdicts logged above)"
      # OL10 only ships a UEKR8 (6.12) track today.
      bt_uek_repo="ol10_UEKR8" ;;
    *) die "ENA_BUILDTEST: OS major ${osmajor} not wired for the container test" ;;
  esac
  if [[ "${osmajor}" == "5" ]]; then
    ol5_verify_preprovisioned
  elif [[ "${INSECURE_TLS}" == "1" ]]; then
    yum -y --setopt=sslverify=false --enablerepo="${bt_uek_repo}" \
      install kernel-uek kernel-uek-devel gcc make tar findutils dkms \
      || die "ENA_BUILDTEST: failed to provision kernel-uek + build deps"
  else
    yum -y --enablerepo="${bt_uek_repo}" \
      install kernel-uek kernel-uek-devel gcc make tar findutils dkms \
      || die "ENA_BUILDTEST: failed to provision kernel-uek + build deps"
  fi
fi

# ---- detect target kernel --------------------------------------------------
# Standalone on a running OL instance: target the LIVE kernel (its modules dir
# exists), so the freshly built module can be loaded/validated immediately.
# In oracle-linux-image-tools provisioning the script runs under a libguestfs
# appliance whose `uname -r` is NOT the guest's kernel and has no modules dir in
# the guest fs, so we fall back to the highest UEK under /lib/modules.
kver="${ENA_DRIVER_KVER:-}"
if [[ -z "${kver}" ]]; then
  runk="$(uname -r 2>/dev/null || true)"
  if [[ -n "${runk}" && -d "/lib/modules/${runk}/kernel" ]]; then
    kver="${runk}"
  fi
fi
if [[ -z "${kver}" ]]; then
  kver="$(highest_modules_dir '/lib/modules/*uek*/')"
fi
if [[ -z "${kver}" ]]; then
  kver="$(highest_modules_dir '/lib/modules/*/')"
fi
[[ -n "${kver}" ]] || die "cannot determine target kernel under /lib/modules"
[[ -d "/lib/modules/${kver}" ]] || die "kernel modules dir /lib/modules/${kver} not found"
log "Target kernel: ${kver}"

# ---- idempotency: skip if the pinned version is already installed ----------
existing_ko="$(find "/lib/modules/${kver}" -type f -name 'ena.ko*' 2>/dev/null | grep -E '/updates/|/extra/' | head -1 || true)"
if [[ -n "${existing_ko}" ]]; then
  cur="$(modinfo -F version "${existing_ko}" 2>/dev/null | head -1 || true)"
  if [[ -n "${cur}" && "${cur}" == "${ena_version}"* ]]; then
    log "ENA ${cur} already installed for ${kver}; nothing to do."
    exit 0
  fi
fi

# ---- boot-default guard: capture (before ANY package transaction) ----------
boot_default_capture

# ---- kernel devel package (UEK vs RHCK) ------------------------------------
develpkg="kernel-uek-devel-${kver}"
if [[ "${kver}" != *uek* ]]; then
  develpkg="kernel-devel-${kver}"
fi

# ---- enable EPEL so dkms is installable ------------------------------------
setup_epel() {
  # The enabled-only early return is NOT taken on OL10: an enabled repo can
  # still be DEAD there (the shipped section ships enabled=1 but its
  # update-versioned URL can lag/lead what Oracle actually publishes), so
  # OL10 always runs the live discover/verify path (idempotent; a re-run
  # rides the dnf metadata cache).
  if [[ "${osmajor}" != "10" ]] && yum repolist enabled 2>/dev/null | grep -qiE 'epel'; then
    log "EPEL already enabled"
    return 0
  fi
  case "${osmajor}" in
    7)
      # Oracle-provided EPEL for OL7
      yum install -y oracle-epel-release-el7 2>/dev/null || true
      if command -v yum-config-manager >/dev/null 2>&1; then
        yum-config-manager --enable ol7_developer_EPEL >/dev/null 2>&1 || true
      fi
      ;;
    8)
      # Oracle-provided EPEL for OL8 (standalone self-build only; the AMI
      # pipeline does not build ENA on OL8).
      yum install -y oracle-epel-release-el8 2>/dev/null || true
      if command -v dnf >/dev/null 2>&1; then
        dnf config-manager --set-enabled ol8_developer_EPEL >/dev/null 2>&1 || true
      elif command -v yum-config-manager >/dev/null 2>&1; then
        yum-config-manager --enable ol8_developer_EPEL >/dev/null 2>&1 || true
      fi
      ;;
    9)
      # Section name confirmed from a real clean-core image's repo file:
      # OL9 -> /etc/yum.repos.d/oracle-epel-ol9.repo [ol9_developer_EPEL]
      # (unversioned path -- .../OL9/developer/EPEL/... -- no per-update
      # churn, unlike OL10). The repo file ships pre-configured (disabled) in
      # the base image, so enabling it directly is the primary path; the
      # oracle-epel-release package install is a best-effort fallback for
      # images that lack the file (never the cause of a new failure).
      if command -v dnf >/dev/null 2>&1; then
        dnf config-manager --set-enabled ol9_developer_EPEL >/dev/null 2>&1 || true
      elif command -v yum-config-manager >/dev/null 2>&1; then
        yum-config-manager --enable ol9_developer_EPEL >/dev/null 2>&1 || true
      fi
      yum install -y oracle-epel-release-el9 2>/dev/null || true
      ;;
    10)
      # OL10's developer-EPEL section is update-versioned and churns per
      # point release; route through the live-verified discovery (see the
      # discover/verify/finalize block above). A verification miss is loud
      # but non-fatal here: the caller's `yum install -y dkms` then fails
      # and the existing plain-make degradation takes over.
      setup_epel_ol10 \
        || log "OL10 EPEL: proceeding without a verified developer-EPEL repo; dkms install will likely fail and fall back to a plain make build"
      ;;
    6)
      # Oracle does NOT provide EPEL 6; point at the Fedora archive directly.
      cat > /etc/yum.repos.d/epel-archive.repo <<EOF
[epel-archive]
name=Extra Packages for Enterprise Linux 6 (archive)
baseurl=${EPEL6_ARCHIVE_BASEURL}
enabled=1
gpgcheck=0
EOF
      ;;
  esac
}

# ---- install build prerequisites -------------------------------------------
# Ensure kernel-uek-devel headers exist for the target kernel. The stock OL ISO
# ships an older kernel-uek whose -devel may have been pruned from the repos
# ("No package kernel-uek-devel-<ver> available"); yum does not fail on a missing
# package, so DKMS then aborts with "kernel headers ... cannot be found". We (1)
# enable the UEK repo and try the exact -devel; (2) if the headers still are not
# present, install the latest kernel-uek + matching -devel and retarget to it
# (always a matched, buildable pair). Self-contained: no external pre-setup.
ensure_kernel_devel() {
  local -a yk=(-y)
  case "${osmajor}" in
    6)  yk+=("--enablerepo=*UEKR4*") ;;
    7)  yk+=("--enablerepo=*UEKR6*") ;;
    # OL8 ships two UEK tracks (UEKR6 5.4 / UEKR7 5.15) and real OL8.10 AMIs
    # from this pipeline run UEKR7 -- enable BOTH so the exact -devel for a
    # UEKR7 target resolves without depending on the guest's own repo config
    # (the old UEKR6-only glob was a leftover of the pre-UEKR7 default; the
    # 2026-07-11 fidelity fix moved the matrix but missed this resolver).
    8)  yk+=("--enablerepo=*UEKR7*" "--enablerepo=*UEKR6*") ;;
    9)  yk+=("--enablerepo=*UEKR8*") ;;
    10) yk+=("--enablerepo=*UEKR8*") ;;
  esac
  yum "${yk[@]}" install "kernel-uek-devel-${kver}" 2>/dev/null || true
  if [[ -e "/lib/modules/${kver}/build" ]]; then
    return 0
  fi
  log "kernel-uek-devel for ${kver} not available; installing the latest kernel-uek + headers and retargeting"
  yum "${yk[@]}" install kernel-uek kernel-uek-devel 2>/dev/null \
    || yum "${yk[@]}" update kernel-uek kernel-uek-devel 2>/dev/null || true
  local newk; newk="$(highest_modules_dir '/lib/modules/*uek*/')"
  if [[ -n "${newk}" && "${newk}" != "${kver}" ]]; then
    log "retargeting kernel: ${kver} -> ${newk}"
    kver="${newk}"; develpkg="kernel-uek-devel-${kver}"
  fi
  yum "${yk[@]}" install "kernel-uek-devel-${kver}" 2>/dev/null || true
  [[ -e "/lib/modules/${kver}/build" ]]
}

stage "installing build prerequisites (gcc, make, kernel headers)"
if [[ "${osmajor}" == "5" ]]; then
  # OL5: verify-only -- the toolchain and headers were pre-provisioned from the
  # host (no in-OS TLS 1.2 path exists on EL5; see ol5_verify_preprovisioned).
  log "OL5: verifying pre-provisioned build prerequisites (host-side provisioning contract)"
  ol5_verify_preprovisioned
  [[ -e "/lib/modules/${kver}/build" ]] || die "OL5: kernel headers for ${kver} not present (pre-provision kernel-uek-devel from the host)"
else
  log "Installing build prerequisites (gcc, make, kernel headers)"
  yum install -y gcc make tar findutils || die "failed to install gcc/make/tar"
  if [[ "${kver}" == *uek* ]]; then
    stage "resolving kernel-uek-devel headers for ${kver}"
    ensure_kernel_devel || die "could not obtain kernel-uek-devel headers for ${kver} (enable the UEK repo / update the kernel and retry)"
  else
    yum install -y "${develpkg}" || die "failed to install ${develpkg}"
    [[ -e "/lib/modules/${kver}/build" ]] || die "kernel headers for ${kver} not present after install"
  fi
fi

# ---- OL9/UEKR8: match the kernel's build-time gcc -------------------------
# OL9's base OS gcc (11.5.0, baseos) is older than the compiler UEKR8's 6.12
# kernel was actually built with (14.2.1) -- confirmed by a real buildtest run:
# the mismatch aborts the DKMS build on an unrecognized flag
# (-fmin-function-alignment=16) before any driver-code issue is even reached.
# Oracle's kernel-uek-devel-<ver> package for UEKR8 ALREADY declares an RPM
# dependency on gcc-toolset-14 (confirmed via a real `yum install` transaction
# log: gcc-toolset-14-gcc 14.2.1-13.el9 pulled in automatically alongside
# kernel-uek-devel) -- so no separate gcc-toolset install is needed here, only
# putting it ahead of the base gcc on PATH for the rest of this script's build
# steps. Only OL9/UEKR8 (kver 6.x) hits this; OL9/UEKR7 (5.15) and OL10 (also
# 6.12, but its base gcc already matched in testing) are left untouched. The
# base /usr/bin/gcc symlink is never modified.
if [[ "${osmajor}" == "9" && "${kver}" == 6.*uek* && -x /opt/rh/gcc-toolset-14/root/usr/bin/gcc ]]; then
  export PATH="/opt/rh/gcc-toolset-14/root/usr/bin:${PATH}"
  log "OL9/UEKR8: using $(/opt/rh/gcc-toolset-14/root/usr/bin/gcc --version | head -1) (pulled in by kernel-uek-devel)"
fi

# ---- OL8/UEKR7: match the kernel's build-time gcc --------------------------
# Same failure mode as OL9/UEKR8 above, one toolset generation earlier. OL8's
# base OS gcc (8.5.0, appstream) is older than the compiler UEKR7's 5.15
# kernel was actually built with (11.5.0) -- confirmed by the first UEKR7 QA
# preflight (2026-07-11): the mismatch aborts the DKMS build on unrecognized
# flags (-ftrivial-auto-var-init=zero, -fzero-call-used-regs=used-gpr) before
# any driver-code issue is even reached; the preserved make.log states "The
# kernel was built by: gcc (GCC) 11.5.0". Oracle's kernel-uek-devel-<ver>
# package for UEKR7 ALREADY declares an RPM dependency on gcc-toolset-11
# (verified with `rpm -qR kernel-uek-devel-5.15.0-322.203.3.3.el8uek` in a
# container FT, 2026-07-12: Requires gcc-toolset-11 / -binutils / ...) -- so
# no separate gcc-toolset install is needed here, only putting it ahead of the
# base gcc on PATH for the rest of this script's build steps. Only OL8/UEKR7
# (kver 5.15.x) hits this; OL8/UEKR6 (5.4, built with the base gcc) is left
# untouched. The base /usr/bin/gcc symlink is never modified. With this block
# (plus the UEK detection retarget below) ENA 2.17.2 builds and DKMS-installs
# as 2.17.2g against 5.15.0-322.203.3.3.el8uek (container FT, 2026-07-12).
if [[ "${osmajor}" == "8" && "${kver}" == 5.15.*uek* && -x /opt/rh/gcc-toolset-11/root/usr/bin/gcc ]]; then
  export PATH="/opt/rh/gcc-toolset-11/root/usr/bin:${PATH}"
  log "OL8/UEKR7: using $(/opt/rh/gcc-toolset-11/root/usr/bin/gcc --version | head -1) (pulled in by kernel-uek-devel)"
fi

use_dkms=1
if [[ "${osmajor}" == "5" ]]; then
  # OL5: DKMS is out of scope by design (no EPEL-5 dkms provisioning path
  # in-OS, and the OL5 target is build-test / PoC only) -- always plain make.
  use_dkms=0
  log "OL5: DKMS is not used on EL5 by design; building via plain make"
else
  stage "enabling EPEL + installing dkms"
  setup_epel
  if ! yum install -y dkms; then
    log "DKMS not installable; falling back to a plain make build (no auto-rebuild on kernel upgrade)"
    use_dkms=0
  fi
  # The OL10 disposable EPEL repo (when materialized) has served its purpose
  # once the dkms provisioning step above completes -- remove it now regardless
  # of the install outcome (D2: the repo configuration is throwaway). DKMS
  # kernel-upgrade rebuilds need the already-installed toolchain, not the repo.
  cleanup_ol10_epel_disposable
fi

# ---- fetch the pinned amzn-drivers source tarball --------------------------
src_tgz="/usr/src/ena_linux_${ena_version}.tar.gz"
src_dir="/usr/src/amzn-drivers-${ena_version}"
url="https://github.com/amzn/amzn-drivers/archive/refs/tags/ena_linux_${ena_version}.tar.gz"
stage "downloading amzn-drivers ${ena_version} source"
rm -rf "${src_dir}"
if [[ "${osmajor}" == "5" ]]; then
  # OL5: the source tarball must be PRE-STAGED from the host -- EL5's curl/
  # openssl (TLS 1.0 max) cannot reach the TLS-1.2-only github.com in-OS
  # (same protocol-level limit as the yum path; the matrix stages it into
  # /usr/src before invoking this script).
  if [[ -f "${src_tgz}" ]]; then
    log "OL5: using pre-staged source ${src_tgz} (host-side staging contract)"
  else
    die "OL5: source tarball not pre-staged at ${src_tgz} -- EL5 cannot fetch from github.com in-OS (TLS 1.0 max); stage it from the host (the matrix's OL5 branch does this automatically)"
  fi
elif command -v curl >/dev/null 2>&1; then
  log "Downloading ${url}"
  if [[ "${ENA_BUILDTEST}" == "1" && "${INSECURE_TLS}" == "1" ]]; then
    curl -fsSL -k "${url}" -o "${src_tgz}" || die "download failed: ${url}"
  else
    curl -fsSL "${url}" -o "${src_tgz}" || die "download failed: ${url}"
  fi
elif command -v wget >/dev/null 2>&1; then
  wget -q -O "${src_tgz}" "${url}" || die "download failed: ${url}"
else
  die "neither curl nor wget is available to download the driver source"
fi
tar -xzf "${src_tgz}" -C /usr/src || die "failed to extract ${src_tgz}"
rm -f "${src_tgz}"
[[ -d "/usr/src/amzn-drivers-ena_linux_${ena_version}" ]] \
  || die "unexpected archive layout for ena_linux_${ena_version}"
mv "/usr/src/amzn-drivers-ena_linux_${ena_version}" "${src_dir}"

# ---- retarget the amzn-drivers Makefile's UEK detection (OL6/OL8 cross-kernel)
# The ENA Makefile derives IS_UEK and ENA_KERNEL_SUBVERSION_* from `uname -r`
# (the RUNNING kernel). Under the libguestfs provisioning appliance -- and in
# the container matrix's chroot -- `uname -r` is the non-UEK host/appliance
# kernel, not the DKMS target, so neither macro is set and every UEK-gated
# kcompat.h guard evaluates as "not UEK". Two guards are known to break the
# build when that happens:
#   - OL6/UEK4: the page_ref_count guard redefines a symbol the backported
#     UEK4 kernel (>= 4.1.12-124.43.1, e.g. -124.48.6) already provides
#     -> "redefinition of 'page_ref_count'".
#   - OL8/UEKR7: the bpf_warn_invalid_xdp_action guard collapses the call to
#     the pre-5.17 1-arg form, but UEKR7 5.15 backports the 3-arg mainline
#     signature; upstream kcompat.h explicitly excludes the macro for
#     IS_UEK >= 5.15.0-100.96.32 -- an exclusion that can only fire when
#     IS_UEK is set -> "passing argument 1 ... makes pointer from integer"
#     (reproduced and fix-verified in a container FT, 2026-07-12).
# The build already passes the target kernel as BUILD_KERNEL, so point the
# detection at it instead. OL6|OL8 only (per-OS isolation): OL7/UEK6 builds
# 2.17.2 fine with IS_UEK unset (2026-07-11 matrix run -- the page_ref_count
# block is compiled out on >= 4.6 kernels and the bpf guard's 1-arg collapse
# matches UEK6's un-backported 5.4 signature); OL9/OL10 UEKR8 (6.12 >= 5.17)
# version-exclude the bpf guard regardless of IS_UEK. Their Makefiles are
# left untouched.
patch_ena_uek_detection() {
  local mk="${src_dir}/kernel/linux/ena/Makefile" S='$' sentinel
  sentinel="echo \"${S}(BUILD_KERNEL)\" | grep uek"
  [[ -f "${mk}" ]] || die "amzn-drivers Makefile not found at ${mk}"
  if grep -Fq "${sentinel}" "${mk}"; then
    log "[ena-uek-detect] Makefile UEK detection already retargeted to BUILD_KERNEL; skipping"
    return 0
  fi
  cp -f "${mk}" "${mk}.uek-detect.bak"
  # Read the DKMS target kernel (BUILD_KERNEL), not the running kernel. The
  # `BUILD_KERNEL ?= $(shell uname -r)` default line carries no pipe, so the
  # two pipe-anchored substitutions below leave it untouched.
  sed -i \
    -e "s#uname -r | grep uek#echo \"${S}(BUILD_KERNEL)\" | grep uek#" \
    -e "s#uname -r | sed#echo \"${S}(BUILD_KERNEL)\" | sed#" \
    "${mk}"
  grep -Fq "${sentinel}" "${mk}" \
    || die "[ena-uek-detect] Makefile UEK-detection patch did not apply (upstream layout changed?)"
  log "[ena-uek-detect] retargeted ENA Makefile UEK detection to the DKMS target kernel (backup ${mk}.uek-detect.bak)"
}
if [[ "${osmajor}" == "6" || "${osmajor}" == "8" ]]; then
  patch_ena_uek_detection
fi

# ---- OL5/UEK R2 (el5uek) source shims [el5uek-shims] ------------------------
# UEK R2 reports 2.6.39 but is a Linux 3.0.36-base kernel carrying Oracle
# backports of 3.1-3.5-era APIs; kcompat.h gates purely on LINUX_VERSION_CODE
# with RHEL/SLE/Ubuntu exceptions and knows nothing about UEK R2 (its Makefile
# even hard-rejects any UEK that is not UEK3 3.8.13, where it checks at all).
# Every el5uek build failure is one of: (a) a backport colliding with kcompat's
# own compat definition, or (b) kcompat assuming an API a mainline 2.6.39 would
# lack -- where RHEL6 is rescued by an explicit RHEL_RELEASE_CODE branch and
# UEK R2 is not (el5uek headers define no RHEL_RELEASE_CODE; live-measured).
# The shim set below is the EXACT transform set a 2026-07-18 investigation
# proved sufficient: 20/20 sampled releases (1.1.2-2.9.1) build against
# kernel-uek-devel 2.6.39-400.297.3.el5uek with plain gcc 4.1.2 (vanilla: 0/20).
# Every transform is exact-string, applied only when its pattern is present,
# and recorded in EL5UEK_SHIMS (emitted in the buildtest result JSON).
# P3/P5/P6 are FUNCTIONAL DEGRADATIONS of performance hints only (the RSS
# L4-hash flag and the DMA skip-cpu-sync attr) -- semantics-safe on x86
# coherent DMA; the rest are exact-semantics collision removals or upstream
# re-implementations. EL5-guest-safe by construction: bash 3.2 + GNU sed 4.1
# only (no python in an EL5 guest).
apply_el5uek_shims() {
  local kc="${src_dir}/kernel/linux/ena/kcompat.h"
  local mk="${src_dir}/kernel/linux/ena/Makefile"
  local btree tab applied=""
  tab="$(printf '\t')"
  [[ -f "${kc}" ]] || die "[el5uek-shims] kcompat.h not found at ${kc}"
  [[ -f "${mk}" ]] || die "[el5uek-shims] Makefile not found at ${mk}"
  _shim_note() { applied="${applied:+${applied},}$1"; }

  # S1 (devel-tree side): include/linux/kconfig.h is absent from the UEK R2
  # tree (introduced upstream in 3.1; RHEL6/OL6 ship a backport, which is why
  # the el6 results never hit this). Install the upstream IS_ENABLED
  # implementation, sentinel-marked and only when the tree has no kconfig.h.
  btree="$(readlink -f "/lib/modules/${kver}/build" 2>/dev/null || true)"
  if [[ -n "${btree}" && -d "${btree}/include/linux" ]]; then
    if [[ ! -f "${btree}/include/linux/kconfig.h" ]]; then
      cat > "${btree}/include/linux/kconfig.h" <<'EOF'
#ifndef __LINUX_KCONFIG_H
#define __LINUX_KCONFIG_H
/* el5uek-shims S1: upstream >=3.1 kconfig.h equivalent. UEK R2 (2.6.39 /
 * 3.0.36 base) does not ship this header; RHEL6 does (backport). */
#define __ARG_PLACEHOLDER_1 0,
#define config_enabled(cfg) _config_enabled(cfg)
#define _config_enabled(value) __config_enabled(__ARG_PLACEHOLDER_##value)
#define __config_enabled(arg1_or_junk) ___config_enabled(arg1_or_junk 1, 0)
#define ___config_enabled(__ignored, val, ...) val
#define IS_ENABLED(option) (config_enabled(option) || config_enabled(option##_MODULE))
#define IS_BUILTIN(option) config_enabled(option)
#define IS_MODULE(option) config_enabled(option##_MODULE)
#endif
EOF
      _shim_note "S1"
    elif grep -q 'el5uek-shims S1' "${btree}/include/linux/kconfig.h" 2>/dev/null; then
      _shim_note "S1"   # idempotent re-run: our stub is already in place
    fi
  fi

  # S2: UEK R2 backports `typedef u32 netdev_features_t` into netdevice.h
  # (upstream 3.3); kcompat's guard is `<3.3 && !RHEL>=6.5` -- suppress its copy.
  if grep -q '^typedef u32 netdev_features_t;$' "${kc}"; then
    sed -i 's|^typedef u32 netdev_features_t;$|/* el5uek-shims S2: suppressed (netdevice.h backports netdev_features_t) */|' "${kc}"
    _shim_note "S2"
  fi

  # S3a: force the proven IS_UEK-unset configuration deterministically. The
  # newer Makefiles derive IS_UEK from `uname -r` (the RUNNING kernel) -- in
  # the matrix chroot that is the non-UEK host kernel, which is exactly the
  # configuration the 20/20 sweep proved; on a UEK host it would flip to
  # untested kcompat paths. Pin it (the retarget-to-BUILD_KERNEL patch used on
  # OL6/OL8 would set IS_UEK for el5uek -- the opposite of the proven config).
  if grep -q 'uname -r | grep uek' "${mk}"; then
    sed -i 's#uname -r | grep uek#echo el5-generic | grep uek#' "${mk}"
    _shim_note "S3a"
  fi
  # S3b: 1.5.2/1.5.3 derive IS_UEK from the TARGET tree's utsrelease.h (which
  # does contain el5uek) and $(error)-reject any UEK that is not UEK3 3.8.13.
  if grep -q 'only UEK3 with kernel version 3.8.13' "${mk}"; then
    # The $(error ...) text is a LITERAL make expression to match, not a shell
    # expansion -- single quotes are the point.
    # shellcheck disable=SC2016
    sed -i 's#$(error only UEK3 with kernel version 3.8.13 is suppported)#\# el5uek-shims S3b: UEK3-only guard neutralized#' "${mk}"
    _shim_note "S3b"
  fi

  # P1/P2: backport collisions (ether_addr_equal / ethtool_rxfh_indir_default
  # exist in the UEK R2 headers; kcompat's `!(RHEL_RELEASE_CODE)` guards fire
  # because el5uek defines no RHEL_RELEASE_CODE). Rename kcompat's copy only;
  # call sites then use the kernel's identical implementation.
  if grep -q 'static inline bool ether_addr_equal(const u8 \*addr1, const u8 \*addr2)' "${kc}"; then
    sed -i 's|static inline bool ether_addr_equal(const u8 \*addr1, const u8 \*addr2)|static inline bool __el5uek_p1_ether_addr_equal(const u8 *addr1, const u8 *addr2)|' "${kc}"
    _shim_note "P1"
  fi
  if grep -q 'static inline u32 ethtool_rxfh_indir_default(u32 index, u32 n_rx_rings)' "${kc}"; then
    sed -i 's|static inline u32 ethtool_rxfh_indir_default(u32 index, u32 n_rx_rings)|static inline u32 __el5uek_p2_ethtool_rxfh_indir_default(u32 index, u32 n_rx_rings)|' "${kc}"
    _shim_note "P2"
  fi

  # P3: kcompat's skb_set_hash compat writes skb->l4_rxhash, absent from the
  # UEK R2 sk_buff. Degrade that one line (rxhash itself is still set; the
  # L4-hash flag is a flow-steering hint only).
  if grep -q "^${tab}skb->l4_rxhash = (type == PKT_HASH_TYPE_L4);\$" "${kc}"; then
    sed -i "s|^${tab}skb->l4_rxhash = (type == PKT_HASH_TYPE_L4);\$|${tab}(void)type; /* el5uek-shims P3: sk_buff has no l4_rxhash on el5uek */|" "${kc}"
    _shim_note "P3"
  fi

  # P4: on the pure-old-mainline path (no RHEL/SLE codes), kcompat defines
  # netdev_rss_key_fill TWICE (the simple get_random_bytes variant AND the
  # get_random_once-based one) -- an upstream blind spot for exactly this
  # kernel class. Rename only the simple variant (identified by its body line).
  if sed -n "/^static inline void netdev_rss_key_fill(void \*buffer, size_t len)\$/{N;N;/get_random_bytes(buffer, len);/p}" "${kc}" | grep -q netdev_rss_key_fill; then
    sed -i "/^static inline void netdev_rss_key_fill(void \*buffer, size_t len)\$/{N;N;/get_random_bytes(buffer, len);/s|netdev_rss_key_fill|__el5uek_p4_netdev_rss_key_fill|}" "${kc}"
    _shim_note "P4"
  fi

  # P5: DMA_ATTR_SKIP_CPU_SYNC (upstream 3.7+) and dma_unmap_page_attrs do not
  # exist on el5uek. Degrade the attr constant to 0 and the attrs-unmap to a
  # plain dma_unmap_page (the attr is a cache-sync performance hint;
  # semantics-safe on x86 coherent DMA).
  if grep -q '^#define ENA_DMA_ATTR_SKIP_CPU_SYNC (1 << DMA_ATTR_SKIP_CPU_SYNC)$' "${kc}"; then
    sed -i 's|^#define ENA_DMA_ATTR_SKIP_CPU_SYNC (1 << DMA_ATTR_SKIP_CPU_SYNC)$|#define ENA_DMA_ATTR_SKIP_CPU_SYNC 0 /* el5uek-shims P5a: attr absent on el5uek */|' "${kc}"
    _shim_note "P5a"
  fi
  if grep -q "^${tab}dma_unmap_page_attrs(dev, addr, size, dir, &dma_attrs);\$" "${kc}"; then
    sed -i "s|^${tab}dma_unmap_page_attrs(dev, addr, size, dir, \&dma_attrs);\$|${tab}dma_unmap_page(dev, addr, size, dir); /* el5uek-shims P5b */|" "${kc}"
    _shim_note "P5b"
  fi
  if grep -q "^${tab}dma_unmap_page_attrs(dev, addr, size, dir, attrs);\$" "${kc}"; then
    sed -i "s|^${tab}dma_unmap_page_attrs(dev, addr, size, dir, attrs);\$|${tab}dma_unmap_page(dev, addr, size, dir); /* el5uek-shims P5c */|" "${kc}"
    _shim_note "P5c"
  fi

  # P6/P7 tail block: (P6) a raw DMA_ATTR_SKIP_CPU_SYNC reference in 2.8.6+
  # ena_netdev.c (value unused after P5); (P7) dma_zalloc_coherent (upstream
  # 3.2+, removed in 5.0) re-implemented exactly. Appended after kcompat.h's
  # own include guard with a SELF-GUARD, so a double inclusion in one TU stays
  # a no-op (preprocessing-equivalent to the proven tail placement).
  if ! grep -q '__EL5UEK_TAIL_SHIM__' "${kc}"; then
    cat >> "${kc}" <<'EOF'

#ifndef __EL5UEK_TAIL_SHIM__
#define __EL5UEK_TAIL_SHIM__
/* el5uek-shims P6/P7 tail block */
#ifndef DMA_ATTR_SKIP_CPU_SYNC
#define DMA_ATTR_SKIP_CPU_SYNC 0 /* el5uek-shims P6: perf-hint attr absent; unmap path degraded to plain dma_unmap_page (P5) */
#endif
#include <linux/dma-mapping.h>
#include <linux/string.h>
static inline void *__el5uek_p7_dma_zalloc_coherent(struct device *dev,
	size_t size, dma_addr_t *dma_handle, gfp_t flag)
{
	void *p = dma_alloc_coherent(dev, size, dma_handle, flag);
	if (p)
		memset(p, 0, size);
	return p;
}
#define dma_zalloc_coherent __el5uek_p7_dma_zalloc_coherent
#endif /* __EL5UEK_TAIL_SHIM__ */
EOF
    _shim_note "P6"
    _shim_note "P7"
  fi

  EL5UEK_SHIMS="${applied}"
  log "[el5uek-shims] applied: ${EL5UEK_SHIMS:-none}"
}
if [[ "${osmajor}" == "5" ]]; then
  apply_el5uek_shims
fi

# ---- report the in-box ENA driver BEFORE the self-build replaces it --------
# The self-build is otherwise silent about what it supersedes. Capture the stock
# in-tree ENA module's identity for the TARGET kernel now, so the before/after
# delta is on record. modinfo's `version` field is frequently empty for an
# in-tree module (e.g. OL7/OL8); fall back to srcversion and always show the
# module file so the line is never uninformative.
report_inbox_ena() {
  command -v modinfo >/dev/null 2>&1 || { log "[in-box ENA] modinfo unavailable; skipping pre-build report"; return 0; }
  local ver src fn
  # '|| true' is LOAD-BEARING (matches every other such pipeline in this file):
  # when the target kernel has NO in-box ena module (observed on a fresh OL8
  # UEK7 guest before kernel-uek-modules lands), modinfo exits non-zero and,
  # under this script's set -euo pipefail, an unguarded substitution kills the
  # WHOLE install silently -- the first real OL8 AMI build (2026-07-11) died
  # exactly here, between the "Building & installing" log line and dkms add,
  # with /usr/src staged and /var/lib/dkms untouched. This function is purely
  # informational and must never be able to abort a build.
  ver="$(modinfo -k "${kver}" -F version ena 2>/dev/null | head -1 || true)"
  src="$(modinfo -k "${kver}" -F srcversion ena 2>/dev/null | head -1 || true)"
  fn="$(modinfo -k "${kver}" -F filename ena 2>/dev/null | head -1 || true)"
  log "[in-box ENA] before self-build: version=${ver:-<none; in-tree, no version field>} srcversion=${src:-?} file=${fn:-<not found>}"
}

# ---- build & install --------------------------------------------------------
build_install_dkms() {
  cat > "${src_dir}/dkms.conf" <<EOF
PACKAGE_NAME="ena"
PACKAGE_VERSION="${ena_version}"
CLEAN="make -C kernel/linux/ena clean"
MAKE="make -C kernel/linux/ena/ BUILD_KERNEL=\${kernelver}"
BUILT_MODULE_NAME[0]="ena"
BUILT_MODULE_LOCATION="kernel/linux/ena"
DEST_MODULE_LOCATION[0]="/updates"
DEST_MODULE_NAME[0]="ena"
REMAKE_INITRD="yes"
AUTOINSTALL="yes"
EOF
  dkms remove  -m amzn-drivers -v "${ena_version}" --all 2>/dev/null || true
  stage "dkms add (amzn-drivers ${ena_version})"
  dkms add     -m amzn-drivers -v "${ena_version}"
  stage "dkms build for ${kver} -- long, quiet in-guest compile (typically a few minutes)"
  dkms build   -m amzn-drivers -v "${ena_version}" -k "${kver}"
  stage "dkms install for ${kver}"
  dkms install -m amzn-drivers -v "${ena_version}" -k "${kver}" --force
  stage "dkms build + install complete for ${kver}"
}

build_install_plain() {
  make -C "${src_dir}/kernel/linux/ena" BUILD_KERNEL="${kver}"
  local dest="/lib/modules/${kver}/updates"
  mkdir -p "${dest}"
  cp -f "${src_dir}/kernel/linux/ena/ena.ko" "${dest}/ena.ko"
  depmod -a "${kver}"
}

if [[ "${use_dkms}" -eq 1 ]]; then
  log "Building & installing ENA ${ena_version} via DKMS for ${kver}"
  report_inbox_ena
  build_install_dkms || { dump_build_diag; _e="$(_ena_first_make_error)"; die "DKMS build/install failed (${_e:-compiler output dumped above; in-guest make.log})"; }
  record_make_log
else
  log "Building & installing ENA ${ena_version} via plain make for ${kver}"
  report_inbox_ena
  build_install_plain || { dump_build_diag; die "plain make build/install failed (build output above)"; }
fi

# ---- regenerate initramfs for the target kernel ----------------------------
if [[ "${osmajor}" == "5" ]]; then
  # OL5 is build-test / PoC scoped: the container is provisioned devel-only
  # (no kernel package, no /lib/modules module tree), so EL5's mkinitrd cannot
  # assemble an initrd here and MUST NOT abort a successful module build.
  # Real-boot initrd handling for an OL5 AMI is a separate future workstream.
  # ena is a NETWORK driver: it is loaded from /lib/modules after the root
  # mount and is NOT needed inside the initrd. The nvme-capable initrd (the
  # actual boot requirement) is owned and hard-asserted by [OLAWS-OL5S1].
  log "OL5: skipping initramfs regeneration (ena is not an initrd module; the nvme initrd is owned by the OL5 host-supply block)"
elif command -v dracut >/dev/null 2>&1; then
  log "Regenerating initramfs for ${kver}"
  dracut -f "/boot/initramfs-${kver}.img" "${kver}" || die "dracut failed for ${kver}"
elif command -v mkinitrd >/dev/null 2>&1; then
  log "Regenerating initrd for ${kver}"
  mkinitrd -f "/boot/initramfs-${kver}.img" "${kver}" || die "mkinitrd failed for ${kver}"
else
  log "WARNING: no dracut/mkinitrd found; initramfs not regenerated"
fi

# ---- boot-default guard: re-assert (after the LAST package transaction) -----
boot_default_restore

# ---- verify -----------------------------------------------------------------
# Trust the installed MODULE VERSION, not the dkms exit code (EL6 dkms returns 0
# even on a failed compile) or mere file presence (kernel-uek ships a stock
# in-tree ena.ko). Walk every ena.ko under the tree, record their versions, and
# take the one whose version matches the request as the self-built result;
# ena_buildtest_verdict turns "no match" / "none found" into a FATAL error so a
# masked build failure can never be reported as success (in the matrix OR in a
# production AMI build).
ko=""; newver=""; _found_vers=""
while IFS= read -r _k; do
  [[ -n "${_k}" ]] || continue
  _v="$(modinfo -F version "${_k}" 2>/dev/null | head -1 || true)"
  [[ -n "${_v}" ]] && _found_vers="${_found_vers} ${_v}"
  if [[ -z "${ko}" && "${_v}" == "${ena_version}"* ]]; then ko="${_k}"; newver="${_v}"; fi
done < <(find "/lib/modules/${kver}" -type f -name 'ena.ko*' 2>/dev/null)
if [[ -z "${ko}" ]]; then
  dump_build_diag
  # The verdict names the mismatch; the make.log first error (when present)
  # names the ROOT CAUSE the dkms exit code masked (EL6 dkms exits 0 on a
  # failed compile) -- both travel in the recorded reason (r61 port).
  _e="$(_ena_first_make_error)"
  # Intentional word-splitting of the space-separated version list into args.
  # shellcheck disable=SC2086
  _verdict="$(ena_buildtest_verdict "${ena_version}" ${_found_vers})" || true
  if [[ -n "${_e}" ]]; then
    die "${_verdict} [make.log first error: ${_e}]"
  else
    die "${_verdict}"
  fi
fi
log "Installed ENA driver: ${ko} (version ${newver})"
log "ENA Express readiness (driver-version floor only): $(ena_express_verdict "${newver%%g*}") -- ENA Express itself is an ENI attribute (AWS API EnaSrdEnabled), not a guest OS setting"

# ---- AMI hygiene: drop stale persistent-net rules --------------------------
rm -f /etc/udev/rules.d/70-persistent-net.rules 2>/dev/null || true

log "ENA driver build complete (OL${osmajor}, kernel ${kver}, version ${ena_version})"

# ENA_BUILDTEST: structured success result for the test harness. Single-line JSON
# tagged [ena-driver][buildtest][result]; the exit code (0) agrees with
# status=ok. Carries the {OS x ena_linux x kernel} facts a build ledger needs.
# Test mode only; production emits nothing here.
if [[ "${ENA_BUILDTEST}" == "1" ]]; then
  printf '[ena-driver][buildtest][result] {"status":"ok","osmajor":"%s","ena_version":"%s","kver":"%s","dkms":%s,"ko":"%s","ko_version":"%s","ena_express":"%s","shims":"%s"}\n' \
    "${osmajor}" "${ena_version}" "${kver}" "${use_dkms}" "${ko}" "${newver}" \
    "$(ena_express_verdict "${ena_version}")" "${EL5UEK_SHIMS}"
fi
