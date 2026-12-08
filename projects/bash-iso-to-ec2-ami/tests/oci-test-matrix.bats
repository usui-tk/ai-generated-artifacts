#!/usr/bin/env bats
# Purpose: Exercise OCI inventory, evidence sealing, and ledger recovery.
# Prerequisites: Bash 4.4+, Bats-core 1.14.0, Python 3.9+, and jq.
# Usage examples: bats tests/oci-test-matrix.bats
# Known limitations: These tests use synthetic OCI evidence and local data.
# AI generation info: OpenAI Codex, 2026-12-07.

setup() {
    bats_require_minimum_version 1.14.0
    ledger="$BATS_TEST_TMPDIR/ledger.json"
    active_case=al2023-awscli
    host='{"qualified":true,"architecture":"x86_64","uid":0,"selinux":"Enforcing","podman":"podman version 5","podman_selinux_enabled":true,"kernel":"test"}'
    status=255 output='' stderr=''
    lines=()
}

matrix_call() {
    python3 "$BATS_TEST_DIRNAME/oci_tool_matrix.py" "$@"
}

mock_run() {
    local name=$1 second=$2 verdict=${3:-pass} sources=${4:-base}
    local fixture_host=${5:-$host} version=${6:-} reuse_id=${7:-}
    local directory="$BATS_TEST_TMPDIR/$name" case_dir row stamp
    case_dir="$directory/$active_case"
    mkdir -- "$directory" "$case_dir" || return
    printf '%s' "$sources" > "$directory/source.sha256" || return
    matrix_call prepare "$directory" || return
    row=$(jq -ec --arg id "$active_case" '.cases[$id]' "$directory/matrix.snapshot.json") || return

    printf '%s\n' "fixture $name" > "$case_dir/case.log" || return
    printf '%s\n' "$fixture_host" > "$directory/host.json" || return
    jq -n --argjson row "$row" --arg status "$verdict" --arg reuse "$reuse_id" '
        {case:$row.id,stage:"oci",status:$status,reason:"synthetic evidence",
         base_image:$row.base_image,identity:$row.identity,
         test_image_id:(if $status == "pass" then "sha256:" + ("a" * 64) else null end),
         reused_from:(if $reuse == "" then null else $reuse end),
         fixture_lock_sha256:$row.fixture_manifest_sha256,log:($row.id + "/case.log")}
    ' > "$case_dir/result.json" || return
    if [[ $verdict == pass ]]; then
        jq -er --arg id "$active_case" '
            .cases[$id] | to_entries | sort_by(.key)[] | "\(.value.sha256)  \(.key)"
        ' "$BATS_TEST_DIRNAME/oci-lock-fixtures.json" > "$case_dir/SHA256SUMS" || return
        jq -n --argjson row "$row" --arg version "$version" '
            {ready:true,v2:true,
             package_version:(if $version == "" then $row.version else $version end),
             package:$row.component_pins.package,terminal_owner:$row.component_pins.package}
        ' > "$case_dir/$(jq -er '.evidence' <<< "$row")" || return
        printf '%s\n' '{"ready":true,"requests_sent":false,"checked":24}' > "$case_dir/aws-cli-model.json" || return
    fi
    printf -v stamp '2026-12-07T04:00:%02d.000000000Z' "$second"
    jq -n --arg time "$stamp" --argjson host "$fixture_host" --slurpfile result "$case_dir/result.json" '
        {schema:2,stage:"oci",host:$host,completed_at:$time,cases:$result,
         summary:({selected:1,pass:0,fail:0,blocked:0,reused:0} + {($result[0].status):1})}
    ' > "$directory/result.json" || return
    printf '%s\n' "$directory"
}

function test_inventory_has_six_host_profiles_and_four_admitted_cases { #@test
    run --separate-stderr matrix_call check
    [[ $status == 0 ]]
    jq -e '. == {active:4,cases:9,valid:true}' <<< "$output"
    run --separate-stderr matrix_call list
    [[ $status == 0 ]]
    jq -e '[.cases[] | select(.role == "host")] | length == 6' <<< "$output"
}

function test_unverified_host_candidate_is_recorded_as_blocked { #@test
    run --separate-stderr "$BATS_TEST_DIRNAME/oci-run-container.sh" --fixtures "$BATS_TEST_TMPDIR/missing" \
        --out "$BATS_TEST_TMPDIR/output" --ledger "$ledger" --case rhel10-awscli
    [[ $status == 3 ]]
    jq -e '
        .full_matrix_qualified_pass == false and
        (.cases[0] | .status == "blocked" and .base_image == null and
        (.reason | contains("licensed signed RPM")))
    ' "$output"
}

function test_online_guest_images_are_pinned_to_vendor_amd64_manifests { #@test
    run --separate-stderr bash "$BATS_TEST_DIRNAME/oci-run-guest.sh" --list
    [[ $status == 0 && ${#lines[@]} == 2 ]]
    [[ ${lines[0]} =~ ^azure-linux/4\.0[[:space:]]mcr\.microsoft\.com/azurelinux/core@sha256:[a-f0-9]{64}$ ]]
    [[ ${lines[1]} =~ ^oracle-linux/10[[:space:]]docker\.io/library/oraclelinux@sha256:[a-f0-9]{64}$ ]]
}

function test_online_guest_report_keeps_a_missing_runtime_blocked { #@test
    local fixture="$BATS_TEST_TMPDIR/no-runtime" result
    mkdir -- "$fixture"
    printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > "$fixture/podman"
    chmod 0755 "$fixture/podman"
    PATH="$fixture:$PATH" run --separate-stderr bash "$BATS_TEST_DIRNAME/oci-run-guest.sh" \
        --metadata-only --profile oracle-linux/10 --out "$BATS_TEST_TMPDIR/guest" --allow-unqualified-host
    [[ $status == 3 ]]
    result=$output
    jq -e '
        .qualified_host == false and .summary == {pass:0,fail:0,blocked:1} and
        (.cases[0] | .profile == "oracle-linux/10" and .mode == "metadata" and
         .status == "blocked" and .image_id == null and .uefi_boot_checked == false)
    ' "$result"
}

function test_merge_idempotent_and_report_without_oci { #@test
    local record
    record=$(mock_run run 1)
    matrix_call seal "$record"
    run --separate-stderr matrix_call merge --ledger "$ledger" "$record"
    [[ $status == 0 ]]
    jq -e '. == {added:1,observations:1}' <<< "$output"
    cp -- "$ledger" "$ledger.before"
    run --separate-stderr matrix_call merge --ledger "$ledger" "$record"
    [[ $status == 0 ]]
    jq -e '. == {added:0,observations:1}' <<< "$output"
    cmp -- "$ledger" "$ledger.before"
    run --separate-stderr matrix_call report --ledger "$ledger" --format json
    [[ $status == 0 ]]
    jq -e '.observations[0].qualified == true' <<< "$output"
    run --separate-stderr matrix_call report --ledger "$ledger"
    [[ $status == 0 && $output == *"$active_case"* ]]
}

function test_tampered_log_rejects_whole_merge { #@test
    local prior record_a record_b record
    prior=$(mock_run prior 1)
    record_a=$(mock_run run-a 2)
    record_b=$(mock_run run-b 3)
    for record in "$prior" "$record_a" "$record_b"; do
        matrix_call seal "$record"
    done
    matrix_call merge --ledger "$ledger" "$prior"
    cp -- "$ledger" "$ledger.before"
    printf '%s\n' corruption > "$record_b/$active_case/case.log"
    run --separate-stderr matrix_call merge --ledger "$ledger" "$record_a" "$record_b"
    [[ $status != 0 && $stderr == *"integrity mismatch"* ]]
    cmp -- "$ledger" "$ledger.before"
}

function test_symlink_evidence_is_rejected { #@test
    local record
    record=$(mock_run run 1)
    ln -s -- "$record/result.json" "$record/link"
    run --separate-stderr matrix_call seal "$record"
    [[ $status != 0 && $stderr == *symlink* ]]
    [[ ! -e $record/integrity.json ]]
}

function test_invalid_component_evidence_cannot_be_sealed { #@test
    local record
    record=$(mock_run run 1 pass base "$host" 9.9.9)
    run --separate-stderr matrix_call seal "$record"
    [[ $status != 0 && $stderr == *"evidence violates"* ]]
    [[ ! -e $record/integrity.json ]]
}

function test_invalid_host_cannot_claim_qualification { #@test
    local record
    record=$(mock_run run 1 pass base "$(jq -ec '.selinux = "Disabled"' <<< "$host")")
    run --separate-stderr matrix_call seal "$record"
    [[ $status != 0 && $stderr == *"invalid qualification"* ]]
}

function test_equivalent_run_reuses_prior_pass_but_new_source_or_host_does_not { #@test
    local previous same new_source new_host
    previous=$(mock_run run 1)
    matrix_call seal "$previous"
    matrix_call merge --ledger "$ledger" "$previous"
    same=$(mock_run same 2)
    new_source=$(mock_run source 2 pass updated)
    new_host=$(mock_run host 2 pass base "$(jq -ec '.kernel = "changed"' <<< "$host")")
    run --separate-stderr matrix_call reuse --ledger "$ledger" "$same" "$active_case"
    [[ $status == 0 && -n $output ]]
    run --separate-stderr matrix_call reuse --ledger "$ledger" "$new_source" "$active_case"
    [[ $status == 0 && -z $output ]]
    run --separate-stderr matrix_call reuse --ledger "$ledger" "$new_host" "$active_case"
    [[ $status == 0 && -z $output ]]
}

function test_later_actual_failure_suppresses_reuse { #@test
    local initial failed next
    initial=$(mock_run initial 1)
    failed=$(mock_run failed 2 fail)
    matrix_call seal "$initial"
    matrix_call seal "$failed"
    matrix_call merge --ledger "$ledger" "$initial" "$failed"
    next=$(mock_run next 3)
    run --separate-stderr matrix_call reuse --ledger "$ledger" "$next" "$active_case"
    [[ $status == 0 && -z $output ]]
}

function test_reuse_must_reference_valid_evidence { #@test
    local initial reused invalid_id
    initial=$(mock_run initial 1)
    printf -v invalid_id '%064d' 0
    invalid_id=${invalid_id//0/b}
    reused=$(mock_run reused 2 reused base "$host" '' "$invalid_id")
    matrix_call seal "$initial"
    matrix_call seal "$reused"
    matrix_call merge --ledger "$ledger" "$initial"
    run --separate-stderr matrix_call merge --ledger "$ledger" "$reused"
    [[ $status != 0 && $stderr == *"prior qualified evidence"* ]]
}

function test_merge_rechecks_reuse_after_intervening_failure { #@test
    local initial reused failed prior
    initial=$(mock_run initial 1)
    matrix_call seal "$initial"
    matrix_call merge --ledger "$ledger" "$initial"
    prior=$(jq -er '.observations | keys[0]' "$ledger")
    reused=$(mock_run reused 3 reused base "$host" '' "$prior")
    failed=$(mock_run failed 2 fail)
    matrix_call seal "$reused"
    matrix_call seal "$failed"
    matrix_call merge --ledger "$ledger" "$failed"
    cp -- "$ledger" "$ledger.before"
    run --separate-stderr matrix_call merge --ledger "$ledger" "$reused"
    [[ $status != 0 && $stderr == *"prior qualified evidence"* ]]
    cmp -- "$ledger" "$ledger.before"
}

function test_parallel_merges_preserve_both_runs { #@test
    local first second first_pid second_pid
    first=$(mock_run first 1)
    second=$(mock_run second 2)
    matrix_call seal "$first"
    matrix_call seal "$second"
    timeout 10 python3 "$BATS_TEST_DIRNAME/oci_tool_matrix.py" merge --ledger "$ledger" "$first" > "$first.merge" &
    first_pid=$!
    timeout 10 python3 "$BATS_TEST_DIRNAME/oci_tool_matrix.py" merge --ledger "$ledger" "$second" > "$second.merge" &
    second_pid=$!
    wait "$first_pid"
    wait "$second_pid"
    jq -e '.observations | length == 2' "$ledger"
}

function test_discovery_only_lists_unlocked_metadata_as_candidate { #@test
    local feed="$BATS_TEST_TMPDIR/versions.json" current
    current=$(jq -er --arg id "$active_case" '.cases[] | select(.id == $id).version' "$BATS_TEST_DIRNAME/oci-catalog-matrix.json")
    jq -n --arg current "$current" '
       {schema:1,releases:([$current,"9.0.0"] | map({profile:"amazon-linux/2023",component:"awscli",
         source_url:"https://docs.aws.amazon.com/cli/latest/reference/",version:.}))}
    ' > "$feed"
    run --separate-stderr matrix_call discover --feed "$feed"
    [[ $status == 0 ]]
    jq -e '([.candidates[].version] == ["9.0.0"]) and .candidates[0].eligible_for_execution == false' <<< "$output"
}
