# Raspberry Pi appliance image

A Raspberry Pi image that turns any Pi into a self-contained TasmotaMatter
appliance: flash it, connect it to your LAN, and the bridge, a bundled MQTT
broker and HTTPS access are running without further configuration. For the
standard Docker, Kubernetes and Node.js installations see the
[root README](../../README.md) and the
[advanced topics](../README.md); this document covers only the image.

## What the image contains

- Raspberry Pi OS Lite 64-bit, customized with [PiBakery](https://pibakery.org).
  The recipe does not touch cloud-init or the Raspberry Pi Imager OS
  customization mechanism, so username, password, Wi-Fi, hostname and SSH
  settings configured in Imager keep working on the custom image.
- Docker with the Compose plugin, running the published
  `holgerimbery/tasmotamatter` image plus two supporting containers:
  - **Mosquitto** (bundled MQTT broker) listening on `127.0.0.1` only, with
    username/password authentication. The bridge uses it by default.
  - **Caddy** terminating HTTPS on port 8443 with a local certificate
    authority (`tls internal`), the same pattern as the
    [Docker HTTPS profile](../docker/README.md#optional-https-for-docker-compose).
    The bridge itself listens on `127.0.0.1:8080` and is never exposed
    directly.
- A first-boot provisioning service that installs Docker, generates the web
  and broker credentials, detects the LAN address for the certificate, copies
  the CA certificate to the boot partition, starts the stack and disables
  itself.
- A **Pi management page** at `https://<host>:8443/pi`, only present in this
  image (see below).

```mermaid
flowchart LR
    B["Browser / Matter controller"] -->|"HTTPS :8443"| C["Caddy (tls internal)"]
    C -->|"/ca: root CA cert"| B
    C -->|"HTTP 127.0.0.1:8080"| A["TasmotaMatter bridge container"]
    A -->|"MQTT 127.0.0.1:1883 (auth)"| M["Mosquitto container"]
    T["Tasmota devices"] -->|"MQTT"| R["Your router / external broker"]
    A <-->|"unix socket"| H["pi-helper (root, whitelist)"]
    H --> S["SSH / Mosquitto / Docker / updates"]
```

## Build the image

The build customizes Raspberry Pi OS Lite 64-bit with PiBakery; the heavy
lifting happens on the Pi itself at first boot, so the recipe stays small.

1. Install PiBakery 4 on any machine and create a new recipe with base image
   **Raspberry Pi OS Lite (64-bit)**.
2. Open [`pibakery/tasmotamatter-appliance.xml`](pibakery/tasmotamatter-appliance.xml)
   from this directory (File → Open). It chains three run-command blocks that
   install Docker and git, fetch this repository, and enable the
   `tasmotamatter-firstboot` oneshot service. The `git clone` is pinned to the
   tagged release matching the Docker image version (currently `v0.5.0`; bump
   both together on each release). For development builds, change
   `--branch v0.5.0` to `--branch main`.
3. Write the recipe to an SD card with PiBakery, boot the Pi once with it
   (internet connection required), then reflash with the released image or use
   the card as-is.

## Hardware requirements

- **64-bit Raspberry Pi models only**: Pi 3 / 3B+ / 3A, Zero 2 W, Pi 4,
  Pi 400 and Pi 5. Recommended: Pi 4 with 2 GB or more RAM, or a Pi 5.
- At least 16 GB of storage. An A1-class SD card works, but an **NVMe or USB
  SSD is strongly recommended**: Docker layer churn, logs and MQTT retained
  messages wear SD cards out quickly.
- A network connection with internet access for the first boot.

## Flashing the image

The released image ships **unprovisioned**: credentials, the LAN address and
the CA certificate are all created on the device at first boot, so nothing
else must be prepared.

### SD card

1. Download `tasmotamatter-raspberry-experimental-<tag>.img.xz` from the
   [GitHub Releases](https://github.com/holgerimbery/TasmotaMatter/releases).
2. Open Raspberry Pi Imager, choose **Use custom image** and select the
   download.
3. Use the OS customization (⚙) to set hostname, username, password, Wi-Fi
   and enable SSH — the image keeps the standard provisioning mechanism, so
   this works exactly as with an official OS.
4. Write the card, insert it and power the Pi on.

### NVMe or USB

- **Pi 5 with an M.2 HAT**: write the image to the NVMe on a PC with Imager
  (or `dd`), fit it into the HAT and boot. The Pi 5 EEPROM boots from NVMe by
  default, so no configuration is needed.
- **Pi 4 with a USB NVMe adapter**: enable USB mass-storage boot once in the
  EEPROM (`sudo rpi-eeprom-config --edit`, set `BOOT_ORDER=0xf41`) or write
  and boot from SD first and clone the card to the NVMe afterwards. Imager
  OS customization works the same either way, because the boot partition and
  all provisioning state live on the NVMe.

## First boot (fully headless)

No monitor, keyboard or console step is required at any point.

1. Power the Pi on. **The first boot needs internet access**: it installs
   Docker, pulls the container images, generates the credentials, detects the
   LAN address and starts the stack. This takes a few minutes; after signing
   in over SSH you can watch it with
   `journalctl -u tasmotamatter-firstboot -f`. When it finishes, the service
   disables itself.
2. Get the generated credentials over SSH (the durable method):

   ```bash
   sudo tasmotamatter-credentials show
   ```

   The same credentials are also written once to
   `/opt/tasmotamatter/onboarding.txt` during the first boot; delete that
   file when done (`sudo rm /opt/tasmotamatter/onboarding.txt`). To generate
   a **new** web password later, use `sudo tasmotamatter-credentials reset` —
   it updates the configuration, recreates the bridge and prints the new
   password.
3. Sign in at `https://<host>:8443` with the shown user (`admin`) and install
   the CA certificate as described below. Change the passwords on the
   [Pi management page](#pi-management-page) if you wish.
4. Commission the bridge with your Matter controller as usual; the host must
   allow UDP 5353 (mDNS) and UDP 5540 (Matter), see the
   [root README](../../README.md).

Everything is re-run-safe: if first boot fails (for example because the network
was not ready), fix the cause and run
`sudo systemctl restart tasmotamatter-firstboot`.

## Experimental Raspberry Pi image

The image build is wired into the release process as an **experimental**
workflow: when a release is published,
[`.github/workflows/raspberry-image.yml`](../../.github/workflows/raspberry-image.yml)
builds the image on a GitHub-hosted QEMU aarch64 runner and attaches
`tasmotamatter-raspberry-experimental-<tag>.img.xz` to the release. The
existing Docker image publishing is untouched. These build decisions are
settled (QEMU route, unprovisioned images, release-tag pinning). The build
itself lives in [`ci/build-image.sh`](ci/build-image.sh): it boots the pinned
Raspberry Pi OS Lite arm64 image in QEMU, simulates the Imager user
provisioning, lets the real first-boot service run on the emulated device,
verifies the stack (containers, HTTPS, `/ca`, credentials CLI), then strips
all provisioning state so the shipped image is unprovisioned.

Known limitations:

- The workflow is experimental: emulation of a full OS build is slow (the
  job allows up to six hours) and the first runs may still expose base-image
  layout quirks; a failed run simply means no asset on that release.
- The `experimental` asset-name prefix flags the image as pre-1.0; expect
  breaking provisioning changes between versions.
- The base OS image URL is pinned in the workflow; bump it deliberately.

An official Raspberry Pi Imager listing remains a possible later step.

## HTTPS and the CA certificate

The web interface is only served over HTTPS through Caddy with a locally
issued certificate, which browsers do not trust automatically. Two copies of
the **public root certificate** are provided:

- on the boot partition as `tasmotamatter-ca.crt` (visible when the card is
  mounted on a computer), and
- for download at `https://<host>:8443/ca` once the stack is running.

Install it as a trusted root on each client device that should reach the
interface:

- **Windows**: double-click the `.crt` → Install certificate → Local
  machine (or Current user) → Place all certificates in the following store →
  **Trusted Root Certification Authorities**.
- **macOS**: double-click in Keychain Access, add to **System**, then set the
  certificate to *Always Trust* in Get Info → Trust.
- **Linux**: copy to `/usr/local/share/ca-certificates/tasmotamatter-ca.crt`
  and run `sudo update-ca-certificates`.
- **iOS/iPadOS**: email or AirDrop the file to the device, install the
  profile, then enable full trust under Settings → General → About →
  Certificate Trust Settings.

Only install the certificate on devices you administer: this CA can issue
certificates for your LAN address. **Never** copy or share Caddy's CA private
key; only the public certificate is exported by the image. Use the image on a
trusted network and restrict port 8443 with your firewall.

## Pi management page

`https://<host>:8443/pi` (linked from device management) exists **only in this
image**. In normal Docker or Node.js deployments the routes are not registered
at all and return 404. Every action requires the web login, HTTPS and the
same session security as the maintenance page.

- **Services**: status of SSH, the bundled broker and the bridge, with
  restart buttons.
- **SSH**: enable/disable the SSH service and change the login password of the
  primary user account.
- **MQTT broker**: switch between the bundled broker and an external broker
  (URL, username, password; the password is stored on the host, shown masked
  and never echoed back). A toggle turns username/password authentication on
  or off for the bundled broker. Saving restarts the bridge so it reconnects
  with the new settings. The bundled broker listens on `127.0.0.1` only; the
  toggle controls authentication, not exposure — **never expose port 1883**.
- **Update**: current application version and image, *Check for updates*
  (downloads and reports whether the image changed) and *Update now* (pulls
  and recreates the bridge container). An optional weekly automatic update
  timer is off by default. An image reference field allows running your own
  build or a private registry image (for example
  `registry.example.com/user/tasmotamatter:tag`); a general container manager
  is out of scope.
- **System**: host health summary (CPU load, memory and disk usage, uptime),
  an OS package update indicator (*Check for OS updates*) and *Update OS now*
  which runs `apt-get upgrade` on the host in the background (log:
  `/var/log/tasmotamatter-apt.log`).
- **Containers**: the compose-managed containers of the stack (bridge,
  broker, Caddy — plus anything added via the image override) with state and
  resource usage (CPU, memory), and start/stop/restart buttons per container.
- **Logs**: a read-only, size-bounded tail of `docker compose logs` with a
  service selector and manual or automatic refresh. Only the last 200 lines
  (max 64 KiB) are fetched per request, so the page stays light on the Pi.

### Trust boundary

The bridge container is unprivileged, but the Pi page can control the host:
SSH, the broker, Docker (including starting/stopping containers and updating
the application image) **and the operating system itself** (`apt-get
upgrade`). It does so through a small root daemon (`pi-helper`, a fixed
command whitelist on a unix socket) — no arbitrary commands are executed, no
Docker socket access is granted to the container, and credentials are
write-only. Consequence: **anyone who can sign in to the web interface
effectively has root control of the Pi, including OS-level updates.** Use
strong credentials, HTTPS only, and a trusted network. The helper, its
whitelist and the socket permissions are documented in
[`scripts/pi-helper.py`](scripts/pi-helper.py).

## Updating

- **Application**: use *Update now* on the Pi page (normal `docker compose
  pull` of the published image), or run
  `sudo /usr/local/lib/tasmotamatter/update.sh` over SSH. OS packages update
  with plain `apt`. Matter identity, device settings and credentials live in
  Docker volumes and `/opt/tasmotamatter`, so updates keep them; see
  [backup, restore and migration](../README.md) before major changes.
- **Image upgrades** (new base OS or provisioning changes) are done by
  reflashing and restoring from an encrypted backup, not by in-place
  migration.

## Layout of this directory

| Path | Purpose |
| --- | --- |
| `pibakery/tasmotamatter-appliance.xml` | PiBakery recipe (first-boot blocks) |
| `scripts/first-boot.sh` | One-time provisioning (credentials, stack, CA) |
| `scripts/tasmotamatter-firstboot.service` | Oneshot unit for the provisioning |
| `scripts/pi-helper.py` | Root helper daemon for the Pi management page |
| `scripts/tasmotamatter-helper.service` | Unit for the helper daemon |
| `scripts/update.sh` | Image pull + recreate (timer and page use it) |
| `scripts/tasmotamatter-credentials` | Headless `show`/`reset` credential CLI (root) |
| `scripts/tasmotamatter-autoupdate.{service,timer}` | Optional weekly update |
| `scripts/mosquitto.conf` | Bundled broker config (loopback, auth) |
| `compose.raspberry.yaml` | Complete Docker stack installed at `/opt/tasmotamatter` |
| `Caddyfile.raspberry` | HTTPS proxy plus the `/ca` certificate download |
| `env.example` | Documentation of the generated `/opt/tasmotamatter/.env` |
| `ci/build-image.sh` | QEMU-based CI builder used by the release workflow |

The release image build lives in the repository workflow
[`.github/workflows/raspberry-image.yml`](../../.github/workflows/raspberry-image.yml)
(experimental; see above).