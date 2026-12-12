#!/usr/bin/env bash
# Purpose: Expand an EC2 build preset into a reusable configuration and fetch pinned ISO media.
# Prerequisites: Source from build-iso-to-ec2-ami.sh with jq, coreutils and the shipped profiles.
# Usage examples: ./build-iso-to-ec2-ami.sh presets
# Known limitations: These presets require an existing EC2 build host. No host is provisioned here.
# AI generation info: OpenAI Codex, 2026-12-12.

# Install a new file atomically. A competing invocation may only reuse the exact same bytes.
build_preset_install() (
    local target=$1 content=$2 stage old new
    stage=$(mktemp -- "$target.tmp.XXXXXXXX") || die "Cannot stage a build preset."
    trap 'rm -f -- "$stage"' EXIT
    printf '%s\n' "$content" > "$stage" || die "Cannot write the build preset."
    if ! ln -T -- "$stage" "$target" 2>/dev/null; then
        [[ -f $target && ! -L $target && -O $target && $(stat -c %a -- "$target") == 600 ]] ||
            die "Unsafe existing preset configuration: $target"
        old=$(sha256_file "$target") || die "Cannot read the existing build preset."
        new=$(sha256_file "$stage") || die "Cannot read the staged build preset."
        [[ $old == "$new" ]] ||
            die "Preset configuration differs. Restore the original options or choose a new run ID."
    fi
)

build_preset_config() {
    local -A opt=()
    local -a args=()
    local name key value root run preset entry template guest_id document rendered mode parent partition=aws
    local checkout="$TOOL_ROOT" ancestor="$TOOL_ROOT"
    local catalog="$TOOL_ROOT/config/build-presets.json"
    while (( $# )); do
        name=$1
        case "$name" in
            --apply|--allow-selinux-permissive|--smoke) value=true; shift ;;
            --preset|--work-root|--run-id|--account-id|--region|--bucket|--role-name|--prefix|--kms-key-id|\
            --parent-ami-id|--parent-run-id|--smoke-subnet-id|--smoke-security-group-id|--smoke-instance-type|\
            --smoke-instance-profile-arn|--smoke-key-name|--smoke-launch-count|--smoke-allowed-agent-version)
                [[ $# -ge 2 && -n $2 && $2 != --* && $2 != *[[:cntrl:]]* ]] || die "$name requires a value."
                value=$2; shift 2 ;;
            *) die "Unsupported option for build --preset: $name" ;;
        esac
        key=${name#--}
        key=${key//-/_}
        [[ ! ${opt[$key]+set} ]] || die "Pass $name once."
        opt[$key]=$value
        args+=(--arg "$key" "$value")
    done
    for key in apply preset work_root run_id account_id region bucket; do
        [[ ${opt[$key]+set} ]] || die "build --preset requires --${key//_/-}"
    done
    preset=${opt[preset]}
    run=${opt[run_id]}
    [[ $run =~ ^[A-Za-z0-9][A-Za-z0-9_-]{2,62}$ ]] || die "Invalid --run-id."
    [[ $preset =~ ^[a-z0-9][a-z0-9-]+$ ]] || die "Invalid --preset."
    [[ ${opt[account_id]} =~ ^[0-9]{12}$ ]] || die "Invalid --account-id."
    single_json "$catalog"
    entry=$(jq -ce --arg name "$preset" '
        select(.schema == 1) | .presets[$name]
        | select(type=="object") | select((.host_profile | test("\\A[a-z0-9][a-z0-9-]*/[0-9]+\\z"))
             and (.profile | test("\\A[a-z0-9][a-z0-9-]*/[0-9][a-z0-9.-]*\\z"))
             and (.template | test("\\A[a-z0-9][a-z0-9.-]*-build[.]example[.]json\\z"))
             and (.mode == "Enforcing") and (.allow_permissive | type == "boolean")
             and (.parent_required | type == "boolean"))' "$catalog") ||
        die "Unknown or malformed build preset: $preset"
    mode=$(jq -r '.mode' <<< "$entry")
    parent=$(jq -r '.parent_required' <<< "$entry")
    if [[ ${opt[allow_selinux_permissive]+set} ]]; then
        jq -e '.allow_permissive == true' <<< "$entry" >/dev/null ||
            die "$preset requires Enforcing. Omit --allow-selinux-permissive."
        mode=Permissive
    fi
    if [[ $parent == true ]]; then
        [[ ${opt[parent_ami_id]:-} =~ ^ami-[0-9a-f]+$ && ${opt[parent_run_id]:-} =~ ^[A-Za-z0-9][A-Za-z0-9_-]{2,62}$ &&
           ${opt[parent_run_id]} != "$run" ]] || die "$preset requires --parent-ami-id and a distinct --parent-run-id."
    elif [[ ${opt[parent_ami_id]+set} || ${opt[parent_run_id]+set} ]]; then
        die "$preset takes no --parent-ami-id or --parent-run-id."
    fi
    if [[ ${opt[smoke]+set} ]]; then
        for key in smoke_subnet_id smoke_security_group_id smoke_instance_type smoke_instance_profile_arn; do
            [[ ${opt[$key]+set} ]] || die "--smoke requires --${key//_/-}."
        done
        case "${opt[region]}" in cn-*) partition=aws-cn ;; us-gov-*) partition=aws-us-gov ;; esac
        [[ ${opt[smoke_subnet_id]} =~ ^subnet-[0-9a-f]+$ &&
           ${opt[smoke_security_group_id]} =~ ^sg-[0-9a-f]+$ &&
           ${opt[smoke_instance_type]} =~ ^[a-z][a-z0-9-]*[.][a-z0-9]+$ &&
           ${opt[smoke_instance_profile_arn]} =~ ^arn:$partition:iam::${opt[account_id]}:instance-profile/([A-Za-z0-9+=,.@_-]+/)*[A-Za-z0-9+=,.@_-]+$ &&
           ${opt[smoke_instance_profile_arn]} != */REPLACE* && ${opt[smoke_key_name]:-} != REPLACE* &&
           ${#opt[smoke_instance_profile_arn]} -le 2048 &&
           ${opt[smoke_key_name]:-} =~ ^[A-Za-z0-9._-]{0,255}$ &&
           ${opt[smoke_launch_count]:-2} =~ ^[12]$ ]] ||
            die "Invalid smoke arguments or foreign instance profile."
    else
        for key in "${!opt[@]}"; do
            [[ $key != smoke_* ]] || die "--${key//_/-} requires --smoke."
        done
    fi

    [[ ${opt[work_root]} == /* ]] || die "Use an absolute --work-root outside the checkout."
    root=$(realpath -m -- "${opt[work_root]}") || die "Cannot resolve --work-root."
    while [[ -n $ancestor && $ancestor != / ]]; do
        if [[ -e $ancestor/.git ]]; then checkout=$ancestor; break; fi
        ancestor=${ancestor%/*}
    done
    [[ $root != / && $root != "$checkout" && $root != "$checkout/"* &&
       $root == "$(realpath -ms -- "${opt[work_root]}")" && ! -L $root/runs && ! -L $root/media ]] ||
        die "Use a dedicated --work-root outside the project without symbolic links."
    template="$TOOL_ROOT/config/$(jq -r '.template' <<< "$entry")"
    guest_id=$(jq -r '.profile' <<< "$entry")
    document="$TOOL_ROOT/profiles/${guest_id/\//-}/guest.json"
    single_json "$template"
    single_json "$document"
    if [[ ${opt[smoke_allowed_agent_version]+set} ]]; then
        jq -e --arg version "${opt[smoke_allowed_agent_version]}" '
            def parts: split(".") | map(tonumber);
            ($version | test("\\A(0|[1-9][0-9]{0,7})([.](0|[1-9][0-9]{0,7})){3}\\z"))
            and (($version | parts) > (.guest.ssm_agent.version | parts))
        ' "$document" >/dev/null || die "--smoke-allowed-agent-version must be an exact newer four-part version."
    fi
    rendered=$(jq -eS "${args[@]}" --arg root "$root" --argjson spec "$entry" --arg mode "$mode" --slurpfile guest "$document" '
        $ARGS.named as $o | $guest[0].media.verification.filename as $filename
        | select(.schema == 1 and .profile == $spec.profile and $guest[0].id == .profile
            and $guest[0].target.boot_mode == "uefi" and $guest[0].installer.automation == "automation.sh"
            and ($filename | test("\\A[A-Za-z0-9][A-Za-z0-9._-]*[.]iso\\z")))
        | .host_profile=$spec.host_profile | .allow_selinux_permissive=($mode=="Permissive")
        | .ec2_host={preset:$o.preset,mode:$mode,parent_ami_id:$o.parent_ami_id,parent_run_id:$o.parent_run_id}
        | .run_id=$o.run_id | .work_root=($root+"/runs") | .iso.path=($root+"/media/"+$filename)
        | .qemu.firmware="uefi" | .aws.account_id=$o.account_id | .aws.region=$o.region
        | .aws.bucket=$o.bucket | .aws.role_name=($o.role_name // .aws.role_name)
        | .aws.prefix=($o.prefix // .aws.prefix)
        | if $o.kms_key_id then .aws.kms_key_id=$o.kms_key_id else . end
        | if $o.smoke then .aws.smoke=({
              subnet_id:$o.smoke_subnet_id,security_group_id:$o.smoke_security_group_id,
              instance_type:$o.smoke_instance_type,launch_count:(($o.smoke_launch_count // "2")|tonumber),
              ssm:{instance_profile_arn:$o.smoke_instance_profile_arn}}
              + if $o.smoke_key_name then {key_name:$o.smoke_key_name} else {} end)
          else del(.aws.smoke) end
        | if $o.smoke_allowed_agent_version then
            .aws.smoke.ssm.allowed_updated_agent_version=$o.smoke_allowed_agent_version
          else . end
        | select(.aws | (.region|test("\\A[a-z]{2}(-[a-z0-9]+)+-[0-9]+\\z"))
            and (.bucket|test("\\A[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]\\z") and . != "replace-with-private-bucket"
              and (contains("..")|not) and (test("\\A[0-9]+([.][0-9]+){3}\\z")|not)
              and (test("\\A(xn--|sthree-|amzn-s3-demo-)|(-s3alias|--ol-s3|[.]mrap|--x-s3|--table-s3)\\z")|not))
            and (.prefix|test("\\A[A-Za-z0-9][A-Za-z0-9._/-]{0,150}\\z"))
            and (.role_name|test("\\A[A-Za-z0-9+=,.@_-]{1,64}\\z"))
            and ((.kms_key_id // "")|test("\\A[A-Za-z0-9:/_-]{0,2048}\\z")))
    ' "$template") || die "Invalid preset template, guest media or AWS parameters."
    mkdir -p -- "$root" || die "Cannot create --work-root."
    [[ -d $root && -O $root && ! -L $root ]] || die "Use a work root owned by the build user."
    CONFIG_ARG="$root/$run.json"
    build_preset_install "$CONFIG_ARG" "$rendered"
    log "Build configuration: $CONFIG_ARG"
    # The CLI reads these switches after expanding the preset.
    # shellcheck disable=SC2034
    APPLY=true FETCH_ISO=true WITH_SMOKE=${opt[smoke]:-false}
}

# Called under the run lock. The ordinary disk verification still runs after this acquisition.
build_fetch_iso() {
    local raw path dir variant report target="$RUN_DIR/media-evidence.json"
    local -a options=()
    raw=$(jq -er '.iso.path' "$CONFIG")
    path=$raw
    if [[ $raw != /* ]]; then path=$CONFIG_DIR/$raw; fi
    [[ $ISO == "$(realpath -ms -- "$path")" && ! -L $target && ( ! -e $target || -f $target ) ]] ||
        die "Refusing to fetch through a symbolic link."
    variant=$(jq -er --arg hash "$ISO_SHA" '
        [.media] + [(.media.alternates // {})[]]
        | map(select(.sha256 == $hash and (.source_url|type=="string")))
        | select(length == 1) | .[0].variant // ""' "$PROFILE") ||
        die "Automatic ISO acquisition needs a pinned profile source."
    if [[ -n $variant ]]; then options+=(--variant "$variant"); fi
    dir=$(dirname -- "$ISO")
    mkdir -p -- "$dir" || die "Cannot create ISO directory."
    report=$("$TOOL_ROOT/tools/fetch-iso.sh" --profile "$PROFILE_ID" "${options[@]}" --output "$ISO") ||
        die "ISO acquisition failed for $PROFILE_ID."
    jq -se --arg profile "$PROFILE_ID" --arg path "$ISO" --arg sha "$ISO_SHA" --arg alt "${ISO_SHA512:-}" '
        length == 1 and (.[0] | .schema_version==1 and .profile_id==$profile and .path==$path
          and .sha256==$sha and ($alt=="" or .sha512==$alt) and (.status | IN("existing-verified","downloaded")))
    ' <<< "$report" >/dev/null || die "ISO acquisition receipt does not match the selected profile."
    # Preserve the original transfer receipt when a retry verifies the same cached ISO.
    if [[ -f $target ]] && jq -e --argjson current "$report" '
        $current.status=="existing-verified" and .status=="downloaded"
        and .profile_id==$current.profile_id and .path==$current.path and .sha256==$current.sha256
    ' "$target" >/dev/null; then return 0; fi
    state_write "$target" <<< "$report"
}
