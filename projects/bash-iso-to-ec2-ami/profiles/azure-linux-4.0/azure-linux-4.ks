# Base Kickstart for the pinned Azure Linux 4 x86_64 ISO.
# In the UEFI live environment run-kickstart.sh verifies the read-only seed
# and checks the disposable disk before creating the approval marker.
# This template locks root and does not provision a login account or SSH key.
text
shutdown
lang en_US.UTF-8
keyboard us
timezone UTC --utc
rootpw --iscrypted --lock !
selinux --enforcing
firewall --enabled --ssh
network --hostname=azurelinux
services --enabled=sshd,systemd-networkd,systemd-resolved
repo --name=azl-offline --baseurl=file:///opt/azl-offline-repo/

ignoredisk --only-use=vda
clearpart --all --initlabel --drives=vda --disklabel=gpt
bootloader --boot-drive=vda --append="console=ttyS0,115200 console=tty0"
part /boot/efi --fstype=efi --size=600 --ondisk=vda
part /boot --fstype=ext4 --size=1024 --ondisk=vda
part pv.01 --size=1 --grow --ondisk=vda
volgroup vg_azl pv.01
logvol swap --vgname=vg_azl --name=lv_swap --fstype=swap --size=512
logvol / --vgname=vg_azl --name=lv_root --fstype=ext4 --size=1 --grow

%pre --erroronfail --log=/tmp/isoami-kickstart-pre.log
set -eu
[ -f /run/isoami-kickstart-approved ]
[ -d /sys/firmware/efi ]
[ -b /dev/vda ]
[ -f /opt/azl-offline-repo/repodata/repomd.xml ]
[ -x /root/post-bootloader.sh ]
[ -x /root/post-install.sh ]
[ "$(lsblk -dn -o NAME,TYPE | awk '$2 == "disk" { print $1 }')" = vda ]
%end

# Packages are from the ISO's offline repository. Additional packages, ENA
# and cloud-init for EC2 are deliberately handled after the base installation.
%packages --nocore
azurelinux-release
azurelinux-repos
setup
rootfiles
shadow-utils
bash
coreutils
dnf5
ca-certificates
glibc-langpack-en
systemd
systemd-networkd
systemd-resolved
kernel
kernel-modules
dracut
grub2-efi-x64
grub2-efi-x64-modules
shim
efibootmgr
lvm2
e2fsprogs
dosfstools
openssh-server
selinux-policy-targeted
firewalld
cracklib-dicts
nvme-cli
iproute
%end

%post --nochroot --erroronfail --log=/mnt/sysroot/var/log/isoami-kickstart-post.log
set -eu
install -m 0700 /root/post-install.sh /mnt/sysroot/tmp/isoami-azl-post-install.sh
chroot /mnt/sysroot /bin/bash /tmp/isoami-azl-post-install.sh
rm -f /mnt/sysroot/tmp/isoami-azl-post-install.sh
/bin/bash /root/post-bootloader.sh
test -s /mnt/sysroot/boot/efi/EFI/BOOT/BOOTX64.EFI
%end
