#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-/etc/lagersystem.env}"
SERVICE_NAME="${SERVICE_NAME:-dms-lagersystem}"
UNIT_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

printf '[legacy] install_update.sh ist veraltet. Nutze install.sh oder update.sh.\n' >&2

if [[ -f "$ENV_FILE" && -f "$UNIT_FILE" ]]; then
  exec "$SCRIPT_DIR/update.sh" "$@"
fi
exec "$SCRIPT_DIR/install.sh" "$@"
