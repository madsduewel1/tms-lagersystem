# Installationsanleitung: TMS Lagersystem unter `/lagersystem`

## Schnellstart

**Neuinstallation** (Systempakete, MariaDB, Env-Datei, systemd, Apache):

```bash
sudo ./install.sh
```

**Update einer bestehenden Installation** (Code synchronisieren, DB-Zugangsdaten abgleichen, Dienste neu starten):

```bash
sudo ./update.sh
```

`update.sh` liest die bestehende `/etc/lagersystem.env`, übernimmt das dortige DB-Passwort und gleicht den MariaDB-Benutzer automatisch darauf an. Es synchronisiert die Dateien nach `/lagersystem`, startet Gunicorn neu, lädt Apache neu und prüft die Erreichbarkeit. Fehlt die Env-Datei, startet es automatisch `install.sh`.

Optionen: `--no-pull`, `--no-restart`, `--install-deps`, `--dry-run`. `install_update.sh` bleibt als Kompatibilitäts-Wrapper erhalten und wählt automatisch Installation oder Update.

## 1. Zielarchitektur

```
Browser --HTTPS--> Apache :443 (vhost projects.schnikdu.internal)
                       |
                       +-- ProxyPass /lagersystem/ --> 127.0.0.1:5014
                                                          |
                                                     Gunicorn (wsgi_lager:app)
                                                          |
                                                     MariaDB (localhost:3306)
```

- Anwendungsverzeichnis: `/lagersystem`
- URL-Präfix (`BASE_PATH`): `/lagersystem`
- WSGI-Target: `wsgi_lager:app`
- Zentral-DB: `testsystem`,pro Lager zusätzlich `dms_lager_<lager_id>`
- Dienst: `dms-lagersystem` (systemd)

## 2. Voraussetzungen

- Debian/Ubuntu mit root- oder sudo-Zugriff (getestet: Apache 2.4, MariaDB 11.8, Python 3.13)
- DNS-Eintrag: `projects.schnikdu.internal` → IP des Servers
- Pakete:

```bash
apt update
apt install -y git curl python3 python3-venv python3-pip apache2 mariadb-server
a2enmod proxy proxy_http ssl headers rewrite
```

## 3. Quellcode ausrollen

```bash
git clone <REPO_URL> /lagersystem
cd /lagersystem
python3 -m venv /lagersystem/.venv
/lagersystem/.venv/bin/pip install --upgrade pip
/lagersystem/.venv/bin/pip install -r requirements.txt gunicorn
```

`gunicorn` steht bewusst **nicht** in `requirements.txt` und muss zusätzlich installiert werden. Auf dem bestehenden Server wird stattdessen das systemweite `/usr/local/bin/gunicorn` verwendet; dann `pip3 install -r requirements.txt gunicorn` und in der Unit `/usr/local/bin/gunicorn` eintragen.

## 4. MariaDB vorbereiten

```bash
openssl rand -hex 24    # generiert <DB_PASSWORD>
sudo mysql
```

```sql
CREATE DATABASE IF NOT EXISTS testsystem
  CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'testsystem'@'localhost' IDENTIFIED BY '<DB_PASSWORD>';
GRANT ALL PRIVILEGES ON testsystem.* TO 'testsystem'@'localhost';
GRANT ALL PRIVILEGES ON `dms_lager_%`.* TO 'testsystem'@'localhost';
FLUSH PRIVILEGES;
EXIT;
```

Das Grant auf `dms_lager_%` ist erforderlich, weil die Anwendung die Lager-Datenbanken zur Laufzeit selbst anlegt.

## 5. Umgebungsdatei `/etc/lagersystem.env`

```bash
openssl rand -hex 32    # generiert <SECRET_KEY>
```

Datei `/etc/lagersystem.env` anlegen:

```ini
DATABASE_URL=mysql+pymysql://testsystem:<DB_PASSWORD>@localhost:3306/testsystem?charset=utf8mb4
SECRET_KEY=<SECRET_KEY>
BASE_PATH=/lagersystem
PYTHONUNBUFFERED=1

# Optional:
# ALLOWED_ORIGINS=https://projects.schnikdu.internal,https://dev-hub.fritz.box
# BOOTSTRAP_ADMIN_ID=admin
# BOOTSTRAP_ADMIN_PASSWORD=<Einmalpasswort>
# ENABLE_SELF_UPDATE=0
```

```bash
chmod 600 /etc/lagersystem.env
```

Wichtig: `BOOTSTRAP_ADMIN_ID` / `BOOTSTRAP_ADMIN_PASSWORD` legen **nur beim ersten Start** einen Admin an (falls noch keiner mit dieser ID existiert). Danach die beiden Zeilen entfernen und den Dienst neu starten. Ohne Bootstrap wird kein Admin erzeugt. `DATABASE_URL` ist zwingend; ohne Variable startet die App nicht.

## 6. systemd-Dienst

`/etc/systemd/system/dms-lagersystem.service`:

```ini
[Unit]
Description=TMS Lagersystem
After=network.target mariadb.service

[Service]
Type=simple
User=root
WorkingDirectory=/lagersystem
EnvironmentFile=/etc/lagersystem.env
ExecStart=/lagersystem/.venv/bin/gunicorn -w 2 -b 127.0.0.1:5014 wsgi_lager:app
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
```

```bash
systemctl daemon-reload
systemctl enable --now dms-lagersystem
systemctl status dms-lagersystem --no-pager
```

Gunicorn lauscht nur auf `127.0.0.1`; der Zugriff erfolgt ausschließlich über Apache.

## 7. Apache-Reverse-Proxy

`/etc/apache2/sites-available/lagersystem.conf`:

```apache
<VirtualHost *:80>
    ServerName projects.schnikdu.internal
    Redirect permanent / https://projects.schnikdu.internal/
</VirtualHost>

<VirtualHost *:443>
    ServerName projects.schnikdu.internal

    SSLEngine on
    SSLCertificateFile /etc/ssl/certs/dev-hub-self.crt
    SSLCertificateKeyFile /etc/ssl/private/dev-hub-self.key

    Header always set Strict-Transport-Security "max-age=63072000; preload"

    ProxyPreserveHost On
    RedirectMatch 301 ^/lagersystem$ /lagersystem/
    ProxyPass /lagersystem/ http://127.0.0.1:5014/lagersystem/
    ProxyPassReverse /lagersystem/ http://127.0.0.1:5014/lagersystem/

    ErrorLog ${APACHE_LOG_DIR}/lagersystem-error.log
    CustomLog ${APACHE_LOG_DIR}/lagersystem-access.log combined
</VirtualHost>
```

Für Produktion ein gültiges TLS-Zertifikat (z. B. Let’s Encrypt) statt des selbst signierten Zertifikats verwenden. Die `RedirectMatch`-Zeile ist nötig, damit auch die URL **ohne** abschließenden Schrägstrich funktioniert.

```bash
a2ensite lagersystem
apachectl configtest
systemctl reload apache2
```

## 8. Schema-Initialisierung

Beim Start von `wsgi_lager.py` ruft die App `init_user_db()` automatisch auf:

- Zentrale Tabellen: `users`, `lager`, `user_groups`, `user_group_members`, `events`, `event_permissions`, `event_cases`, `event_devices`, `event_lagers`, `event_contacts`, `event_attachments`, `app_settings`, `event_requests`
- Pro Lager: `geraete`, `ausleihen`, `ausleih_details`, `cases`, `case_devices`, `label_layouts` (angelegt beim ersten Aufruf von `/lagersystem/lager/<id>`)

Ein separates Migrationswerkzeug ist nicht nötig; `CREATE TABLE IF NOT EXISTS` / `ALTER TABLE` laufen idempotent beim Start.

## 9. Verifikation

```bash
curl -k -L -o /dev/null -w '%{http_code} %{url_effective}\n' \
  https://projects.schnikdu.internal/lagersystem
# erwartet: 200 https://projects.schnikdu.internal/lagersystem/

curl -k -s -o /dev/null -w '%{http_code}\n' \
  https://projects.schnikdu.internal/lagersystem/static/favicon.svg
# erwartet: 200

journalctl -u dms-lagersystem -f
mysql -e "SHOW TABLES FROM testsystem;"
```

Im Browser anmelden, danach die `BOOTSTRAP_*`-Zeilen aus `/etc/lagersystem.env` entfernen und `systemctl restart dms-lagersystem` ausführen.

## 10. Betrieb & Sicherheit

- `/etc/lagersystem.env` mit `chmod 600` schützen; keine Secrets ins Git-Repo schreiben.
- HTTPS erzwingen; Gunicorn bleibt auf Loopback gebunden (kein Port 5014 nach außen öffnen).
- CSRF-Tokens sind aktiv (Hidden Field in POST-Formularen, `X-CSRF-Token` für AJAX). Fremde CORS-Origins werden abgelehnt; `ALLOWED_ORIGINS` bei Bedarf explizit setzen.
- Self-Update ist standardmäßig deaktiviert. Nur bei Bedarf `ENABLE_SELF_UPDATE=1` setzen; die Route `/update` erfordert dann Administrationsrechte und POST.
- Backups: Vollständiger Systemexport als ZIP über `/lagersystem/verwaltung/system-export`; zusätzlich `mysqldump` für alle Schemas. Vor einem Systemimport wird automatisch ein ZIP unter `system_backups/` angelegt.
- Update des Codes:

```bash
sudo /lagersystem/update.sh
# optional: Abhängigkeiten aktualisieren
sudo /lagersystem/update.sh --install-deps
```

Manuell (ohne Skript):

```bash
cd /lagersystem
git pull
/lagersystem/.venv/bin/pip install -r requirements.txt
systemctl restart dms-lagersystem
```

- Logs: `journalctl -u dms-lagersystem`, `/var/log/apache2/lagersystem-error.log`, `/var/log/apache2/lagersystem-access.log`.

## 11. Fehlerbehebung

| Symptom | Ursache / Lösung |
|---|---|
| `404` bei `/lagersystem` (ohne `/`) | `RedirectMatch 301 ^/lagersystem$ /lagersystem/` fehlt im vhost |
| `502 Bad Gateway` | Gunicorn läuft nicht: `systemctl status dms-lagersystem`, Journal prüfen |
| `403` bei Formular-Absendung | Session abgelaufen oder CSRF-Token fehlt: neu anmelden, Formular neu laden |
| `Access denied for user 'testsystem'` | `DATABASE_URL`, Passwort oder MariaDB-Grants prüfen |
| Login nicht möglich | Bootstrap-Admin prüfen; nach Passwortänderung ggf. `reset_user_password` in der Verwaltung nutzen |
| CORS-Fehler im Browser | Origin in `ALLOWED_ORIGINS` ergänzen |
| `DATABASE_URL muss als Umgebungsvariable gesetzt sein` | `/etc/lagersystem.env` fehlt oder wird vom Dienst nicht geladen (`EnvironmentFile`, `daemon-reload`) |
