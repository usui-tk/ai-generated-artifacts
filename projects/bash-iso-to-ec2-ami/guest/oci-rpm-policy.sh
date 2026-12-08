#!/usr/bin/env bash

# Purpose: Plan, resolve, and verify RPM requirements from a locked official OCI inventory.
# Prerequisites: Bash 4.4+, jq, coreutils, and a native RPM implementation with Lua.
# Usage examples: oci-rpm-policy.sh plan POLICY INVENTORY PROFILE_ID
# Known limitations: The policy selects x86_64/noarch packages for an x86_64 RPM guest.
# AI generation info: OpenAI Codex, 2026-12-08.

set -euo pipefail
export LC_ALL=C

fail() { printf 'oci-rpm-policy: %s\n' "$*" >&2; exit 1; }

input_file() {
    [[ -f $1 && -r $1 && -s $1 && ! -L $1 ]] || fail "expected a nonempty regular input file: $1"
}

digest() {
    local checksum
    checksum=$(sha256sum < "$1") || fail "cannot hash $1"
    printf '%s\n' "${checksum%% *}"
}

# The dollar expressions belong to jq.
# shellcheck disable=SC2016
readonly jq_rpm='
    def rpm_name: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._+_-]*$");
    def rpm_part: type == "string" and test("^[A-Za-z0-9._+~^]+$");
    def target: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._+_-]*[.](x86_64|noarch)$");
    def repo_id: type == "string" and test("^[a-z][a-z0-9._-]*$");
    def checksum: type == "string" and test("^[a-f0-9]{64}$");
    def manifest_image:
        type == "string" and test("^[a-z0-9.-]+(/[a-z0-9._-]+)+@sha256:[a-f0-9]{64}$");
    def guest_id: type == "string" and test("^[a-z][a-z0-9-]+/[0-9]+([.][0-9]+)?$");
    def as_nevra: "\(.name)-\(.epoch):\(.version)-\(.release).\(.arch)";
    def rpm_row($kind):
        split("\t") as $fields
        | if ($fields | length) != (if $kind == "repository" then 6 else 5 end)
            then error("unexpected " + $kind + " column count") else . end
        | $fields as [$name, $epoch, $version, $release, $arch, $repo]
        | if ($name | rpm_name) and ($version | rpm_part) and ($release | rpm_part)
             and ($epoch | test("^([0-9]{1,10}|[(]none[)])$"))
             and (($epoch | if . == "(none)" then 0 else tonumber end) <= 4294967295)
             and ($arch | test("^([A-Za-z0-9_]+|[(]none[)])$"))
             and (($arch == "(none)") == ($name == "gpg-pubkey"))
             and ($kind != "repository" or ($repo | repo_id))
            then {name:$name, epoch:(if $epoch == "(none)" then 0 else $epoch | tonumber end),
                  version:$version, release:$release, arch:$arch}
                 | . + {identity:(.name + "." + .arch), nevra:as_nevra}
                 | if $kind == "repository" then . + {repo:$repo} else . end
            else error("invalid " + $kind + " RPM row: " + $name) end;
    def parse_rows($kind):
        if endswith("\n") then rtrimstr("\n") else error("RPM table must end with a newline") end
        | split("\n") | map(rpm_row($kind))
        | if length == 0 or length != (unique | length) then error("empty or duplicate RPM records") else . end;
    def selected_plan:
        .schema == 1 and (.profile_id | guest_id) and (.image | manifest_image)
        and (.inventory_sha256 | checksum) and (.policy_sha256 | checksum)
        and (.repositories | type == "array" and length > 0 and length == (unique | length) and all(.[]; repo_id))
        and (.requests | type == "array" and length > 0 and . == unique and all(.[]; target))
        and (.decisions | type == "array" and length > 0
            and all(.[];
                (.source.name | rpm_name) and (.source.version | rpm_part) and (.source.release | rpm_part)
                and (.source.epoch | type == "number" and . == floor and . >= 0 and . <= 4294967295)
                and (.source.nevra == (.source | as_nevra))
                and (.source.identity == (.source.name + "." + .source.arch))
                and (if .action == "include" then (.target | target) and .target == .source.identity and .reason == null
                     elif .action == "map" then (.target | target) and .target != .source.identity
                         and (.reason | type == "string" and length > 0)
                     elif .action == "exclude" then .target == null and (.reason | type == "string" and length > 0)
                     else false end)))
        and .requests == ([.decisions[].target | select(. != null)] | unique);
'

plan() {
    local policy=$1 inventory=$2 profile=$3
    input_file "$policy"
    input_file "$inventory"

    jq -ne --slurpfile policy "$policy" --rawfile table "$inventory" --arg profile "$profile" \
        --arg inventory_sha256 "$(digest "$inventory")" --arg policy_sha256 "$(digest "$policy")" "$jq_rpm"'
        ($table | parse_rows("inventory")) as $rows
        | if ($policy | length) != 1 then error("expected exactly one RPM policy") else $policy[0] end
        | . as $policy
        | if .schema != 1 or .profile_id != $profile or (.profile_id | guest_id | not)
             or (.image | manifest_image | not) or .inventory_sha256 != $inventory_sha256
             or .inventory_rows != ($rows | length)
             or (.repositories | type != "array" or length == 0 or length != (unique | length) or any(.[]; repo_id | not))
             or (.overrides | type != "array"
                 or any(.[]; (.name | rpm_name | not) or (.arch != "noarch" and .arch != "x86_64")
                     or (.name == "gpg-pubkey") or (.reason | type != "string" or length == 0)
                     or (if .action == "map" then (.target | target | not) or .target == (.name + "." + .arch)
                         elif .action == "exclude" then .target != null
                         else true end)))
            then error("invalid OCI RPM policy, guest profile, or inventory lock") else . end
        | if any($rows[]; .arch != "(none)" and .arch != "x86_64" and .arch != "noarch")
              or ([$rows[] | select(.name != "gpg-pubkey") | .identity] | length != (unique | length))
            then error("unsupported architecture or duplicate OCI package identity") else . end
        | if ($policy.overrides | map(.name + "." + .arch) | length != (unique | length))
             or any($policy.overrides[]; (.name + "." + .arch) as $identity
                 | all($rows[]; .identity != $identity))
            then error("duplicate or unmatched OCI RPM policy override") else . end
        | [$rows[] | . as $row
            | first($policy.overrides[] | select((.name + "." + .arch) == $row.identity)) // null
            | if . != null then {source:$row, action, target, reason}
                elif $row.name == "gpg-pubkey"
                    then {source:$row, action:"exclude", target:null, reason:"RPM key record; trust comes from guest profile"}
                else {source:$row, action:"include", target:$row.identity, reason:null} end] as $decisions
        | {schema:1, profile_id:$profile, image:$policy.image, $inventory_sha256, $policy_sha256,
           repositories:$policy.repositories, requests:([$decisions[].target | select(. != null)] | unique), $decisions}
        | if selected_plan then . else error("empty or invalid set of OCI package requests") end
    '
}

resolve() {
    local plan_file=$1 candidates=$2 resolved comparisons checked
    input_file "$plan_file"
    input_file "$candidates"
    resolved=$(jq -ne --slurpfile plan "$plan_file" --rawfile table "$candidates" "$jq_rpm"'
        ($table | parse_rows("repository")) as $rows
        | if ($plan | length) == 1 and ($plan[0] | selected_plan) then $plan[0] else error("invalid OCI RPM plan") end
        | . as $plan
        | if any($rows[]; .identity as $identity | .repo as $repo
                 | ($plan.requests | index($identity)) == null or ($plan.repositories | index($repo)) == null)
             then error("official repository query returned an unexpected RPM identity or repository") else . end
        | [$plan.requests[] | . as $identity | [$rows[] | select(.identity == $identity)] as $found
            | if ($found | length) == 0 then error("missing required OCI RPM: " + $identity)
                elif ($found | map(.nevra) | unique | length) != 1
                    then error("ambiguous latest official candidates for " + $identity)
                else ($found[0] | del(.repo)) + {repositories:($found | map(.repo) | unique)} end] as $packages
        | . + {$packages}
    ') || fail 'could not resolve the OCI package requirements from the official repositories'

    comparisons=$(jq -r '
        .packages[] as $candidate | .decisions[]
        | select(.action == "include" and .target == $candidate.identity)
        | [$candidate.identity, .source.epoch, .source.version, .source.release,
           $candidate.epoch, $candidate.version, $candidate.release] | @tsv
    ' <<< "$resolved") || fail 'could not compare official RPM versions'
    if [[ -n $comparisons ]]; then
        checked=$(rpm --eval '%{lua:
        for line in io.lines() do
            local name,e,v,r,ce,cv,cr=line:match("^(%S+)\t(%d+)\t(%S+)\t(%S+)\t(%d+)\t(%S+)\t(%S+)$")
            if not name then error("invalid RPM version comparison input") end
            local version=rpm.vercmp(cv,v)
            if tonumber(ce)<tonumber(e) or (ce==e and (version<0 or (version==0 and rpm.vercmp(cr,r)<0))) then
                error("official RPM candidate is older than the OCI package: "..name)
            end
        end
        print("verified")
    }' <<< "$comparisons") || fail 'official RPM versions failed comparison'
        [[ $checked == verified ]] || fail 'native RPM version check did not complete'
    fi
    printf '%s\n' "$resolved"
}

verify() {
    local resolved=$1 installed=$2
    input_file "$resolved"
    input_file "$installed"
    jq -ne --slurpfile plan "$resolved" --rawfile table "$installed" --arg resolved_sha256 "$(digest "$resolved")" "$jq_rpm"'
        ($table | parse_rows("installed")) as $rows
        | if ($plan | length) == 1 and ($plan[0] | selected_plan)
            then $plan[0] else error("invalid resolved OCI RPM plan") end
        | . as $plan
        | if (.packages | type != "array" or map(.identity) != $plan.requests
                or any(.[];
                    .identity != (.name + "." + .arch) or .nevra != as_nevra
                    or (.repositories | type != "array" or length == 0 or . != unique
                        or any(.[]; . as $repo | ($plan.repositories | index($repo)) == null))))
            then error("invalid resolved OCI package identities") else . end
        | [.packages[] | .nevra as $nevra | select(all($rows[]; .nevra != $nevra)) | $nevra] as $missing
        | if ($missing | length) != 0
            then error("required resolved RPMs are not installed: " + ($missing | join(", "))) else . end
        | if any(.decisions[]; . as $decision
                 | .action != "include" and .source.name != "gpg-pubkey"
                   and any($rows[]; .identity == $decision.source.identity))
            then error("mapped or excluded container RPM is installed") else . end
        | {schema, profile_id, image, inventory_sha256, policy_sha256, $resolved_sha256, repositories,
           counts:{inventory:(.decisions | length), include:([.decisions[] | select(.action == "include")] | length),
                   map:([.decisions[] | select(.action == "map")] | length),
                   exclude:([.decisions[] | select(.action == "exclude")] | length), installed:(.packages | length)},
           resolved:.packages, decisions}
    '
}

case ${1:-} in
    plan)
        (( $# == 4 )) || fail 'usage: plan POLICY INVENTORY PROFILE_ID'
        plan "$2" "$3" "$4"
        ;;
    resolve)
        (( $# == 3 )) || fail 'usage: resolve PLAN REPOQUERY_TSV'
        resolve "$2" "$3"
        ;;
    verify)
        (( $# == 3 )) || fail 'usage: verify RESOLVED INSTALLED_TSV'
        verify "$2" "$3"
        ;;
    *) fail 'expected plan, resolve, or verify' ;;
esac
