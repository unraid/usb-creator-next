#!/usr/bin/env bash
# Install packages into a raw Ubuntu cloud image, natively, in a chroot.
# Called by run.sh --preinstall, as root.
#
# usage: preinstall.sh IMAGE PACKAGE...
set -euo pipefail

image=${1:?image required}
shift
[[ $# -gt 0 ]] || { echo "No packages given" >&2; exit 2; }
[[ $EUID -eq 0 ]] || { echo "preinstall.sh must run as root" >&2; exit 2; }
test -f "$image" || { echo "Not a regular file: $image" >&2; exit 2; }

loop=
root=$(mktemp -d)
cleanup() {
    # Lazy and recursive: dev and sys carry the host's own submounts.
    if mountpoint -q "$root"; then umount -R -l "$root"; fi
    if [[ -n "$loop" ]]; then losetup -d "$loop"; fi
    rmdir "$root"
}
trap cleanup EXIT

# The image has too little free space. Its root file system is partition 1.
truncate -s +3G "$image"
growpart "$image" 1
loop=$(losetup --find --show --partscan "$image")
udevadm settle
e2fsck -f -p "${loop}p1" || [[ $? -eq 1 ]]
resize2fs "${loop}p1"

mount "${loop}p1" "$root"
mount --make-private "$root"
for dir in dev sys proc; do
    mount --rbind "/$dir" "$root/$dir"
    mount --make-rslave "$root/$dir"
done
# The image's resolv.conf is a link into /run.
mount -t tmpfs tmpfs "$root/run"
mkdir -p "$root/run/systemd/resolve"
cp -L /etc/resolv.conf "$root/run/systemd/resolve/stub-resolv.conf"

export DEBIAN_FRONTEND=noninteractive
chroot "$root" apt-get update
chroot "$root" apt-get install -y "$@"
chroot "$root" apt-get clean
for dir in run proc sys dev; do umount -R "$root/$dir" || umount -R -l "$root/$dir"; done
# Not lazily: the data must be on the image before it is copied.
umount "$root"
