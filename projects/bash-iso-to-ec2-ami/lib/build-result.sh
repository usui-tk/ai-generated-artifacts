#!/usr/bin/env bash
# Purpose: Bind a chained build to its declared host and report the verified result.
# Prerequisites: Source from build-iso-to-ec2-ami.sh with jq and the loaded configuration.
# Usage examples: ./build-iso-to-ec2-ami.sh status --config /data/iso-ami/ol10-first.json
# Known limitations: A saved result describes one execution. It does not refresh AWS state.
# AI generation info: OpenAI Codex, 2026-12-12.

validate_ec2_config() {
    # Apply the same policy when resuming from the generated JSON directly.
    jq -e --slurpfile catalog "$TOOL_ROOT/config/build-presets.json" '
        .ec2_host as $host | $catalog[0].presets[$host.preset] as $spec
        | ($host | type=="object" and keys==["mode","parent_ami_id","parent_run_id","preset"])
        and ($spec | type=="object" and .mode=="Enforcing" and (.allow_permissive|type=="boolean")
             and (.parent_required|type=="boolean"))
        and ($host.mode==$spec.mode or ($spec.allow_permissive and $host.mode=="Permissive"))
        and .profile==$spec.profile and .host_profile==$spec.host_profile
        and .allow_selinux_permissive==($host.mode=="Permissive")
        and .qemu.firmware=="uefi" and .aws.image.record_component_versions==true
        and .aws.image.imds_support=="v2.0"
        and (if $spec.parent_required then
            ($host.parent_ami_id|test("\\Aami-[0-9a-f]+\\z"))
            and ($host.parent_run_id|test("\\A[A-Za-z0-9][A-Za-z0-9_-]{2,62}\\z"))
            and $host.parent_run_id!=.run_id
          else $host.parent_ami_id==null and $host.parent_run_id==null end)
    ' "$CONFIG" >/dev/null || die "EC2 host, guest, parent or SELinux policy conflicts with the selected preset."
    case "$COMMAND" in
        build|plan|status|publish|smoke|abort-upload) ;;
        *) die "Use build to create an image with this EC2 preset." ;;
    esac
    [[ $BUILD_ONLY == false ]] || die "EC2 presets require publication. For local export use a regular build configuration."
}

check_ec2_origin() {
    if [[ $EC2_PRESET == true ]]; then
        record_phase ec2-host
        AWS_DISK_BOOT="$BOOT_MODE" aws_config_read --preflight >&2
        # shellcheck source=lib/ec2-host.sh
        source "$TOOL_ROOT/lib/ec2-host.sh"
        ec2_host_verify >&2
        record_phase preflight
    fi
}

published_result() {
    local ec2=null smoked=false inventory
    if [[ $EC2_PRESET == true ]]; then
        ec2=$(jq -ce 'select(.verified == true)' "$RUN_DIR/ec2-host.json") || die "Missing EC2 host evidence."
    fi
    if [[ $WITH_SMOKE == true || $COMMAND == smoke ]]; then smoked=true; fi
    inventory=$(aws_resource_inventory) || die "Cannot read recorded resources."
    jq -e --arg run "$RUN_ID" --arg profile "$PROFILE_ID" --arg dir "$RUN_DIR" \
        --arg cfg "$CONFIG_PATH" --arg command "$COMMAND" --argjson ec2 "$ec2" \
        --argjson inventory "$inventory" --argjson smoked "$smoked" \
        --slurpfile artifact "$MANIFEST" --slurpfile host "$HOST_EVIDENCE" '
        select(.run_id==$run and .ami_available==true and .upload_verified==true
            and (.ami_id | test("\\Aami-[a-f0-9]+\\z")) and (.snapshot_id | test("\\Asnap-[a-f0-9]+\\z"))
            and .disk_sha256==$artifact[0].sha256)
        | {success:true,command:$command,run_id,profile_id:$profile,run_dir:$dir,config_path:$cfg,
           ami_id,ami_name,ami_available,snapshot_id,account_id,region,
           artifact_path:$artifact[0].vmdk_path,artifact_sha256:.disk_sha256,boot_mode:$artifact[0].boot_mode,
           host_profile_id:$host[0].profile_id,selinux:$host[0].selinux,ec2_host:$ec2,
           launch_permissions_verified:($ec2!=null),smoke_requested:$smoked,
           smoke_status:(if $smoked then .smoke_status else null end),
           aws_resources:$inventory}
    ' "$AWS_STATE" | state_write "$RUN_DIR/result.json" || die "Missing or inconsistent private AMI result."
    cat "$RUN_DIR/result.json"
}
