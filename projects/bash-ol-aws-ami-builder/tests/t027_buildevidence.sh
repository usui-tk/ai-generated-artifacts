#!/usr/bin/env bash
#==============================================================================
# tests/t027_buildevidence.sh - Phase-5 build evidence report (SPEC D.36) (L1/L2)
#
# A successful build shows no in-guest output on the console; upstream copies
# builder.log and /.build-info out into the VM directory, which lives on the
# build host. When the host was gone, D.34's open question lost its evidence.
# The wrapper now prints that evidence into the console log itself.
#
# (a) BUILD_EVIDENCE: summary | full | off (any case), anything else rejected;
#     load_env defaults it to summary and dies on an invalid value.
# (b) BEHAVIOURAL, on the wrapper's real functions (sourced) against fixture
#     VM directories: the summary report (inventory, kernel.txt, kernel
#     packages incl. the OL5 csv form, repolist, the ENA boot-default record
#     on OL8-OL10 ENA builds only, the filtered builder.log excerpt -- verbatim,
#     CR dropped, bounded with a notice), full (every line), off (one line),
#     absent inputs, and the failure path (this run's builder.log vs an older
#     one vs none).
# (c) WIRING: Phase 5 runs the report after the VMDK lines (never failing the
#     build) and the failure report before each of its two dies; Phase 6 does
#     not depend on it.
#==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(cd "${HERE}/.." && pwd)"
# shellcheck source=lib/assert.sh
. "${HERE}/lib/assert.sh"

MAIN="${PROJ}/build-ol-aws-ami.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# A VM directory as upstream leaves it (contents copied from real build-info
# shapes: pkglist.csv quoting, kernel.txt one line, repolist table).
mkvm() {
  local d="$1"; mkdir -p "${d}"
  printf '6.12.0-208.112.5.4.el9uek.x86_64\n' > "${d}/kernel.txt"
  printf '%s\n' \
    '"bash","0","5.1.8","9.el9","x86_64"' \
    '"kernel-headers","0","5.14.0","741.29.1.el9_9","x86_64"' \
    '"kernel-uek-core","0","6.12.0","208.112.5.4.el9uek","x86_64"' \
    '"kernel-uek-modules-core","0","6.12.0","208.112.5.4.el9uek","x86_64"' > "${d}/pkglist.csv"
  printf '%s\n' 'repo id              repo name' 'ol9_UEKR8            Oracle Linux 9 UEK Release 8 (x86_64)' > "${d}/repolist.txt"
  printf '%s\n' 'before: /boot/vmlinuz-U (ENA target U; DEFAULTKERNEL=kernel-uek-core)' 'context: installed kernel-uek-core-U' 'after: /boot/vmlinuz-U -- as expected' > "${d}/ol-aws-ena-boot-default.txt"
  {
    printf '%s\n' '--- Kickstart post log - Start ---'
    printf '%s\n' '... Kickstart: Kernel selection: uek ...'
    printf '%s\n' 'kernel-core-5.14.0-741.20.1.el9_9.x86_64'
    printf '%s\n' 'Dependencies resolved.'
    printf '%s\n' ' Package          Arch     Version'
    printf '%s\n' ' kernel-uek-core  x86_64   6.12.0-208.112.5.4.el9uek'
    printf '%s\n' '--- Kickstart post log - End ---'
    printf '%s\n' '[ena-driver] [boot-default] before: /boot/vmlinuz-U'
    printf '%s\r\n' '[ena-driver][stage] DKMS make.log kept at /var/lib/dkms/x'
    printf '%s\n' '[ssm-agent] installed'
    printf '%s\n' '[awscli][stage] done \n \033 verbatim'
    printf '%s\n' 'Complete!'
    printf '%s\r\n' '=== Cleanup ==='   # CRLF on a $-anchored pattern
  } > "${d}/builder.log"
  : > "${d}/disk.vmdk"
}

# report <vm_dir> <OL major> <ENA build 0|1> <BUILD_EVIDENCE> [<excerpt max>]
# -> "rc=<rc>" then the ANSI-stripped output.
report() {
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    # Globals consumed by the sourced report.
    # shellcheck disable=SC2034
    {
      OL_MAJOR_VERSION="$2"; ENA_DRIVER_BUILD="$3"; BUILD_EVIDENCE="$4"
      [[ -z "${5:-}" ]] || BUILD_EVIDENCE_EXCERPT_MAX="$5"
    }
    # Sourcing enables set -e: capture the rc explicitly.
    r=0; build_evidence_report "$1" > "${work}/out.raw" 2>&1 || r=$?
    echo "rc=${r}"
    sed 's/\x1b\[[0-9;]*m//g' "${work}/out.raw"
  )
}
# Strip the leading timestamp so lines compare exactly.
body() { sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} //'; }

# ---- (a) the knob ------------------------------------------------------------
modes="$(
  # shellcheck source=/dev/null
  . "${MAIN}" >/dev/null 2>&1
  for v in summary FULL Off; do r=0; m="$(build_evidence_mode "${v}")" || r=$?; echo "${v}:${m}:${r}"; done
  for v in verbose ""; do r=0; m="$(build_evidence_mode "${v}")" || r=$?; echo "${v}:${m}:${r}"; done
)"
assert_eq "summary:summary:0
FULL:full:0
Off:off:0
verbose::1
::1" "${modes}" "knob: summary/full/off in any case are normalized; anything else -> rc 1, no output"
le="$(sed -n '/^load_env() {/,/^}/p' "${MAIN}")"
# shellcheck disable=SC2016
assert_match "${le}" 'local _build_evidence_in="\$\{BUILD_EVIDENCE:-summary\}"' "knob: load_env defaults BUILD_EVIDENCE to summary"
assert_match "${le}" 'die "BUILD_EVIDENCE must be summary, full or off' "knob: load_env dies on an invalid value"

# ---- (b) behaviour -------------------------------------------------------------
vm="${work}/OL9U9_x86_64-aws-b0"; mkvm "${vm}"
s="$(report "${vm}" 9 1 summary)"
sb="$(body <<<"${s}")"
assert_match "${s}" '^rc=0$' "summary: rc 0"
assert_match "${sb}" '^\[INFO\]  Build evidence report \(BUILD_EVIDENCE=summary; ' "summary: the header names the mode"
assert_eq "    builder.log ($(wc -c < "${vm}/builder.log" | tr -d ' ') bytes)
    disk.vmdk (0 bytes)
    kernel.txt (33 bytes)" "$(grep -E '^\[INFO\] +(builder|disk|kernel)\.' <<<"${sb}" | sed 's/^\[INFO\]  //')" "EVID01: the VM directory inventory, sorted, with sizes"
assert_match "${sb}" '\[OLAWS-EVID02\] default kernel \(kernel\.txt\): 6\.12\.0-208\.112\.5\.4\.el9uek\.x86_64$' "EVID02: kernel.txt"
assert_eq "[GUEST] [pkglist.csv] kernel-headers-5.14.0-741.29.1.el9_9.x86_64
[GUEST] [pkglist.csv] kernel-uek-core-6.12.0-208.112.5.4.el9uek.x86_64
[GUEST] [pkglist.csv] kernel-uek-modules-core-6.12.0-208.112.5.4.el9uek.x86_64" "$(grep -F '[pkglist.csv]' <<<"${sb}")" "EVID02: only the kernel* packages, as NAME-VERSION-RELEASE.ARCH"
assert_eq "2" "$(grep -c -F '[GUEST] [repolist.txt]' <<<"${sb}")" "EVID03: repolist.txt lines"
assert_match "${sb}" '\[OLAWS-ENA03\] ENA boot-default guard \(in-guest record from the package-install step\):' "ENA03: OL9 ENA build -> the record header"
assert_eq "3" "$(grep -c -F '[GUEST] [ol-aws-ena-boot-default.txt]' <<<"${sb}")" "ENA03: every record line (incl. context) as [GUEST]"
assert_match "${sb}" '\[OLAWS-EVID04\] builder\.log excerpt \(9 of 13 lines: ' "EVID04: the excerpt header counts shown of total"
assert_eq "[GUEST] [builder.log] --- Kickstart post log - Start ---
[GUEST] [builder.log] ... Kickstart: Kernel selection: uek ...
[GUEST] [builder.log] kernel-core-5.14.0-741.20.1.el9_9.x86_64
[GUEST] [builder.log] --- Kickstart post log - End ---
[GUEST] [builder.log] [ena-driver] [boot-default] before: /boot/vmlinuz-U
[GUEST] [builder.log] [ena-driver][stage] DKMS make.log kept at /var/lib/dkms/x
[GUEST] [builder.log] [ssm-agent] installed
[GUEST] [builder.log] [awscli][stage] done \n \033 verbatim
[GUEST] [builder.log] === Cleanup ===" "$(grep -F '[builder.log]' <<<"${sb}")" "EVID04: step/kickstart/kernel/hook lines only, verbatim, CR dropped"
if grep -q -E 'Dependencies resolved|Complete!| Package  ' <<<"${sb}"; then
  t_fail "EVID04: dnf transaction output is left out of the summary"
else
  t_pass "EVID04: dnf transaction output is left out of the summary"
fi

c="$(body <<<"$(report "${vm}" 9 1 summary 3)")"
assert_eq "3" "$(grep -c -F '[GUEST] [builder.log]' <<<"${c}")" "EVID04: the excerpt is bounded (BUILD_EVIDENCE_EXCERPT_MAX)"
assert_match "${c}" '\[OLAWS-EVID04\] \.\.\. 6 more excerpt lines not shown \(BUILD_EVIDENCE=full prints the whole builder\.log\)$' "EVID04: a bounded excerpt says how many lines it left out"

f="$(body <<<"$(report "${vm}" 9 1 FULL)")"
assert_match "${f}" '\[OLAWS-EVID04\] builder\.log \(all 13 lines\):$' "full: header"
assert_eq "$(sed 's/\r$//' "${vm}/builder.log")" "$(grep -F '[GUEST] [builder.log]' <<<"${f}" | sed 's/^\[GUEST\] \[builder\.log\] //')" "full: every builder.log line, in order, verbatim"

o="$(report "${vm}" 9 1 off)"
assert_eq "rc=0
[INFO]  Build evidence report: skipped (BUILD_EVIDENCE=off)" "$(body <<<"${o}")" "off: one line, nothing else"

if grep -q 'OLAWS-ENA03' <<<"$(report "${vm}" 7 1 summary)"; then t_fail "ENA03: not on OL7"; else t_pass "ENA03: not on OL7"; fi
if grep -q 'OLAWS-ENA03' <<<"$(report "${vm}" 9 0 summary)"; then t_fail "ENA03: not with --skip-ena-driver"; else t_pass "ENA03: not with --skip-ena-driver"; fi
vm2="${work}/norec"; mkvm "${vm2}"; rm -f "${vm2}/ol-aws-ena-boot-default.txt" "${vm2}/kernel.txt" "${vm2}/builder.log"
n="$(body <<<"$(report "${vm2}" 10 1 summary)")"
assert_match "${n}" "\[OLAWS-ENA03\] ENA boot-default guard: no record in ${vm2} \(guard inactive\)$" "ENA03: OL10 without a record says so"
assert_match "${n}" '\[OLAWS-EVID02\] default kernel \(kernel\.txt\): absent$' "absent: kernel.txt"
assert_match "${n}" '\[OLAWS-EVID04\] builder\.log: absent$' "absent: builder.log"
m="$(report "${work}/nonexistent" 9 1 summary)"
assert_match "${m}" '^rc=0$' "absent: a missing VM directory -> rc 0"
assert_match "${m}" '\[OLAWS-EVID01\] VM directory not found: ' "absent: a missing VM directory is reported"

vm5="${work}/ol5"; mkdir -p "${vm5}"
printf '%s\n' '"kernel-uek","(none)","2.6.39","400.297.3.el5uek","x86_64"' '"zlib","(none)","1.2.3","29.el5","x86_64"' > "${vm5}/pkglist.csv"
assert_match "$(report "${vm5}" 5 1 summary)" '\[GUEST\] \[pkglist\.csv\] kernel-uek-2\.6\.39-400\.297\.3\.el5uek\.x86_64$' "EVID02: the OL5 pkglist.csv form (EPOCH (none)) parses too"

# failure path: this run's builder.log / an older one / none
fail_run() {  # <workspace> <ref> <mode>
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    # shellcheck disable=SC2034
    { OL_MAJOR_VERSION=9; ENA_DRIVER_BUILD=1; BUILD_EVIDENCE="$3"; }
    r=0; build_evidence_on_failure "$1" "$2" > "${work}/fout.raw" 2>&1 || r=$?
    echo "rc=${r}"
    sed 's/\x1b\[[0-9;]*m//g' "${work}/fout.raw"
  )
}
ws="${work}/ws"; mkdir -p "${ws}/repo"; ref="${ws}/repo/env.properties.local"
mkvm "${ws}/OL9U9_x86_64-aws-b0"
touch -d '2020-01-01 00:00:00' "${ws}/OL9U9_x86_64-aws-b0/builder.log"; touch -d '2020-01-02 00:00:00' "${ref}"
old="$(fail_run "${ws}" "${ref}" summary)"
assert_match "${old}" '\[OLAWS-EVID01\] no VM-directory evidence for this run: builder\.log was not copied out' "failure: an older run's builder.log is not taken for this run's"
touch "${ws}/OL9U9_x86_64-aws-b0/builder.log"
new="$(fail_run "${ws}" "${ref}" summary)"
assert_match "${new}" 'Build evidence report \(BUILD_EVIDENCE=summary; .*\) -- the build FAILED after the in-guest provisioning step$' "failure: this run's builder.log -> the report, marked as a failed build"
assert_match "${new}" '\[OLAWS-EVID04\] builder\.log excerpt' "failure: the report includes the builder.log excerpt"
assert_eq "rc=0" "$(fail_run "${ws}" "${ref}" off)" "failure: BUILD_EVIDENCE=off -> silent"

# ---- (c) wiring ----------------------------------------------------------------
p5="$(sed -n '/^phase5_run_build() {/,/^}/p' "${MAIN}")"
# Literal source text: the ${...} must not expand.
# shellcheck disable=SC2016
assert_eq "2" "$(grep -c -F 'build_evidence_on_failure "${WORKSPACE}" "${tool_env}" || true' <<<"${p5}")" "wiring: the failure report runs on both failure paths (timeout, failed)"
n_timeout="$(grep -n -F 'die "build-image.sh timed out' <<<"${p5}" | cut -d: -f1)"
n_failed="$(grep -n -F 'die "build-image.sh failed' <<<"${p5}" | cut -d: -f1)"
# Literal source text: the ${...} must not expand.
# shellcheck disable=SC2016
n_fr="$(grep -n -F 'build_evidence_on_failure "${WORKSPACE}"' <<<"${p5}" | cut -d: -f1 | tr '\n' ' ')"
if [[ "${n_fr}" == "$((n_timeout - 1)) $((n_failed - 1)) " ]]; then
  t_pass "wiring: each failure report sits right before its die"
else
  t_fail "wiring: each failure report sits right before its die (reports at ${n_fr}; dies at ${n_timeout} ${n_failed})"
fi
n_vmdk="$(grep -n -F 'log_info "Size:      ' <<<"${p5}" | cut -d: -f1)"
# Literal source text: the ${...} must not expand.
# shellcheck disable=SC2016
n_rep="$(grep -n -F 'build_evidence_report "$(dirname "${VMDK_PATH}")"' <<<"${p5}" | cut -d: -f1)"
if [[ -n "${n_vmdk}" && -n "${n_rep}" && "${n_rep}" -gt "${n_vmdk}" ]]; then
  t_pass "wiring: the success report follows the VMDK lines, at the end of Phase 5"
else
  t_fail "wiring: the success report follows the VMDK lines, at the end of Phase 5"
fi
assert_match "$(sed -n "${n_rep},$((n_rep + 1))p" <<<"${p5}")" '\|\| log_warn "Build evidence report could not be completed \(ignored; the build itself succeeded\)"' "wiring: the success report can never fail the build"
p6="$(sed -n '/^phase6_nitro_readiness_check() {/,/^}/p' "${MAIN}")"
if grep -q 'build_evidence_' <<<"${p6}"; then
  t_fail "wiring: Phase 6 does not run the report (so NITRO_PRECHECK=off keeps it)"
else
  t_pass "wiring: Phase 6 does not run the report (so NITRO_PRECHECK=off keeps it)"
fi

t_done
