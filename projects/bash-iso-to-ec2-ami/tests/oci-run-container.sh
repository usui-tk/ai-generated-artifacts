#!/usr/bin/env bash
# Purpose: Run the project's digest-pinned OCI test matrix and record results.
# Prerequisites: Bash, Python 3, jq, GnuPG, local Podman, and admitted case fixtures.
# Usage examples: ./tests/oci-run-container.sh --fixtures /var/tmp/isoami-fixtures --out /var/tmp/isoami-oci
# Known limitations: Qualification requires x86_64, root, and SELinux Enforcing.
# AI generation info: OpenAI Codex, 2026-12-07.

set -euo pipefail
umask 077

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
project=$(cd -- "$here/.." && pwd -P)
matrix="$here/oci_tool_matrix.py"
selected=()
fixtures=''
output=''
pull=false
allow_unqualified=false
case_timeout=1800
all_cases=false
updates_only=false
retain_ena_bundle=false
ledger=''

usage() {
    cat <<'EOF'
Usage: tests/oci-run-container.sh --fixtures DIR --out DIR [--case NAME ... | --all]
       [--pull] [--timeout SECONDS] [--allow-unqualified-host] [--ledger FILE] [--updates-only]
       [--retain-ena-bundle]
       tests/oci-run-container.sh --list | --check

The default runs all admitted cases using locally cached base images.
--all also emits blocked results for catalogued candidates without verified inputs.
--updates-only uses the ledger to reuse qualified results for identical inputs and host.
--retain-ena-bundle retains verified ENA artifacts for independent inspection.
--pull acquires missing digest-pinned images. Build and case execution stay offline.
Default qualification requires local Podman, x86_64, root and SELinux Enforcing.
--allow-unqualified-host records a non-qualifying engineering run.
Exit codes: 0 all cases pass on a qualified host, 1 some fail, 2 CLI error,
            3 some are blocked or host qualification did not pass.
EOF
}

usage_error() { printf '%s\n' "$*" >&2; usage >&2; exit 2; }

if [[ $# == 1 && ( $1 == --list || $1 == --check ) ]]; then
    exec python3 "$matrix" "${1#--}"
fi

while (( $# )); do
    case "$1" in
        --fixtures|--out|--case|--timeout|--ledger)
            (( $# >= 2 )) || usage_error "$1 requires a value"
            case "$1" in
                --fixtures) fixtures=$2 ;;
                --out) output=$2 ;;
                --case) selected+=("$2") ;;
                --timeout) case_timeout=$2 ;;
                --ledger) ledger=$2 ;;
            esac
            shift 2
            ;;
        --pull) pull=true; shift ;;
        --all) all_cases=true; shift ;;
        --updates-only) updates_only=true; shift ;;
        --retain-ena-bundle) retain_ena_bundle=true; shift ;;
        --allow-unqualified-host) allow_unqualified=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage_error "unknown argument: $1" ;;
    esac
done

[[ -n $fixtures && -n $output ]] || usage_error '--fixtures and --out are required'
[[ $case_timeout =~ ^[1-9][0-9]{0,4}$ ]] || usage_error '--timeout must be 1 to 99999 seconds'
command -v jq >/dev/null || usage_error 'jq is required to write the test report'
command -v python3 >/dev/null || usage_error 'python3 is required for the test inventory'
if $updates_only && [[ -z $ledger ]]; then usage_error '--updates-only requires --ledger'; fi
if $all_cases && (( ${#selected[@]} )); then usage_error '--all and --case cannot be combined'; fi
inventory=$(python3 "$matrix" list)
active_count=$(jq -er '[.cases[] | select(.state == "active")] | length' <<< "$inventory")
if (( ! ${#selected[@]} )); then
    mapfile -t selected < <(jq -r --argjson all "$all_cases" '.cases[] | select($all or .state == "active") | .id' <<< "$inventory")
fi
for name in "${selected[@]}"; do
    jq -e --arg name "$name" '.cases | any(.id == $name)' <<< "$inventory" >/dev/null ||
        usage_error "unknown case: $name"
done
mkdir -p -- "$output"
report_dir=$(mktemp -d -- "$output/run.XXXXXX")
stage=$(mktemp -d -- /tmp/isoami-oci.XXXXXX)
run_id=$(printf '%s' "${stage##*.}" | od -An -tx1 | tr -d '[:space:]')
mkdir -- "$stage/hooks"
podman_cmd=(podman --remote=false --default-mounts-file /dev/null --hooks-dir "$stage/hooks")
active_cid_file=''
declare -A test_images=()
declare -A test_image_ids=()
remove_case_container() {
    local id
    if [[ -n $active_cid_file && -r $active_cid_file ]]; then
        id=$(< "$active_cid_file")
    else
        return 0
    fi
    if [[ $id =~ ^[a-f0-9]{64}$ ]]; then
        timeout 30 "${podman_cmd[@]}" rm --force --ignore "$id" >> "$report_dir/cleanup.log" 2>&1 || true
    fi
}
cleanup() {
    local tag
    remove_case_container
    for tag in "${test_images[@]}"; do
        if timeout 30 "${podman_cmd[@]}" image exists "$tag"; then
            timeout 30 "${podman_cmd[@]}" image rm "$tag" >> "$report_dir/cleanup.log" 2>&1 || true
        fi
    done
    rm -rf -- "$stage"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

uid=$(id -u)
arch=$(uname -m)
selinux=Unavailable
if command -v getenforce >/dev/null; then
    selinux=$(getenforce || printf Unknown)
elif [[ -r /sys/fs/selinux/enforce ]]; then
    read -r enforce < /sys/fs/selinux/enforce
    case "$enforce" in 1) selinux=Enforcing ;; 0) selinux=Permissive ;; esac
fi
host_qualified=false
if [[ $arch == x86_64 && $uid == 0 && $selinux == Enforcing ]]; then host_qualified=true; fi
host_blocker=''
podman_version=''
engine_selinux=''
if [[ $arch != x86_64 ]]; then
    host_blocker="x86_64 required, found $arch"
elif ! $host_qualified && ! $allow_unqualified; then
    host_blocker='root and SELinux Enforcing are required for host qualification'
elif ! command -v podman >/dev/null; then
    host_blocker='local Podman is missing'
elif ! podman_version=$("${podman_cmd[@]}" --version 2> "$report_dir/podman.log"); then
    host_blocker='local Podman cannot disable default secret mounts and OCI hooks'
elif ! command -v python3 >/dev/null || ! command -v gpg >/dev/null; then
    host_blocker='python3 and gpg are required to validate and stage fixture files'
elif ! engine_selinux=$(timeout 30 "${podman_cmd[@]}" info --format '{{.Host.Security.SELinuxEnabled}}' 2>> "$report_dir/podman.log"); then
    host_blocker='local Podman engine is unavailable; see podman.log'
elif $host_qualified && [[ $engine_selinux != true ]]; then
    host_qualified=false
    if ! $allow_unqualified; then host_blocker='Podman does not report SELinux-enabled isolation'; fi
fi

write_case() {
    local name=$1 status=$2 reason=$3 base=$4 fixture_lock=$5 image_id=${6:-} reused_from=${7:-} identity
    identity=$(jq -er --arg name "$name" '.cases[$name].identity' "$report_dir/matrix.snapshot.json")
    jq -n --arg name "$name" --arg status "$status" --arg reason "$reason" \
        --arg base "$base" --arg fixture_lock "$fixture_lock" --arg image_id "$image_id" \
        --arg log "$name/case.log" --arg reused_from "$reused_from" --arg identity "$identity" \
        'def optional: if length == 0 then null else . end;
         {case:$name, stage:"oci", status:$status, reason:$reason, base_image:($base|optional),
          identity:$identity, test_image_id:($image_id|optional), reused_from:($reused_from|optional),
          fixture_lock_sha256:($fixture_lock|optional), log:$log}' \
        > "$report_dir/$name/result.json"
}

mkdir -- "$stage/context"
printf '{"auths":{}}\n' > "$stage/auth.json"
mapfile -t inputs < <(jq -r '.source_files[]' <<< "$inventory")
for input in "${inputs[@]}"; do
    install -D -m 0644 -- "$project/$input" "$stage/project/$input"
done
(cd -- "$stage/project" && sha256sum -- "${inputs[@]}") > "$report_dir/source.sha256"
python3 "$matrix" prepare "$report_dir" --staged-project "$stage/project"
if [[ -n $host_blocker ]]; then host_qualified=false; fi
os_release=$(sha256sum /etc/os-release 2>/dev/null || true)
jq -n --arg arch "$arch" --arg selinux "$selinux" --arg podman "$podman_version" \
    --arg engine_selinux "$engine_selinux" --arg kernel "$(uname -r)" --arg os_release "${os_release%% *}" \
    --argjson uid "$uid" --argjson qualified "$host_qualified" \
    '{architecture:$arch, uid:$uid, selinux:$selinux, podman:$podman, kernel:$kernel,
      os_release_sha256:$os_release, podman_selinux_enabled:($engine_selinux=="true"), qualified:$qualified}' \
    > "$report_dir/host.json"

run_case() {
    local name=$1 image_family containerfile base key_fingerprint log lock_file lock_fingerprint primary tag image_id
    local rc evidence expected_evidence expected_lock empty_work row reason prior
    row=$(jq -cer --arg name "$name" '.cases[$name]' "$report_dir/matrix.snapshot.json")
    mkdir -p -- "$report_dir/$name"
    log=$report_dir/$name/case.log
    : > "$log"
    if [[ $(jq -r .state <<< "$row") == candidate ]]; then
        reason=$(jq -er .block_reason <<< "$row")
        printf '%s\n' "$reason" >> "$log"
        write_case "$name" blocked "$reason" '' ''
        return
    fi
    IFS=$'\t' read -r base containerfile key_fingerprint expected_evidence expected_lock \
        < <(jq -r '[.base_image,.containerfile,.vendor_fingerprint,.evidence,.fixture_manifest_sha256] | @tsv' <<< "$row")
    image_family=${containerfile#oci-image-}
    image_family=${image_family%.containerfile}
    if [[ -n $host_blocker ]]; then
        printf '%s\n' "$host_blocker" >> "$log"
        write_case "$name" blocked "$host_blocker" "$base" ''
        return
    fi
    if $updates_only && ! { $retain_ena_bundle && [[ $expected_evidence == ena.json ]]; }; then
        prior=$(python3 "$matrix" reuse --ledger "$ledger" "$report_dir" "$name")
        if [[ -n $prior ]]; then
            printf 'Reused qualified observation %s\n' "$prior" >> "$log"
            write_case "$name" reused 'identical admitted inputs and qualified host' "$base" "$expected_lock" '' "$prior"
            return
        fi
    fi
    mkdir -- "$stage/$name"
    empty_work=$stage/$name
    if ! python3 "$stage/project/tests/oci_tool_stage_fixtures.py" "$name" "$fixtures/$name" "$empty_work/fixtures" >> "$log" 2>&1; then
        write_case "$name" blocked 'fixture is missing or does not match its lock' "$base" ''
        return
    fi
    lock_file=$empty_work/fixtures/SHA256SUMS
    read -r lock_fingerprint _ < <(sha256sum -- "$lock_file")
    cp -- "$lock_file" "$report_dir/$name/SHA256SUMS"
    if [[ $lock_fingerprint != "$expected_lock" ]]; then
        write_case "$name" blocked 'supplied fixture manifest does not match the admitted version' "$base" "$lock_fingerprint"
        return
    fi
    mkdir -- "$empty_work/gnupg"
    if ! primary=$(gpg --batch --no-options --homedir "$empty_work/gnupg" --with-colons --show-keys \
        "$empty_work/fixtures/vendor-rpm-key.asc" 2>> "$log" |
        awk -F: '$1=="pub" {primary=1; next} $1=="fpr" && primary {print $10; primary=0}') ||
        [[ $primary != "$key_fingerprint" ]]; then
        write_case "$name" fail 'vendor RPM signing key fingerprint mismatch' "$base" "$lock_fingerprint"
        return
    fi

    tag=localhost/iso-ami-oci-$run_id-$image_family:run
    if ! "${podman_cmd[@]}" image exists "$tag"; then
        if ! "${podman_cmd[@]}" image exists "$base"; then
            if ! $pull || ! timeout 300 "${podman_cmd[@]}" pull --authfile "$stage/auth.json" \
                --platform linux/amd64 "$base" >> "$log" 2>&1; then
                write_case "$name" blocked 'digest-pinned base image unavailable in local Podman storage' "$base" "$lock_fingerprint"
                return
            fi
        fi
        test_images[$image_family]=$tag
        if ! timeout 300 "${podman_cmd[@]}" build --network=none --http-proxy=false --pull=never \
            --platform linux/amd64 --no-cache --force-rm --label "io.iso-ami.test-run=$run_id" \
            --tag "$tag" --file "$stage/project/tests/$containerfile" "$stage/context" >> "$log" 2>&1; then
            write_case "$name" blocked 'local OCI build failed' "$base" "$lock_fingerprint"
            return
        fi
        if ! image_id=$("${podman_cmd[@]}" image inspect --format '{{.Id}}' "$tag" 2>> "$log") ||
            [[ ! $image_id =~ ^(sha256:)?[a-f0-9]{64}$ ]]; then
            write_case "$name" blocked 'built OCI image ID could not be recorded' "$base" "$lock_fingerprint"
            return
        fi
        test_image_ids[$image_family]=$image_id
    fi
    image_id=${test_image_ids[$image_family]:-}
    if [[ -z $image_id ]]; then
        write_case "$name" blocked 'built OCI image ID is missing for this run' "$base" "$lock_fingerprint"
        return
    fi
    mkdir -- "$empty_work/out"
    active_cid_file=$empty_work/cid
    rc=0
    timeout --kill-after=30 "${case_timeout}s" "${podman_cmd[@]}" run --rm --name "iso-ami-oci-$run_id-$name" \
        --cidfile "$active_cid_file" \
        --label "io.iso-ami.test-run=$run_id" --network=none --pull=never --http-proxy=false \
        --pid=private --ipc=private --uts=private \
        --security-opt=no-new-privileges --cap-drop=NET_RAW --cap-drop=SYS_MODULE --systemd=false \
        --user=0 --unsetenv-all --image-volume=ignore \
        --env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        --env AWS_EC2_METADATA_DISABLED=true \
        --env "ISO_AMI_RETAIN_ENA_BUNDLE=$retain_ena_bundle" \
        --volume "$stage/project:/project:ro,Z" \
        --volume "$empty_work/fixtures:/fixtures:ro,Z" \
        --volume "$empty_work/out:/out:rw,Z" \
        "$tag" "$name" >> "$log" 2>&1 || rc=$?
    if [[ $rc != 0 ]]; then remove_case_container; fi
    active_cid_file=''
    for evidence in "$empty_work/out/$expected_evidence" "$empty_work/out/awscli-configure.txt" \
        "$empty_work/out/aws-cli-model.json" \
        "$empty_work/out/fixture-rpms.tsv" "$empty_work/out/installed-rpms.tsv"; do
        [[ -f $evidence && ! -L $evidence ]] || continue
        cp -- "$evidence" "$report_dir/$name/"
    done
    if [[ $rc == 0 && $expected_evidence == ena.json ]] && $retain_ena_bundle; then
        local bundle=$empty_work/out/ena-bundle
        if [[ ! -d $bundle || -L $bundle || -n $(find "$bundle" ! -type d ! -type f -print -quit) ]]; then
            write_case "$name" fail 'case did not produce a regular ENA verification bundle' "$base" "$lock_fingerprint" "$image_id"
            return
        fi
        cp -R -- "$bundle" "$report_dir/$name/"
    fi
    case "$rc" in
        0)
            if [[ -f $report_dir/$name/$expected_evidence ]] &&
                jq -e 'type == "object"' "$report_dir/$name/$expected_evidence" >/dev/null; then
                write_case "$name" pass 'completed offline case and collected evidence' "$base" "$lock_fingerprint" "$image_id"
            else
                write_case "$name" fail 'case exited without the required JSON evidence' "$base" "$lock_fingerprint" "$image_id"
            fi
            ;;
        3) write_case "$name" blocked 'offline fixture or prerequisites incomplete' "$base" "$lock_fingerprint" "$image_id" ;;
        124|125|126|127|137)
            write_case "$name" blocked "container startup, runtime or timeout error ($rc)" "$base" "$lock_fingerprint" "$image_id"
            ;;
        *) write_case "$name" fail "case checks failed ($rc)" "$base" "$lock_fingerprint" "$image_id" ;;
    esac
}

case_results=()
declare -A already_run=()
for name in "${selected[@]}"; do
    [[ ! ${already_run[$name]+yes} ]] || continue
    already_run[$name]=1
    run_case "$name"
    case_results+=("$report_dir/$name/result.json")
done

jq -s --slurpfile host "$report_dir/host.json" --arg completed_at "$(date -u +'%Y-%m-%dT%H:%M:%S.%NZ')" \
    --argjson active_count "$active_count" --argjson qualified "$host_qualified" \
    '{schema:2, stage:"oci", completed_at:$completed_at, host:$host[0], cases:.,
      summary:{selected:length, pass:map(select(.status=="pass"))|length,
               fail:map(select(.status=="fail"))|length,
               reused:map(select(.status=="reused"))|length,
               blocked:map(select(.status=="blocked"))|length},
      qualified_pass:($qualified and all(.[]; .status == "pass")),
      qualified_selection_satisfied:($qualified and all(.[]; .status == "pass" or .status == "reused")),
      full_matrix_qualified_pass:($qualified and length == $active_count and all(.[]; .status == "pass"))}' \
    "${case_results[@]}" > "$report_dir/result.json"
cleanup
trap - EXIT
python3 "$matrix" seal "$report_dir"
if [[ -n $ledger ]]; then
    python3 "$matrix" merge --ledger "$ledger" "$report_dir" > /dev/null
fi
printf '%s\n' "$report_dir/result.json"
if jq -e '.summary.fail > 0' "$report_dir/result.json" >/dev/null; then exit 1; fi
if ! jq -e '.qualified_selection_satisfied' "$report_dir/result.json" >/dev/null; then exit 3; fi
