#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/../.." && pwd)

appimage=
dev_image=
backup_zip=
ready_metadata=
customization=skip
preinstall=
artifacts_root="$repo_root/build/e2e-qemu"
cache=${USB_CREATOR_E2E_CACHE:-"$HOME/.cache/unraid-usb-creator-e2e"}

usage() {
    cat <<'EOF'
usage: e2e/qemu/run.sh --appimage PATH (--dev-image PATH | --custom-backup ZIP) [--ready-metadata IMAGE_JSON] [--customize] [--preinstall] [--artifacts PATH]

--preinstall  Install the guest's packages into a copy of its disk image before
              it boots, through sudo and a loop device. For a host without KVM,
              where installing them inside the guest takes 15 minutes or more.
              The host must have the guest's architecture.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --appimage) appimage=${2:?}; shift 2 ;;
        --ready-metadata) ready_metadata=${2:?}; shift 2 ;;
        --customize) customization=customized; shift ;;
        --preinstall) preinstall=1; shift ;;
        --dev-image) dev_image=${2:?}; shift 2 ;;
        --custom-backup) backup_zip=${2:?}; shift 2 ;;
        --artifacts) artifacts_root=${2:?}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

test -f "$appimage" || { echo "AppImage not found: $appimage" >&2; exit 2; }
if [[ -n "$backup_zip" ]]; then
    [[ -z "$dev_image" && -z "$ready_metadata" && "$customization" == skip ]] || {
        echo '--custom-backup cannot be combined with --dev-image, --ready-metadata or --customize' >&2
        exit 2
    }
    dev_image=$backup_zip
fi
test -f "$dev_image" || { echo "Development image not found: $dev_image" >&2; exit 2; }
[[ "$customization" == skip || -n "$ready_metadata" ]] || { echo '--customize requires --ready-metadata' >&2; exit 2; }

# The guest has the AppImage's architecture: e_machine in its ELF header.
case "$(od -An -tu2 -j18 -N2 "$appimage" | tr -d ' ')" in
    62) guest_arch=x86_64; image_arch=amd64 ;;
    183) guest_arch=aarch64; image_arch=arm64 ;;
    *) echo "Not an x86_64 or aarch64 AppImage: $appimage" >&2; exit 2 ;;
esac

for command in cloud-localds curl mcopy mdir mlabel parted qemu-img \
    "qemu-system-$guest_arch" scp sha256sum ssh ssh-keygen; do
    command -v "$command" >/dev/null || {
        echo "Missing required command: $command" >&2
        exit 2
    }
done

if [[ -n "$ready_metadata" ]]; then
    command -v zstd >/dev/null || { echo "Missing required command: zstd" >&2; exit 2; }
fi

mkdir -p "$cache" "$artifacts_root"
cache=$(cd "$cache" && pwd)
artifacts_root=$(cd "$artifacts_root" && pwd)
artifacts="$artifacts_root/run-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$artifacts"

base_name=noble-server-cloudimg-$image_arch.img
base_url="https://cloud-images.ubuntu.com/noble/current/$base_name"
checksums_url="https://cloud-images.ubuntu.com/noble/current/SHA256SUMS"
base_image="$cache/$base_name"

if [[ ! -f "$base_image" ]]; then
    tmp_download="$base_image.partial"
    curl --fail --location --retry 3 --output "$tmp_download" "$base_url"
    curl --fail --location --retry 3 --output "$cache/SHA256SUMS" "$checksums_url"
    expected=$(awk -v file="*$base_name" '$2 == file || $2 == substr(file, 2) {print $1}' "$cache/SHA256SUMS")
    test -n "$expected" || { echo "No checksum found for $base_name" >&2; exit 3; }
    actual=$(sha256sum "$tmp_download" | awk '{print $1}')
    test "$actual" = "$expected" || { echo "Ubuntu image checksum mismatch" >&2; exit 3; }
    mv "$tmp_download" "$base_image"
fi

packages=(at-spi2-core dbus-x11 dosfstools imagemagick libegl1 libfuse2t64 libgl1
    libopengl0 libxcb-cursor0 openbox python3-dogtail udisks2 unzip xvfb)
# debian/lib.sh leaves libxkbcommon out of the aarch64 AppImage, because every
# desktop has it. This guest is a server image. The x86_64 AppImage bundles it.
[[ "$guest_arch" != aarch64 ]] || packages+=(libxkbcommon-x11-0)

if [[ -n "$preinstall" ]]; then
    [[ "$guest_arch" == "$(uname -m)" ]] || { echo "--preinstall needs a $guest_arch host" >&2; exit 2; }
    prepared_image="$cache/preinstalled-$base_name"
    if [[ ! -f "$prepared_image" ]]; then
        qemu-img convert -O raw "$base_image" "$prepared_image.partial"
        sudo "$script_dir/preinstall.sh" "$prepared_image.partial" "${packages[@]}"
        qemu-img convert -O qcow2 "$prepared_image.partial" "$prepared_image.qcow2"
        rm "$prepared_image.partial"
        mv "$prepared_image.qcow2" "$prepared_image"
    fi
    base_image=$prepared_image
fi

state=$(mktemp -d "${TMPDIR:-/tmp}/usb-creator-qemu-e2e.XXXXXX")
case "$state" in
    "${TMPDIR:-/tmp}"/usb-creator-qemu-e2e.*) ;;
    *) echo "Unexpected temporary path: $state" >&2; exit 4 ;;
esac

qemu_pid=
cleanup() {
    if [[ -n "$qemu_pid" ]] && kill -0 "$qemu_pid" 2>/dev/null; then
        kill "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
    fi
    rm -rf "$state"
}
trap cleanup EXIT

overlay="$state/system.qcow2"
target="$state/target.raw"
seed="$state/seed.img"
key="$state/id_ed25519"
qemu-img create -q -f qcow2 -F qcow2 -b "$base_image" "$overlay" 24G
target_size=2147483648
if [[ -n "$ready_metadata" ]]; then
    target_size=$(python3 - "$ready_metadata" "$dev_image" <<'PYMETA'
import hashlib, json, pathlib, sys
meta=json.loads(pathlib.Path(sys.argv[1]).read_text())
with open(sys.argv[2],'rb') as stream: digest=hashlib.file_digest(stream,'sha256').hexdigest()
assert meta['schema']=='unraid.ready-image.v1' and meta['init_format']=='UNRAID-RAW'
assert digest==meta['image_download_sha256']
size=meta['extract_size']
assert isinstance(size,int) and 0<size<=128*1024**3
print(size+1048576)
PYMETA
    )
fi
qemu-img create -q -f raw "$target" "$target_size"
ssh-keygen -q -t ed25519 -N '' -f "$key"
public_key=$(<"$key.pub")

cat >"$state/meta-data" <<EOF
instance-id: usb-creator-e2e
local-hostname: usb-creator-e2e
EOF
cat >"$state/user-data" <<EOF
#cloud-config
users:
  - name: e2e
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $public_key
package_update: true
packages:
$(printf '  - %s\n' "${packages[@]}")
runcmd:
  - [ sh, -c, 'systemctl enable --now udisks2.service || true' ]
  - [ cloud-init-per, once, ready, touch, /var/tmp/usb-creator-e2e-ready ]
EOF

cloud-localds "$seed" "$state/user-data" "$state/meta-data"

ssh_port=${USB_CREATOR_E2E_SSH_PORT:-22222}
if command -v ss >/dev/null && ss -ltn | awk '{print $4}' | grep -q ":$ssh_port$"; then
    echo "SSH port is already in use: $ssh_port" >&2
    exit 4
fi

accel=tcg
cpu=max
smp=4
if [[ "$guest_arch" == "$(uname -m)" && -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then
    accel=kvm
    cpu=host
    smp=2
fi

if [[ "$guest_arch" == aarch64 ]]; then
    # The arm64 cloud image boots through UEFI only.
    firmware=
    for candidate in /usr/share/qemu-efi-aarch64/QEMU_EFI.fd /usr/share/edk2/aarch64/QEMU_EFI.fd; do
        if [[ -f "$candidate" ]]; then firmware=$candidate; break; fi
    done
    test -n "$firmware" || { echo "Missing arm64 UEFI firmware (qemu-efi-aarch64)" >&2; exit 2; }
    machine=(-machine "virt,gic-version=max,accel=$accel" -bios "$firmware")
    # Emulating the default pointer authentication algorithm is very slow.
    [[ "$accel" == kvm ]] || cpu=max,pauth-impdef=on
else
    machine=(-machine "q35,accel=$accel")
fi
echo "Guest: $guest_arch, accelerator: $accel"

"qemu-system-$guest_arch" \
    "${machine[@]}" \
    -cpu "$cpu" -smp "$smp" -m 4096 \
    -display none -serial "file:$artifacts/qemu.log" \
    -drive "if=virtio,format=qcow2,file=$overlay" \
    -drive "if=virtio,format=raw,readonly=on,file=$seed" \
    -drive "if=none,id=e2eusb,format=raw,file=$target" \
    -device qemu-xhci,id=xhci \
    -device usb-storage,bus=xhci.0,drive=e2eusb,removable=on,serial=E2E000000000001 \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$ssh_port-:22" \
    -device virtio-net-pci,netdev=net0 \
    -no-reboot &
qemu_pid=$!

ssh_opts=(-i "$key" -p "$ssh_port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
scp_opts=(-i "$key" -P "$ssh_port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
for _ in $(seq 1 180); do
    if ssh "${ssh_opts[@]}" e2e@127.0.0.1 'test -e /var/tmp/usb-creator-e2e-ready' 2>/dev/null; then
        break
    fi
    if ! kill -0 "$qemu_pid" 2>/dev/null; then
        echo "QEMU exited before the guest became ready" >&2
        exit 5
    fi
    sleep 5
done
ssh "${ssh_opts[@]}" e2e@127.0.0.1 'test -e /var/tmp/usb-creator-e2e-ready'

ssh "${ssh_opts[@]}" e2e@127.0.0.1 'sudo mkdir -p /opt/usb-creator-e2e && sudo chown e2e:e2e /opt/usb-creator-e2e'
capture_id=${USB_CREATOR_CAPTURE_ID:-${GITHUB_SHA:-local}}
[[ "$capture_id" =~ ^[A-Za-z0-9._-]+$ ]] || {
    echo "Invalid capture id: $capture_id" >&2
    exit 4
}
printf '%s\n' "$capture_id" >"$state/capture-id"
scp "${scp_opts[@]}" "$appimage" e2e@127.0.0.1:/opt/usb-creator-e2e/creator.AppImage
if [[ -n "$backup_zip" ]]; then
    scp "${scp_opts[@]}" "$backup_zip" e2e@127.0.0.1:/opt/usb-creator-e2e/unraid-backup.zip
elif [[ -n "$ready_metadata" ]]; then
    scp "${scp_opts[@]}" "$dev_image" e2e@127.0.0.1:/opt/usb-creator-e2e/ready-image.img.zst
    scp "${scp_opts[@]}" "$ready_metadata" e2e@127.0.0.1:/opt/usb-creator-e2e/ready-image.json
else
    scp "${scp_opts[@]}" "$dev_image" e2e@127.0.0.1:/opt/usb-creator-e2e/unraid-dev-image.zip
fi
scp "${scp_opts[@]}" "$state/capture-id" e2e@127.0.0.1:/opt/usb-creator-e2e/capture-id
scp "${scp_opts[@]}" "$script_dir/guest/drive_creator.py" "$script_dir/guest/run-e2e.sh" e2e@127.0.0.1:/opt/usb-creator-e2e/
if [[ "$customization" == customized ]]; then
    printf '1\n' >"$state/customize"
    scp "${scp_opts[@]}" "$state/customize" e2e@127.0.0.1:/opt/usb-creator-e2e/customize
fi

set +e
ssh "${ssh_opts[@]}" e2e@127.0.0.1 'sudo bash /opt/usb-creator-e2e/run-e2e.sh'
guest_status=$?
set -e
ssh "${ssh_opts[@]}" e2e@127.0.0.1 \
    'sudo tar -C /opt/usb-creator-e2e/artifacts -cf - .' \
    | tar -C "$artifacts" -xf - || true
if [[ $guest_status -ne 0 ]]; then
    echo "Guest UI journey failed with exit code $guest_status" >&2
    exit "$guest_status"
fi
ssh "${ssh_opts[@]}" e2e@127.0.0.1 'sudo poweroff' || true

for _ in $(seq 1 60); do
    kill -0 "$qemu_pid" 2>/dev/null || break
    sleep 1
done
if kill -0 "$qemu_pid" 2>/dev/null; then
    echo "Guest did not power off within 60 seconds" >&2
    exit 6
fi
wait "$qemu_pid" || true
qemu_pid=

cp --sparse=always "$target" "$artifacts/target.raw"
if [[ -n "$backup_zip" ]]; then
    "$script_dir/verify-image.sh" "$artifacts/target.raw" "$backup_zip" backup | tee "$artifacts/verification.txt"
elif [[ -n "$ready_metadata" ]]; then
    python3 "$script_dir/verify-ready-image.py" "$artifacts/target.raw" "$dev_image" "$ready_metadata" "$customization" | tee "$artifacts/verification.txt"
else
    "$script_dir/verify-image.sh" "$artifacts/target.raw" "$dev_image" | tee "$artifacts/verification.txt"
fi
echo "E2E evidence: $artifacts"
