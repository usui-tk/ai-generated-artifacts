#!/usr/bin/env bash

# Purpose: Re-verify the guest AWS CLI provider, version and executable ownership.
# Prerequisites: Installed proof data and the original RPM or ZIP verification helper.
# Usage examples: bash /usr/local/libexec/iso-ami/aws-cli-proof.sh
# Known limitations: The result proves only local CLI integrity and executability.
# AI generation info: OpenAI Codex, 2026-12-08.

set -Eeuo pipefail
export LC_ALL=C PATH=/usr/bin:/usr/sbin:/bin:/sbin AWS_EC2_METADATA_DISABLED=true AWS_PAGER='' \
    AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null

dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
receipt=$dir/aws-cli-proof.json
[[ -r $receipt && -f $receipt && ! -L $receipt ]] || exit 1
record=$(jq -ser '
    select(length == 1) | .[0]
    | select(.schema == 1 and (.version | type == "string" and test("^2\\.[0-9]+\\.[0-9]+$")))
    | select(.provider == "aws-zip" or
          (.provider == "rpm" and (.package | type == "string" and test("^(awscli2|awscli-2|aws-cli-v2|aws-cli|awscli)$"))
           and (.package_nevra | type == "string")))
    | [.provider,.version,(.package // ""),(.package_nevra // "")] | @tsv
' "$receipt")
IFS=$'\t' read -r provider version package nevra <<< "$record"
case "$provider" in
    rpm)
        [[ ! -e /usr/local/bin/aws && ! -L /usr/local/bin/aws && -r $dir/aws-cli.sh &&
           -f $dir/aws-cli.sh && ! -L $dir/aws-cli.sh ]] || exit 1
        # shellcheck source=lib/aws-cli.sh
        source "$dir/aws-cli.sh"
        proof=$(aws_cli_native_probe "$package")
        jq -e --arg version "$version" --arg nevra "$nevra" '
            .ready == true and .package_version == $version and .package_nevra == $nevra
        ' <<< "$proof" >/dev/null
        jq -c '{provider,version,package_nevra}' "$receipt" ;;
    aws-zip)
        [[ -L /usr/local/bin/aws && $(readlink -- /usr/local/bin/aws) == "/opt/iso-ami/aws-cli/$version/bin/aws" &&
           -r $dir/install-awscli-zip.sh && -f $dir/install-awscli-zip.sh && ! -L $dir/install-awscli-zip.sh ]] || exit 1
        proof=$(bash "$dir/install-awscli-zip.sh" --check)
        jq -e --arg version "$version" '.ready == true and .version_id == $version' <<< "$proof" >/dev/null
        jq -c '{provider,version}' "$receipt" ;;
esac
