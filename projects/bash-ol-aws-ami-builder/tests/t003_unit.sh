#!/usr/bin/env bash
#==============================================================================
# tests/t003_unit.sh - B-T3 pure-function unit (test pyramid layer L1, hermetic)
#
# Source the wrapper (its tail `main` is guarded, so sourcing has no side
# effects) and exercise pure functions in isolated subshells. Dependency classes
# touched (Axis 2): arguments only - no external commands, filesystem, or
# network - so these are hermetic and deterministic on any host.
#
# Covered: parse_ol_version_from_iso (table-driven, Axis 3) and the parse_args
# contract (exit codes + error messages). The load_env IMDS `v2.0` OL6 rejection
# is planned for a later increment (it lives inside the large load_env; testing
# it needs either a small behaviour-neutral extraction or a fixture-driven run).
#==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(cd "${HERE}/.." && pwd)"
# shellcheck source=lib/assert.sh
. "${HERE}/lib/assert.sh"
MAIN="${PROJ}/build-ol-aws-ami.sh"

# --- parse_ol_version_from_iso : table-driven (Axis 3 data variation) ---------
# row: iso_ref | expect_rc | expect_major | expect_update
while IFS='|' read -r iso erc emaj eupd; do
  [ -z "${iso}" ] && continue
  result="$(
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    if parse_ol_version_from_iso "${iso}"; then rc=0; else rc=$?; fi
    printf '%s|%s|%s' "${rc}" "${OL_MAJOR_VERSION:-}" "${OL_UPDATE_VERSION:-}"
  )"
  arc="${result%%|*}"; tmp="${result#*|}"; amaj="${tmp%%|*}"; aupd="${tmp##*|}"
  assert_eq "${erc}" "${arc}" "parse_ol_version_from_iso rc :: ${iso}"
  if [ "${erc}" = "0" ]; then
    assert_eq "${emaj}" "${amaj}" "  -> major :: ${iso}"
    assert_eq "${eupd}" "${aupd}" "  -> update :: ${iso}"
  fi
done <<'TABLE'
OracleLinux-R10-U2-x86_64-dvd.iso|0|10|2
OracleLinux-R9-U6-x86_64-dvd.iso|0|9|6
OracleLinux-R8-U10-x86_64-dvd.iso|0|8|10
OracleLinux-R7-U9-Server-x86_64-dvd.iso|0|7|9
OracleLinux-R6-U10-x86_64-dvd.iso|0|6|10
https://example.com/path/OracleLinux-R9-U6-x86_64-dvd.iso|0|9|6
not-an-ol-image.iso|1||
TABLE

# --- parse_args : contract (exit codes + messages; Axis 2 arguments) ----------

# unknown flag -> usage(1)
err="$(
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    parse_args --bogus-flag
  ) 2>&1 >/dev/null
)"; rc=$?
assert_eq 1 "${rc}" "parse_args: unknown flag exits 1"
assert_match "${err}" "Unknown option" "parse_args: unknown flag logs an error"

# missing --env -> die
err="$(
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    parse_args
  ) 2>&1 >/dev/null
)"; rc=$?
assert_eq 1 "${rc}" "parse_args: missing --env exits 1"
assert_match "${err}" "env option is required" "parse_args: missing --env message"

# valid --env (existing file) -> rc 0, ENV_FILE set
fix="$(mktemp)"; printf '# fixture env\n' > "${fix}"
out="$(
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    if parse_args --env "${fix}"; then printf 'ENV_FILE=%s' "${ENV_FILE:-}"; else exit "$?"; fi
  ) 2>/dev/null
)"; rc=$?
rm -f "${fix}"
assert_eq 0 "${rc}" "parse_args: valid --env returns 0"
assert_match "${out}" "ENV_FILE=/" "parse_args: sets ENV_FILE"

# --- normalize_imds_support : normalisation + OL6 rejection (Axis 2/3) ---------
# row: input_IMDS | ol_major | expect (value on success, or DIE:<needle>)
while IFS='|' read -r imds ol expect; do
  [ -z "${imds}${ol}${expect}" ] && continue
  case "${expect}" in
    DIE:*)
      needle="${expect#DIE:}"
      err="$(
        (
          # shellcheck source=/dev/null
          . "${MAIN}" >/dev/null 2>&1
          IMDS_SUPPORT="${imds}" OL_MAJOR_VERSION="${ol}" normalize_imds_support
        ) 2>&1 >/dev/null
      )"; rc=$?
      assert_eq 1 "${rc}" "normalize_imds_support: '${imds}' (OL${ol}) exits 1"
      assert_match "${err}" "${needle}" "normalize_imds_support: '${imds}' (OL${ol}) message"
      ;;
    *)
      val="$(
        (
          # shellcheck source=/dev/null
          . "${MAIN}" >/dev/null 2>&1
          IMDS_SUPPORT="${imds}"
          OL_MAJOR_VERSION="${ol}" normalize_imds_support
          printf '%s' "${IMDS_SUPPORT}"
        ) 2>/dev/null
      )"
      assert_eq "${expect}" "${val}" "normalize_imds_support: '${imds}' (OL${ol}) -> ${expect}"
      ;;
  esac
done <<'TABLE'
|9|default
v1+v2|9|default
V2.0|7|v2.0
v2only|7|v2.0
default|6|default
v2.0|7|v2.0
bogus|9|DIE:Invalid IMDS_SUPPORT
v2.0|6|DIE:not supported for OL6
TABLE

# --- parse_args : --enable-amazon-time-sync (opt-in flag, Axis 2) -------------
fix="$(mktemp)"; printf '# fixture env\n' > "${fix}"
out="$(
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    if parse_args --env "${fix}" --enable-amazon-time-sync; then
      printf 'CLI=%s' "${AMAZON_TIME_SYNC_CLI:-unset}"
    else exit "$?"; fi
  ) 2>/dev/null
)"; rc=$?
rm -f "${fix}"
assert_eq 0 "${rc}" "parse_args: --enable-amazon-time-sync accepted (rc 0)"
assert_eq "CLI=1" "${out}" "parse_args: --enable-amazon-time-sync sets AMAZON_TIME_SYNC_CLI=1"

# --- _ks_add_sos_package : insertion / idempotency / assert-then-write --------
# Pure function over a file path; exercised on synthetic kickstarts shaped like
# the real upstream distr files (both '%packages' and '%packages --nobase').
kstmp="$(mktemp -d)"
printf 'install\n%%packages --nobase\nyum\n%%end\n' > "${kstmp}/ks.cfg"
(
  # shellcheck source=/dev/null
  . "${MAIN}" >/dev/null 2>&1
  _ks_add_sos_package "${kstmp}/ks.cfg" >/dev/null 2>&1
  _ks_add_sos_package "${kstmp}/ks.cfg" >/dev/null 2>&1   # second call: idempotent
) </dev/null
assert_eq 1 "$(grep -c '^sos$' "${kstmp}/ks.cfg")" "_ks_add_sos_package: exactly one sos line after two calls (idempotent)"
assert_eq 1 "$(grep -c 'ol-aws-ami-builder PATCH sos-package' "${kstmp}/ks.cfg")" "_ks_add_sos_package: wrapper marker present exactly once"
assert_eq "sos" "$(grep -A2 '^%packages' "${kstmp}/ks.cfg" | sed -n '3p')" "_ks_add_sos_package: sos inserted directly under %packages"

printf 'install\nreboot\n' > "${kstmp}/bad.cfg"
err="$(
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    _ks_add_sos_package "${kstmp}/bad.cfg"
  ) 2>&1 >/dev/null
)"; rc=$?
assert_eq 1 "${rc}" "_ks_add_sos_package: missing %packages section dies (rc 1)"
assert_match "${err}" "no %packages section" "_ks_add_sos_package: die message names the missing section"
assert_eq 0 "$(grep -c 'sos' "${kstmp}/bad.cfg")" "_ks_add_sos_package: assert-then-write leaves the file untouched on die"
rm -rf "${kstmp}"

# --- _ena_pin_for_major / _ena_fallback_pin : shape-guarded extraction ---------
# BUG HISTORY (2026-07-11, first real OL8-10 build): the original sed used
# '[^}"]+' which does not match the empty default of the latest-resolving
# majors' pins (NAME="${NAME:-}"), so the WHOLE assignment line passed through
# and leaked into the AMI name. The extractors are now shape-guarded: only a
# concrete x.y.z is ever emitted; empty defaults and unrecognized pin forms
# both yield "".
#
# (a) Fixture-driven: SCRIPT_DIR is readonly and derived from BASH_SOURCE, so
# the fixture installer is planted next to a SYMLINK of the wrapper and the
# symlink is sourced (SCRIPT_DIR then resolves to the fixture dir).
pintmp="$(mktemp -d)"
ln -s "${MAIN}" "${pintmp}/build-ol-aws-ami.sh"
cat > "${pintmp}/install-ena-driver.sh" <<'PIN_FIXTURE'
ENA_VERSION_OL6="${ENA_VERSION_OL6:-1.2.3}"
ENA_VERSION_OL8="${ENA_VERSION_OL8:-}"
ENA_VERSION_OL9="9.9.9"
ENA_VERSION_OL10=not-a-pin-form
ENA_LATEST_FALLBACK_PIN="${ENA_LATEST_FALLBACK_PIN:-}"
PIN_FIXTURE
out="$(
  (
    # shellcheck source=/dev/null
    . "${pintmp}/build-ol-aws-ami.sh" >/dev/null 2>&1
    printf '6=[%s] 8=[%s] 9=[%s] 10=[%s] fb=[%s]' \
      "$(_ena_pin_for_major 6)" "$(_ena_pin_for_major 8)" \
      "$(_ena_pin_for_major 9)" "$(_ena_pin_for_major 10)" \
      "$(_ena_fallback_pin)"
  ) 2>/dev/null
)"
assert_eq '6=[1.2.3] 8=[] 9=[] 10=[] fb=[]' "${out}" \
  "ena-pin: concrete pin extracted; empty default, non-:- form, garbage, empty fallback ALL yield '' (no raw-line leak)"
rm -rf "${pintmp}"

# (b) Real-file shape regression against the shipped installer: OL6/OL7 pins
# must be concrete x.y.z; the latest-resolving majors (OL8/9/10) must be
# EXACTLY empty (this is the line the AMI-name leak rode in on); the fallback
# pin must be concrete x.y.z. Shape-only (no hardcoded versions) so routine
# pin bumps do not break the tier.
out="$(
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    for m in 6 7 8 9 10; do printf '%s|' "$(_ena_pin_for_major "${m}")"; done
    printf '%s' "$(_ena_fallback_pin)"
  ) 2>/dev/null
)"
IFS='|' read -r p6 p7 p8 p9 p10 pfb <<<"${out}"
assert_match "${p6}"  '^[0-9]+\.[0-9]+\.[0-9]+$' "ena-pin(real): OL6 pin is a concrete x.y.z"
assert_match "${p7}"  '^[0-9]+\.[0-9]+\.[0-9]+$' "ena-pin(real): OL7 pin is a concrete x.y.z"
assert_eq "" "${p8}"  "ena-pin(real): OL8 (latest-resolving) extracts to empty, not the raw line"
assert_eq "" "${p9}"  "ena-pin(real): OL9 (latest-resolving) extracts to empty, not the raw line"
assert_eq "" "${p10}" "ena-pin(real): OL10 (latest-resolving) extracts to empty, not the raw line"
assert_match "${pfb}" '^[0-9]+\.[0-9]+\.[0-9]+$' "ena-pin(real): fallback pin is a concrete x.y.z"

# --- _p3_validate_ks / _p3_validate_provision : Phase-3 exit-gate validators ---
# Structural conformance of the FINAL patched artifacts, on fixtures shaped
# like the real ones. The validators RETURN a finding count (never die), so
# they are directly unit-testable; the gate driver owns the die.
p3tmp="$(mktemp -d)"
cat > "${p3tmp}/good.cfg" <<'GOODKS'
bootloader --append="console=tty0" --location=mbr
part /boot --fstype="xfs" --size=500
part / --fstype="xfs" --grow --size=4096
%packages --nobase
# [ol-aws-ami-builder PATCH sos-package] sosreport tooling baked into every AMI
sos
yum
%end
%post --log=/root/ks-post.log
echo done
%end
GOODKS
sed 's/^%packages --nobase/#gone/'      "${p3tmp}/good.cfg" > "${p3tmp}/nopkg.cfg"
sed 's/^yum$/sos/'                      "${p3tmp}/good.cfg" > "${p3tmp}/dupsos.cfg"
cat > "${p3tmp}/good-prov.sh" <<'GOODPROV'
#!/usr/bin/env bash
echo provisioning
# >>> [ol-aws-ami-builder PATCH demo-hook] >>>
cat > /usr/local/sbin/demo.sh <<'OLAWS_DEMO_EOF'
echo demo
OLAWS_DEMO_EOF
# <<< [ol-aws-ami-builder PATCH demo-hook] <<<
GOODPROV
grep -v '^# <<<' "${p3tmp}/good-prov.sh" > "${p3tmp}/broken-prov.sh"

run_p3() { # <fn> <args...> -> echoes rc
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    if "$@" >/dev/null 2>&1; then echo 0; else echo "$?"; fi
  ) </dev/null
}
assert_eq 0 "$(run_p3 _p3_validate_ks "${p3tmp}/good.cfg" 7)"        "p3-gate: sound patched ks passes (0 findings)"
rc="$(run_p3 _p3_validate_ks "${p3tmp}/nopkg.cfg" 7)"
if [ "${rc}" -ge 1 ]; then t_pass "p3-gate: missing %packages is caught (${rc} findings)"; else t_fail "p3-gate: missing %packages is caught"; fi
rc="$(run_p3 _p3_validate_ks "${p3tmp}/dupsos.cfg" 7)"
if [ "${rc}" -ge 1 ]; then t_pass "p3-gate: duplicated sos line is caught (${rc} findings)"; else t_fail "p3-gate: duplicated sos line is caught"; fi
assert_eq 0 "$(run_p3 _p3_validate_provision "${p3tmp}/good-prov.sh")" "p3-gate: sound provision.sh passes (paired markers + terminated heredoc)"
rc="$(run_p3 _p3_validate_provision "${p3tmp}/broken-prov.sh")"
if [ "${rc}" -ge 1 ]; then t_pass "p3-gate: unpaired hook bracket is caught (${rc} findings)"; else t_fail "p3-gate: unpaired hook bracket is caught"; fi

# EL8-family shape (regression pin, 2026-07-13 OL8 E2E false FAIL): OL8/9/10
# upstream kickstarts carry an '%addon com_redhat_kdump' section and NO
# static 'part' lines -- %pre partitions with parted and writes the ks
# 'part' commands to /tmp/partitions-ks.cfg, pulled in by '%include'. The
# fixture mirrors the real upstream ol8-ks.cfg shape (condensed); the
# original gate failed this sound shape twice ("3 openers vs 4 '%end'" +
# "no 'part' lines found").
cat > "${p3tmp}/good-el8.cfg" <<'GOODKS8'
bootloader --append="console=tty0" --location=mbr --timeout=1  --boot-drive=sda
%pre --erroronfail --interpreter /bin/bash
parted -s /dev/sda mklabel gpt
for p in "${parts[@]}"; do
  echo "$p"
done > /tmp/partitions-ks.cfg
%end
%include /tmp/partitions-ks.cfg
%packages
# [ol-aws-ami-builder PATCH sos-package] sosreport tooling baked into every AMI
sos
hwdata
%end
%post --interpreter /bin/bash --log=/root/ks-post.log
echo done
%end
%addon com_redhat_kdump --disable
%end
GOODKS8
grep -v '^%include /tmp/partitions-ks.cfg$' "${p3tmp}/good-el8.cfg" > "${p3tmp}/noinc-el8.cfg"
sed 's!> /tmp/partitions-ks.cfg$!> /tmp/other.cfg!'  "${p3tmp}/good-el8.cfg" > "${p3tmp}/prenogen-el8.cfg"
sed '$d'                                             "${p3tmp}/good-el8.cfg" > "${p3tmp}/unend-el8.cfg"
assert_eq 0 "$(run_p3 _p3_validate_ks "${p3tmp}/good-el8.cfg" 8)" "p3-gate: EL8-family shape (%addon + %pre-generated %include partitioning) passes (0 findings)"
rc="$(run_p3 _p3_validate_ks "${p3tmp}/noinc-el8.cfg" 8)"
if [ "${rc}" -ge 1 ]; then t_pass "p3-gate: dynamic partitioning with the %include line lost is caught (${rc} findings)"; else t_fail "p3-gate: dynamic partitioning with the %include line lost is caught"; fi
rc="$(run_p3 _p3_validate_ks "${p3tmp}/prenogen-el8.cfg" 8)"
if [ "${rc}" -ge 1 ]; then t_pass "p3-gate: %include whose target is not generated in %pre is caught (${rc} findings)"; else t_fail "p3-gate: %include whose target is not generated in %pre is caught"; fi
rc="$(run_p3 _p3_validate_ks "${p3tmp}/unend-el8.cfg" 8)"
if [ "${rc}" -ge 1 ]; then t_pass "p3-gate: unbalanced sections still caught with %addon counted (${rc} findings)"; else t_fail "p3-gate: unbalanced sections still caught with %addon counted"; fi
rm -rf "${p3tmp}"

# --- guide_ec2_kvm_issue : 3-case routing (nested-virt family list sync) ------
# The Case A family pattern mirrors the AWS User Guide list (2026-08: the
# Feb 2026 launch families plus the June 2026 expansion). Rows pin one
# representative per class: an original family (regression), newly added
# families (7i generation, flex, X8i, I7i), a non-capable family (Case B),
# and bare metal (Case C -- the D.8 ordering regression).
# row: instance_type | expected_case_regex
while IFS='|' read -r itype eregex; do
  [ -z "${itype}" ] && continue
  out="$(
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    # shellcheck disable=SC2034  # consumed inside the sourced function
    EC2_INSTANCE_ID="i-0123456789abcdef0"
    # shellcheck disable=SC2034  # consumed inside the sourced function
    EC2_REGION="ap-northeast-1"
    guide_ec2_kvm_issue "${itype}" 2>&1
  )"; rc=$?
  assert_rc 1 "${rc}" "guide_ec2_kvm_issue: ${itype} exits 1"
  assert_match "${out}" "${eregex}" "  -> routes to the expected case :: ${itype}"
done <<'CASES'
m8i.xlarge|\[Case A\] m8i supports nested virtualization
m7i.xlarge|\[Case A\] m7i supports nested virtualization
c7i-flex.2xlarge|\[Case A\] c7i-flex supports nested virtualization
x8i.xlarge|\[Case A\] x8i supports nested virtualization
i7i.2xlarge|\[Case A\] i7i supports nested virtualization
m5.xlarge|\[Case B\] m5 does NOT support nested virtualization
c5n.metal|\[Case C\] c5n.metal is bare metal
CASES

# Case B guidance carries no hardcoded hourly price (pricing drifts and is
# centralized in README section 7; the in-script message must stay price-free).
out="$(
  # shellcheck source=/dev/null
  . "${MAIN}" >/dev/null 2>&1
  # shellcheck disable=SC2034  # consumed inside the sourced function
  EC2_INSTANCE_ID="i-0123456789abcdef0"
  # shellcheck disable=SC2034  # consumed inside the sourced function
  EC2_REGION="ap-northeast-1"
  guide_ec2_kvm_issue "m5.xlarge" 2>&1
)" || true
if grep -Eq -- '\$[0-9]+([.][0-9]+)?/h' <<<"${out}"; then
  t_fail "guide_ec2_kvm_issue: Case B message is price-free (found a \$N/h price)"
else
  t_pass "guide_ec2_kvm_issue: Case B message is price-free"
fi

# --- _patch_distr_remove_rpms_unprotect_running_kernel (SPEC D.33) -----------
# 2026-12-06 OL10.3 real build: the libguestfs appliance ran the build host's
# RHCK 6.12.0-264.22.1.el10_3, dkms had pulled the SAME RHCK into the guest,
# and upstream's `dnf -C -y remove` of both RHCK kernel-core builds died with
# "protected packages: kernel-core". The fixture is upstream's distr::remove_rpms
# VERBATIM (oracle/oracle-linux cb0a65d, distr/ol10-slim/provision.sh L20-32;
# identical in ol8-slim/ol9-slim).
rk="$(mktemp -d)"
cat > "${rk}/upstream.sh" <<'UPSTREAM_REMOVE_RPMS'
#######################################
# Invoke dnf to remove packages
# Globals:
#   None
# Arguments:
#   List of packages to be removed
# Returns:
#   None
#######################################
distr::remove_rpms() {
  # clean_requirements_on_remove is default with dnf
  dnf -C -y remove "$@"
}
UPSTREAM_REMOVE_RPMS
run_rk() { # <file> -> echoes rc of the patch function (dies -> non-zero)
  (
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    if _patch_distr_remove_rpms_unprotect_running_kernel "$1" >/dev/null 2>&1; then echo 0; else echo "$?"; fi
  ) </dev/null
}
cp "${rk}/upstream.sh" "${rk}/p.sh"
assert_eq 0 "$(run_rk "${rk}/p.sh")" "remove-rpms patch: applies to the verbatim upstream distr::remove_rpms"
assert_eq 1 "$(grep -Fcx '  dnf -C -y --setopt=protect_running_kernel=False remove "$@"' "${rk}/p.sh")" \
  "remove-rpms patch: exactly one --setopt=protect_running_kernel=False removal line"
assert_eq 0 "$(grep -c '^  dnf -C -y remove "\$@"$' "${rk}/p.sh" || true)" "remove-rpms patch: the unprotected upstream line is gone"
assert_eq 1 "$(grep -Fc '[ol-aws-ami-builder PATCH remove-rpms-unprotect-running-kernel]' "${rk}/p.sh")" "remove-rpms patch: marker present once"
if bash -n "${rk}/p.sh" 2>/dev/null; then t_pass "remove-rpms patch: patched file parses"; else t_fail "remove-rpms patch: patched file parses"; fi
if [ -f "${rk}/p.sh.unprotect-running-kernel.bak" ] && cmp -s "${rk}/p.sh.unprotect-running-kernel.bak" "${rk}/upstream.sh"; then
  t_pass "remove-rpms patch: .bak holds the pristine upstream bytes"
else
  t_fail "remove-rpms patch: .bak holds the pristine upstream bytes"
fi
# behavioral: "$@" survived the sed -- the patched function passes the package
# list through unchanged behind the setopt (mock dnf echoes its argv).
argv="$(bash -c '. "$1"; dnf() { printf "%s|" "$@"; }; distr::remove_rpms kernel-core-A kernel-core-B' _ "${rk}/p.sh")"
assert_eq '-C|-y|--setopt=protect_running_kernel=False|remove|kernel-core-A|kernel-core-B|' "${argv}" \
  "remove-rpms patch: patched distr::remove_rpms argv (setopt + pass-through package list)"
sum1="$(sha256sum < "${rk}/p.sh")"
assert_eq 0 "$(run_rk "${rk}/p.sh")" "remove-rpms patch: re-apply is a no-op success (idempotency guard)"
assert_eq "${sum1}" "$(sha256sum < "${rk}/p.sh")" "remove-rpms patch: re-apply leaves the file byte-identical"
# anchor drift -> warn + rc 2 + untouched (refactored upstream / duplicated line / missing file)
sed 's/dnf -C -y remove/dnf -y remove/' "${rk}/upstream.sh" > "${rk}/drift.sh"
assert_eq 2 "$(run_rk "${rk}/drift.sh")" "remove-rpms patch: refactored upstream line -> rc 2 (warn, not applied)"
if cmp -s "${rk}/drift.sh" <(sed 's/dnf -C -y remove/dnf -y remove/' "${rk}/upstream.sh"); then
  t_pass "remove-rpms patch: refactored upstream file left untouched"
else
  t_fail "remove-rpms patch: refactored upstream file left untouched"
fi
{ cat "${rk}/upstream.sh"; printf '%s\n' 'other() {' '  dnf -C -y remove "$@"' '}'; } > "${rk}/dup.sh"
assert_eq 2 "$(run_rk "${rk}/dup.sh")" "remove-rpms patch: anchor found twice -> rc 2 (ambiguous, not applied)"
assert_eq 2 "$(run_rk "${rk}/absent.sh")" "remove-rpms patch: missing distr provision.sh -> rc 2"
# OS separation: the call site gates on the dnf majors (OL8-OL10) only.
# shellcheck disable=SC2016  # literal wrapper source text
if grep -A1 -F 'if [[ "${OL_MAJOR_VERSION}" -ge 8 ]]; then' "${MAIN}" | grep -Fq '_patch_distr_remove_rpms_unprotect_running_kernel'; then
  t_pass "remove-rpms patch: call site gated on OL_MAJOR_VERSION >= 8 (yum majors untouched)"
else
  t_fail "remove-rpms patch: call site gated on OL_MAJOR_VERSION >= 8 (yum majors untouched)"
fi
rm -rf "${rk}"

# --- classify_os_variant (2026-12-06 OL10.3 real-build review) ---------------
# The detector's FIRST choice ('ol<M>.<N>', current osinfo-db) must class as
# native; before the fix 'ol10.3' fell through to "unusual". 'ol1' pins the
# prefix boundary (it must not class as OL10-native).
# row: variant | target_major | expected_class
while IFS='|' read -r v m want; do
  [ -z "${v}" ] && continue
  got="$(
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    classify_os_variant "${v}" "${m}"
  )"
  assert_eq "${want}" "${got}" "classify_os_variant: ${v} @ OL${m} -> ${want}"
done <<'VARIANTS'
ol10.3|10|native
ol10|10|native
oraclelinux10.0|10|native
rhel10.3|10|compatible
centos-stream10|10|compatible
ol9.6|10|other-major
oraclelinux9|10|other-major
ol1|10|other-major
linux2024|10|generic
win2k22|10|unusual
VARIANTS

# --- nitro_assurance_tiers / nitro_family_examples (2026-12-06 AWS re-measure) --
# Thresholds per the AWS "Instances built on the AWS Nitro System" requirements:
# ENA 2.2.9g recommended for v4, REQUIRED for v5 or later (<2.2.9 -> ENI attach
# fails on v5+), <1.2.0 -> ENAv3 attach fails on v4+ and is listed unsupported
# on v2/v3 too (2026-12-06 adjudication). v7 follows the v5+ rule.
# row: ena_version | kver | v2 v3 v4 v5 v6 v7 (tier prefix up to the first space)
while IFS='|' read -r ver kv want; do
  [ -z "${want}" ] && continue
  got="$(
    # shellcheck source=/dev/null
    . "${MAIN}" >/dev/null 2>&1
    nitro_assurance_tiers "${ver}" "${kv}" | awk -F'|' '{split($2,a," "); printf "%s ", a[1]}'
  )"
  assert_eq "${want}" "${got% }" "nitro tiers: ena='${ver:-<in-tree>}' kver=${kv}"
done <<'TIERS'
2.18.0g|6.12.0-208.112.5.4.el10uek.x86_64|ASSURED ASSURED ASSURED ASSURED ASSURED ASSURED
2.2.9|6.12.0-208.112.5.4.el10uek.x86_64|ASSURED ASSURED ASSURED ASSURED ASSURED ASSURED
2.2.8|6.12.0-208.112.5.4.el10uek.x86_64|ASSURED ASSURED DEGRADED NOT-ASSURED NOT-ASSURED NOT-ASSURED
1.2.0|4.1.12-124.48.6.el6uek.x86_64|ASSURED ASSURED DEGRADED NOT-ASSURED NOT-ASSURED NOT-ASSURED
1.1.2|4.1.12-124.48.6.el6uek.x86_64|NOT-ASSURED NOT-ASSURED NOT-ASSURED NOT-ASSURED NOT-ASSURED NOT-ASSURED
1.1.3K|4.1.12-124.48.6.el6uek.x86_64|NOT-ASSURED NOT-ASSURED NOT-ASSURED NOT-ASSURED NOT-ASSURED NOT-ASSURED
garbage|6.12.0-208.112.5.4.el10uek.x86_64|ASSURED ASSURED ASSURED ASSURED ASSURED ASSURED
|3.10.0-1160.el7.x86_64|ASSURED ASSURED SUPPORTED SUPPORTED SUPPORTED SUPPORTED
|5.15.0-322.203.3.3.el8uek.x86_64|ASSURED ASSURED ASSURED ASSURED ASSURED ASSURED
TIERS
# v2/v3 below 1.2.0 are NOT-ASSURED on the AWS support statement only: their
# reason must say so and must NOT claim the ENAv3 attach failure, which the
# sources document for Nitro v4 (ENAv3) alone; v4 keeps the ENAv3 reason.
old_tiers="$(
  # shellcheck source=/dev/null
  . "${MAIN}" >/dev/null 2>&1
  nitro_assurance_tiers 1.1.2 4.1.12-124.48.6.el6uek.x86_64
)"
old_v2="$(printf '%s\n' "${old_tiers}" | grep '^v2|' || true)"
old_v4="$(printf '%s\n' "${old_tiers}" | grep '^v4|' || true)"
assert_match "${old_v2}" '^v2\|NOT-ASSURED \(driver <1\.2\.0: unsupported per AWS Nitro requirements for all pre-v5 Nitro' "nitro tiers: v2 below 1.2.0 cites the AWS support statement"
assert_eq "" "$(printf '%s' "${old_v2}" | grep -o 'ENAv3 ENI attach fails' || true)" "nitro tiers: v2 reason does not claim the ENAv3 attach failure"
assert_match "${old_v4}" '^v4\|NOT-ASSURED \(driver <1\.2\.0: ENAv3 ENI attach fails' "nitro tiers: v4 below 1.2.0 keeps the documented ENAv3 attach failure"
fam="$(
  # shellcheck source=/dev/null
  . "${MAIN}" >/dev/null 2>&1
  for g in v2 v3 v4 v5 v6 v7; do printf '%s=%s\n' "${g}" "$(nitro_family_examples "${g}")"; done
)"
assert_match "${fam}" 'v7=e.g. \(no x86-64 type yet; P7-VeraRubin and C9gn are arm64\)' "nitro families: v7 carries the no-x86-64-yet note (its only types are arm64)"
assert_match "${fam}" 'v5=e.g. I7ie P5en Trn2' "nitro families: v5 lists Trn2 (Trainium hosts are Intel x86-64)"
assert_match "${fam}" 'v6=e.g. M8i C8i R8i M8a C8a R8a X8i T8i' "nitro families: v6 includes X8i and T8i"
assert_match "${fam}" 'v4=e.g. M6i M7i C6i C7i R6i R7i I4i I7i' "nitro families: v4 includes I7i"
# No arm64 family may be offered as an example for an x86-64 AMI: Graviton
# names carry a 'g' right after the generation digit (M8g, C7gn, I8ge, Hpc7g,
# C9gn ...), and NVIDIA Grace/Vera hosts are P6e-GB200 / P*-VeraRubin. The v7
# line names two arm64 types only inside its "no x86-64 type yet" note.
arm="$(printf '%s\n' "${fam}" | sed 's/(no x86-64 type yet;[^)]*)//' | grep -oE '\b[A-Z][a-z]*[0-9]+g[a-z]*\b|GB200|VeraRubin' || true)"
assert_eq "" "${arm}" "nitro families: no arm64 (Graviton / Grace / Vera) family in any example list"

t_done
