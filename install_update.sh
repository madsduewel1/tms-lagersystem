#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_DIR="${SOURCE_DIR:-$SCRIPT_DIR}"
DEPLOY_DIR="${DEPLOY_DIR:-/lagersystem}"
MIRROR_DIRS="${MIRROR_DIRS:-/srv/tms-lagersystem}"
ENV_FILE="${ENV_FILE:-/etc/lagersystem.env}"
SERVICE_NAME="${SERVICE_NAME:-dms-lagersystem}"
BASE_PATH="${BASE_PATH:-/lagersystem}"
SERVER_NAME="${SERVER_NAME:-projects.schnikdu.internal}"
SSL_CERT_FILE="${SSL_CERT_FILE:-/etc/ssl/certs/dev-hub-self.crt}"
SSL_KEY_FILE="${SSL_KEY_FILE:-/etc/ssl/private/dev-hub-self.key}"
VHOST_FILE="${VHOST_FILE:-/etc/apache2/sites-available/lagersystem.conf}"
LEGACY_VHOST="${LEGACY_VHOST:-/etc/apache2/sites-available/lagersystem-ssl.conf}"
BIND_ADDR="${BIND_ADDR:-127.0.0.1:5014}"
WORKERS="${WORKERS:-2}"

DO_APT=1
DO_PULL=1
DO_RESTART=1

usage() {
  printf 'Usage: %s [--no-apt] [--no-pull] [--no-restart] [--help]\n' "$0"
  printf '  --no-apt      Pakete nicht installieren\n'
  printf '  --no-pull     kein git pull ausfuehren\n'
  printf '  --no-restart  Dienste nicht neu starten\n'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-apt) DO_APT=0; shift ;;
    --no-pull) DO_PULL=0; shift ;;
    --no-restart) DO_RESTART=0; shift ;;
    --help|-h) usage; exit 0 ;;
    *) printf 'Unbekannte Option: %s\n' "$1" >&2; usage; exit 2 ;;
  esac
done

log() { printf '[install/update] %s\n' "$*"; }
warn() { printf '[warn] %s\n' "$*" >&2; }
die() { printf '[error] %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die 'Bitte als root ausfuehren (sudo).'
command -v python3 >/dev/null || die 'python3 fehlt.'
command -v openssl >/dev/null || die 'openssl fehlt.'
[[ -d "$SOURCE_DIR" ]] || die "Quellverzeichnis fehlt: $SOURCE_DIR"

rand_hex() { openssl rand -hex "$1"; }

set_env_var() {
  local key="$1" value="$2"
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

remove_env_var() {
  local key="$1"
  python3 - "$ENV_FILE" "$key" <<'PY'
import os, sys, tempfile
path, key = sys.argv[1:3]
with open(path, encoding='utf-8') as handle:
    lines = [line for line in handle if not line.startswith(key + '=')]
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

strip_legacy_projects_vhost() {
  [[ -f "$LEGACY_VHOST" ]] || return 0
  python3 - "$LEGACY_VHOST" "$SERVER_NAME" <<'PY'
import os, re, sys, tempfile
path, server = sys.argv[1:3]
with open(path, encoding='utf-8') as handle:
    text = handle.read()
pattern = re.compile(
    r'\n?<VirtualHost \*:443>\s*\n(?:(?!</VirtualHost>).)*?ServerName\s+' + re.escape(server) +
    r'\s*\n(?:(?!</VirtualHost>).)*?</VirtualHost>\s*\n?',
    re.S,
)
new_text = pattern.sub('\n', text)
if new_text == text:
    raise SystemExit(0)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix='.lagersystem-vhost.', text=True)
with os.fdopen(fd, 'w', encoding='utf-8') as handle:
    handle.write(new_text)
os.chmod(tmp, 0o644)
os.replace(tmp, path)
PY
}

normalize_apache_sites() {
  for site in lagersystem lagersystem-ssl; do
    local available="/etc/apache2/sites-available/${site}.conf"
    local enabled="/etc/apache2/sites-enabled/${site}.conf"
    [[ -f "$available" ]] || continue
    if [[ -e "$enabled" && ! -L "$enabled" ]]; then
      cp -a "$enabled" "${enabled}.bak.$(date +%s)" || true
      rm -f "$enabled"
    fi
    [[ -e "$enabled" ]] || ln -s "../sites-available/${site}.conf" "$enabled"
  done
}

if [[ $DO_APT -eq 1 ]]; then
  log 'Installiere Systempakete ...'
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq git curl ca-certificates openssl rsync apache2 mariadb-server \
    python3 python3-pip gunicorn \
    python3-flask python3-flask-cors python3-pymysql python3-docx \
    python3-reportlab python3-qrcode python3-pil python3-requests
  a2enmod proxy proxy_http ssl headers rewrite >/dev/null
  systemctl enable --now mariadb
  systemctl enable --now apache2
fi

if [[ $DO_PULL -eq 1 && -d "$SOURCE_DIR/.git" ]] && command -v git >/dev/null; then
  log "Aktualisiere Quellcode in $SOURCE_DIR ..."
  git -C "$SOURCE_DIR" pull --ff-only || warn 'git pull fehlgeschlagen; verwende lokalen Stand.'
fi

NEW_ENV=0
BOOTSTRAP_ID=''
BOOTSTRAP_PASSWORD=''
if [[ ! -f "$ENV_FILE" ]]; then
  NEW_ENV=1
  BOOTSTRAP_ID='admin'
  BOOTSTRAP_PASSWORD="$(rand_hex 18)"
  cat > "$ENV_FILE" <<EOF
DATABASE_URL=mysql+pymysql://testsystem:$(rand_hex 24)@localhost:3306/testsystem?charset=utf8mb4
SECRET_KEY=$(rand_hex 32)
BASE_PATH=${BASE_PATH}
PYTHONUNBUFFERED=1
ENABLE_SELF_UPDATE=0
BOOTSTRAP_ADMIN_ID=${BOOTSTRAP_ID}
BOOTSTRAP_ADMIN_PASSWORD=${BOOTSTRAP_PASSWORD}
EOF
  chmod 600 "$ENV_FILE"
  log "Neue $ENV_FILE erstellt."
else
  chmod 600 "$ENV_FILE"
  log "Verwende vorhandene $ENV_FILE."
fi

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
fi

[[ "$DB_USER" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Ungueltiger DB-Benutzer in DATABASE_URL."
[[ "$DB_PASS" =~ ^[A-Za-z0-9_.-]*$ ]] || die "Ungueltiges DB-Passwort in DATABASE_URL."
[[ "$DB_NAME" =~ ^[A-Za-z0-9_]+$ ]] || die "Ungueltiger DB-Name in DATABASE_URL."
[[ "$DB_HOST" == "localhost" || "$DB_HOST" == "127.0.0.1" ]] || die "Auto-Setup unterstuetzt nur lokale MariaDB; bitte DB-Manual prüfen."

log 'Bereite MariaDB vor ...'
mysql <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
GRANT ALL PRIVILEGES ON \`dms_lager_%\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQL

log "Rolliere Quellcode nach $DEPLOY_DIR ..."
mkdir -p "$DEPLOY_DIR"
copy_tree "$SOURCE_DIR" "$DEPLOY_DIR"
for mirror in $MIRROR_DIRS; do
  [[ -n "$mirror" ]] || continue
  [[ "$mirror" == "$DEPLOY_DIR" || "$mirror" == "$SOURCE_DIR" ]] && continue
  log "Spiegele nach $mirror ..."
  copy_tree "$DEPLOY_DIR" "$mirror"
done

GUNICORN_BIN="$(command -v gunicorn || true)"
[[ -n "$GUNICORN_BIN" ]] || die 'gunicorn wurde nicht gefunden.'

UNIT_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
[[ -f "$UNIT_FILE" ]] && cp -a "$UNIT_FILE" "${UNIT_FILE}.bak.$(date +%s)" || true
cat > "$UNIT_FILE" <<EOF
[Unit]
Description=DMS Lagersystem
After=network.target mariadb.service

[Service]
Type=simple
User=root
WorkingDirectory=${DEPLOY_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=${GUNICORN_BIN} -w ${WORKERS} -b ${BIND_ADDR} wsgi_lager:app
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable "$SERVICE_NAME" >/dev/null
if [[ $DO_RESTART -eq 1 ]]; then
  systemctl restart "$SERVICE_NAME"
else
  warn 'Dienst wurde nicht neu gestartet (--no-restart).'
fi

if [[ $NEW_ENV -eq 1 && $DO_RESTART -eq 1 ]]; then
  ADMIN_OK=0
  for _ in $(seq 1 20); do
    if [[ "$(MYSQL_PWD="$DB_PASS" mysql -N -u "$DB_USER" -h "$DB_HOST" -P "$DB_PORT" "$DB_NAME" -e "SELECT id FROM users WHERE id='${BOOTSTRAP_ID}'" 2>/dev/null || true)" == "$BOOTSTRAP_ID" ]]; then
      ADMIN_OK=1
      break
    fi
    sleep 1
  done
  if [[ $ADMIN_OK -eq 1 ]]; then
    remove_env_var BOOTSTRAP_ADMIN_ID
    remove_env_var BOOTSTRAP_ADMIN_PASSWORD
    cat >> /root/lagersystem-credentials.txt <<EOF
$(date -Is) fresh-install admin=${BOOTSTRAP_ID} password=${BOOTSTRAP_PASSWORD}
EOF
    chmod 600 /root/lagersystem-credentials.txt
    systemctl restart "$SERVICE_NAME"
    log "Bootstrap-Admin erzeugt; Zugangsdaten unter /root/lagersystem-credentials.txt."
  else
    warn 'Bootstrap-Admin konnte nicht verifiziert werden; BOOTSTRAP_* bleibt in der Umgebungsdatei.'
  fi
fi

if [[ ! -f "$SSL_CERT_FILE" || ! -f "$SSL_KEY_FILE" ]]; then
  log 'Erzeuge selbstsigniertes TLS-Zertifikat ...'
  mkdir -p "$(dirname "$SSL_CERT_FILE")" "$(dirname "$SSL_KEY_FILE")"
  openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
    -keyout "$SSL_KEY_FILE" -out "$SSL_CERT_FILE" \
    -subj "/CN=${SERVER_NAME}" >/dev/null 2>&1
  chmod 600 "$SSL_KEY_FILE"
fi

[[ -f "$VHOST_FILE" ]] && cp -a "$VHOST_FILE" "${VHOST_FILE}.bak.$(date +%s)" || true
strip_legacy_projects_vhost
cat > "$VHOST_FILE" <<EOF
<VirtualHost *:80>
    ServerName ${SERVER_NAME}
    Redirect permanent / https://${SERVER_NAME}/
</VirtualHost>

<VirtualHost *:443>
    ServerName ${SERVER_NAME}

    SSLEngine on
    SSLCertificateFile ${SSL_CERT_FILE}
    SSLCertificateKeyFile ${SSL_KEY_FILE}

    Header always set Strict-Transport-Security "max-age=63072000; preload"

    ProxyPreserveHost On
    RedirectMatch 302 ^/favicon\.ico$ ${BASE_PATH}/static/favicon.svg
    RedirectMatch 301 ^${BASE_PATH}\$ ${BASE_PATH}/
    ProxyPass ${BASE_PATH}/ http://${BIND_ADDR}${BASE_PATH}/
    ProxyPassReverse ${BASE_PATH}/ http://${BIND_ADDR}${BASE_PATH}/

    ErrorLog \${APACHE_LOG_DIR}/lagersystem-error.log
    CustomLog \${APACHE_LOG_DIR}/lagersystem-access.log combined
</VirtualHost>
EOF
normalize_apache_sites
a2ensite lagersystem >/dev/null
apachectl configtest
systemctl reload apache2

if [[ $DO_RESTART -eq 1 ]]; then
  sleep 2
  systemctl is-active --quiet "$SERVICE_NAME" || die "Dienst $SERVICE_NAME ist nicht aktiv."
  CODE_NO_SLASH="$(curl -ksS -o /dev/null -w '%{http_code}' --resolve "${SERVER_NAME}:443:127.0.0.1" "https://${SERVER_NAME}${BASE_PATH}" || true)"
  CODE_SLASH="$(curl -ksS -o /dev/null -w '%{http_code}' --resolve "${SERVER_NAME}:443:127.0.0.1" "https://${SERVER_NAME}${BASE_PATH}/" || true)"
  log "HTTP ${BASE_PATH}=${CODE_NO_SLASH} ${BASE_PATH}/=${CODE_SLASH}"
  [[ "$CODE_SLASH" == "200" ]] || warn "Erwarteter HTTP-Status 200 fehlt; bitte journalctl -u ${SERVICE_NAME} pruefen."
fi

log 'Fertig.'
