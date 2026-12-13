#!/usr/bin/env bash
# Purpose: Prepare local KVM access for an explicitly named non-root build user.
# Prerequisites: Source from tools/setup-build-host.sh on an x86_64 Linux host.
# Usage examples: kvm_setup_validate_user ec2-user; kvm_setup_prepare ec2-user
# Known limitations: The EC2 CPU option and any required new login are operator actions.
# AI generation info: OpenAI Codex, 2026-12-12.

# Accept a named local account only. Reject numeric selectors and NSS shadowing.
kvm_setup_validate_user() {
    local user=$1 entry name uid
    [[ $user =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ && $user != root ]] ||
        die 'Use --kvm-user with a named non-root local account.'
    entry=$(getent -s files passwd "$user") || die "Local KVM user not found: $user"
    IFS=: read -r name _ uid _ <<< "$entry"
    [[ $name == "$user" && $uid =~ ^[1-9][0-9]*$ && $(id -u -- "$user") == "$uid" ]] ||
        die "Invalid or conflicting KVM account identity: $user"
}

# runuser initializes supplementary groups from the account database. Do not pass
# operator credentials or a caller-controlled environment to the new process.
kvm_as_user() (
    local user=$1
    shift
    kvm_setup_validate_user "$user"
    [[ ${1:-} == /* ]] || die 'Use an absolute executable path for the KVM user check.'
    cd / || die 'Cannot enter the root directory for the KVM user check.'
    runuser -u "$user" -- /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C \
        HOME=/ USER="$user" LOGNAME="$user" AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null \
        AWS_PAGER= AWS_CLI_AUTO_PROMPT=off AWS_EC2_METADATA_V1_DISABLED=true "$@"
)

kvm_setup_cpuinfo() { cat /proc/cpuinfo; }
kvm_setup_module_loaded() { [[ -d /sys/module/$1 ]]; }
kvm_setup_device_number() { cat /sys/class/misc/kvm/dev; }
kvm_setup_device_stat() {
    local path=$1 raw major minor
    local pattern='^([0-9a-fA-F]{1,8}):([0-9a-fA-F]{1,8}) ([0-9]+) ([0-9]+) ([0-7]{3,4})$'
    [[ -c $path && ! -L $path ]] || return 1
    # GNU stat 8.32 can return success with unknown decimal directives.
    # Read the device type in hexadecimal, then compare with decimal sysfs.
    raw=$(stat -c '%t:%T %u %g %a' -- "$path") || return 1
    [[ $raw =~ $pattern ]] || return 1
    major=$((16#${BASH_REMATCH[1]}))
    minor=$((16#${BASH_REMATCH[2]}))
    printf '%d:%d %s %s %s\n' "$major" "$minor" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "${BASH_REMATCH[5]}"
}

kvm_setup_device() {
    local node major_minor owner gid mode number
    node=$(kvm_setup_device_stat /dev/kvm) || return 1
    read -r major_minor owner gid mode <<< "$node"
    number=$(kvm_setup_device_number) || return 1
    [[ $number =~ ^[0-9]+:[0-9]+$ && $major_minor == "$number" && $owner == 0 &&
        $gid =~ ^[0-9]+$ && $mode =~ ^[0-7]{3}$ ]] || return 1
    printf '%s %s\n' "$gid" "$mode"
}

kvm_setup_access() {
    # An open failure despite read/write access requires inspection (SELinux,
    # device policy, etc.). A group change is only considered for missing access.
    # Expand EUID and the expected UID only inside the delegated Bash process.
    # shellcheck disable=SC2016
    kvm_as_user "$1" /usr/bin/bash --noprofile --norc -c '
        [[ $EUID == "$1" && -c /dev/kvm && ! -L /dev/kvm ]] || exit 1
        if [[ -r /dev/kvm && -w /dev/kvm ]]; then
            : <>/dev/kvm || exit 1
            printf "%s\n" accessible
        else
            printf "%s\n" denied
        fi' kvm-check "$2"
}

kvm_setup_prepare() (
    local user=$1 uid module loaded=false added=false node='' gid mode group groups access attempt
    setup_is_root || die 'KVM preparation requires root.'
    kvm_setup_validate_user "$user"
    uid=$(id -u -- "$user") || die 'Cannot read KVM user identity.'
    module=$(kvm_setup_cpuinfo | awk '
        $1=="flags" {
            for(i=3;i<=NF;i++) { if($i=="vmx") vmx=1; if($i=="svm") svm=1 }
        }
        END { if(vmx==svm) exit 1; print vmx ? "kvm_intel" : "kvm_amd" }
    ') || die 'No unambiguous VMX/SVM support. Check EC2 Nested Virtualization and the selected instance type.'
    if ! kvm_setup_module_loaded "$module"; then
        modprobe "$module" >&2 || die "Cannot load $module. Check the running kernel modules and EC2 CPU options."
        kvm_setup_module_loaded "$module" || die "Expected $module to be active after modprobe."
        loaded=true
    fi

    # Device creation and udev group assignment can lag module initialization.
    for ((attempt=0; attempt<25; attempt++)); do
        if node=$(kvm_setup_device 2>/dev/null); then
            read -r gid mode <<< "$node"
            if [[ $gid != 0 || $mode == ??[67] ]]; then break; fi
        fi
        sleep 0.2
    done
    [[ -n $node ]] || die 'Missing or invalid /dev/kvm. Inspect the KVM module and udev device mapping.'
    access=$(kvm_setup_access "$user" "$uid") || die "Cannot test /dev/kvm as $user. Check SELinux and device policy."
    if [[ $access == denied ]]; then
        group=$(getent -s files group kvm) || die 'No local kvm group. Inspect the host KVM packages.'
        [[ $gid != 0 && $mode == ?[67]? && $group == kvm:*:"$gid":* && $(getent group kvm) == "$group" ]] ||
            die 'Expected /dev/kvm to grant group read/write to the local kvm group. Check udev and ACLs.'
        groups=$(id -G -- "$user") || die "Cannot read the groups for $user."
        [[ " $groups " != *" $gid "* ]] || die "$user already has kvm membership. Inspect SELinux, ACLs and device policy."
        usermod -aG kvm -- "$user" >&2 || die "Cannot grant $user membership in kvm."
        added=true
        printf 'Host setup: added %s to kvm. Start a new login session before building.\n' "$user" >&2
        access=$(kvm_setup_access "$user" "$uid") ||
            die "Cannot test /dev/kvm after adding $user to kvm. Inspect SELinux and device policy."
    fi
    [[ $access == accessible ]] || die "A fresh session for $user cannot access /dev/kvm."
    jq -cn --arg user "$user" --argjson uid "$uid" --arg module "$module" \
        --argjson loaded "$loaded" --argjson added "$added" '
        {user:$user,uid:$uid,module:$module,module_loaded_by_setup:$loaded,
         group_added:$added,relogin_required:$added,device_access:true}'
)
