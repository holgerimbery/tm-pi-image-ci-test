#!/bin/bash
# CI builder for the TasmotaMatter Raspberry Pi appliance image (experimental).
# Runs on a GitHub-hosted x64 runner: boots the Raspberry Pi OS Lite arm64
# image in QEMU (aarch64, TCG), lets the real first-boot provisioning run on
# the "device", verifies the stack, then strips all provisioning state so the
# shipped image stays unprovisioned (credentials, LAN IP and CA certificate
# are generated on the user's device at first boot, like the PiBakery path).
#
# Required environment:
#   OS_IMAGE_URL  full URL of a Raspberry Pi OS Lite arm64 .img.xz (pinned)
#   OUT_DIR       output directory for the final .img.xz
#   REF           release tag or branch, used for the artifact name
# The repository checkout (containing advanced/raspberry) is the cwd.
set -euo pipefail

: "${OS_IMAGE_URL:?Set OS_IMAGE_URL}"
: "${OUT_DIR:?Set OUT_DIR}"
REF="${REF:-dev}"
VM_USER=ciadmin
# openssl rand avoids a SIGPIPE broken-pipe failure that `tr ... | head` hits under pipefail.
VM_PASSWORD=$(openssl rand -hex 12)
SSH="ssh -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10"
SCP="scp -P 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
WORK="$PWD/work"
mkdir -p "$WORK" "$OUT_DIR"
DISK="$WORK/disk.img"
SERIAL="$WORK/serial.log"
MNT="$WORK/mnt"
INITD="$WORK/initrd"

fail() {
    echo "::error:: $*"
    echo "----- serial log (tail) -----"
    tail -n 80 "$SERIAL" 2>/dev/null || true
    exit 1
}

echo "== Download base image =="
BASE_NAME=$(basename "$OS_IMAGE_URL")
wget -q "$OS_IMAGE_URL" -O "$WORK/$BASE_NAME"
wget -q "${OS_IMAGE_URL}.sha256" -O "$WORK/$BASE_NAME.sha256"
(cd "$WORK" && sha256sum -c "$BASE_NAME.sha256") || fail "base image checksum mismatch"
# Decompress straight into the working disk to keep runner disk usage down.
xz -dc "$WORK/$BASE_NAME" > "$DISK"
rm -f "$WORK/$BASE_NAME" "$WORK/$BASE_NAME.sha256"

echo "== Simulate Raspberry Pi Imager user provisioning =="
# Same mechanism Imager uses: userconf.txt (user:hash) + ssh stub on the boot
# partition. These are removed again during cleanup; the shipped image has
# neither, exactly like an official OS image.
mount_p1() {
    sudo mount -o rw "${LOOP}p1" "$MNT" || { ls -l "${LOOP}"* 2>&1; sudo fdisk -l "$DISK" 2>&1; fail "cannot mount boot partition ${LOOP}p1"; }
}
umount_p1() {
    sync
    sudo umount "$MNT" || sudo umount -l "$MNT" || fail "cannot unmount $MNT"
}

LOOP=$(sudo losetup -Pf --show "$DISK")
[ -n "$LOOP" ] || fail "losetup returned no device"
# The kernel scans partitions asynchronously; give the p* nodes a moment.
for _ in $(seq 1 20); do [ -e "${LOOP}p1" ] && break; sleep 0.5; done
[ -e "${LOOP}p1" ] || fail "no p1 partition node for $LOOP (fdisk: $(sudo fdisk -l "$DISK" 2>&1 | tr '\n' ' '))"

mkdir -p "$MNT"
mount_p1
BOOT="$MNT"
sudo bash -c "echo '$VM_USER:$(openssl passwd -6 "$VM_PASSWORD")' > '$BOOT/userconf.txt'"
sudo touch "$BOOT/ssh"
umount_p1

echo "== Extract the arm64 kernel from the boot partition =="
mount_p1
KERNEL=$(ls "$MNT"/kernel8.img "$MNT"/kernel_8.img "$MNT"/Image 2>/dev/null | head -n1 || true)
[ -n "$KERNEL" ] || fail "no arm64 kernel found on the boot partition"
cp "$KERNEL" "$WORK/kernel.img"
umount_p1

# The Raspberry Pi kernel ships without a PCI host-bridge driver for QEMU's
# virt machine, so NVMe/PCI-virtio devices never appear. The kernel does carry
# virtio_mmio/virtio_blk/virtio_net as modules though, so we boot with a tiny
# initramfs that loads them and mounts the root over the MMIO transport.
# (QEMU-side we therefore use virtio-*-device, not the PCI variants.)
echo "== Build a minimal initramfs with the virtio modules =="
ROOTMNT="$WORK/rootfs"
mkdir -p "$ROOTMNT" "$INITD" "$INITD/modules"
sudo mount "${LOOP}p2" "$ROOTMNT"
# The image may carry several kernel flavors; pick the one matching the
# kernel8.img we extracted (embedded "Linux version ..." string), then collect
# the virtio modules (virtio*.ko under drivers/virtio, virtio_blk.ko under
# drivers/block).
# find -L: the rootfs is usr-merged (lib is a symlink), and find does not
# follow symlinked path components by default.
has_virtio_mmio() { sudo find -L "$ROOTMNT/lib/modules/$1" -name 'virtio_mmio.ko*' 2>/dev/null | grep -q .; }
KVER=$(strings -a "$WORK/kernel.img" 2>/dev/null | grep -m1 -oE 'Linux version [0-9][^ ]*' | awk '{print $3}' || true)
if [ -z "$KVER" ] || [ ! -d "$ROOTMNT/lib/modules/$KVER" ] || ! has_virtio_mmio "$KVER"; then
    # Fall back to the flavor directory that actually ships virtio_mmio.
    for d in $(ls "$ROOTMNT/lib/modules"); do
        if has_virtio_mmio "$d"; then KVER="$d"; break; fi
    done
fi
if [ -z "$KVER" ]; then
    echo "== DIAGNOSTICS =="
    echo "lib/modules listing:"; ls -la "$ROOTMNT/lib/modules/" 2>&1 || true
    echo "kernel module dirs:"; ls "$ROOTMNT/lib/modules/" 2>&1 || true
    echo "virtio files anywhere under lib/modules:"; sudo find -L "$ROOTMNT/lib/modules" -name '*virtio*' 2>/dev/null | head -n 30 || true
    echo "total .ko files:"; sudo find -L "$ROOTMNT/lib/modules" -name '*.ko*' 2>/dev/null | wc -l || true
    echo "boot dir:"; ls "$ROOTMNT/boot/" 2>&1 || true
    for cfg in $(sudo find -L "$ROOTMNT/lib/modules" -maxdepth 2 -name config 2>/dev/null) $(ls "$ROOTMNT"/boot/config-* 2>/dev/null); do
        [ -f "$cfg" ] && { echo "== config: $cfg =="; sudo grep -E 'VIRTIO|NVME|PCI_HOST|BLK_DEV_|MMC' "$cfg" 2>/dev/null | head -n 40; }
    done
    fail "no usable modules directory in the rootfs"
fi
echo "Using modules for kernel $KVER"
MODROOT="$ROOTMNT/lib/modules/$KVER"
sudo find -L "$MODROOT" -name 'virtio*.ko*' -exec cp -a {} "$INITD/modules/" \; 2>/dev/null || true
ls "$INITD"/modules/ | grep -q 'virtio_mmio' || {
    echo "virtio files in tree:"; sudo find -L "$MODROOT" -name 'virtio*' 2>&1 | head -n 20 || true
    fail "kernel $KVER has no virtio_mmio module"
}
ls "$INITD"/modules/ | grep -q 'virtio_blk' || fail "kernel $KVER has no virtio_blk module"
# The kernel cannot load zstd-compressed .ko from the initramfs; unpack them here.
for z in "$INITD"/modules/*.ko.zst; do [ -e "$z" ] && zstd -qdf "$z"; done
ls "$INITD"/modules/ | grep -q 'virtio_blk' || fail "virtio_blk module missing for $KVER"
sudo chown -R "$(id -u):$(id -g)" "$INITD"
# busybox-static installs /bin/busybox.
[ -x /bin/busybox ] || fail "busybox-static not installed"
mkdir -p "$INITD/bin"
sudo cp /bin/busybox "$INITD/bin/busybox"
sudo chown -R "$(id -u):$(id -g)" "$INITD/bin"
chmod +x "$INITD/bin/busybox"
cat > "$INITD/init" <<'INIT'
#!/bin/busybox sh
exec /bin/busybox sh -c '
    /bin/busybox --install -s / 2>/dev/null || true
    mount -t proc proc /proc
    mount -t sysfs sysfs /sys
    mount -t devtmpfs devtmpfs /dev 2>/dev/null || mdev -s
    # Bring up the MMIO virtio bus and block device (a few attempts: devices
    # may appear after the driver is loaded).
    i=0
    while [ $i -lt 30 ]; do
        for m in /modules/*.ko; do insmod "$m" 2>/dev/null || true; done
        [ -e /dev/vda ] && break
        sleep 1
        i=$((i+1))
    done
    if [ ! -e /dev/vda ]; then
        echo "initramfs: /dev/vda never appeared" > /dev/console
        sleep 3600
        exit 1
    fi
    mkdir -p /newroot
    mount -t ext4 /dev/vda2 /newroot || mount /dev/vda2 /newroot
    mount --move /proc /newroot/proc
    mount --move /sys /newroot/sys
    mount --move /dev /newroot/dev
    exec switch_root /newroot /sbin/init
'
INIT
chmod +x "$INITD/init"
( cd "$INITD" && find . | cpio -o -H newc --quiet | gzip -9 > "$WORK/initrd.img" )
sudo umount "$ROOTMNT"

echo "== Boot in QEMU and wait for SSH =="
QEMU=(qemu-system-aarch64 -machine virt -cpu cortex-a72 -smp 4 -m 4G -accel tcg
      -kernel "$WORK/kernel.img" -initrd "$WORK/initrd.img"
      -append "console=ttyAMA0,115200 root=/dev/vda2 rw earlycon"
      -drive "file=$DISK,format=raw,if=none,id=disk" -device virtio-blk-device,drive=disk
      -netdev "user,id=net,hostfwd=tcp:127.0.0.1:2222-:22" -device virtio-net-device,netdev=net
      -display none -serial "file:$SERIAL" -no-reboot -pidfile "$WORK/qemu.pid")
"${QEMU[@]}" &
QEMU_PID=$!
trap 'kill "$QEMU_PID" 2>/dev/null || true' EXIT

for _ in $(seq 1 120); do   # up to 30 minutes
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then fail "QEMU exited before SSH came up"; fi
    if $SSH "$VM_USER@127.0.0.1" true 2>/dev/null; then break; fi
    sleep 15
done
$SSH "$VM_USER@127.0.0.1" true 2>/dev/null || fail "SSH did not come up in time"
echo "SSH is up."

echo "== Run the real first-boot provisioning on the device =="
$SCP -r "$PWD/advanced/raspberry" "$VM_USER@127.0.0.1:/tmp/raspberry" >/dev/null
$SSH "$VM_USER@127.0.0.1" "sudo bash -s" <<'PROVISION'
set -e
mkdir -p /usr/local/lib/tasmotamatter
cp -r /tmp/raspberry /usr/local/lib/tasmotamatter/raspberry
install -m 0644 /usr/local/lib/tasmotamatter/raspberry/scripts/tasmotamatter-firstboot.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now tasmotamatter-firstboot.service
PROVISION

for _ in $(seq 1 240); do   # up to 2 hours for apt + docker pulls under emulation
    if $SSH "$VM_USER@127.0.0.1" "test -f /opt/tasmotamatter/.provisioned" 2>/dev/null; then break; fi
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then fail "QEMU exited during provisioning"; fi
    sleep 30
done
$SSH "$VM_USER@127.0.0.1" "test -f /opt/tasmotamatter/.provisioned" 2>/dev/null \
    || fail "first-boot provisioning did not finish in time"

echo "== Verify the provisioned stack =="
$SSH "$VM_USER@127.0.0.1" 'sudo bash -s' <<'VERIFY'
set -e
docker ps --format '{{.Names}}' | grep -qx tasmotamatter
docker ps --format '{{.Names}}' | grep -qx tasmotamatter-mosquitto
docker ps --format '{{.Names}}' | grep -qx tasmotamatter-caddy
HOST=$(grep -m1 '^CADDY_HTTPS_HOST=' /opt/tasmotamatter/.env | cut -d= -f2)
curl -sk --fail "https://$HOST:8443/api/status" >/dev/null
curl -sk --fail "https://$HOST:8443/ca" | grep -q 'BEGIN CERTIFICATE'
sudo tasmotamatter-credentials show >/dev/null
systemctl is-active --quiet tasmotamatter-helper
echo "verification passed"
VERIFY

echo "== Strip provisioning state (ship unprovisioned) =="
$SSH "$VM_USER@127.0.0.1" "sudo bash -s" <<'CLEANUP'
set -e
systemctl disable --now tasmotamatter-helper.service tasmotamatter-autoupdate.timer 2>/dev/null || true
cd /opt/tasmotamatter && docker compose --env-file .env down -v >/dev/null 2>&1 || true
rm -rf /opt/tasmotamatter /opt/tasmotamatter-src /srv/tasmotamatter
rm -rf /usr/local/lib/tasmotamatter /usr/local/bin/tasmotamatter-credentials
rm -f /etc/systemd/system/tasmotamatter-*.service /etc/systemd/system/tasmotamatter-*.timer
rm -f /etc/systemd/system/multi-user.target.wants/tasmotamatter-* \
      /etc/systemd/system/timers.target.wants/tasmotamatter-*
rm -rf /var/lib/docker
rm -f /etc/ssh/ssh_host_*
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
pkill -u "$SUDO_USER" 2>/dev/null || true
userdel -r -f "$SUDO_USER" 2>/dev/null || true
rm -rf /home/"$SUDO_USER" /root/.ssh /tmp/raspberry /var/log/tasmotamatter-update.log
find /root /home -name '.*history' -delete 2>/dev/null || true
rm -rf /var/log/journal
systemctl daemon-reload
CLEANUP
$SSH "$VM_USER@127.0.0.1" "sudo poweroff" 2>/dev/null || true
for _ in $(seq 1 60); do kill -0 "$QEMU_PID" 2>/dev/null || break; sleep 5; done
kill "$QEMU_PID" 2>/dev/null || true
wait "$QEMU_PID" 2>/dev/null || true
trap - EXIT

echo "== Remove the simulated Imager provisioning from the boot partition =="
sudo losetup -d "$LOOP" || true
LOOP=$(sudo losetup -Pf --show "$DISK")
mount_p1
sudo rm -f "$MNT/userconf.txt" "$MNT/ssh"
umount_p1
sudo mount "${LOOP}p2" "$MNT"
sudo truncate -s 0 "$MNT/etc/machine-id"   # host-side safety net
sync
sudo umount "$MNT"
sudo losetup -d "$LOOP"

echo "== Compress the final image =="
OUT="$OUT_DIR/tasmotamatter-raspberry-experimental-$REF.img.xz"
xz -9 -c "$DISK" > "$OUT"
ls -lh "$OUT"