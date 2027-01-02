#!/bin/bash
# First-boot provisioning for the TasmotaMatter Raspberry Pi appliance image.
# Installed as tasmotamatter-firstboot.service (systemd oneshot) by the
# PiBakery recipe; it disables itself after a successful run and is guarded by
# a marker file, so re-running is safe. Requires internet access.
set -euo pipefail

STACK=/opt/tasmotamatter
LIB=/usr/local/lib/tasmotamatter
BOOT=/boot/firmware
SRC="$(cd "$(dirname "$0")/.." && pwd)"
MARKER="$STACK/.provisioned"

if [ -f "$MARKER" ]; then
    echo "TasmotaMatter is already provisioned; nothing to do."
    exit 0
fi

echo "Installing Docker and helpers (this needs internet access)..."
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    docker.io docker-compose-v2 ca-certificates
systemctl enable --now docker

install -d "$STACK/config" "$STACK/mosquitto" "$LIB" /srv/tasmotamatter/ca /run/tasmotamatter
install -m 0644 "$SRC/compose.raspberry.yaml" "$STACK/docker-compose.yml"
install -m 0644 "$SRC/Caddyfile.raspberry" "$STACK/Caddyfile"
install -m 0644 "$SRC/scripts/mosquitto.conf" "$STACK/mosquitto/mosquitto.conf"
install -m 0755 "$SRC/scripts/pi-helper.py" "$LIB/pi-helper.py"
install -m 0755 "$SRC/scripts/update.sh" "$LIB/update.sh"
install -m 0755 "$SRC/scripts/tasmotamatter-credentials" /usr/local/bin/tasmotamatter-credentials
install -m 0644 "$SRC/scripts/tasmotamatter-helper.service" /etc/systemd/system/
install -m 0644 "$SRC/scripts/tasmotamatter-autoupdate.service" /etc/systemd/system/
install -m 0644 "$SRC/scripts/tasmotamatter-autoupdate.timer" /etc/systemd/system/
# The automatic update timer stays disabled until enabled on the Pi page.
systemctl daemon-reload

# Empty password file so Mosquitto starts cleanly before credentials exist.
touch "$STACK/mosquitto/passwd"
chmod 0600 "$STACK/mosquitto/passwd"

if [ ! -f "$STACK/.env" ]; then
    IP=$(ip -4 -o addr show scope global | awk '{split($4, address, "/"); print address[1]; exit}')
    [ -n "$IP" ] || { echo "No network address detected; retry first boot after connecting." >&2; exit 1; }
    # Pipe-free on purpose: "tr < /dev/urandom | head -c 24" makes tr die of
    # SIGPIPE, which fails the pipeline under pipefail and aborts provisioning.
    random_password() {
        if command -v openssl >/dev/null 2>&1; then
            openssl rand -hex 12    # 24 characters, 96 bits of entropy
        else
            local out=''
            while [ "${#out}" -lt 24 ]; do out+="$RANDOM"; done
            printf '%s' "${out:0:24}"
        fi
    }
    umask 077
    cat > "$STACK/.env" <<EOF
# Seeded by first boot on $(date -u +%FT%TZ). Credentials were shown once in
# the first-boot onboarding output; change them on the Pi management page.
MQTT_BROKER_URL=mqtt://127.0.0.1
MQTT_USERNAME=admin
MQTT_PASSWORD=$(random_password)
WEB_USERNAME=admin
WEB_PASSWORD=$(random_password)
CADDY_HTTPS_HOST=$IP
CADDY_HTTPS_PORT=8443
TASMOTAMATTER_IMAGE=holgerimbery/tasmotamatter:latest
EOF
fi

systemctl enable --now tasmotamatter-helper.service

echo "Starting the TasmotaMatter stack..."
(cd "$STACK" && docker compose up -d)

echo "Configuring broker authentication..."
for _ in $(seq 1 30); do
    docker inspect --format '{{.State.Running}}' tasmotamatter-mosquitto 2>/dev/null | grep -q true && break
    sleep 2
done
MQTT_PASSWORD_VALUE=$(grep -m1 '^MQTT_PASSWORD=' "$STACK/.env" | cut -d= -f2-)
docker compose --project-directory "$STACK" -f "$STACK/docker-compose.yml" \
    --env-file "$STACK/.env" exec -T mosquitto \
    mosquitto_passwd -b /mosquitto/config/passwd admin "$MQTT_PASSWORD_VALUE"
docker compose --project-directory "$STACK" -f "$STACK/docker-compose.yml" \
    --env-file "$STACK/.env" restart mosquitto

echo "Waiting for the Caddy certificate authority..."
CA_SOURCE=/var/lib/docker/volumes/tasmotamatter-caddy-data/_data/caddy/pki/authorities/local/root.crt
for _ in $(seq 1 60); do
    [ -s "$CA_SOURCE" ] && break
    sleep 2
done
if [ -s "$CA_SOURCE" ]; then
    install -m 0644 "$CA_SOURCE" /srv/tasmotamatter/ca/tasmotamatter-ca.crt
    if [ -d "$BOOT" ]; then
        install -m 0644 "$CA_SOURCE" "$BOOT/tasmotamatter-ca.crt"
    fi
else
    echo "WARNING: the Caddy root certificate was not ready; rerun after the bridge is reachable." >&2
fi

ONBOARDING="$STACK/onboarding.txt"
{
    echo "TasmotaMatter Raspberry Pi appliance — first-boot credentials"
    echo "Generated $(date -u +%FT%TZ). This file is a convenience copy; the"
    echo "durable way to view or reset these credentials over SSH is:"
    echo "  sudo tasmotamatter-credentials show   # or: ... reset"
    echo "Delete this file when done:"
    echo "  sudo rm $ONBOARDING"
    echo
    echo "Web login (maintenance and Pi management pages):"
    grep -E '^(WEB_USERNAME|WEB_PASSWORD)=' "$STACK/.env"
    echo
    echo "Bundled MQTT broker login:"
    grep -E '^(MQTT_USERNAME|MQTT_PASSWORD)=' "$STACK/.env"
    echo
    echo "Open https://$(grep -m1 '^CADDY_HTTPS_HOST=' "$STACK/.env" | cut -d= -f2):8443"
    echo "Install the CA certificate from https://<host>:8443/ca or from the"
    echo "boot partition file tasmotamatter-ca.crt."
} > "$ONBOARDING"
chmod 0600 "$ONBOARDING"
cat "$ONBOARDING"

touch "$MARKER"
systemctl disable tasmotamatter-firstboot.service
echo "First-boot provisioning complete."