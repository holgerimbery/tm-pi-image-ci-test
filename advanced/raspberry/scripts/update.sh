#!/bin/bash
# Pull the current TasmotaMatter image and recreate the app container.
# Used by the weekly timer and by the Pi management page's "Update now".
set -euo pipefail
STACK=/opt/tasmotamatter
echo "== TasmotaMatter update $(date -u +%FT%TZ) =="
docker compose --project-directory "$STACK" -f "$STACK/docker-compose.yml" \
    --env-file "$STACK/.env" pull tasmotamatter
docker compose --project-directory "$STACK" -f "$STACK/docker-compose.yml" \
    --env-file "$STACK/.env" up -d tasmotamatter