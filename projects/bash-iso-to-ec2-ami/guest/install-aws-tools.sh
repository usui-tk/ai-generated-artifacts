#!/usr/bin/env bash

# Purpose: Install guest AWS CLI v2 from trusted OS repositories or a verified AWS ZIP, and enable signed SSM Agent.
# Prerequisites: An x86_64 RPM guest, DNF, DNF5, or TDNF, the trusted kit, and prepared official repositories.
# Usage examples: bash install-aws-tools.sh --kit /mnt/isoami --package-manager dnf --reposdir /etc/iso-ami/repos --repo baseos --apply
# Known limitations: Verify guest registration separately. Only SSM Agent's next-boot service state is changed here.
# AI generation info: OpenAI Codex, 2026-12-08.

set -Eeuo pipefail
export LC_ALL=C
umask 077

fail() { printf 'install-aws-tools: %s\n' "$*" >&2; exit 1; }
usage() {
    printf '%s\n' 'Usage: install-aws-tools.sh --kit DIR --package-manager dnf|dnf5|tdnf --reposdir DIR --repo ID [--repo ID ...] --apply'
}

kit='' manager='' reposdir='' apply=false
repos=()
while (( $# )); do
    case "$1" in
        --kit|--package-manager|--reposdir|--repo)
            (( $# >= 2 )) || fail "$1 needs a value"
            [[ -n $2 && $2 != -* && $2 != *$'\n'* ]] || fail "invalid $1 value"
            case "$1" in
                --kit) [[ -z $kit ]] || fail 'duplicate --kit'; kit=$2 ;;
                --package-manager) [[ -z $manager ]] || fail 'duplicate --package-manager'; manager=$2 ;;
                --reposdir) [[ -z $reposdir ]] || fail 'duplicate --reposdir'; reposdir=$2 ;;
                --repo)
                    [[ $2 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || fail 'invalid repository ID'
                    repos+=("$2") ;;
            esac
            shift 2 ;;
        --apply) [[ $apply == false ]] || fail 'duplicate --apply'; apply=true; shift ;;
        --help|-h) usage; exit 0 ;;
        *) fail "unknown argument: $1" ;;
    esac
done
[[ -d $kit && -d $reposdir && ( $manager == dnf || $manager == dnf5 || $manager == tdnf ) ]] ||
    fail 'supply the kit, prepared repository directory, and package manager'
(( ${#repos[@]} )) || fail 'at least one official repository must be selected'
[[ $apply == true ]] || fail 'supply --apply to install tools'
(( EUID == 0 )) || fail 'run inside the target guest as root'
[[ $(uname -m) == x86_64 ]] || fail 'this kit requires x86_64'

for tool in "$manager" awk bash cmp curl find flock gpg jq rpm rpmkeys sha256sum systemctl unzip; do
    command -v "$tool" >/dev/null || fail "required command missing: $tool"
done

kit=$(realpath -e -- "$kit") || fail 'cannot resolve the kit'
reposdir=$(realpath -e -- "$reposdir") || fail 'cannot resolve the repository directory'
[[ $reposdir != *,* ]] || fail 'use a repository path with no commas'
for asset in profile.json aws-cli.sh aws-cli-proof.sh install-awscli-zip.sh aws-cli-zip.lock.json \
             aws-cli-signing-key.asc install-ssm-agent.sh aws-ssm-agent-signing-key.asc; do
    [[ -f $kit/$asset && ! -L $kit/$asset && -r $kit/$asset ]] || fail "unsafe or missing kit asset: $asset"
done

requested_repos=$(printf '%s\n' "${repos[@]}" | jq -Rcs 'split("\n")[:-1]')
ssm_pin=$(jq -ers --arg manager "$manager" --argjson repos "$requested_repos" '
    select(length == 1) | .[0]
    | select(.guest.repository_updates == true and .guest.repository_package_manager == $manager
        and ($repos | length == (unique | length))
        and (.guest.repository_ids | sort) == ($repos | sort))
    | .guest.identity_id as $guest_id
    | .guest.ssm_agent
    | select(.distribution | type == "string" and test("^[a-z0-9][a-z0-9-]*$"))
    | select(.verification == "signed-rpm" or
        (.verification == "oracle-linux10-detached" and .distribution == "oracle-linux" and $guest_id == "ol"))
    | select(.base_url == "https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent")
    | select(.version | type == "string" and test("^[0-9]+(\\.[0-9]+){3}$"))
    | select([.rpm_sha256,.signature_sha256] | all(type == "string" and test("^[a-f0-9]{64}$")))
    | [.distribution,.verification,.base_url,.version,.rpm_sha256,.signature_sha256] | @tsv
' "$kit/profile.json") || fail 'invalid SSM Agent source policy or lock, or package manager/repositories differ from the profile'
IFS=$'\t' read -r ssm_distribution ssm_verification ssm_base_url ssm_version ssm_sha ssm_sig_sha <<< "$ssm_pin"

if [[ $manager == tdnf ]]; then
    tdnf_config=$(dirname -- "$reposdir")/tdnf.conf
    [[ -f $tdnf_config && ! -L $tdnf_config ]] || fail 'TDNF requires a prepared repository configuration'
    [[ $(awk '/^[[:space:]]*repodir[[:space:]]*=/ {print}' "$tdnf_config") == "repodir=$reposdir" ]] ||
        fail 'TDNF configuration does not select the prepared repository directory'
    repo_list=$(IFS=,; printf '%s' "${repos[*]}")
    repo_args=(-c "$tdnf_config" --noplugins "--repoid=$repo_list")
    for id in "${repos[@]}"; do
        repo_args+=("--setopt=$id.gpgcheck=1" "--setopt=$id.sslverify=1" "--setopt=$id.skip_if_unavailable=0")
    done
else
    repo_args=("--setopt=reposdir=$reposdir" --setopt=gpgcheck=True --setopt=sslverify=True)
    if [[ $manager == dnf ]]; then repo_args+=(--noplugins); else repo_args+=(--no-plugins); fi
    for id in "${repos[@]}"; do
        repo_args+=("--repo=$id" "--setopt=$id.gpgcheck=True" "--setopt=$id.sslverify=True" "--setopt=$id.skip_if_unavailable=False")
    done
fi

stage=$(mktemp -d -- /tmp/iso-ami-aws-tools.XXXXXXXX)
pending=''
trap 'rm -rf -- "$stage"; if [[ -n $pending ]]; then rm -f -- "$pending"; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p -- /run/lock
exec {guest_aws_lock}>/run/lock/iso-ami-install-aws-tools.lock
flock -n "$guest_aws_lock" || fail 'another guest AWS tool installation is running'

sha_matches() {
    local file=$1 expected=$2 actual
    [[ -f $file && ! -L $file && -r $file && $expected =~ ^[a-f0-9]{64}$ ]] || return 1
    actual=$(sha256sum < "$file") || return 1
    [[ ${actual%% *} == "$expected" ]]
}

fetch() {
    local url=$1 destination=$2 ceiling=$3
    curl -q --fail --silent --show-error --location --max-redirs 3 \
        --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 20 \
        --max-time 300 --retry 2 --max-filesize "$ceiling" --output "$destination" -- "$url"
}

# Constrain candidate versions in the repository query. DNF applies RPM order
# before the limit, so selecting a row needs no separate version sorter.
packages=(awscli2 awscli-2 aws-cli-v2 aws-cli awscli)
specs=()
for name in "${packages[@]}"; do specs+=("$name-2.*"); done
if [[ $manager == tdnf ]]; then
    "$manager" "${repo_args[@]}" --assumeyes --refresh makecache >&2 ||
        fail 'TDNF repository metadata refresh failed'
    metadata=$("$manager" "${repo_args[@]}" --cacheonly --json list --available "${packages[@]}" 2>"$stage/tdnf-query.stderr") ||
        fail 'TDNF AWS CLI repository query failed; package availability is unknown'
    [[ ! -s $stage/tdnf-query.stderr ]] || fail 'TDNF AWS CLI query reported a repository error'
    metadata=$(jq -r --argjson repos "$requested_repos" '
        if type != "array" then error("expected package list") else .[] end
        | if (.Name | IN("awscli2","awscli-2","aws-cli-v2","aws-cli","awscli"))
             and (.Repo as $repository | ($repos | index($repository)) != null)
             and (.Arch | type == "string" and test("^[A-Za-z0-9_]+$"))
             and (.Evr | type == "string" and test("^([0-9]+:)?[A-Za-z0-9._+~^]+-[A-Za-z0-9._+~^]+$"))
          then . else error("unexpected TDNF package metadata") end
        | . as $rpm
        | .Evr | capture("^(?:(?<epoch>[0-9]+):)?(?<version>[^-]+)-(?<release>[^-]+)$")
        | select(.version | test("^2[.][0-9]+[.][0-9]+$"))
        | [$rpm.Name, (.epoch // "0"), .version, .release, $rpm.Arch] | join(" ")
    ' <<< "$metadata") || fail 'cannot validate TDNF AWS CLI candidates'
else
    metadata=$("$manager" "${repo_args[@]}" -q --refresh repoquery --available --latest-limit=1 \
        --queryformat '%{name} %{epoch} %{version} %{release} %{arch}\n' "${specs[@]}") ||
        fail 'AWS CLI repository query failed; package availability is unknown'
fi

declare -A package_candidates=()
while IFS=' ' read -r name epoch version release arch extra; do
    [[ -n $name ]] || continue
    case "$name" in awscli2|awscli-2|aws-cli-v2|aws-cli|awscli) ;; *) fail 'unexpected AWS CLI package query result' ;; esac
    if [[ $epoch == '(none)' ]]; then epoch=0; fi
    [[ $epoch =~ ^[0-9]+$ && $version =~ ^2\.[0-9]+\.[0-9]+$ &&
       $release =~ ^[A-Za-z0-9._+]+$ && $arch =~ ^[A-Za-z0-9_]+$ && -z $extra ]] ||
        fail 'unexpected AWS CLI package metadata'
    if [[ $arch != x86_64 && $arch != noarch ]]; then continue; fi
    nevra="$name-$epoch:$version-$release.$arch"
    [[ -z ${package_candidates[$name.$arch]:-} || ${package_candidates[$name.$arch]} == "$nevra" ]] ||
        fail 'conflicting latest AWS CLI package identities'
    package_candidates[$name.$arch]=$nevra
done <<< "$metadata"

selected='' selected_nevra=''
for name in "${packages[@]}"; do
    selected_nevra=${package_candidates[$name.x86_64]:-${package_candidates[$name.noarch]:-}}
    if [[ -n $selected_nevra ]]; then selected=$name; break; fi
done

if [[ -n $selected ]]; then
    [[ ! -e /usr/local/bin/aws && ! -L /usr/local/bin/aws ]] || fail 'a local AWS CLI launcher would shadow the OS package'
    candidate=$selected_nevra
    if [[ $manager == tdnf ]]; then
        evr_arch=${selected_nevra#"$selected-"}
        candidate="$selected=${evr_arch%.*}"
    fi
    "$manager" "${repo_args[@]}" --assumeyes --best install "$candidate" >&2 ||
        fail 'AWS CLI package transaction failed'
    # shellcheck source=lib/aws-cli.sh
    source "$kit/aws-cli.sh"
    result=$(
        export PATH=/usr/bin:/usr/sbin:/bin:/sbin AWS_EC2_METADATA_DISABLED=true AWS_PAGER='' \
            AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null
        aws_cli_native_probe "$selected"
    ) || fail 'cannot inspect installed AWS CLI RPM'
    jq -e --arg nevra "$selected_nevra" '.ready == true and .package_nevra == $nevra' <<< "$result" >/dev/null ||
        fail 'installed AWS CLI RPM failed verification'
    jq -e '{schema:1,provider:"rpm",version:.package_version,package:.package,package_nevra:.package_nevra}' <<< "$result" > "$stage/receipt.json"
else
    cli_pin=$(jq -er '
        .version as $version | .archive.filename as $archive | .signature.filename as $signature
        | select(.schema == 1 and .architecture == "x86_64")
        | select($version | type == "string" and test("^2\\.[0-9]+\\.[0-9]+$"))
        | select($archive == ("awscli-exe-linux-x86_64-" + $version + ".zip") and $signature == ($archive + ".sig"))
        | select(.archive.url == ("https://awscli.amazonaws.com/" + $archive)
            and .signature.url == ("https://awscli.amazonaws.com/" + $signature))
        | [$version,$archive,$signature,.archive.url,.signature.url] | @tsv
    ' "$kit/aws-cli-zip.lock.json") || fail 'invalid official AWS CLI download lock'
    IFS=$'\t' read -r cli_version cli_zip cli_signature cli_zip_url cli_signature_url <<< "$cli_pin"
    cli_dir=$kit/aws-cli
    if [[ ! -e $cli_dir && ! -L $cli_dir ]]; then
        cli_dir=$stage/aws-cli
        mkdir -- "$cli_dir"
        fetch "$cli_zip_url" "$cli_dir/$cli_zip" 209715200 || fail 'cannot fetch the pinned AWS CLI ZIP'
        fetch "$cli_signature_url" "$cli_dir/$cli_signature" 1048576 || fail 'cannot fetch the AWS CLI ZIP signature'
    else
        [[ -d $cli_dir && ! -L $cli_dir ]] || fail 'unsafe staged AWS CLI input directory'
    fi
    cli_launcher="/opt/iso-ami/aws-cli/$cli_version/bin/aws"
    if [[ -e /usr/local/bin/aws || -L /usr/local/bin/aws ]]; then
        [[ -L /usr/local/bin/aws && $(readlink -- /usr/local/bin/aws) == "$cli_launcher" ]] ||
            fail 'an unowned local AWS CLI launcher already exists'
    fi
    bash "$kit/install-awscli-zip.sh" --fixtures "$cli_dir" --apply {guest_aws_lock}>&- >&2 ||
        fail 'verified AWS CLI ZIP installation failed'
    install -d -m 0755 -- /usr/local/bin
    if [[ ! -L /usr/local/bin/aws ]]; then
        ln -s -- "$cli_launcher" /usr/local/bin/aws || fail 'cannot create the managed AWS CLI launcher'
    fi
    jq -n --arg version "$cli_version" '{schema:1,provider:"aws-zip",version:$version}' > "$stage/receipt.json"
fi

ssm_dir=$kit/ssm
if [[ ! -e $ssm_dir && ! -L $ssm_dir ]]; then
    ssm_dir=$stage/ssm
    mkdir -- "$ssm_dir"
    ssm_base="$ssm_base_url/$ssm_version/linux_amd64"
    printf 'Fetching SSM Agent for %s from %s/amazon-ssm-agent.rpm\n' "$ssm_distribution" "$ssm_base" >&2
    fetch "$ssm_base/amazon-ssm-agent.rpm" "$ssm_dir/amazon-ssm-agent.rpm" 104857600 ||
        fail 'cannot fetch the pinned SSM Agent RPM'
    fetch "$ssm_base/amazon-ssm-agent.rpm.sig" "$ssm_dir/amazon-ssm-agent.rpm.sig" 1048576 ||
        fail 'cannot fetch the SSM Agent signature'
else
    [[ -d $ssm_dir && ! -L $ssm_dir ]] || fail 'unsafe staged SSM Agent input directory'
fi
sha_matches "$ssm_dir/amazon-ssm-agent.rpm" "$ssm_sha" || fail 'SSM Agent RPM SHA-256 mismatch'
sha_matches "$ssm_dir/amazon-ssm-agent.rpm.sig" "$ssm_sig_sha" || fail 'SSM Agent signature SHA-256 mismatch'
ssm_install_options=()
if [[ $ssm_verification == oracle-linux10-detached ]]; then ssm_install_options+=(--oracle-linux10); fi
bash "$kit/install-ssm-agent.sh" "${ssm_install_options[@]}" \
    "$ssm_dir/amazon-ssm-agent.rpm" "$ssm_dir/amazon-ssm-agent.rpm.sig" \
    "$kit/aws-ssm-agent-signing-key.asc" "$ssm_version" "$ssm_sha" {guest_aws_lock}>&- >&2 ||
    fail 'verified SSM Agent installation failed'

proof_dir=/usr/local/libexec/iso-ami
[[ ! -L $proof_dir ]] || fail 'unsafe AWS CLI proof directory'
install -d -m 0755 -- "$proof_dir"
install -m 0755 -- "$kit/aws-cli-proof.sh" "$proof_dir/"
if [[ -n $selected ]]; then
    install -m 0644 -- "$kit/aws-cli.sh" "$proof_dir/"
else
    install -m 0755 -- "$kit/install-awscli-zip.sh" "$proof_dir/"
    install -m 0644 -- "$kit/aws-cli-zip.lock.json" "$proof_dir/"
fi
pending=$(mktemp -- "$proof_dir/.aws-cli-proof.XXXXXXXX")
install -m 0644 -- "$stage/receipt.json" "$pending"
mv -fT -- "$pending" "$proof_dir/aws-cli-proof.json"
pending=''
if command -v selinuxenabled >/dev/null && selinuxenabled; then
    restorecon -RF -- "$proof_dir" || fail 'cannot restore AWS proof helper labels'
    if [[ -L /usr/local/bin/aws ]]; then
        restorecon -F -- /usr/local/bin/aws || fail 'cannot restore the AWS CLI launcher label'
    fi
fi
bash "$proof_dir/aws-cli-proof.sh"
