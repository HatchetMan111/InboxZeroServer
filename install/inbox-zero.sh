#!/usr/bin/env bash
# inbox-zero.sh — Proxmox VE Community-Scripts Style Installer
# Installs Inbox Zero (elie222/inbox-zero) as Docker-in-LXC
# https://github.com/elie222/inbox-zero
#
# Usage:
#   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/InboxZeroServer/main/install/inbox-zero.sh)"
#
# Update-Modus (bestehenden CT aktualisieren):
#   UPDATE=1 CT_ID=123 bash -c "$(wget -qLO - ...)"
#
# Optionale Umgebungsvariablen:
#   CT_ID=100        # Container-ID (Standard: nächste freie)
#   CT_HOSTNAME=inbox-zero
#   STORAGE=local-lvm        # leer = automatisch (Thin-Pool bevorzugt)
#   TEMPLATE_STORAGE=local   # leer = automatisch (erstes vztmpl-Storage)
#   CORES=2
#   MEMORY=2048
#   DISK=8
#   PORT=80                  # Externer nginx-Port
#   APP_PORT=3000            # Interner Next.js-Port (loopback)
#   TIMEZONE=Europe/Berlin
#   PASSWORD=                # Root-PW im CT (leer = generiert)
#   SSH_KEY=                 # Authorized Key für root@CT
#   BRIDGE=vmbr0
#   DEBUG=1              # Trace-Ausgabe (bash -x) fuer die volle Fehlerkette
#
# Nach Installation:
#   1. pct exec <CT_ID> -- nano /opt/inbox-zero/.env   # OAuth + LLM-Keys
#   2. pct exec <CT_ID> -- systemctl restart inbox-zero
#   3. Web-UI: http://<CT-IP>/

set -euo pipefail

# ═══════════════════════════════════════════════════════════════════════
# KONFIGURATION
# ═══════════════════════════════════════════════════════════════════════

# shellcheck disable=SC2034
APP="inbox-zero"
APP_VERSION="1.4.3"
REPO_RAW_BASE="https://raw.githubusercontent.com/HatchetMan111/InboxZeroServer/main"

# Host-/Template-Architektur erkennen (amd64 ist Standard, arm64 zukunftssicher)
case "$(uname -m)" in
  x86_64|amd64)   HOST_ARCH="amd64" ;;
  aarch64|arm64)  HOST_ARCH="arm64" ;;
  *)              HOST_ARCH="amd64" ;;
esac

# ACHTUNG: NICHT "HOSTNAME" verwenden — Bash setzt diese Variable selbst!
CT_HOSTNAME="${CT_HOSTNAME:-inbox-zero}"

STORAGE="${STORAGE:-}"                 # leer = automatisch erkennen
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"  # leer = automatisch erkennen
CORES="${CORES:-2}"
MEMORY="${MEMORY:-2048}"               # MB
DISK="${DISK:-8}"                      # GB
PORT="${PORT:-80}"
APP_PORT="${APP_PORT:-3000}"
TIMEZONE="${TIMEZONE:-Europe/Berlin}"
PASSWORD="${PASSWORD:-}"
SSH_KEY="${SSH_KEY:-}"
BRIDGE="${BRIDGE:-vmbr0}"
IMAGE="${IMAGE:-ghcr.io/elie222/inbox-zero:latest}"   # per IMAGE=... ueberschreibbar (z. B. eigenes Fork-Image)
LOCAL_ADMIN_AUTH="${LOCAL_ADMIN_AUTH:-1}"             # 1 = nginx Basic-Auth (lokaler Admin) vor der Web-UI
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@inboxzero.local}"
ADMIN_PASSWORD_SHOWN=""                               # wird bei Neu-Anlage gesetzt (fuer Finalausgabe)
UPDATE="${UPDATE:-0}"

# Interne Pfade (im Container)
APP_DIR="/opt/inbox-zero"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
ENV_FILE="${APP_DIR}/.env"
NGINX_CONF="/etc/nginx/sites-available/inbox-zero"
NGINX_ENABLED="/etc/nginx/sites-enabled/inbox-zero"
SERVICE_NAME="inbox-zero"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

# Farben
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'

# ═══════════════════════════════════════════════════════════════════════
# HILFSFUNKTIONEN
# ═══════════════════════════════════════════════════════════════════════

log()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
ok()   { echo -e "${GREEN}[OK]${NC}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()  { echo -e "${RED}[ERR]${NC}   $*" >&2; }

die() { err "$*"; exit 1; }

# pct-Wrapper: TTY-stdin abtrennen. pct exec erbt sonst das Terminal aus der
# SSH-Shell und stirbt zufaellig mit SIGHUP (Exit 129) — Live-Funde in CT
# 113/117/121 an beliebigen Stellen (tee, install, apt...). Pipes (stdin ist
# kein TTY, z. B. printf | pct exec tee) bleiben unveraendert durchgereicht.
pct() {
  if [[ -t 0 ]]; then
    command pct "$@" </dev/null
  else
    command pct "$@"
  fi
}

# Führt Befehl im CT aus, mit vollständiger Fehlerkette + Retry bei SIGHUP(129)
run_in_ct() {
  local cmd="$*"
  # Mehrzeilige Befehle (z. B. Env-Reparatur) nur in der ersten Zeile loggen
  local cmd_first="${cmd%%$'\n'*}"
  if [[ "${cmd_first}" == "${cmd}" ]]; then
    log "CT ${CT_ID}: ${cmd}"
  else
    log "CT ${CT_ID}: ${cmd_first} ... ($(printf '%s' "${cmd}" | awk 'END{print NR}') Zeilen)"
  fi
  local rc=0 attempt=1
  while (( attempt <= 3 )); do
    rc=0
    pct exec "${CT_ID}" -- bash -c "${cmd}" || rc=$?
    [[ ${rc} -ne 129 ]] && break
    (( attempt >= 3 )) && break
    warn "Exit 129 (SIGHUP) bei CT-Befehl — Retry $((attempt+1))/3 nach 2s..."
    sleep 2
    attempt=$((attempt+1))
  done
  if [[ ${rc} -ne 0 ]]; then
    err "Befehl fehlgeschlagen (Exit ${rc}): ${cmd}"
    err "--- journalctl -n 50 ---"
    pct exec "${CT_ID}" -- journalctl -n 50 --no-pager 2>/dev/null || true
    err "--- Ende Log ---"
    die "Installation abgebrochen bei: ${cmd}"
  fi
}

# Schreibt Datei im CT. Primaer: pct push (Proxmox-eigener Datei-Transfer,
# kein stdin — vermeidet SIGHUP/Exit-129-Probleme von pct exec auf manchen
# Hosts). Fallback: stdin via tee. Fehler werden laut gemeldet — sonst
# stirbt das Script per set -e still (Live-Fund CT 113/117)!
write_in_ct() {
  local dest="$1"; shift
  local content="$*"
  log "CT ${CT_ID}: schreibe ${dest} ($(printf '%s' "${content}" | wc -c) Bytes)"
  local rc=0 tmp=""
  tmp=$(mktemp) || die "mktemp fuer ${dest} fehlgeschlagen"
  printf '%s\n' "${content}" > "${tmp}" || { rm -f "${tmp}"; die "Temp-Datei fuer ${dest} nicht schreibbar"; }
  pct push "${CT_ID}" "${tmp}" "${dest}" >/dev/null 2>&1 || rc=$?
  rm -f "${tmp}"
  if [[ ${rc} -ne 0 ]]; then
    warn "pct push fehlgeschlagen (Exit ${rc}) — Fallback: stdin-tee fuer ${dest}"
    local tee_try=1
    while (( tee_try <= 2 )); do
      rc=0
      printf '%s\n' "${content}" | pct exec "${CT_ID}" -- tee "${dest}" >/dev/null || rc=$?
      [[ ${rc} -ne 129 ]] && break
      (( tee_try >= 2 )) && break
      warn "tee Exit 129 (SIGHUP) — Retry 2/2 nach 2s..."
      sleep 2
      tee_try=$((tee_try+1))
    done
  fi
  if [[ ${rc} -ne 0 ]]; then
    err "Datei-Schreiben fehlgeschlagen (Exit ${rc}): ${dest} (pct push + tee-Fallback beide fehlgeschlagen)"
    pct exec "${CT_ID}" -- ls -ld "$(dirname "${dest}")" 2>&1 || true
    pct exec "${CT_ID}" -- df -h "$(dirname "${dest}")" 2>&1 || true
    pct exec "${CT_ID}" -- id 2>&1 || true
    die "Abbruch beim Schreiben von ${dest} in CT ${CT_ID}"
  fi
}

gen_password() { head -c 1024 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 24; }
gen_hex32()    { openssl rand -hex 32 2>/dev/null || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
gen_hex16()    { openssl rand -hex 16 2>/dev/null || head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# ── Template automatisch finden (Namen rotieren im Proxmox-Repo!) ──────
detect_template_storage() {
  if [[ -n "${TEMPLATE_STORAGE}" ]]; then
    echo "${TEMPLATE_STORAGE}"; return 0
  fi
  local s
  s=$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 {print $1; exit}')
  [[ -z "${s}" ]] && die "Kein Storage mit Content-Type 'vztmpl' gefunden. Bitte Template-Storage anlegen: Datacenter → Storage → Add (z.B. 'local')."
  echo "${s}"
}

detect_template() {
  local tstor="$1"
  local name="" pat

  # Bevorzugt Debian 12 (breit getestet), sonst Debian 13 — immer passend zur Host-Architektur
  for pat in 'debian-12-standard' 'debian-13-standard'; do
    name=$(pveam list "${tstor}" 2>/dev/null \
           | awk -v p="${pat}" -v a="${HOST_ARCH}" '$0 ~ p "_" && $0 ~ "_"a"\\.tar\\.(zst|gz)$" {print $1}' \
           | sed 's|.*/||' | sort -V | tail -1)
    [[ -n "${name}" ]] && break
  done

  if [[ -z "${name}" ]]; then
    # WICHTIG: Alles außer dem finalen echo muss auf stderr — stdout wird von $(...) eingefangen!
    log "Kein Debian-Template (${HOST_ARCH}) vorhanden — aktualisiere Template-Liste..." >&2
    pveam update >/dev/null 2>&1 || true
    for pat in 'debian-12-standard' 'debian-13-standard'; do
      name=$(pveam available --section system 2>/dev/null \
             | awk -v p="${pat}" -v a="${HOST_ARCH}" '$2 ~ ("^"p"_.*_"a"\\.tar\\.(zst|gz)$") {print $2}' \
             | sort -V | tail -1)
      [[ -n "${name}" ]] && break
    done
    [[ -z "${name}" ]] && die "Kein Debian-Template für Architektur ${HOST_ARCH} gefunden. Prüfen: pveam available --section system | grep debian"
    log "Lade Template herunter: ${name}" >&2
    pveam download "${tstor}" "${name}" >&2 || die "pveam download fehlgeschlagen für ${name} (Storage: ${tstor})"
  fi
  echo "${name}"
}

# ── Storage automatisch wählen: Thin-Pool bevorzugt ───────────────────
detect_ct_storage() {
  if [[ -n "${STORAGE}" ]]; then
    echo "${STORAGE}"; return 0
  fi
  local s
  # 1. lvmthin (Thin-Pool) — beste Wahl
  s=$(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 && $2=="lvmthin" {print $1; exit}')
  # 2. fallback: erster rootdir-fähiger Storage
  [[ -z "${s}" ]] && s=$(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1; exit}')
  [[ -z "${s}" ]] && die "Kein Storage mit Content-Type 'rootdir' gefunden (für CT-Rootfs nötig)."
  echo "${s}"
}

wait_for_ct_network() {
  log "Warte auf CT-Netzwerk..."
  local i=0
  while ! pct exec "${CT_ID}" -- timeout 2 getent hosts deb.debian.org >/dev/null 2>&1; do
    i=$((i+1))
    if (( i > 90 )); then
      err "CT ${CT_ID} hat nach 90s kein funktionierendes Netzwerk/DNS."
      err "--- CT /etc/resolv.conf ---"
      pct exec "${CT_ID}" -- cat /etc/resolv.conf 2>/dev/null || true
      err "--- CT IP ---"
      pct exec "${CT_ID}" -- ip -4 addr show 2>/dev/null || true
      die "Netzwerk-Timeout — bitte DNS/DHCP auf dem Host prüfen."
    fi
    sleep 1
  done
  ok "CT-Netzwerk & DNS bereit"
}

verify_ct_started() {
  local status
  status=$(pct status "${CT_ID}" 2>/dev/null | awk '{print $2}') || status=""
  if [[ "${status}" != "running" ]]; then
    log "Starte CT ${CT_ID}..."
    pct start "${CT_ID}" || die "pct start ${CT_ID} fehlgeschlagen"
    sleep 3
  else
    ok "CT ${CT_ID} läuft bereits"
  fi
  wait_for_ct_network
}

ct_ip() {
  pct exec "${CT_ID}" -- hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit}}'
}

apt_update() {
  log "APT Update im CT..."
  # Sandbox-Benutzer _apt kann in LXC an Rechten scheitern -> Fallback
  if ! pct exec "${CT_ID}" -- bash -c 'LC_ALL=C apt-get update -qq' >/dev/null 2>&1; then
    warn "apt-get update fehlgeschlagen — Retry ohne APT-Sandbox"
    run_in_ct "printf 'APT::Sandbox::User \"root\";\n' > /etc/apt/apt.conf.d/99sandbox-root"
    run_in_ct "LC_ALL=C apt-get update -qq"
  fi
}

apt_install() {
  local pkgs="$*"
  log "Installiere Pakete: ${pkgs}"
  run_in_ct "LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends ${pkgs}"
}

# ── Eingaben frühzeitig validieren (klare Fehler statt kryptischer pct-Meldungen) ──
validate_inputs() {
  local v
  for v in CORES MEMORY DISK PORT APP_PORT; do
    [[ "${!v}" =~ ^[0-9]+$ ]] || die "${v} muss eine Zahl sein (aktuell: '${!v}')"
  done
  (( CORES >= 1 && CORES <= 64 ))                 || die "CORES muss zwischen 1 und 64 liegen"
  (( MEMORY >= 512 && MEMORY <= 1048576 ))        || die "MEMORY muss zwischen 512 MB und 1 TB liegen"
  (( DISK >= 2 && DISK <= 1000 ))                 || die "DISK muss zwischen 2 und 1000 GB liegen"
  (( PORT >= 1 && PORT <= 65535 ))                || die "PORT muss zwischen 1 und 65535 liegen"
  (( APP_PORT >= 1 && APP_PORT <= 65535 ))        || die "APP_PORT muss zwischen 1 und 65535 liegen"
  [[ "${PORT}" != "${APP_PORT}" ]]               || die "PORT und APP_PORT dürfen nicht gleich sein (beide binden sonst denselben Port)"
  [[ "${CT_HOSTNAME}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "CT_HOSTNAME ungültig: '${CT_HOSTNAME}' (nur Kleinbuchstaben, Ziffern, Bindestriche erlaubt)"
  if [[ "${UPDATE}" != "1" ]]; then
    ip link show "${BRIDGE}" >/dev/null 2>&1 || die "Netzwerk-Bridge '${BRIDGE}' existiert auf diesem Host nicht. Verfügbare Bridges: $(ip -br link show type bridge 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
    if [[ -n "${STORAGE}" ]]; then
      pvesm status 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "${STORAGE}" || die "Storage '${STORAGE}' existiert nicht (pvesm status prüfen). Leer lassen für Auto-Erkennung."
    fi
    if [[ -n "${TEMPLATE_STORAGE}" ]]; then
      pvesm status 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "${TEMPLATE_STORAGE}" || die "Template-Storage '${TEMPLATE_STORAGE}' existiert nicht. Leer lassen für Auto-Erkennung."
    fi
  fi
}

# Prüft, ob die Next.js-App selbst antwortet (nicht nur nginx-statisch!)
app_responds() {
  pct exec "${CT_ID}" -- timeout 3 curl -fsS "http://127.0.0.1:${APP_PORT}/api/health" >/dev/null 2>&1 && return 0
  pct exec "${CT_ID}" -- timeout 3 curl -fsS "http://127.0.0.1:${APP_PORT}/" >/dev/null 2>&1
}

# Wartet bis nginx UND App antworten
wait_for_health() {
  local max="${1:-300}" waited=0
  log "Warte auf App-Healthcheck (nginx + Next.js, max. ${max}s)..."
  while (( waited < max )); do
    if pct exec "${CT_ID}" -- timeout 3 curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 && app_responds; then
      ok "Healthcheck erfolgreich (nginx + App)"
      return 0
    fi
    waited=$((waited+5))
    if (( waited < max )); then log "  ... warte (${waited}/${max}s)"; sleep 5; fi
  done
  return 1
}

# ── docker-compose.yml schreiben (Upstream-Struktur, fuer Install + Update) ──
write_compose_file() {
log "Schreibe docker-compose.yml..."
local compose_content
compose_content="$(cat <<'COMPOSEEOF'
name: inbox-zero

services:
  db:
    image: postgres:16
    container_name: inbox-zero-db
    restart: always
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-postgres}
      POSTGRES_DB: ${POSTGRES_DB:-inboxzero}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    volumes:
      - database-data:/var/lib/postgresql/data/
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER:-postgres}"]
      interval: 10s
      timeout: 5s
      retries: 10
    networks:
      - inbox-zero-network

  redis:
    image: redis:7
    container_name: inbox-zero-redis
    restart: always
    volumes:
      - redis-data:/data
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s
      timeout: 5s
      retries: 10
    networks:
      - inbox-zero-network

  serverless-redis-http:
    image: hiett/serverless-redis-http:latest
    container_name: inbox-zero-redis-http
    restart: always
    environment:
      SRH_MODE: env
      SRH_TOKEN: ${REDIS_HTTP_TOKEN}
      SRH_CONNECTION_STRING: "redis://redis:6379"
    depends_on:
      redis:
        condition: service_healthy
    networks:
      - inbox-zero-network

  web:
    image: __IMAGE__
    container_name: inbox-zero-web
    pull_policy: always
    restart: always
    env_file:
      - .env
    environment:
      # Interne Service-DNS-Namen (überschreiben evtl. Host-Werte aus .env)
      DATABASE_URL: postgresql://${POSTGRES_USER:-postgres}:${POSTGRES_PASSWORD}@db:5432/${POSTGRES_DB:-inboxzero}?schema=public
      DIRECT_URL: postgresql://${POSTGRES_USER:-postgres}:${POSTGRES_PASSWORD}@db:5432/${POSTGRES_DB:-inboxzero}?schema=public
      REDIS_HTTP_URL: http://serverless-redis-http:80
      INTERNAL_API_URL: http://web:3000
      NODE_ENV: production
    depends_on:
      db:
        condition: service_healthy
      serverless-redis-http:
        condition: service_started
    ports:
      # Nur loopback — nginx proxyt von außen
      - "127.0.0.1:__APP_PORT__:3000"
    networks:
      - inbox-zero-network

volumes:
  database-data:
  redis-data:

networks:
  inbox-zero-network:
COMPOSEEOF
)"
compose_content="${compose_content//__APP_PORT__/${APP_PORT}}"
compose_content="${compose_content//__IMAGE__/${IMAGE}}"
write_in_ct "${COMPOSE_FILE}" "${compose_content}"
ok "docker-compose.yml erstellt"
}


# ── Pflicht-Env-Variablen sicherstellen/reparieren ─────────────────────
# Upstream (apps/web/env.ts) verlangt min(1): GOOGLE_CLIENT_ID/SECRET,
# GOOGLE_PUBSUB_TOPIC_NAME, DEFAULT_LLMS. Leere Werte -> App startet nicht
# ("Invalid environment variables" bei jedem Request).
# Echte, bereits gesetzte Werte bleiben unveraendert erhalten.
ensure_env_defaults() {
  local base="$1"
  log "Pruefe/repariere Pflicht-Env-Variablen in ${ENV_FILE}..."
  run_in_ct "
    set -e
    f='${ENV_FILE}'
    gen_tok() { openssl rand -hex 32 2>/dev/null || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
    set_kv() {
      local k=\$1 v=\$2
      if grep -qE \"^\${k}=.+\" \"\$f\"; then return 0; fi
      if grep -q \"^\${k}=\" \"\$f\"; then sed -i \"s|^\${k}=.*|\${k}=\${v}|\" \"\$f\";
      else printf '%s=%s\n' \"\$k\" \"\$v\" >> \"\$f\"; fi
    }
    force_kv() {
      local k=\$1 v=\$2
      if grep -q \"^\${k}=\" \"\$f\"; then sed -i \"s|^\${k}=.*|\${k}=\${v}|\" \"\$f\";
      else printf '%s=%s\n' \"\$k\" \"\$v\" >> \"\$f\"; fi
    }
    # Alte REPLACE_ME-Platzhalter (<=v1.3.2) in deaktivierenden your-... migrieren:
    # Upstream hasGoogleOauthConfig() behandelt your-* als NICHT konfiguriert ->
    # kein kaputter Google-Button mit Fake-Credentials (verursachte Google-400).
    sed -i \"s|^GOOGLE_CLIENT_ID=REPLACE_ME_SET_GOOGLE_CLIENT_ID_IN_ENV|GOOGLE_CLIENT_ID=your-google-client-id-set-in-env|\" \"\$f\" || true
    sed -i \"s|^GOOGLE_CLIENT_SECRET=REPLACE_ME_SET_GOOGLE_CLIENT_SECRET_IN_ENV|GOOGLE_CLIENT_SECRET=your-google-client-secret-set-in-env|\" \"\$f\" || true
    set_kv GOOGLE_CLIENT_ID 'your-google-client-id-set-in-env'
    set_kv GOOGLE_CLIENT_SECRET 'your-google-client-secret-set-in-env'
    set_kv GOOGLE_PUBSUB_TOPIC_NAME 'projects/placeholder/topics/inbox-zero'
    set_kv GOOGLE_PUBSUB_VERIFICATION_TOKEN \"\$(gen_tok)\"
    set_kv DEFAULT_LLMS 'openrouter:anthropic/claude-sonnet-4.5'
    set_kv EMAIL_ENCRYPT_SECRET \"\$(gen_tok)\"
    set_kv EMAIL_ENCRYPT_SALT \"\$(gen_tok)\"
    set_kv INTERNAL_API_KEY \"\$(gen_tok)\"
    force_kv NEXT_PUBLIC_BASE_URL '${base}'
  "
  run_in_ct "chmod 600 ${ENV_FILE} && grep -qE '^GOOGLE_CLIENT_ID=.+' ${ENV_FILE} && grep -qE '^GOOGLE_CLIENT_SECRET=.+' ${ENV_FILE} && grep -qE '^GOOGLE_PUBSUB_TOPIC_NAME=.+' ${ENV_FILE} && grep -qE '^DEFAULT_LLMS=.+' ${ENV_FILE}"
  ok "Pflicht-Env-Variablen vorhanden (Platzhalter bis echte Keys eingetragen sind)"
}


# ── Lokaler Admin (nginx Basic-Auth) ────────────────────────────────────
# User-Flow: Browser fragt zuerst Nutzer/Passwort (lokaler Admin, generiert +
# am Install-Ende angezeigt) -> Inbox-Zero-UI -> dort Google/Microsoft als
# Postfach verbinden. Idempotent: vorhandene htpasswd bleibt unveraendert.
ensure_local_admin() {
  if [[ "${LOCAL_ADMIN_AUTH}" != "1" ]]; then
    log "Lokaler Admin deaktiviert (LOCAL_ADMIN_AUTH=0)"
    return 0
  fi
  # Rechte IMMER setzen (auch bei vorhandener Datei): nginx-Worker (www-data)
  # muss die htpasswd lesen koennen — 600/root gibt sonst HTTP 500 (Live-Fund CT 113)!
  local fix_perms="chgrp www-data /etc/nginx/.htpasswd-inbox-zero 2>/dev/null || true; chmod 640 /etc/nginx/.htpasswd-inbox-zero"
  if pct exec "${CT_ID}" -- test -f /etc/nginx/.htpasswd-inbox-zero >/dev/null 2>&1; then
    run_in_ct "${fix_perms}"
    ok "Lokaler Admin (Basic-Auth) bereits vorhanden — Zugangsdaten unveraendert, Rechte geprueft"
    return 0
  fi
  local admin_pw admin_hash creds_content
  admin_pw="$(gen_password)"
  ADMIN_PASSWORD_SHOWN="${admin_pw}"
  admin_hash="$(openssl passwd -apr1 "${admin_pw}")"
  write_in_ct "/etc/nginx/.htpasswd-inbox-zero" "${ADMIN_EMAIL}:${admin_hash}"
  run_in_ct "${fix_perms}"
  creds_content="Lokaler Admin fuer Inbox Zero (Browser-Login vor der Web-UI)
Benutzer/E-Mail: ${ADMIN_EMAIL}
Passwort: ${admin_pw}
Ablage: /opt/inbox-zero-local-admin.txt (chmod 600)
Danach in der UI mit Google/Microsoft anmelden und Postfach verbinden."
  write_in_ct "/opt/inbox-zero-local-admin.txt" "${creds_content}"
  run_in_ct "chmod 600 /opt/inbox-zero-local-admin.txt"
  ok "Lokaler Admin angelegt: ${ADMIN_EMAIL} (Passwort wird am Ende angezeigt)"
}

# ── nginx-Config schreiben (fuer Install + Repair) ────────────────────────
write_nginx_config() {
  # ── nginx ──────────────────────────────────────────────────────────
  log "Konfiguriere nginx..."
  local nginx_content
  nginx_content="$(cat <<NGINXEOF
server {
    listen ${PORT};
    listen [::]:${PORT};
    server_name _;

    client_max_body_size 50M;
    server_tokens off;
__AUTH_BLOCK__

    # Healthcheck für Proxmox/Monitoring
    location = /health {
        auth_basic off;
        access_log off;
        add_header Content-Type text/plain;
        return 200 "healthy\n";
    }

    location / {
        proxy_pass http://127.0.0.1:${APP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_buffering off;
    }
}
NGINXEOF
)"
  local ws_map_content
  # shellcheck disable=SC2016  # nginx-Variablen ($http_upgrade) sollen literal bleiben
  ws_map_content='map $http_upgrade $connection_upgrade {
    default upgrade;
    ""      close;
}'
  local auth_block=""
  if [[ "${LOCAL_ADMIN_AUTH}" == "1" ]]; then
    auth_block='    auth_basic "Inbox Zero - lokaler Admin";
    auth_basic_user_file /etc/nginx/.htpasswd-inbox-zero;'
  fi
  nginx_content="${nginx_content//__AUTH_BLOCK__/${auth_block}}"
  write_in_ct "/etc/nginx/conf.d/00-websocket-upgrade.conf" "${ws_map_content}"
  write_in_ct "${NGINX_CONF}" "${nginx_content}"
  run_in_ct "ln -sf ${NGINX_CONF} ${NGINX_ENABLED}"
  run_in_ct "rm -f /etc/nginx/sites-enabled/default"
  run_in_ct "nginx -t"
  run_in_ct "systemctl enable --now nginx"
  run_in_ct "systemctl reload nginx"
  ok "nginx konfiguriert"
}

# ── systemd-Unit schreiben (fuer Install + Repair) ──────────────────────
write_systemd_unit() {
  # ── systemd-Unit ───────────────────────────────────────────────────
  log "Installiere systemd-Unit..."
  local service_content
  service_content="$(cat <<'SERVICEEOF'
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
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
ExecReload=/usr/bin/docker compose up -d --force-recreate
TimeoutStartSec=600
TimeoutStopSec=120
Restart=on-failure
RestartSec=15
StandardOutput=journal
StandardError=journal
SyslogIdentifier=inbox-zero

[Install]
WantedBy=multi-user.target
SERVICEEOF
)"
  write_in_ct "${SERVICE_FILE}" "${service_content}"
  run_in_ct "systemctl daemon-reload"
  run_in_ct "systemctl enable ${SERVICE_NAME}"
  ok "systemd-Unit aktiviert (Auto-Start bei Boot)"
}

# ── .env mit generierten Secrets schreiben (fuer Install + Resume) ─────────
write_env_file() {
  local base_url="$1"
  # ── Secrets generieren (einmalig, bleiben bei Re-Run erhalten) ─────
  local db_password auth_secret email_encrypt_secret email_encrypt_salt
  local internal_api_key api_key_salt cron_secret redis_http_token

  db_password="$(gen_password)"
  auth_secret="$(gen_hex32)"
  email_encrypt_secret="$(gen_hex32)"
  email_encrypt_salt="$(gen_hex16)"
  internal_api_key="$(gen_hex32)"
  api_key_salt="$(gen_hex32)"
  cron_secret="$(gen_hex32)"
  redis_http_token="$(gen_hex32)"
  pubsub_token="$(gen_hex32)"

  # ── .env schreiben (Upstream-Variablen!) ───────────────────────────
  log "Schreibe .env (Secrets auto-generiert)..."
  local env_content
  env_content="$(cat <<ENVEOF
# =============================================================================
# Inbox Zero — Konfiguration
# Nach Änderungen: systemctl restart inbox-zero
# =============================================================================

# --- URLs (öffentliche Adresse — wichtig für OAuth-Redirects!) ---
NEXT_PUBLIC_BASE_URL=${base_url}

# --- Datenbank (interner Docker-Service) ---
DATABASE_URL=postgresql://postgres:${db_password}@db:5432/inboxzero?schema=public
DIRECT_URL=postgresql://postgres:${db_password}@db:5432/inboxzero?schema=public
POSTGRES_USER=postgres
POSTGRES_DB=inboxzero
POSTGRES_PASSWORD=${db_password}

# --- Redis (HTTP-Proxy für die App) ---
REDIS_HTTP_URL=http://serverless-redis-http:80
REDIS_HTTP_TOKEN=${redis_http_token}

# --- Pflicht-Secrets (bereits generiert — NICHT ändern ohne Datenverlust) ---
AUTH_SECRET=${auth_secret}
EMAIL_ENCRYPT_SECRET=${email_encrypt_secret}
EMAIL_ENCRYPT_SALT=${email_encrypt_salt}
INTERNAL_API_KEY=${internal_api_key}
API_KEY_SALT=${api_key_salt}
CRON_SECRET=${cron_secret}

# --- Self-Hosting: Premium-Checks aus ---
NEXT_PUBLIC_BYPASS_PREMIUM_CHECKS=true

# =============================================================================
# HIER EINTRAGEN: OAuth-Provider
# =============================================================================
# Google (Gmail) — https://console.cloud.google.com/apis/credentials
#   Redirect URI: ${base_url}/api/auth/callback/google
GOOGLE_CLIENT_ID=your-google-client-id-set-in-env
GOOGLE_CLIENT_SECRET=your-google-client-secret-set-in-env
GOOGLE_PUBSUB_TOPIC_NAME=projects/placeholder/topics/inbox-zero
GOOGLE_PUBSUB_VERIFICATION_TOKEN=${pubsub_token}

# Microsoft (Outlook/365) — https://portal.azure.com → App registrations
#   Redirect URI: ${base_url}/api/auth/callback/microsoft
MICROSOFT_CLIENT_ID=
MICROSOFT_CLIENT_SECRET=
# Leer lassen für "common" (alle Tenants), oder Tenant-ID eintragen:
MICROSOFT_TENANT_ID=
# Empfohlen: nur diese E-Mail darf sich als Erstnutzer registrieren/anmelden:
# AUTH_ALLOWED_EMAILS=deine@gmail.com

# =============================================================================
# HIER EINTRAGEN: KI-Provider (für die KI-Features zwingend nötig)
# =============================================================================
# Beispiel OpenRouter:
#   LLM_API_KEY=sk-or-v1-...
#   DEFAULT_LLMS=openrouter:anthropic/claude-sonnet-4.5
# Beispiel OpenAI:
#   LLM_API_KEY=sk-...
#   DEFAULT_LLMS=openai:gpt-4o-mini
# (DEFAULT_LLMS ist Pflicht und vorbelegt — bei anderem Provider oben anpassen)
DEFAULT_LLMS=openrouter:anthropic/claude-sonnet-4.5
LLM_API_KEY=

# Optional: E-Mail-Code-Login ("Sign in with email") — KEIN Erst-Login!
# Geht nur fuer bestehende Nutzer, die ihn in den Settings aktiviert haben,
# und braucht einen eigenen Resend-Account zum Versenden der Codes:
# RESEND_API_KEY=re_...

# Optional: lokales Ollama (kein Cloud-Zwang)
# DEFAULT_LLMS=ollama:qwen3:4b
# OLLAMA_BASE_URL=http://<HOST-IP>:11434/api
ENVEOF
)"
  write_in_ct "${ENV_FILE}" "${env_content}"
  run_in_ct "chmod 600 ${ENV_FILE}"
  ensure_env_defaults "${base_url}"
  ok ".env erstellt"
}

# ── Docker installieren (idempotent, fuer Install + Resume in do_update) ──
install_docker() {
  if pct exec "${CT_ID}" -- docker compose version >/dev/null 2>&1; then
    log "Docker ist bereits installiert — ueberspringe Installation"
    run_in_ct "systemctl enable --now docker"
    return 0
  fi
  log "Installiere Docker & Compose Plugin..."
  run_in_ct "install -m 0755 -d /etc/apt/keyrings"
  run_in_ct "curl -fsSL --retry 3 --retry-delay 2 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc"
  run_in_ct "chmod a+r /etc/apt/keyrings/docker.asc"
  run_in_ct "printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\\n' \"\$(dpkg --print-architecture)\" \"\$(. /etc/os-release && echo \$VERSION_CODENAME)\" > /etc/apt/sources.list.d/docker.list"
  apt_update
  apt_install "docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin"
  run_in_ct "systemctl enable --now docker"
  run_in_ct "docker compose version"
}

# ═══════════════════════════════════════════════════════════════════════
# UPDATE-MODUS
# ═══════════════════════════════════════════════════════════════════════

do_update() {
  log "═══════════════════════════════════════════"
  log "  Inbox Zero — UPDATE-Modus (CT ${CT_ID})"
  log "═══════════════════════════════════════════"

  pct status "${CT_ID}" >/dev/null 2>&1 || die "CT ${CT_ID} existiert nicht."

  # ── IDENTITAETS-GUARD: Niemals fremde CTs anfassen! ─────────────────
  # Hintergrund: CT 112 war ein fremder "ods"-Container — UPDATE=1 darf dort
  # nichts veraendern. Identitaet = Hostname == CT_HOSTNAME oder Compose-Projektname.
  local ct_seen_hostname="" is_inbox_ct=0
  ct_seen_hostname=$(pct exec "${CT_ID}" -- hostname 2>/dev/null | tail -1)
  log "CT ${CT_ID} Hostname: '${ct_seen_hostname:-unbekannt}' (erwartet: '${CT_HOSTNAME}')"
  [[ "${ct_seen_hostname}" == "${CT_HOSTNAME}" ]] && is_inbox_ct=1
  if pct exec "${CT_ID}" -- grep -q "^name: inbox-zero" "${COMPOSE_FILE}" >/dev/null 2>&1; then
    is_inbox_ct=1
  fi
  if [[ "${is_inbox_ct}" -ne 1 ]]; then
    die "CT ${CT_ID} ('${ct_seen_hostname}') ist KEIN Inbox-Zero-CT — weder Hostname '${CT_HOSTNAME}' noch Compose-Projekt 'inbox-zero' gefunden. ABBRUCH, es wurde nichts veraendert. Fuer eine Neuinstallation den Einzeiler OHNE UPDATE=1 ausfuehren (die naechste freie CT-ID wird automatisch gewaehlt)."
  fi
  ok "Identitaet bestaetigt: CT ${CT_ID} ist ein Inbox-Zero-CT"

  verify_ct_started

  # Reparatur: Compose neu schreiben + Pflicht-Env-Variablen heilen
  # (fixt z. B. CTs aus aelteren Installer-Versionen mit leerem GOOGLE_CLIENT_ID)
  local upd_ip upd_base
  upd_ip=$(ct_ip)
  [[ -n "${upd_ip}" ]] || die "CT ${CT_ID}: keine IPv4-Adresse ermittelt — bitte Base-URL manuell in ${ENV_FILE} setzen"
  upd_base="http://${upd_ip}"
  [[ "${PORT}" != "80" ]] && upd_base="http://${upd_ip}:${PORT}"
  # Converge/Repair: fehlende Teile einer abgebrochenen Erstinstallation
  # (Basis-Pakete/Docker/.env/Compose/nginx/systemd) werden hier nachgezogen —
  # kein Neuinstall noetig (idempotent, vorhandene Secrets bleiben erhalten).
  apt_update
  apt_install "curl ca-certificates gnupg git nginx openssl jq"
  install_docker
  run_in_ct "mkdir -p ${APP_DIR}"
  write_compose_file
  if pct exec "${CT_ID}" -- test -f "${ENV_FILE}" >/dev/null 2>&1; then
    ensure_env_defaults "${upd_base}"
  else
    warn "Keine bestehende .env in CT ${CT_ID} — lege sie neu an (Resume einer abgebrochenen Erstinstallation)"
    write_env_file "${upd_base}"
  fi
  ensure_local_admin
  write_nginx_config
  write_systemd_unit

  run_in_ct "docker compose -f ${COMPOSE_FILE} pull"
  run_in_ct "systemctl restart ${SERVICE_NAME}"

  if wait_for_health 300; then
    ok "Update erfolgreich — ${upd_base}/"
    echo -e "  ${YELLOW}Google-Redirect-URI (exakt so in Google Cloud eintragen):${NC}"
    echo "    ${upd_base}/api/auth/callback/google"
    echo -e "  ${YELLOW}Microsoft-Redirect-URI:${NC} ${upd_base}/api/auth/callback/microsoft"
    if [[ "${LOCAL_ADMIN_AUTH}" == "1" ]]; then
      echo "  Lokaler Admin: ${ADMIN_EMAIL} (Passwort im CT: /opt/inbox-zero-local-admin.txt)"
    fi
    echo "  Echte Keys in ${ENV_FILE} eintragen (your-... ersetzen), dann:"
    echo "    pct exec ${CT_ID} -- systemctl restart ${SERVICE_NAME}"
    return 0
  fi
  err "Healthcheck nach Update fehlgeschlagen."
  pct exec "${CT_ID}" -- journalctl -u "${SERVICE_NAME}" -n 60 --no-pager 2>/dev/null || true
  pct exec "${CT_ID}" -- bash -c "cd ${APP_DIR} && docker compose logs --tail=80" 2>/dev/null || true
  die "Update unvollständig"
}

# ═══════════════════════════════════════════════════════════════════════
# HAUPTINSTALLATION
# ═══════════════════════════════════════════════════════════════════════

main() {
  log "═══════════════════════════════════════════"
  log "  Inbox Zero Proxmox Installer"
  log "═══════════════════════════════════════════"

  # ── CT-ID bestimmen ────────────────────────────────────────────────
  CT_ID="${CT_ID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 100)}"
  [[ "${CT_ID}" =~ ^[0-9]+$ ]] || die "CT_ID muss eine Zahl sein (aktuell: '${CT_ID}')"
  (( CT_ID >= 100 )) || die "CT_ID muss >= 100 sein (aktuell: ${CT_ID})"
  validate_inputs
  log "Inbox Zero Installer v${APP_VERSION} — CT-ID: ${CT_ID} | Hostname: ${CT_HOSTNAME} | Arch: ${HOST_ARCH}"

  if [[ "${UPDATE}" == "1" ]]; then
    do_update
    return 0
  fi

  if pct status "${CT_ID}" >/dev/null 2>&1; then
    die "CT ${CT_ID} existiert bereits. Update: UPDATE=1 CT_ID=${CT_ID} bash -c \"\$(wget -qLO - ${REPO_RAW_BASE}/install/inbox-zero.sh)\""
  fi

  # ── Storages & Template erkennen ───────────────────────────────────
  local ct_storage tpl_storage template
  ct_storage=$(detect_ct_storage | tail -1)
  tpl_storage=$(detect_template_storage | tail -1)
  log "CT-Storage: ${ct_storage} | Template-Storage: ${tpl_storage}"
  template=$(detect_template "${tpl_storage}" | tail -1)
  # Defensiv: nur der reine Dateiname darf hier landen (kein Log-Text!)
  template="$(basename "${template}")"
  [[ "${template}" =~ ^debian-[0-9]+-standard_.+\.tar\.(zst|gz)$ ]] \
    || die "Unerwarteter Template-Name erkannt: '${template}' (Länge: ${#template}) — bitte Template-Storage prüfen: pveam list ${tpl_storage}"
  ok "Template: ${template}"

  # ── CT erstellen ───────────────────────────────────────────────────
  local ct_password="${PASSWORD:-$(gen_password)}"
  local create_log="/tmp/pct-create-${CT_ID}.log"

  log "Erstelle CT ${CT_ID}..."
  if ! pct create "${CT_ID}" "${tpl_storage}:vztmpl/${template}" \
      --hostname "${CT_HOSTNAME}" \
      --cores "${CORES}" \
      --memory "${MEMORY}" \
      --swap 512 \
      --rootfs "${ct_storage}:${DISK}" \
      --net0 "name=eth0,bridge=${BRIDGE},ip=dhcp" \
      --timezone "${TIMEZONE}" \
      --password "${ct_password}" \
      --features nesting=1,keyctl=1 \
      --onboot 1 \
      --startup order=10 \
      --unprivileged 1 2>&1 | tee "${create_log}"; then
    err "CT-Erstellung fehlgeschlagen. Vollständiges Log: ${create_log}"
    cat "${create_log}" >&2
    exit 1
  fi
  ok "CT ${CT_ID} erstellt"

  if [[ -n "${SSH_KEY}" ]]; then
    log "Hinterlege SSH-Key (sicher via stdin, keine Quote-Probleme)..."
    printf '%s\n' "${SSH_KEY}" | pct exec "${CT_ID}" -- bash -c 'mkdir -p /root/.ssh && chmod 700 /root/.ssh && cat >> /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys' \
      || die "SSH-Key konnte nicht hinterlegt werden"
  fi

  verify_ct_started

  # CT-IP mit Guard (leer = kaputte BASE_URL/OAuth-Redirects!)
  local ip="" ip_try=0
  while [[ -z "${ip}" ]] && (( ip_try < 30 )); do
    ip=$(ct_ip)
    [[ -z "${ip}" ]] && { sleep 2; ip_try=$((ip_try+1)); }
  done
  if [[ -z "${ip}" ]]; then
    err "--- CT Netzwerkstatus ---"
    pct exec "${CT_ID}" -- ip -4 addr show 2>/dev/null || true
    pct exec "${CT_ID}" -- cat /etc/resolv.conf 2>/dev/null || true
    die "CT ${CT_ID} hat keine IPv4-Adresse (DHCP auf Bridge ${BRIDGE} prüfen)"
  fi
  log "CT-IP: ${ip}"

  # Öffentliche Basis-URL (ohne :80 — sonst OAuth-Redirect-Mismatch)
  local base_url="http://${ip}"
  [[ "${PORT}" != "80" ]] && base_url="http://${ip}:${PORT}"

  # ── Basis-Pakete ───────────────────────────────────────────────────
  apt_update
  apt_install "curl ca-certificates gnupg git nginx openssl jq"

  install_docker

  # ── App-Verzeichnis ────────────────────────────────────────────────
  run_in_ct "mkdir -p ${APP_DIR}"

  write_env_file "${base_url}"

  write_compose_file

  ensure_local_admin
  write_nginx_config

  write_systemd_unit

  # ── Start ──────────────────────────────────────────────────────────
  log "Ziehe Images & starte Stack (kann einige Minuten dauern)..."
  run_in_ct "cd ${APP_DIR} && docker compose pull"
  run_in_ct "systemctl start ${SERVICE_NAME}"

  # ── Verifikation (nginx UND echte App — Migrationszeit eingerechnet) ──
  if ! wait_for_health 600; then
    err "═══════════ FEHLERDIAGNOSE ═══════════"
    err "--- systemctl status ${SERVICE_NAME} ---"
    pct exec "${CT_ID}" -- systemctl status "${SERVICE_NAME}" --no-pager -l 2>&1 || true
    err "--- docker compose ps ---"
    pct exec "${CT_ID}" -- bash -c "cd ${APP_DIR} && docker compose ps" 2>&1 || true
    err "--- docker compose logs (letzte 120 Zeilen) ---"
    pct exec "${CT_ID}" -- bash -c "cd ${APP_DIR} && docker compose logs --tail=120" 2>&1 || true
    err "--- nginx error.log ---"
    pct exec "${CT_ID}" -- tail -n 40 /var/log/nginx/error.log 2>&1 || true
    err "--- Container-Ressourcen ---"
    pct exec "${CT_ID}" -- bash -c "docker stats --no-stream" 2>&1 || true
    err "═══════════════════════════════════════"
    die "Installation unvollständig — siehe Diagnose oben."
  fi

  ok "Healthcheck erfolgreich!"

  # ── Abschluss ──────────────────────────────────────────────────────
  log "═══════════════════════════════════════════"
  echo -e "${GREEN}✅ INSTALLATION ERFOLGREICH${NC}"
  log "═══════════════════════════════════════════"
  echo
  echo -e "  ${GREEN}Container:${NC}      ${CT_HOSTNAME}  (CT-ID: ${CT_ID})"
  echo -e "  ${GREEN}IP-Adresse:${NC}     ${ip}"
  echo -e "  ${GREEN}Web-UI:${NC}         ${base_url}/"
  if [[ "${LOCAL_ADMIN_AUTH}" == "1" ]]; then
    echo -e "  ${GREEN}Lokaler Admin:${NC}  ${ADMIN_EMAIL}"
    if [[ -n "${ADMIN_PASSWORD_SHOWN}" ]]; then
      echo -e "  ${GREEN}Passwort:${NC}       ${ADMIN_PASSWORD_SHOWN}"
    else
      echo -e "  ${GREEN}Passwort:${NC}       (unveraendert — im CT: pct exec ${CT_ID} -- cat /opt/inbox-zero-local-admin.txt)"
    fi
    echo "  → Erst mit diesen Daten im Browser einloggen, dann in der UI Google/Microsoft verbinden."
  fi
  echo -e "  ${GREEN}Root-Passwort:${NC}  ${ct_password}"
  echo
  echo -e "${YELLOW}Hinweis: \"Sign in with email\" ist KEIN Erst-Login (nur Zusatz fuer Bestandskonto, braucht Resend) — nutze Google/Microsoft.${NC}"
  echo -e "${YELLOW}Hinweis: DHCP-Reservierung für ${ip} im Router setzen — sonst ändert sich die IP und damit BASE_URL/OAuth."
  echo -e "${YELLOW}⚠  NÄCHSTE SCHRITTE (einmalig, sonst keine Anmeldung möglich):${NC}"
  echo
  echo "  1) Konfiguration öffnen:"
  echo "     pct exec ${CT_ID} -- nano ${ENV_FILE}"
  echo
  echo "  2) OAuth eintragen (mindestens einer):"
  echo "     GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET"
  echo "       → Redirect URI: ${base_url}/api/auth/callback/google"
  echo "     MICROSOFT_CLIENT_ID / MICROSOFT_CLIENT_SECRET"
  echo "       → Redirect URI: ${base_url}/api/auth/callback/microsoft"
  echo
  echo "  3) KI-Provider eintragen (Pflicht für KI-Features):"
  echo "     LLM_API_KEY=...   (OpenRouter / OpenAI / Anthropic / Ollama)"
  echo
  echo "  4) Neustarten:"
  echo "     pct exec ${CT_ID} -- systemctl restart ${SERVICE_NAME}"
  echo
  echo "  5) Browser öffnen: ${base_url}/"
  echo
  echo -e "${BLUE}Update:${NC}     UPDATE=1 CT_ID=${CT_ID} bash -c \"\$(wget -qLO - ${REPO_RAW_BASE}/install/inbox-zero.sh)\""
  echo -e "${BLUE}Logs:${NC}       pct exec ${CT_ID} -- journalctl -u ${SERVICE_NAME} -f"
  echo -e "${BLUE}Uninstall:${NC}  pct stop ${CT_ID} && pct destroy ${CT_ID} --purge"
  echo
}

# ═══════════════════════════════════════════════════════════════════════
# ENTRYPOINT
# ═══════════════════════════════════════════════════════════════════════

# Nur bei direkter Ausführung ODER via bash -c (BASH_SOURCE leer) starten.
# Bei "source script.sh" (Harness) NICHT starten.
if [[ "${#BASH_SOURCE[@]}" -eq 0 ]] || [[ "${#BASH_SOURCE[@]}" -eq 1 && "${BASH_SOURCE[0]}" == "${0}" ]]; then
  # DEBUG=1 aktiviert Trace (bash -x-Aequivalent) fuer die volle Fehlerkette
  [[ "${DEBUG:-0}" == "1" ]] && set -x
  if [[ ${EUID} -ne 0 ]]; then
    die "Bitte als root auf dem Proxmox-VE-Host ausführen."
  fi
  if ! command -v pct >/dev/null 2>&1 || ! command -v pvesm >/dev/null 2>&1; then
    die "pct/pvesm nicht gefunden — dies ist kein Proxmox-VE-Host. (Check: grep -i proxmox /etc/os-release)"
  fi
  main "$@"
fi
