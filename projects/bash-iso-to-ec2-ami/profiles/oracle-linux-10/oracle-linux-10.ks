# Unattended installation from the Oracle Linux 10 full DVD and its official package repositories.
# The only installable disk is the disposable virtio target.
cmdline
shutdown
eula --agreed
firstboot --disable
lang en_US.UTF-8
keyboard us
timezone UTC --utc
rootpw --iscrypted --lock !
selinux --enforcing
firewall --enabled --ssh
network --bootproto=dhcp --device=link --activate --onboot=yes --hostname=localhost.localdomain
services --enabled=NetworkManager,sshd
cdrom

ignoredisk --only-use=vda
clearpart --all --initlabel --drives=vda --disklabel=gpt
bootloader --boot-drive=vda --timeout=2 --append="console=tty0 console=ttyS0,115200n8"
part /boot/efi --fstype=efi --size=600 --ondisk=vda
part /boot --fstype=ext4 --size=2048 --ondisk=vda
part / --fstype=ext4 --size=4096 --grow --ondisk=vda

%pre --interpreter=/bin/bash --erroronfail --log=/tmp/isoami-kickstart-pre.log
set -euo pipefail
seed=/run/isoami-ks
source=$(readlink -e -- /dev/disk/by-label/ISOAMI_KS)
[[ $source =~ ^/dev/sr[0-9]+$ && $(blockdev --getro "$source") == 1 ]]
mkdir -m 0700 -- "$seed"
mount -t iso9660 -o ro,nosuid,nodev,noexec -- "$source" "$seed"
(cd -- "$seed" && sha256sum --strict --check --status SHA256SUMS)
/bin/bash "$seed/install-stage.sh" pre
%end

# The DVD bootstraps the guest. The post-install steps refresh it from Oracle production repositories.
%packages --exclude-weakdeps
@core
kernel
kernel-core
kernel-modules-core
kernel-modules
-kernel-uek*
ca-certificates
dnf-plugins-core
dracut
grubby
kmod
rpm
shim-x64
grub2-efi-x64
grub2-tools
efibootmgr
dosfstools
e2fsprogs
nvme-cli
util-linux
selinux-policy-targeted
libselinux-utils
policycoreutils
openssh-server
sudo
NetworkManager
firewalld
jq
cloud-init
python3-pyyaml
gnupg2
unzip
%end

%post --nochroot --interpreter=/bin/bash --erroronfail --log=/mnt/sysroot/var/log/isoami-oracle-repositories.log
set -euo pipefail
/bin/bash /run/isoami-ks/install-stage.sh stage
%end

%post --nochroot --interpreter=/bin/bash --erroronfail --log=/tmp/isoami-kickstart-post.log
set -euo pipefail
/bin/bash /run/isoami-ks/install-stage.sh post
%end
