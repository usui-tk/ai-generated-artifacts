#!/usr/bin/env bash
#==============================================================================
# tests/t026_bootdefault.sh - ENA installer boot-default guard (SPEC D.34) (L1/L2)
#
# Regression guard for the 2026-12-06 OL9.9 failure "Package kernel-uek-core is
# not installed": the ENA hook's dkms dragged the repos' latest RHCK into the
# guest, its kernel-install moved the BLS default to that RHCK (the guest had
# DEFAULTKERNEL=kernel-core), and upstream's distr::kernel_config -- which takes
# its target from `grubby --default-kernel` -- then kept the RHCK and removed
# every UEK. The installer now captures the boot default before its package
# transactions and re-asserts it afterwards, failing closed.
#
# (a) BEHAVIOURAL: the installer's real guard functions (extracted verbatim)
#     against a mock grubby with a state file: unchanged / moved -> restored /
#     restore ineffective -> die / OL5-7 and the container compile-test are out
#     of scope / no grubby -> inactive / the installer's own retarget is
#     followed / a non-target default (standalone) is kept / the record file.
# (b) WIRING: capture sits after the idempotency exit and before the first
#     package transaction; restore after the last one (initramfs) and before
#     verify; the wrapper passes the record path on OL8-OL10 only; Phase 6
#     prints the record ([OLAWS-ENA03]).
#==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(cd "${HERE}/.." && pwd)"
# shellcheck source=lib/assert.sh
. "${HERE}/lib/assert.sh"

INST="${PROJ}/install-ena-driver.sh"
MAIN="${PROJ}/build-ol-aws-ami.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

UEK4="6.12.0-208.112.5.4.el9uek.x86_64"
UEK5="6.12.0-208.112.5.5.el9uek.x86_64"
RHCK="5.14.0-741.29.1.el9_9.x86_64"
RHCK0="5.14.0-741.20.1.el9_9.x86_64"

# The installer's helpers + guard, extracted verbatim (function bodies only).
fns="${work}/fns.sh"
{
  sed -n '/^_env_tag()/p; /^log()/p' "${INST}"
  for f in die _bd_emit boot_default_kernel boot_default_type boot_default_capture boot_default_restore; do
    sed -n "/^${f}() {/,/^}/p" "${INST}"
  done
} > "${fns}"
for f in _bd_emit boot_default_kernel boot_default_type boot_default_capture boot_default_restore; do
  if grep -q "^${f}() {" "${fns}"; then
    t_pass "extract: ${f}() found in install-ena-driver.sh"
  else
    t_fail "extract: ${f}() found in install-ena-driver.sh"
  fi
done

# run_case <name> <osmajor> <buildtest> <default-before> <default-after-txn>
#          <kver-before> <kver-after> <DEFAULTKERNEL> <stuck 0|1> <record 0|1>
# Prints the guard's output; writes rc / final default / set-default calls /
# record into ${work}/<name>.{rc,final,calls,rec}.
run_case() {
  local name="$1" om="$2" bt="$3" d0="$4" d1="$5" k0="$6" k1="$7" dk="$8" stuck="$9" rec="${10}"
  local cd="${work}/${name}"; mkdir -p "${cd}/bi"
  printf '%s\n' "${d0}" > "${cd}/state"
  : > "${cd}/calls"
  printf 'UPDATEDEFAULT=yes\nDEFAULTKERNEL=%s\n' "${dk}" > "${cd}/sysconfig"
  printf 'stale line from a previous run\n' > "${cd}/bi/rec.txt"
  (
    # shellcheck source=/dev/null
    . "${fns}"
    # Mock: invoked by the extracted guard functions, not directly here.
    # shellcheck disable=SC2329
    grubby() {
      case "$1" in
        --default-kernel) cat "${cd}/state" ;;
        --set-default=*)
          printf '%s\n' "${1#--set-default=}" >> "${cd}/calls"
          [[ "${stuck}" == "1" ]] && return 1
          printf '%s\n' "${1#--set-default=}" > "${cd}/state" ;;
      esac
    }
    osmajor="${om}"; ENA_BUILDTEST="${bt}"; kver="${k0}"
    BOOT_DEFAULT_SYSCONFIG="${cd}/sysconfig"
    BOOT_DEFAULT_BEFORE=""; BOOT_DEFAULT_KVER0=""
    if [[ "${rec}" == "1" ]]; then ENA_BOOT_DEFAULT_RECORD="${cd}/bi/rec.txt"; else ENA_BOOT_DEFAULT_RECORD=""; fi
    boot_default_capture
    printf '%s\n' "${d1}" > "${cd}/state"      # the package transactions
    kver="${k1}"                               # (optional) installer retarget
    boot_default_restore
  ) > "${cd}/out" 2>&1
  echo "$?" > "${cd}/rc"
  cp "${cd}/state" "${cd}/final"
}
out()   { cat "${work}/$1/out"; }
rc()    { cat "${work}/$1/rc"; }
final() { cat "${work}/$1/final"; }
calls() { cat "${work}/$1/calls"; }
rec()   { cat "${work}/$1/bi/rec.txt" 2>/dev/null; }

# ---- (a) behaviour -----------------------------------------------------------
# 1. unchanged default: no-op, both lines recorded (the old record truncated)
run_case same 9 0 "/boot/vmlinuz-${UEK4}" "/boot/vmlinuz-${UEK4}" "${UEK4}" "${UEK4}" kernel-uek-core 0 1
assert_eq "0" "$(rc same)" "unchanged: rc 0"
assert_match "$(out same)" "\[ena-driver\] \[boot-default\] before: /boot/vmlinuz-${UEK4} \(ENA target ${UEK4}; DEFAULTKERNEL=kernel-uek-core\)" "unchanged: before line names the default, the ENA target and DEFAULTKERNEL"
assert_match "$(out same)" "after: /boot/vmlinuz-${UEK4} -- as expected" "unchanged: after line says as expected"
assert_eq "" "$(calls same)" "unchanged: grubby --set-default never called"
assert_eq "2" "$(rec same | wc -l | tr -d ' ')" "unchanged: record holds exactly before+after (a stale record is truncated at capture)"

# 2. the OL9.9 case: DEFAULTKERNEL=kernel-core, the dkms RHCK took the default
run_case moved 9 0 "/boot/vmlinuz-${UEK4}" "/boot/vmlinuz-${RHCK}" "${UEK4}" "${UEK4}" kernel-core 0 1
assert_eq "0" "$(rc moved)" "moved: rc 0"
assert_match "$(out moved)" "moved the default to /boot/vmlinuz-${RHCK} \(DEFAULTKERNEL=kernel-core\); restoring /boot/vmlinuz-${UEK4}" "moved: the move and DEFAULTKERNEL are reported"
assert_match "$(out moved)" "restored: /boot/vmlinuz-${UEK4}" "moved: restored line"
assert_eq "/boot/vmlinuz-${UEK4}" "$(final moved)" "moved: the default is back on the target UEK"
assert_eq "/boot/vmlinuz-${UEK4}" "$(calls moved)" "moved: exactly one grubby --set-default, to the captured default"
assert_match "$(rec moved)" "restoring /boot/vmlinuz-${UEK4}" "moved: the record carries the restore (Phase 6 shows it on a successful build)"

# 3. fail-closed: grubby cannot restore -> die before upstream deletes kernels
run_case stuck 9 0 "/boot/vmlinuz-${UEK4}" "/boot/vmlinuz-${RHCK}" "${UEK4}" "${UEK4}" kernel-core 1 1
assert_eq "1" "$(rc stuck)" "stuck: the installer exits 1 (fail-closed)"
assert_match "$(out stuck)" "\[ena-driver\]\[ERROR\] boot default kernel could not be restored to /boot/vmlinuz-${UEK4}" "stuck: the ERROR names the kernel it could not restore"
assert_match "$(rec stuck)" "FAILED: the default is /boot/vmlinuz-${RHCK}, expected /boot/vmlinuz-${UEK4}" "stuck: the record carries the failure"

# 4. OS separation: OL5-OL7 are out of scope (no capture, no restore)
for m in 5 6 7; do
  run_case "ol${m}" "${m}" 0 "/boot/vmlinuz-${UEK4}" "/boot/vmlinuz-${RHCK}" "${UEK4}" "${UEK4}" kernel-core 0 1
  if [[ -z "$(out "ol${m}")" && -z "$(calls "ol${m}")" && "$(rc "ol${m}")" == "0" ]]; then
    t_pass "OL${m}: the guard is inactive (no output, no grubby call, rc 0)"
  else
    t_fail "OL${m}: the guard is inactive (no output, no grubby call, rc 0)"
  fi
done

# 5. the container compile-test has no boot path
run_case bt 9 1 "/boot/vmlinuz-${UEK4}" "/boot/vmlinuz-${RHCK}" "${UEK4}" "${UEK4}" kernel-core 0 1
if [[ -z "$(out bt)" && -z "$(calls bt)" ]]; then
  t_pass "ENA_BUILDTEST=1: the guard is inactive"
else
  t_fail "ENA_BUILDTEST=1: the guard is inactive"
fi

# 6. no grubby on PATH: inactive, says so, never fails
nogb="${work}/nogrubby"; mkdir -p "${nogb}/bin" "${nogb}/bi"
for t in sed head mkdir dirname cat; do ln -s "$(command -v "${t}")" "${nogb}/bin/${t}"; done
printf 'DEFAULTKERNEL=kernel-uek-core\n' > "${nogb}/sysconfig"
(
  # shellcheck source=/dev/null
  . "${fns}"
  PATH="${nogb}/bin"
  # Globals consumed by the sourced guard functions.
  # shellcheck disable=SC2034
  {
    osmajor=10; ENA_BUILDTEST=0; kver="${UEK4}"
    BOOT_DEFAULT_SYSCONFIG="${nogb}/sysconfig"; ENA_BOOT_DEFAULT_RECORD="${nogb}/bi/rec.txt"
    BOOT_DEFAULT_BEFORE=""; BOOT_DEFAULT_KVER0=""
  }
  boot_default_capture
  boot_default_restore
) > "${nogb}/out" 2>&1
echo "$?" > "${nogb}/rc"
assert_eq "0" "$(cat "${nogb}/rc")" "no grubby: rc 0"
assert_match "$(cat "${nogb}/out")" "inactive: no grubby or no default boot entry \(ENA target ${UEK4}; DEFAULTKERNEL=kernel-uek-core\)" "no grubby: the inactive line is logged and recorded"

# 7. the installer's own retarget (pruned headers -> latest UEK) is followed
run_case rt 9 0 "/boot/vmlinuz-${UEK4}" "/boot/vmlinuz-${RHCK}" "${UEK4}" "${UEK5}" kernel-core 0 1
assert_eq "/boot/vmlinuz-${UEK5}" "$(final rt)" "retarget: the default follows the retarget to the new UEK"
run_case rt2 9 0 "/boot/vmlinuz-${UEK4}" "/boot/vmlinuz-${UEK5}" "${UEK4}" "${UEK5}" kernel-uek-core 0 1
assert_eq "" "$(calls rt2)" "retarget: kernel-install already moved it to the new target -> no grubby call"

# 8. standalone: a default that was NOT the ENA target is the operator's choice -> kept
run_case own 9 0 "/boot/vmlinuz-${RHCK0}" "/boot/vmlinuz-${RHCK}" "${UEK4}" "${UEK4}" kernel-core 0 0
assert_eq "/boot/vmlinuz-${RHCK0}" "$(final own)" "standalone: a non-target default is restored as found"
assert_eq "stale line from a previous run" "$(rec own)" "standalone (no ENA_BOOT_DEFAULT_RECORD): no record file is written"

# ---- (b) wiring --------------------------------------------------------------
ln_of() { grep -n -F -e "$1" "${INST}" | head -1 | cut -d: -f1; }
# Literal source text is searched for: the ${...} must NOT expand (SC2016).
# shellcheck disable=SC2016
n_idem="$(ln_of 'already installed for ${kver}; nothing to do.')"
n_cap="$(grep -n '^boot_default_capture$' "${INST}" | cut -d: -f1)"
n_pre="$(ln_of 'yum install -y gcc make tar findutils')"
n_bld="$(ln_of 'build_install_dkms || {')"
# shellcheck disable=SC2016
n_ird="$(grep -n -F 'dracut -f "/boot/initramfs-${kver}.img" "${kver}" || die' "${INST}" | tail -1 | cut -d: -f1)"
n_rst="$(grep -n '^boot_default_restore$' "${INST}" | cut -d: -f1)"
n_ver="$(ln_of '# ---- verify ----')"
assert_eq "1" "$(grep -c '^boot_default_capture$' "${INST}")" "wiring: exactly one capture call"
assert_eq "1" "$(grep -c '^boot_default_restore$' "${INST}")" "wiring: exactly one restore call"
if [[ -n "${n_idem}" && -n "${n_cap}" && -n "${n_pre}" && "${n_idem}" -lt "${n_cap}" && "${n_cap}" -lt "${n_pre}" ]]; then
  t_pass "wiring: capture follows the idempotency exit and precedes the first package transaction"
else
  t_fail "wiring: capture follows the idempotency exit and precedes the first package transaction (idem=${n_idem} cap=${n_cap} prereq=${n_pre})"
fi
if [[ -n "${n_bld}" && -n "${n_ird}" && -n "${n_rst}" && -n "${n_ver}" && "${n_bld}" -lt "${n_rst}" && "${n_ird}" -lt "${n_rst}" && "${n_rst}" -lt "${n_ver}" ]]; then
  t_pass "wiring: restore follows the DKMS build and the initramfs regen, and precedes verify"
else
  t_fail "wiring: restore follows the DKMS build and the initramfs regen, and precedes verify (build=${n_bld} initramfs=${n_ird} restore=${n_rst} verify=${n_ver})"
fi

assert_match "$(grep -F 'ENA_BOOT_DEFAULT_RECORD_NAME=' "${MAIN}")" '^ENA_BOOT_DEFAULT_RECORD_NAME="ol-aws-ena-boot-default\.txt"$' "wrapper: the record file name constant"
hook="$(awk '/OL8-OL10: the boot-default guard.s record goes into upstream/,/^      fi$/' "${MAIN}")"
assert_match "${hook}" 'if \[\[ "\$\{OL_MAJOR_VERSION\}" -ge 8 \]\]; then' "wrapper: the record path is passed on OL8-OL10 only"
assert_match "${hook}" '_ena_hook_invoke="ENA_BOOT_DEFAULT_RECORD=/\.build-info/\$\{ENA_BOOT_DEFAULT_RECORD_NAME\} \$\{_ena_hook_invoke\}"' "wrapper: the hook names the installer's ENA_BOOT_DEFAULT_RECORD in upstream's /.build-info"
# shellcheck disable=SC2016
if grep -q '^ENA_BOOT_DEFAULT_RECORD="${ENA_BOOT_DEFAULT_RECORD:-}"$' "${INST}"; then
  t_pass "installer: reads the same ENA_BOOT_DEFAULT_RECORD the wrapper sets"
else
  t_fail "installer: reads the same ENA_BOOT_DEFAULT_RECORD the wrapper sets"
fi

p6="${work}/vmdir"; mkdir -p "${p6}"
got="$(
  # shellcheck source=/dev/null
  . "${MAIN}" >/dev/null 2>&1
  # The wrapper runs under set -e once sourced: capture the rc explicitly.
  r=0; ena_boot_default_record "${p6}" || r=$?; echo "rc=${r}"
  printf 'before: /boot/vmlinuz-X\nrestored: /boot/vmlinuz-X\n' > "${p6}/${ENA_BOOT_DEFAULT_RECORD_NAME}"
  r=0; ena_boot_default_record "${p6}" || r=$?; echo "rc=${r}"
)"
assert_eq "rc=1
before: /boot/vmlinuz-X
restored: /boot/vmlinuz-X
rc=0" "${got}" "Phase 6: ena_boot_default_record -> rc 1 without a record, the record verbatim with one"
p6blk="$(awk '/D\.34: the in-guest boot-default guard.s record/,/^    fi$/' "${MAIN}")"
assert_match "${p6blk}" 'OL_MAJOR_VERSION\}" -ge 8 && "\$\{ENA_DRIVER_BUILD\}" -eq 1' "Phase 6: the record is printed on OL8-OL10 ENA builds"
assert_match "${p6blk}" '\[OLAWS-ENA03\] ENA boot-default guard' "Phase 6: the record lines carry [OLAWS-ENA03]"

t_done
