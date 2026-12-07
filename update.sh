#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_DIR="${SOURCE_DIR:-$SCRIPT_DIR}"
DEPLOY_DIR="${DEPLOY_DIR:-/lagersystem}"
MIRROR_DIRS="${MIRROR_DIRS:-/srv/tms-lagersystem}"
ENV_FILE="${ENV_FILE:-/etc/lagersystem.env}"
SERVICE_NAME="${SERVICE_NAME:-dms-lagersystem}"
APACHE_SERVICE="${APACHE_SERVICE:-apache2}"
BASE_PATH="${BASE_PATH:-/lagersystem}"
SERVER_NAME="${SERVER_NAME:-projects.schnikdu.internal}"
BIND_ADDR="${BIND_ADDR:-127.0.0.1:5014}"
WORKERS="${WORKERS:-2}"
VHOST_FILE="${VHOST_FILE:-/etc/apache2/sites-available/lagersystem.conf}"
UNIT_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

DO_PULL=1
DO_RESTART=1
DO_DEPS=0
DRY_RUN=0

usage() {
  printf 'Usage: %s [--no-pull] [--no-restart] [--install-deps] [--dry-run] [--help]\n' "$0"
  printf '  --no-pull       kein git pull ausfuehren\n'
  printf '  --no-restart    Dienste nicht neu starten\n'
  printf '  --install-deps  Python-Abhaengigkeiten aus requirements.txt installieren\n'
  printf '  --dry-run       nur anzeigen, nichts veraendern\n'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-pull) DO_PULL=0; shift ;;
    --no-restart) DO_RESTART=0; shift ;;
    --install-deps) DO_DEPS=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) printf 'Unbekannte Option: %s\n' "$1" >&2; usage; exit 2 ;;
  esac
done

log() { printf '[update] %s\n' "$*"; }
warn() { printf '[warn] %s\n' "$*" >&2; }
die() { printf '[error] %s\n' "$*" >&2; exit 1; }
run() {
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '[dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

[[ $EUID -eq 0 ]] || die 'Bitte als root ausfuehren (sudo).'
command -v python3 >/dev/null || die 'python3 fehlt.'
command -v systemctl >/dev/null || die 'systemctl fehlt.'
[[ -d "$SOURCE_DIR" ]] || die "Quellverzeichnis fehlt: $SOURCE_DIR"

rand_hex() { openssl rand -hex "$1"; }

set_env_var() {
  local key="$1" value="$2"
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '[dry-run] setze %s in %s\n' "$key" "$ENV_FILE"
    return 0
  fi
  python3 - "$ENV_FILE" "$key" "$value" <<'PY'
import os, sys, tempfile
path, key, value = sys.argv[1:4]
lines = []
done = False
with open(path, encoding='utf-8') as handle:
    for line in handle:
        if line.startswith(key + '='):
            if not done:
                lines.append(f'{key}={value}\n')
                done = True
            continue
        lines.append(line)
if not done:
    if lines and not lines[-1].endswith('\n'):
        lines[-1] += '\n'
    lines.append(f'{key}={value}\n')
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix='.lagersystem.env.', text=True)
with os.fdopen(fd, 'w', encoding='utf-8') as handle:
    handle.writelines(lines)
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PY
}

copy_tree() {
  local src="$1" dst="$2"
  [[ "$src" == "$dst" ]] && return 0
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '[dry-run] rsync %s -> %s\n' "$src" "$dst"
    return 0
  fi
  mkdir -p "$dst"
  if command -v rsync >/dev/null; then
    rsync -a --delete \
      --exclude='.git' --exclude='.venv' --exclude='venv' --exclude='__pycache__' \
      --exclude='*.pyc' --exclude='system_backups' --exclude='node_modules' \
      "$src/" "$dst/"
  else
    tar --exclude='./.git' --exclude='./.venv' --exclude='./venv' --exclude='*/__pycache__' \
        --exclude='*.pyc' --exclude='./system_backups' --exclude='./node_modules' \
        -cf - -C "$src" . | tar -xf - -C "$dst"
  fi
}

write_default_unit() {
  local gunicorn_bin="$1"
  cat > "$UNIT_FILE" <<EOF
[Unit]
Description=TMS Lagersystem
After=network.target mariadb.service

[Service]
Type=simple
User=root
WorkingDirectory=${DEPLOY_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=${gunicorn_bin} -w ${WORKERS} -b ${BIND_ADDR} wsgi_lager:app
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
}

if [[ ! -f "$ENV_FILE" ]]; then
  warn "Keine $ENV_FILE gefunden – starte Vollinstallation."
  exec "$SCRIPT_DIR/install.sh" "$@"
fi

if [[ $DO_PULL -eq 1 && -d "$SOURCE_DIR/.git" ]] && command -v git >/dev/null; then
  log "Aktualisiere Quellcode in $SOURCE_DIR ..."
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '[dry-run] git -C %s pull --ff-only\n' "$SOURCE_DIR"
  else
    git -C "$SOURCE_DIR" pull --ff-only || warn 'git pull fehlgeschlagen; verwende lokalen Stand.'
  fi
fi

if [[ $DRY_RUN -eq 0 ]]; then
  log 'Pruefe Python-Code ...'
  python3 -m py_compile "$SOURCE_DIR/main.py" || die 'main.py enthaelt Syntaxfehler; Update abgebrochen.'
fi

chmod 600 "$ENV_FILE" 2>/dev/null || true
set -a
. "$ENV_FILE"
set +a

if [[ -z "${SECRET_KEY:-}" ]]; then
  SECRET_KEY="$(rand_hex 32)"
  set_env_var SECRET_KEY "$SECRET_KEY"
  export SECRET_KEY
fi

if [[ -z "${DATABASE_URL:-}" ]]; then
  DATABASE_URL="mysql+pymysql://testsystem:$(rand_hex 24)@localhost:3306/testsystem?charset=utf8mb4"
  set_env_var DATABASE_URL "$DATABASE_URL"
  export DATABASE_URL
fi

mapfile -t DB_INFO < <(python3 - "$DATABASE_URL" <<'PY'
import sys
from urllib.parse import urlparse, unquote
u = urlparse(sys.argv[1])
print(unquote(u.username or 'testsystem'))
print(unquote(u.password or ''))
print((u.path or '/testsystem').lstrip('/') or 'testsystem')
print(u.hostname or 'localhost')
print(str(u.port or 3306))
PY
)
DB_USER="${DB_INFO[0]}"
DB_PASS="${DB_INFO[1]}"
DB_NAME="${DB_INFO[2]}"
DB_HOST="${DB_INFO[3]}"
DB_PORT="${DB_INFO[4]}"

if [[ -z "$DB_PASS" ]]; then
  DB_PASS="$(rand_hex 24)"
  set_env_var DATABASE_URL "mysql+pymysql://${DB_USER}:${DB_PASS}@${DB_HOST}:${DB_PORT}/${DB_NAME}?charset=utf8mb4"
  export DATABASE_URL
fi

[[ "$DB_USER" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Ungueltiger DB-Benutzer in DATABASE_URL."
[[ "$DB_PASS" =~ ^[A-Za-z0-9_.-]*$ ]] || die "Ungueltiges DB-Passwort in DATABASE_URL."
[[ "$DB_NAME" =~ ^[A-Za-z0-9_]+$ ]] || die "Ungueltiger DB-Name in DATABASE_URL."

if [[ "$DB_HOST" == "localhost" || "$DB_HOST" == "127.0.0.1" ]]; then
  command -v mysql >/dev/null || die 'mysql fehlt.'
  log 'Gleiche MariaDB-Zugangsdaten mit DATABASE_URL ab ...'
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '[dry-run] MariaDB-Benutzer %s auf Passwort aus %s setzen\n' "$DB_USER" "$ENV_FILE"
  else
    mysql <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
GRANT ALL PRIVILEGES ON \`dms_lager_%\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQL
  fi
else
  warn "DB_HOST=${DB_HOST} ist nicht lokal; Passwort wird nicht automatisch in MariaDB gesetzt."
fi

if [[ $DO_DEPS -eq 1 ]]; then
  log 'Installiere Python-Abhaengigkeiten ...'
  if [[ -x "$DEPLOY_DIR/.venv/bin/pip" ]]; then
    run "$DEPLOY_DIR/.venv/bin/pip" install --upgrade -r "$SOURCE_DIR/requirements.txt"
  else
    run python3 -m pip install --upgrade --break-system-packages -r "$SOURCE_DIR/requirements.txt"
  fi
fi

log "Synchronisiere Dateien nach $DEPLOY_DIR ..."
copy_tree "$SOURCE_DIR" "$DEPLOY_DIR"
for mirror in $MIRROR_DIRS; do
  [[ -n "$mirror" ]] || continue
  [[ "$mirror" == "$DEPLOY_DIR" || "$mirror" == "$SOURCE_DIR" ]] && continue
  log "Spiegele nach $mirror ..."
  copy_tree "$DEPLOY_DIR" "$mirror"
done

GUNICORN_BIN="$(command -v gunicorn || true)"
if [[ -f "$UNIT_FILE" ]]; then
  log "Verwende vorhandene systemd-Unit $UNIT_FILE."
else
  [[ -n "$GUNICORN_BIN" ]] || die 'gunicorn wurde nicht gefunden.'
  log "Erzeuge fehlende systemd-Unit $UNIT_FILE ..."
  [[ $DRY_RUN -eq 1 ]] && printf '[dry-run] schreibe %s\n' "$UNIT_FILE" || write_default_unit "$GUNICORN_BIN"
  run systemctl daemon-reload
  run systemctl enable "$SERVICE_NAME"
fi

if [[ $DO_RESTART -eq 1 ]]; then
  log "Starte Backend-Dienst $SERVICE_NAME neu ..."
  run systemctl restart "$SERVICE_NAME"
  log "Lade Apache-Frontend neu ..."
  if systemctl is-active --quiet "$APACHE_SERVICE"; then
    run systemctl reload "$APACHE_SERVICE"
  else
    warn "$APACHE_SERVICE ist nicht aktiv; bitte Vhost/Proxy pruefen."
  fi
  if [[ $DRY_RUN -eq 0 ]]; then
    sleep 2
    systemctl is-active --quiet "$SERVICE_NAME" || die "Dienst $SERVICE_NAME ist nach dem Update nicht aktiv."
    CODE_SLASH="$(curl -ksS -o /dev/null -w '%{http_code}' --resolve "${SERVER_NAME}:443:127.0.0.1" "https://${SERVER_NAME}${BASE_PATH}/" || true)"
    log "Healthcheck ${BASE_PATH}/=${CODE_SLASH}"
    [[ "$CODE_SLASH" == "200" ]] || warn "Erwarteter HTTP-Status 200 fehlt; bitte journalctl -u ${SERVICE_NAME} pruefen."
  fi
else
  warn 'Dienste wurden nicht neu gestartet (--no-restart).'
fi

log 'Update abgeschlossen.'
