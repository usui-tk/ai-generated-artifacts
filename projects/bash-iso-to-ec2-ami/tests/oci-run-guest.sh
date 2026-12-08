#!/usr/bin/env bash
# Purpose: Run the official repository and guest component checks in digest-pinned OCI images.
# Prerequisites: Bash, coreutils, jq, and local Podman with access to the official distribution repositories.
# Usage examples: tests/oci-run-guest.sh --pull --out /var/tmp/isoami-guest-results
# Known limitations: UEFI, Nitro, and in-guest service activity require a booted VM and separate acceptance.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
umask 077

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
project=$(cd -- "$here/.." && pwd -P)
lock=$here/oci-lock-guest-images.json
output=''
mode=components
pull=false
allow_unqualified=false
duration=2700
profiles=()
usage() {
    cat <<'EOF'
Usage: tests/oci-run-guest.sh [--profile ID ...] --out DIR [--pull] [--timeout SECONDS]
                             [--metadata-only] [--allow-unqualified-host]
       tests/oci-run-guest.sh --list

The default selects official Azure Linux 4 and Oracle Linux 10 OCI images.
Package installation and source artifact retrieval require access to the vendor endpoints.
--pull acquires missing digest-pinned OCI images. --metadata-only checks repository resolution.
Exit 0 passes the selected checks on a qualified host. Exit 1 reports failed checks,
exit 2 reports invalid arguments, and exit 3 reports a blocker or unqualified host.
EOF
}
die() { printf '%s\n' "$*" >&2; usage >&2; exit 2; }
command -v jq >/dev/null || die 'jq is required'
if [[ $# == 1 && $1 == --list ]]; then
    exec jq -er '.images | to_entries[] | [.key,.value.image] | @tsv' "$lock"
fi
while (( $# )); do
    case "$1" in
        --out|--profile|--timeout)
            (( $# >= 2 )) || die "$1 requires a value"
            case "$1" in
                --out) output=$2 ;;
                --profile) profiles+=("$2") ;;
                --timeout) duration=$2 ;;
            esac
            shift 2 ;;
        --metadata-only) mode=metadata; shift ;;
        --allow-unqualified-host) allow_unqualified=true; shift ;;
        --pull) pull=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[[ -n $output && $duration =~ ^[1-9][0-9]{0,4}$ ]] || die 'external --out and valid --timeout are required'
jq -e '.schema == 1 and .architecture == "linux/amd64" and
       (.images | type == "object" and length > 0) and
       (.images | all(.[]; (.image | type == "string" and test("^[a-z0-9./_-]+@sha256:[a-f0-9]{64}$"))))' \
    "$lock" >/dev/null || die 'invalid guest OCI image lock'
if (( ! ${#profiles[@]} )); then mapfile -t profiles < <(jq -r '.images | keys[]' "$lock"); fi
for profile in "${profiles[@]}"; do
    if [[ ! $profile =~ ^[a-z][a-z0-9-]+/[0-9]+(\.[0-9]+)?$ ]] ||
        ! jq -e --arg profile "$profile" '.images[$profile]' "$lock" >/dev/null; then
        die "unknown profile: $profile"
    fi
done
output=$(realpath -m -- "$output")
[[ $output != "$project" && $output != "$project/"* ]] || die 'output must be outside the source checkout'
mkdir -p -- "$output"
report=$(mktemp -d -- "$output/guest.XXXXXXXX")
stage=$(mktemp -d)
active_container=''
mkdir -m 0700 -- "$stage/hooks"
podman=(podman --remote=false --default-mounts-file /dev/null --hooks-dir "$stage/hooks")
cleanup() {
    if [[ -n $active_container ]]; then
        timeout 20 "${podman[@]}" rm --force --ignore "$active_container" >> "$report/cleanup.log" 2>&1 || :
    fi
    rm -rf -- "$stage"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

arch=$(uname -m)
selinux=$(getenforce 2>/dev/null || true)
selinux=${selinux:-Unavailable}
qualified=false
host_blocker=''
engine=''
if [[ $arch != x86_64 ]]; then
    host_blocker='x86_64 host required'
elif ! command -v podman >/dev/null; then
    host_blocker='local Podman is missing'
elif ! engine=$(timeout 20 "${podman[@]}" info --format '{{.Host.Security.SELinuxEnabled}}' 2>"$report/podman.log"); then
    host_blocker='local Podman runtime unavailable'
elif [[ $EUID == 0 && $selinux == Enforcing && $engine == true ]]; then
    qualified=true
elif ! $allow_unqualified; then
    host_blocker='root with host SELinux Enforcing and SELinux-enabled local Podman required'
fi

printf '{"auths":{}}\n' > "$stage/auth.json"
if [[ -z $host_blocker ]]; then
    # Stage source-only inputs. Podman can label this copy without relabeling the checkout.
    source_files=(tests/oci-run-guest-case.sh guest/ena.sh guest/oci-rpm-policy.sh guest/oci-rpm-install.sh)
    if [[ $mode == components ]]; then
        source_files+=(guest/install-aws-tools.sh lib/aws-cli.sh guest/aws-cli-proof.sh tools/install-awscli-zip.sh
            config/aws-cli-zip.lock.json config/aws-cli-signing-key.asc config/aws-ssm-agent-signing-key.asc
            config/ena-source.lock.json guest/install-ssm-agent.sh)
    fi
    for profile in "${profiles[@]}"; do
        path=profiles/${profile/\//-}
        planned=$(bash "$project/guest/oci-rpm-policy.sh" plan "$project/$path/oci-rpm-policy.json" \
            "$project/$path/oci-rpms.tsv" "$profile") || die "invalid official OCI RPM inputs for $profile"
        [[ $(jq -er '.image' <<< "$planned") == "$(jq -er --arg profile "$profile" '.images[$profile].image' "$lock")" ]] ||
            die "official OCI image and RPM inventory locks disagree for $profile"
        source_files+=("$path/oci-rpm-policy.json" "$path/oci-rpms.tsv")
        case "$profile" in
            azure-linux/4.0)
                source_files+=("$path/azure-linux-base.repo" "$path/azure-linux-4-signing-key.asc")
                if [[ $mode == components ]]; then
                    source_files+=("$path/guest.json" "$path/packages.txt" "$path/install-repository-packages.sh")
                fi ;;
            oracle-linux/10)
                source_files+=("$path/oracle-linux-10.repo")
                if [[ $mode == components ]]; then
                    source_files+=("$path/guest.json" "$path/install-uek.sh")
                fi ;;
        esac
    done
    for path in "${source_files[@]}"; do install -D -m 0644 -- "$project/$path" "$stage/project/$path"; done
    (cd -- "$stage/project" && sha256sum -- "${source_files[@]}") > "$report/source.sha256"
fi

case_result() {
    local profile=$1 case_dir=$2 image=$3 status=$4 reason=$5 image_id=${6:-}
    jq -n --arg profile "$profile" --arg image "$image" --arg status "$status" --arg reason "$reason" \
        --arg image_id "$image_id" --arg mode "$mode" '{
            profile:$profile,image:$image,mode:$mode,status:$status,reason:$reason,
            image_id:(if $image_id == "" then null else $image_id end),
            uefi_boot_checked:false,guest_kernel_loaded:false,aws_managed_node_checked:false
        }' > "$case_dir/result.json"
}
run_case() {
    local profile=$1 case_dir image image_id rc=0
    case_dir=$report/${profile/\//-}
    image=$(jq -er --arg profile "$profile" '.images[$profile].image' "$lock")
    mkdir -- "$case_dir"
    : > "$case_dir/case.log"
    if [[ -n $host_blocker ]]; then
        printf '%s\n' "$host_blocker" > "$case_dir/case.log"
        case_result "$profile" "$case_dir" "$image" blocked "$host_blocker"
        return
    fi
    if ! "${podman[@]}" image exists "$image" && { ! $pull || ! timeout 300 "${podman[@]}" pull \
        --authfile "$stage/auth.json" --platform linux/amd64 "$image" >> "$case_dir/case.log" 2>&1; }; then
        case_result "$profile" "$case_dir" "$image" blocked 'locked image unavailable'
        return
    fi
    if ! image_id=$("${podman[@]}" image inspect --format '{{.Id}}' "$image" 2>> "$case_dir/case.log") ||
        [[ ! $image_id =~ ^(sha256:)?[a-f0-9]{64}$ ]]; then
        case_result "$profile" "$case_dir" "$image" blocked 'could not record image ID'
        return
    fi
    active_container="isoami-guest-${report##*.}-${profile/\//-}"
    timeout --kill-after=20 "${duration}s" "${podman[@]}" run --rm --name "$active_container" \
        --network=bridge --pull=never --http-proxy=false --pid=private --ipc=private --uts=private \
        --security-opt=no-new-privileges --cap-drop=NET_RAW --cap-drop=SYS_MODULE --systemd=false \
        --user=0 --unsetenv-all --image-volume=ignore --entrypoint /bin/bash \
        --env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        --env AWS_EC2_METADATA_DISABLED=true --volume "$stage/project:/project:ro,Z" \
        --volume "$case_dir:/out:rw,Z" \
        "$image" /project/tests/oci-run-guest-case.sh "$profile" "$mode" >> "$case_dir/case.log" 2>&1 || rc=$?
    if [[ $rc != 0 ]]; then
        timeout 20 "${podman[@]}" rm --force --ignore "$active_container" >> "$report/cleanup.log" 2>&1 || :
    fi
    active_container=''
    case "$rc" in
        0)
            if [[ $mode == metadata && -s $case_dir/packages.tsv && -s $case_dir/oci-source-rpms.tsv ]]; then
                case_result "$profile" "$case_dir" "$image" pass 'official repository metadata checks completed' "$image_id"
            elif [[ $mode == components && -s $case_dir/packages.tsv && -s $case_dir/repository-install.json &&
                -s $case_dir/oci-source-rpms.tsv && -s $case_dir/oci-rpm-install.json &&
                -s $case_dir/ena.json && -s $case_dir/aws-cli.txt && -s $case_dir/ssm-version.txt ]]; then
                case_result "$profile" "$case_dir" "$image" pass 'official repositories, ENA and AWS guest tool checks completed' "$image_id"
            else
                case_result "$profile" "$case_dir" "$image" fail 'required evidence missing' "$image_id"
            fi ;;
        3|124|125|126|127|137)
            case_result "$profile" "$case_dir" "$image" blocked "repository, container, or timeout error ($rc)" "$image_id" ;;
        *) case_result "$profile" "$case_dir" "$image" fail "guest component check failed ($rc)" "$image_id" ;;
    esac
}

declare -A completed=()
reports=()
for profile in "${profiles[@]}"; do
    [[ ! ${completed[$profile]+yes} ]] || continue
    completed[$profile]=1
    run_case "$profile"
    reports+=("$report/${profile/\//-}/result.json")
done
jq -s --arg mode "$mode" --arg selinux "$selinux" --argjson qualified "$qualified" '
    {schema:1,stage:"oci-guest",mode:$mode,host_selinux:$selinux,qualified_host:$qualified,cases:.,
     summary:{pass:map(select(.status=="pass"))|length,fail:map(select(.status=="fail"))|length,
              blocked:map(select(.status=="blocked"))|length}}
' "${reports[@]}" > "$report/result.json"
printf '%s\n' "$report/result.json"
if jq -e '.summary.fail > 0' "$report/result.json" >/dev/null; then exit 1; fi
if ! $qualified || jq -e '.summary.blocked > 0' "$report/result.json" >/dev/null; then exit 3; fi
