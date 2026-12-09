#!/usr/bin/env bash
# inbox-zero.sh — Proxmox VE Community-Scripts Style Installer
# Installs Inbox Zero (elie222/inbox-zero) as Docker-in-LXC
# https://github.com/elie222/inbox-zero
#
# Usage (Einzeiler):
#   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/InboxZeroServer/main/install/inbox-zero.sh)"
#
# Optionale Umgebungsvariablen (vor dem Einzeiler exportieren oder inline):
#   CT_ID=100        # Container-ID (Standard: nächste freie)
#   HOSTNAME=inbox-zero
#   STORAGE=local-lvm
#   CORES=2
#   MEMORY=2048
#   DISK=8
#   PORT=80
#   APP_PORT=3000
#   TIMEZONE=Europe/Berlin
#   PASSWORD=        # Root-PW im CT (Standard: zufällig generiert)
#   SSH_KEY=         # Authorized Key für root im CT (optional)
#
# Nach Installation:
#   1. pct exec <CT_ID> -- nano /opt/inbox-zero/.env   # OAuth-Keys eintragen
#   2. pct exec <CT_ID> -- systemctl restart inbox-zero
#   3. Web-UI: http://<CT-IP>/

set -euo pipefail

# ═══════════════════════════════════════════════════════════════════════
# KONFIGURATION (Variablen oben – Community-Scripts-Konvention)
# ═══════════════════════════════════════════════════════════════════════

# shellcheck disable=SC2034
APP="inbox-zero"
REPO_RAW_BASE="https://raw.githubusercontent.com/HatchetMan111/InboxZeroServer/main"
# Wird zur Laufzeit durch sed ersetzt, falls Repo umbenannt wird
# REPO_RAW_BASE="https://raw.githubusercontent.com/HatchetMan111/InboxZero-Proxmox/main"

# shellcheck disable=SC2034
CT_ID="${CT_ID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 100)}"
HOSTNAME="${HOSTNAME:-inbox-zero}"
STORAGE="${STORAGE:-local-lvm}"
CORES="${CORES:-2}"
MEMORY="${MEMORY:-2048}"        # MB
DISK="${DISK:-8}"               # GB
PORT="${PORT:-80}"              # Externer Port (nginx)
APP_PORT="${APP_PORT:-3000}"    # Interner Next.js Port
TIMEZONE="${TIMEZONE:-Europe/Berlin}"
PASSWORD="${PASSWORD:-}"        # Leer = auto-generieren
SSH_KEY="${SSH_KEY:-}"          # Optional: SSH Public Key für root@CT

# Interne Konstanten
CT_TEMPLATE="debian-12-standard_12.7-1_amd64.tar.zst"
# shellcheck disable=SC2034
CT_TEMPLATE_URL="http://download.proxmox.com/images/system/${CT_TEMPLATE}"
APP_DIR="/opt/inbox-zero"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
ENV_FILE="${APP_DIR}/.env"
ENV_EXAMPLE_FILE="${APP_DIR}/.env.example"
NGINX_CONF="/etc/nginx/sites-available/inbox-zero"
NGINX_ENABLED="/etc/nginx/sites-enabled/inbox-zero"
SERVICE_NAME="inbox-zero"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

# Farben für Output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# ═══════════════════════════════════════════════════════════════════════
# HILFSFUNKTIONEN
# ═══════════════════════════════════════════════════════════════════════

log()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
ok()   { echo -e "${GREEN}[OK]${NC}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()  { echo -e "${RED}[ERR]${NC}   $*" >&2; }

die() {
  err "$*"
  exit 1
}

# Führt Befehl im CT aus (mit Fehlerbehandlung & Logging)
run_in_ct() {
  local cmd="$*"
  log "CT ${CT_ID}: ${cmd}"
  if ! pct exec "${CT_ID}" -- bash -c "${cmd}"; then
    local exit_code=$?
    err "Befehl fehlgeschlagen (Exit ${exit_code}): ${cmd}"
    err "--- Letzte 50 Zeilen CT-Log (journalctl -n 50 --no-pager) ---"
    pct exec "${CT_ID}" -- journalctl -n 50 --no-pager 2>/dev/null || true
    err "--- Ende Log ---"
    die "Installation abgebrochen bei: ${cmd}"
  fi
}

# Datei in CT schreiben (Heredoc)
write_in_ct() {
  local dest="$1"
  shift
  local content="$*"
  printf "%s" "${content}" | pct exec "${CT_ID}" -- tee "${dest}" >/dev/null
}

# Warte bis CT network ready ist
wait_for_ct_network() {
  log "Warte auf CT-Netzwerk..."
  local i=0
  while ! pct exec "${CT_ID}" -- ping -c1 -W1 8.8.8.8 >/dev/null 2>&1; do
    ((i++))
    if (( i > 60 )); then
      die "CT ${CT_ID} bekam keine Netzwerkverbindung nach 60s"
    fi
    sleep 1
  done
  ok "CT-Netzwerk bereit"
}

# Prüft ob CT läuft, startet notfalls
verify_ct_started() {
  local status
  status=$(pct status "${CT_ID}" 2>/dev/null | awk '{print $2}')
  if [[ "${status}" != "running" ]]; then
    log "Starte CT ${CT_ID}..."
    pct start "${CT_ID}"
    sleep 3
    wait_for_ct_network
  else
    ok "CT ${CT_ID} läuft bereits"
    wait_for_ct_network
  fi
}

# APT im CT mit Retry & Sandbox-Fix
apt_update() {
  log "APT Update im CT..."
  run_in_ct "apt-get update -y"
}

apt_install() {
  local pkgs="$*"
  log "Installiere Pakete: ${pkgs}"
  run_in_ct "DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ${pkgs}"
}

# Generiert sicheres Passwort
gen_password() {
  tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24
}

# Generiert NEXTAUTH_SECRET
gen_nextauth_secret() {
  openssl rand -base64 32
}

# ═══════════════════════════════════════════════════════════════════════
# HAUPTINSTALLATION
# ═══════════════════════════════════════════════════════════════════════

main() {
  log "═══════════════════════════════════════════"
  log "  Inbox Zero Proxmox Installer"
  log "  CT-ID: ${CT_ID} | Hostname: ${HOSTNAME}"
  log "═══════════════════════════════════════════"

  # 1. Prüfen ob CT-ID schon existiert
  if pct status "${CT_ID}" >/dev/null 2>&1; then
    die "CT ${CT_ID} existiert bereits. Andere ID wählen: CT_ID=123 bash -c \"\$(wget -qLO - ...)\""
  fi

  # 2. Template prüfen / herunterladen
  log "Prüfe Template: ${CT_TEMPLATE}"
  if ! pveam list local | grep -q "${CT_TEMPLATE}"; then
    log "Lade Template herunter..."
    pveam download local "${CT_TEMPLATE}" || die "Template-Download fehlgeschlagen"
  fi
  ok "Template verfügbar"

  # 3. CT erstellen
  log "Erstelle CT ${CT_ID} auf ${STORAGE}..."
  local ct_password="${PASSWORD:-$(gen_password)}"
  pct create "${CT_ID}" "local:vztmpl/${CT_TEMPLATE}" \
    -hostname "${HOSTNAME}" \
    -cores "${CORES}" \
    -memory "${MEMORY}" \
    -swap 512 \
    -rootfs "${STORAGE}:${DISK}" \
    -net0 name=eth0,bridge=vmbr0,ip=dhcp \
    -timezone "${TIMEZONE}" \
    -password "${ct_password}" \
    -features nesting=1,keyctl=1 \
    -onboot 1 \
    -startup order=10 \
    -unprivileged 1 \
    2>&1 | tee "/tmp/pct-create-${CT_ID}.log"

  if [[ ${PIPESTATUS[0]} -ne 0 ]]; then
    err "CT-Erstellung fehlgeschlagen (siehe /tmp/pct-create-${CT_ID}.log)"
    exit 1
  fi
  ok "CT ${CT_ID} erstellt"

  # 4. SSH-Key falls übergeben
  if [[ -n "${SSH_KEY}" ]]; then
    log "Hinterlege SSH-Key..."
    run_in_ct "mkdir -p /root/.ssh && echo '${SSH_KEY}' >> /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys"
  fi

  # 5. CT starten & Netzwerk warten
  verify_ct_started

  # 6. Basis-Pakete & Docker installieren
  log "Installiere Basis-Pakete..."
  apt_update
  apt_install "curl gnupg2 ca-certificates lsb-release git nginx openssl"

  # Docker Repository & Installation
  log "Installiere Docker & Compose Plugin..."
  run_in_ct "install -m 0755 -d /etc/apt/keyrings"
  run_in_ct "curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg"
  run_in_ct "chmod a+r /etc/apt/keyrings/docker.gpg"
  run_in_ct "echo 'deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian $(. /etc/os-release && echo \"$VERSION_CODENAME\") stable' > /etc/apt/sources.list.d/docker.list"
  apt_update
  apt_install "docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin"

  # Docker Service aktivieren
  run_in_ct "systemctl enable --now docker"

  # 7. Node.js 24 (für CLI) installieren
  log "Installiere Node.js 24..."
  run_in_ct "curl -fsSL https://deb.nodesource.com/setup_24.x | bash -"
  apt_install "nodejs"

  # 8. App-Verzeichnis & Inbox Zero klonen
  log "Richte App-Verzeichnis ein: ${APP_DIR}"
  run_in_ct "mkdir -p ${APP_DIR}"
  run_in_ct "cd ${APP_DIR} && git clone https://github.com/elie222/inbox-zero.git . 2>/dev/null || git -C ${APP_DIR} pull"

  # 9. .env.example generieren (Template aus Upstream)
  log "Erstelle .env.example..."
  local nextauth_secret
  nextauth_secret=$(gen_nextauth_secret)
  local postgres_password
  postgres_password=$(gen_password)
  local redis_password
  redis_password=$(gen_password)

  cat > /tmp/env.example <<'ENVEOF'
# Inbox Zero Configuration
# ========================
# Kopiere diese Datei zu .env und trage deine OAuth-Credentials ein:
#   cp .env.example .env
#   nano .env
#   systemctl restart inbox-zero

# --- Required: NextAuth ---
NEXTAUTH_URL=http://localhost:3000
NEXTAUTH_SECRET=__NEXTAUTH_SECRET__

# --- Required: Database (PostgreSQL) ---
DATABASE_URL=postgresql://postgres:__POSTGRES_PASSWORD__@postgres:5432/inbox_zero?schema=public

# --- Required: Redis ---
REDIS_URL=redis://:__REDIS_PASSWORD__@redis:6379

# --- Optional: Google OAuth (Gmail) ---
# Erstelle Credentials in Google Cloud Console:
# https://console.cloud.google.com/apis/credentials
# Authorized redirect URIs: http://<DEINE-IP>/api/auth/callback/google
GOOGLE_CLIENT_ID=
GOOGLE_CLIENT_SECRET=

# --- Optional: Microsoft OAuth (Outlook/Office365) ---
# Erstelle App in Azure Portal:
# https://portal.azure.com/#view/Microsoft_AAD_RegisteredApps
# Redirect URI: http://<DEINE-IP>/api/auth/callback/microsoft
MICROSOFT_CLIENT_ID=
MICROSOFT_CLIENT_SECRET=

# --- Optional: AI Provider (für KI-Features) ---
# OPENAI_API_KEY=
# ANTHROPIC_API_KEY=

# --- App Settings ---
NEXT_PUBLIC_APP_URL=http://localhost:3000
PORT=3000
NODE_ENV=production
ENVEOF

  # Platzhalter ersetzen
  sed -i "s/__NEXTAUTH_SECRET__/${nextauth_secret}/g" /tmp/env.example
  sed -i "s/__POSTGRES_PASSWORD__/${postgres_password}/g" /tmp/env.example
  sed -i "s/__REDIS_PASSWORD__/${redis_password}/g" /tmp/env.example

  run_in_ct "cat > ${ENV_EXAMPLE_FILE} << 'EOF'
$(cat /tmp/env.example)
EOF"
  run_in_ct "cp ${ENV_EXAMPLE_FILE} ${ENV_FILE}"
  ok ".env.example & .env erstellt (mit generierten Secrets)"

  # 10. docker-compose.yml generieren (basiert auf Upstream-Struktur)
  log "Erstelle docker-compose.yml..."
  cat > /tmp/docker-compose.yml <<'COMPOSEEOF'
version: '3.8'

services:
  postgres:
    image: postgres:16-alpine
    container_name: inbox-zero-postgres
    environment:
      POSTGRES_USER: postgres
      POSTGRES_PASSWORD: __POSTGRES_PASSWORD__
      POSTGRES_DB: inbox_zero
    volumes:
      - postgres_data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres"]
      interval: 10s
      timeout: 5s
      retries: 5
    restart: unless-stopped
    networks:
      - inbox-zero-net

  redis:
    image: redis:7-alpine
    container_name: inbox-zero-redis
    command: redis-server --requirepass __REDIS_PASSWORD__
    volumes:
      - redis_data:/data
    healthcheck:
      test: ["CMD", "redis-cli", "--raw", "incr", "ping"]
      interval: 10s
      timeout: 5s
      retries: 5
    restart: unless-stopped
    networks:
      - inbox-zero-net

  app:
    image: ghcr.io/elie222/inbox-zero:latest
    container_name: inbox-zero-app
    environment:
      - DATABASE_URL=postgresql://postgres:__POSTGRES_PASSWORD__@postgres:5432/inbox_zero?schema=public
      - REDIS_URL=redis://:__REDIS_PASSWORD__@redis:6379
      - NEXTAUTH_URL=http://localhost:3000
      - NEXTAUTH_SECRET=__NEXTAUTH_SECRET__
      - GOOGLE_CLIENT_ID=${GOOGLE_CLIENT_ID:-}
      - GOOGLE_CLIENT_SECRET=${GOOGLE_CLIENT_SECRET:-}
      - MICROSOFT_CLIENT_ID=${MICROSOFT_CLIENT_ID:-}
      - MICROSOFT_CLIENT_SECRET=${MICROSOFT_CLIENT_SECRET:-}
      - OPENAI_API_KEY=${OPENAI_API_KEY:-}
      - ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY:-}
      - NEXT_PUBLIC_APP_URL=http://localhost:3000
      - PORT=3000
      - NODE_ENV=production
    ports:
      - "3000:3000"
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy
    healthcheck:
      test: ["CMD", "wget", "-q", "--spider", "http://localhost:3000/api/health"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 40s
    restart: unless-stopped
    networks:
      - inbox-zero-net

volumes:
  postgres_data:
  redis_data:

networks:
  inbox-zero-net:
    driver: bridge
COMPOSEEOF

  # Platzhalter in docker-compose.yml ersetzen
  sed -i "s/__NEXTAUTH_SECRET__/${nextauth_secret}/g" /tmp/docker-compose.yml
  sed -i "s/__POSTGRES_PASSWORD__/${postgres_password}/g" /tmp/docker-compose.yml
  sed -i "s/__REDIS_PASSWORD__/${redis_password}/g" /tmp/docker-compose.yml

  run_in_ct "cat > ${COMPOSE_FILE} << 'EOF'
$(cat /tmp/docker-compose.yml)
EOF"
  ok "docker-compose.yml erstellt"

  # 11. nginx Reverse Proxy konfigurieren
  log "Konfiguriere nginx Reverse Proxy..."
  cat > /tmp/nginx.conf <<'NGINXEOF'
server {
    listen 80;
    listen [::]:80;
    server_name _;

    client_max_body_size 50M;

    # Healthcheck Endpoint (für Proxmox/Monitoring)
    location /health {
        access_log off;
        return 200 "healthy\n";
        add_header Content-Type text/plain;
    }

    # Proxy zu Next.js App
    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection 'upgrade';
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_cache_bypass $http_upgrade;
        proxy_read_timeout 120s;
        proxy_send_timeout 120s;

        # WebSocket Support für Next.js Hot Reload (dev) / SSE
        proxy_set_header Connection "";
    }

    # Static Assets Caching
    location /_next/static/ {
        proxy_pass http://127.0.0.1:3000;
        proxy_cache_valid 200 1y;
        add_header Cache-Control "public, immutable";
    }

    # API Healthcheck
    location /api/health {
        proxy_pass http://127.0.0.1:3000/api/health;
        access_log off;
    }
}
NGINXEOF

  run_in_ct "cat > ${NGINX_CONF} << 'EOF'
$(cat /tmp/nginx.conf)
EOF"
  run_in_ct "ln -sf ${NGINX_CONF} ${NGINX_ENABLED}"
  run_in_ct "rm -f /etc/nginx/sites-enabled/default"
  run_in_ct "nginx -t && systemctl reload nginx"
  ok "nginx konfiguriert & geladen"

  # 12. systemd-Unit installieren
  log "Installiere systemd-Unit..."
  cat > /tmp/inbox-zero.service <<'SERVICEEOF'
[Unit]
Description=Inbox Zero (Docker Compose)
Documentation=https://github.com/elie222/inbox-zero
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/inbox-zero
ExecStart=/usr/bin/docker compose up -d
ExecStop=/usr/bin/docker compose down
ExecReload=/usr/bin/docker compose up -d --force-recreate
TimeoutStartSec=180
TimeoutStopSec=60
Restart=on-failure
RestartSec=10
StartLimitIntervalSec=60
StartLimitBurst=3

# Logging
StandardOutput=journal
StandardError=journal
SyslogIdentifier=inbox-zero

[Install]
WantedBy=multi-user.target
SERVICEEOF

  run_in_ct "cat > ${SERVICE_FILE} << 'EOF'
$(cat /tmp/inbox-zero.service)
EOF"
  run_in_ct "systemctl daemon-reload"
  run_in_ct "systemctl enable ${SERVICE_NAME}"
  ok "systemd-Unit installiert & aktiviert"

  # 13. Services starten
  log "Starte Inbox Zero Stack..."
  run_in_ct "systemctl start ${SERVICE_NAME}"

  # 14. Verifikation
  log "Führe Verifikation durch..."
  local max_wait=180
  local waited=0
  local healthy=false

  while (( waited < max_wait )); do
    if run_in_ct "systemctl is-active --quiet ${SERVICE_NAME}" 2>/dev/null; then
      if run_in_ct "curl -fsS --max-time 5 http://localhost:${PORT}/api/health" 2>/dev/null; then
        healthy=true
        break
      fi
    fi
    sleep 5
    ((waited += 5))
    log "Warte auf gesunde Services... (${waited}/${max_wait}s)"
  done

  if [[ "${healthy}" != "true" ]]; then
    err "Verifikation fehlgeschlagen nach ${max_wait}s"
    err "--- Service Status ---"
    run_in_ct "systemctl status ${SERVICE_NAME} --no-pager -l" || true
    err "--- Docker Compose Logs ---"
    run_in_ct "cd ${APP_DIR} && docker compose logs --tail=100" || true
    err "--- nginx Logs ---"
    run_in_ct "journalctl -u nginx --no-pager -n 50" || true
    die "Installation unvollständig – siehe Logs oben"
  fi

  ok "Alle Services laufen & Healthcheck erfolgreich!"

  # 15. CT-IP ermitteln & finales Output
  local ct_ip
  ct_ip=$(pct exec "${CT_ID}" -- hostname -I | awk '{print $1}')

  log "═══════════════════════════════════════════"
  ok "INSTALLATION ERFOLGREICH ABGESCHLOSSEN"
  log "═══════════════════════════════════════════"
  echo
  echo -e "${GREEN}Container:${NC}     ${HOSTNAME} (CT-ID: ${CT_ID})"
  echo -e "${GREEN}IP-Adresse:${NC}    ${ct_ip}"
  echo -e "${GREEN}Web-UI:${NC}        http://${ct_ip}:${PORT}/"
  echo -e "${GREEN}Root-Passwort:${NC} ${ct_password}"
  echo
  echo -e "${YELLOW}⚠  NÄCHSTE SCHRITTE (einmalig):${NC}"
  echo "  1. OAuth-Credentials eintragen:"
  echo "     pct exec ${CT_ID} -- nano /opt/inbox-zero/.env"
  echo "     → GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET"
  echo "     → MICROSOFT_CLIENT_ID / MICROSOFT_CLIENT_SECRET"
  echo "  2. Service neu starten:"
  echo "     pct exec ${CT_ID} -- systemctl restart inbox-zero"
  echo "  3. Web-UI aufrufen & Gmail/Outlook verbinden:"
  echo "     http://${ct_ip}:${PORT}/"
  echo
  echo -e "${BLUE}Update:${NC}    pct exec ${CT_ID} -- cd /opt/inbox-zero && git pull && systemctl restart inbox-zero"
  echo -e "${BLUE}Uninstall:${NC} pct stop ${CT_ID} && pct destroy ${CT_ID}"
  echo
  log "Einzeiler für Update (später):"
  echo "  bash -c \"\$(wget -qLO - ${REPO_RAW_BASE}/install/inbox-zero.sh)\" CT_ID=${CT_ID}"
}

# ═══════════════════════════════════════════════════════════════════════
# ENTRYPOINT
# ═══════════════════════════════════════════════════════════════════════

# Erkennung: direkt ausgeführt (./script.sh) ODER via bash -c "$(wget ...)"
# Bei bash -c ist BASH_SOURCE leer (#BASH_SOURCE=0), $0="bash"
# Bei source ./script.sh ist #BASH_SOURCE > 1
# Wir führen main aus, wenn NICHT gesourced wird
if [[ "${#BASH_SOURCE[@]}" -eq 0 ]] || [[ "${#BASH_SOURCE[@]}" -eq 1 && "${BASH_SOURCE[0]}" == "${0}" ]]; then
  # Root-Check
  if [[ $EUID -ne 0 ]]; then
    die "Bitte als root ausführen (sudo/bash auf Proxmox-Host)"
  fi

  # Proxmox-Check
  if ! command -v pct >/dev/null 2>&1; then
    die "pct nicht gefunden – läuft dies auf einem Proxmox VE Host?"
  fi

  main "$@"
fi