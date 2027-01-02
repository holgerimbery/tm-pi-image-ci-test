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
WORK="$PWD/work"
mkdir -p "$WORK" "$OUT_DIR"
# CI logs into the VM with a generated key (cloud-init installs it on first
# boot); no password auth, so everything stays non-interactive.
SSH_KEY="$WORK/ci_key"
ssh-keygen -q -t ed25519 -N '' -f "$SSH_KEY"
SSH="ssh -i $SSH_KEY -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o BatchMode=yes"
SCP="scp -i $SSH_KEY -P 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
DISK="$WORK/disk.img"
SERIAL="$WORK/serial.log"
MNT="$WORK/mnt"

fail() {
    echo "::error:: $*"
    echo "----- network/disk related serial lines -----"
    grep -aE 'virtio|end0|eth0|wlan0|LINK|dhcp|DHCP|vda|nvme|mmc' "$SERIAL" 2>/dev/null | tail -n 60 || true
    echo "----- serial log (tail) -----"
    tail -n 120 "$SERIAL" 2>/dev/null || true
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

echo "== Simulate Raspberry Pi Imager user provisioning (cloud-init) =="
# Trixie images are provisioned through cloud-init NoCloud files on the boot
# partition - the same mechanism Raspberry Pi Imager 2.0 uses. We write
# user-data/meta-data with an SSH key for the CI user plus an ssh stub for
# sshswitch.service. Originals (if the image ships placeholders) are backed
# up and restored during cleanup, so the shipped image stays unprovisioned.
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

mkdir -p "$MNT" "$WORK/bootorig"
mount_p1
for f in user-data meta-data network-config; do
    [ -f "$MNT/$f" ] && cp "$MNT/$f" "$WORK/bootorig/$f"
done
SSH_PUB=$(cat "$SSH_KEY.pub")
cat > "$WORK/user-data" <<EOF
#cloud-config
hostname: tasmotamatter
users:
  - name: $VM_USER
    groups: [sudo]
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - $SSH_PUB
ssh_pwauth: false
EOF
printf 'instance-id: tasmotamatter-ci\nlocal-hostname: tasmotamatter\n' > "$WORK/meta-data"
sudo cp "$WORK/user-data" "$WORK/meta-data" "$MNT/"
sudo touch "$MNT/ssh"
sync
umount_p1

echo "== Extract the arm64 kernel from the boot partition =="
mount_p1
KERNEL=$(ls "$MNT"/kernel8.img "$MNT"/kernel_8.img "$MNT"/Image 2>/dev/null | head -n1 || true)
[ -n "$KERNEL" ] || fail "no arm64 kernel found on the boot partition"
cp "$KERNEL" "$WORK/kernel.img"
umount_p1

# The Raspberry Pi OS kernel targets real hardware: it has no PCI host-bridge
# driver for QEMU's virt machine and no virtio drivers at all, so neither NVMe
# nor virtio disk/network would be usable. To boot and verify the image in CI
# we therefore cross-compile a QEMU-only kernel from the same source with the
# virtio stack built in, and install its modules inside the running VM only.
# The shipped image keeps its original boot partition and modules untouched;
# the cleanup step removes the CI kernel's module directory again.
LINUX_REF="${LINUX_REF:-rpi-6.18.y}"
echo "== Cross-compile a QEMU boot kernel (ref: $LINUX_REF) =="
ROOTMNT="$WORK/rootfs"
mkdir -p "$ROOTMNT"
sudo mount "${LOOP}p2" "$ROOTMNT"

# Base the custom kernel on the shipped config (kernel8.img is the rpi-v8
# flavor; fall back to any config-* shipped on the rootfs).
SHIPPED_CONFIG=$(ls "$ROOTMNT"/boot/config-*v8 2>/dev/null | head -n1 || true)
[ -n "$SHIPPED_CONFIG" ] || SHIPPED_CONFIG=$(ls "$ROOTMNT"/boot/config-* 2>/dev/null | head -n1 || true)
[ -n "$SHIPPED_CONFIG" ] || fail "no kernel config found in the rootfs"
echo "Base config: $SHIPPED_CONFIG"

SRC="$WORK/linux"
git clone --quiet --depth 1 --branch "$LINUX_REF" https://github.com/raspberrypi/linux "$SRC"
cp "$SHIPPED_CONFIG" "$SRC/.config"
KCFG() { "$SRC/scripts/config" --file "$SRC/.config" "$@"; }
# QEMU virt needs the MMIO virtio stack built in (root disk + network with no
# module dependencies at boot) plus the generic PCI host bridge for good measure.
for opt in PCI_HOST_GENERIC VIRTIO VIRTIO_MMIO VIRTIO_BLK VIRTIO_NET VIRTIO_PCI VIRTIO_CONSOLE; do
    KCFG --enable "$opt" 2>/dev/null || true
done
# Trim debug info to keep the CI build fast.
for opt in DEBUG_INFO DEBUG_INFO_NONE DEBUG_INFO_DWARF4 DEBUG_INFO_DWARF5 DEBUG_INFO_SPLIT GDB_SCRIPTS DEBUG_INFO_BTF; do
    KCFG --disable "$opt" 2>/dev/null || true
done
make -C "$SRC" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig >/dev/null
make -C "$SRC" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j"$(nproc)" Image modules
# kernelversion output can carry "make: Entering/Leaving directory" lines; keep just the version.
# kernelrelease (not kernelversion) includes the localversion suffix from the
# shipped config (e.g. 6.18.71-v8+), which is the actual module directory name.
KVER=$(make -C "$SRC" ARCH=arm64 -s kernelrelease 2>/dev/null | grep -E '^[0-9]' | tail -n 1)
[ -n "$KVER" ] || fail "could not determine the custom kernel release"
echo "Custom kernel release: $KVER"

# Stage the modules for transfer into the VM (installed under /lib/modules there,
# keyed by the custom release, so the shipped module trees stay untouched).
MODSTAGE="$WORK/modstage"
make -C "$SRC" ARCH=arm64 INSTALL_MOD_PATH="$MODSTAGE" modules_install >/dev/null
tar -C "$MODSTAGE" -czf "$WORK/modules.tar.gz" lib
rm -rf "$MODSTAGE"
sudo umount "$ROOTMNT"

echo "== Boot in QEMU and wait for SSH =="
QEMU=(qemu-system-aarch64 -machine virt -cpu cortex-a72 -smp 4 -m 4G -accel tcg
      -kernel "$SRC/arch/arm64/boot/Image"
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

echo "== Install the CI kernel's modules in the VM =="
ls -lh "$WORK/modules.tar.gz"
tar -tzf "$WORK/modules.tar.gz" | head -n 3 || true   # head closes the pipe; ignore SIGPIPE
$SCP "$WORK/modules.tar.gz" "$VM_USER@127.0.0.1:/tmp/" >/dev/null
# Extract under /usr on usr-merged rootfs: the tarball's "lib" directory entry
# would otherwise replace the /lib -> usr/lib symlink and break the dynamic
# loader (sudo and friends stop executing).
$SSH "$VM_USER@127.0.0.1" "
    set -e
    if [ -L /lib ]; then DEST=/usr; else DEST=/; fi
    echo \"extracting to \$DEST\"
    sudo tar -xzf /tmp/modules.tar.gz -C \"\$DEST\"
    echo \"/lib readlink: \$(readlink /lib || echo none)\"
    sudo ls /lib/modules/ || true
    sudo ls \"\$DEST/lib/modules/\" || true
    test -d /lib/modules/$KVER || { echo \"MISSING /lib/modules/$KVER\"; exit 1; }
    sudo depmod $KVER
    rm -f /tmp/modules.tar.gz
    echo modules-installed
"

echo "== Run the real first-boot provisioning on the device =="
$SCP -r "$PWD/advanced/raspberry" "$VM_USER@127.0.0.1:/tmp/raspberry" >/dev/null
$SSH "$VM_USER@127.0.0.1" "sudo bash -s" <<'PROVISION'
set -e
mkdir -p /usr/local/lib/tasmotamatter
cp -r /tmp/raspberry /usr/local/lib/tasmotamatter/raspberry
install -m 0644 /usr/local/lib/tasmotamatter/raspberry/scripts/tasmotamatter-firstboot.service /etc/systemd/system/
# The repo may be checked out without exec bits; make the scripts runnable.
chmod 0755 /usr/local/lib/tasmotamatter/raspberry/scripts/first-boot.sh \
           /usr/local/lib/tasmotamatter/raspberry/scripts/update.sh \
           /usr/local/lib/tasmotamatter/raspberry/scripts/pi-helper.py \
           /usr/local/lib/tasmotamatter/raspberry/scripts/tasmotamatter-credentials
systemctl daemon-reload
if ! systemctl enable --now tasmotamatter-firstboot.service; then
    echo "---- first-boot unit failed; dumping logs ----"
    systemctl status -l --no-pager tasmotamatter-firstboot.service || true
    journalctl -u tasmotamatter-firstboot.service --no-pager -n 200 || true
    exit 1
fi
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
rm -rf /home/"$SUDO_USER" /root/.ssh /tmp/raspberry /var/log/tasmotamatter-update.log /var/log/tasmotamatter-apt.log
find /root /home -name '.*history' -delete 2>/dev/null || true
rm -rf /var/log/journal
systemctl daemon-reload
CLEANUP
# Remove the CI kernel's module tree so the shipped image only contains the
# original Raspberry Pi OS modules (the custom kernel itself lives on the host).
$SSH "$VM_USER@127.0.0.1" "sudo rm -rf /usr/lib/modules/$KVER /lib/modules/$KVER" 2>/dev/null || true
$SSH "$VM_USER@127.0.0.1" "sudo poweroff" 2>/dev/null || true
for _ in $(seq 1 60); do kill -0 "$QEMU_PID" 2>/dev/null || break; sleep 5; done
kill "$QEMU_PID" 2>/dev/null || true
wait "$QEMU_PID" 2>/dev/null || true
trap - EXIT

echo "== Remove the simulated Imager provisioning from the boot partition =="
sudo losetup -d "$LOOP" || true
LOOP=$(sudo losetup -Pf --show "$DISK")
mount_p1
sudo rm -f "$MNT/ssh"
# Restore the image's original cloud-init placeholders; if it shipped none,
# remove the ones we wrote so the image is unprovisioned.
if [ -n "$(ls -A "$WORK/bootorig" 2>/dev/null)" ]; then
    for f in user-data meta-data network-config; do
        [ -f "$WORK/bootorig/$f" ] && sudo cp "$WORK/bootorig/$f" "$MNT/$f"
    done
else
    sudo rm -f "$MNT/user-data" "$MNT/meta-data"
fi
sync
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