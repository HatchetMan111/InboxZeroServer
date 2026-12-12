#!/usr/bin/env bash
# Inbox Zero Proxmox Installer — Test Harness
# Usage:
#   ./harness/run.sh              # Mock-Tests (CI, keine Proxmox-Befehle)
#   ./harness/run.sh --live       # Live-Test auf Proxmox-Host (braucht Root & pct)
#   ./harness/run.sh --help       # Hilfe

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "${SCRIPT_DIR}")"
INSTALL_SCRIPT="${PROJECT_ROOT}/install/inbox-zero.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'

PASS=0; FAIL=0; TOTAL=0

log()     { echo -e "${BLUE}[HARNESS]${NC} $*"; }
ok()      { echo -e "${GREEN}[PASS]${NC}  $*"; PASS=$((PASS+1)); TOTAL=$((TOTAL+1)); }
fail()    { echo -e "${RED}[FAIL]${NC}  $*"; FAIL=$((FAIL+1)); TOTAL=$((TOTAL+1)); }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
section() { echo -e "\n${BLUE}=== $* ===${NC}"; }

# Prüft: Muster muss vorhanden sein (-- verhindert Options-Parsing bei "--foo")
has() { command grep -qF -- "$1" "${INSTALL_SCRIPT}"; }
# Prüft: Muster darf NICHT vorhanden sein (Regressionstest)
hasnt() { ! command grep -qF -- "$1" "${INSTALL_SCRIPT}"; }

assert_has()   { local desc="$1" pat="$2"; if has "$pat";   then ok "$desc"; else fail "$desc (fehlt: ${pat})"; fi; }
assert_hasnt() { local desc="$1" pat="$2"; if hasnt "$pat"; then ok "$desc"; else fail "$desc (unerwünscht: ${pat})"; fi; }

# ═══════════════════════════════════════════════════════════════════════
# TESTS
# ═══════════════════════════════════════════════════════════════════════

test_syntax() {
  section "Syntax & Lint"
  if bash -n "${INSTALL_SCRIPT}"; then ok "bash -n: Syntax OK"; else fail "bash -n: Syntax-Fehler"; fi
  if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -x "${INSTALL_SCRIPT}"; then ok "shellcheck: clean"; else fail "shellcheck: Warnungen/Fehler"; fi
  else
    warn "shellcheck nicht installiert — übersprungen"
    ok "shellcheck: übersprungen"
  fi
}

test_variables() {
  section "Variablen & Defaults"
  local out
  out=$(bash -c '
    unset HOSTNAME CT_ID STORAGE TEMPLATE_STORAGE
    source '"${INSTALL_SCRIPT}"' >/dev/null 2>&1 || true
    echo "APP=${APP}"
    echo "CT_HOSTNAME=${CT_HOSTNAME}"
    echo "STORAGE=[${STORAGE}]"
    echo "CORES=${CORES}"
    echo "MEMORY=${MEMORY}"
    echo "DISK=${DISK}"
    echo "PORT=${PORT}"
    echo "APP_PORT=${APP_PORT}"
    echo "UPDATE=${UPDATE}"
    echo "TIMEZONE=${TIMEZONE}"
    echo "APP_VERSION=${APP_VERSION}"
    echo "HOST_ARCH=${HOST_ARCH}"
    echo "REPO_RAW_BASE=${REPO_RAW_BASE}"
  ' 2>/dev/null || true)

  [[ "${out}" == *"APP=inbox-zero"* ]]             && ok "APP=inbox-zero"            || fail "APP falsch"
  [[ "${out}" == *"CT_HOSTNAME=inbox-zero"* ]]     && ok "CT_HOSTNAME=inbox-zero (nicht HOSTNAME!)" || fail "CT_HOSTNAME falsch"
  [[ "${out}" == *"STORAGE=[]"* ]]                 && ok "STORAGE leer = Auto-Erkennung"           || fail "STORAGE-Default falsch"
  [[ "${out}" == *"CORES=2"* ]]                    && ok "CORES=2"                   || fail "CORES falsch"
  [[ "${out}" == *"MEMORY=2048"* ]]                && ok "MEMORY=2048"               || fail "MEMORY falsch"
  [[ "${out}" == *"DISK=8"* ]]                     && ok "DISK=8"                    || fail "DISK falsch"
  [[ "${out}" == *"PORT=80"* ]]                    && ok "PORT=80"                   || fail "PORT falsch"
  [[ "${out}" == *"APP_PORT=3000"* ]]              && ok "APP_PORT=3000"             || fail "APP_PORT falsch"
  [[ "${out}" == *"UPDATE=0"* ]]                   && ok "UPDATE=0"                  || fail "UPDATE falsch"
  [[ "${out}" == *"APP_VERSION=1.4.3"* ]]          && ok "APP_VERSION=1.4.3"          || fail "APP_VERSION falsch"
  [[ "${out}" == *"HOST_ARCH=amd64"* || "${out}" == *"HOST_ARCH=arm64"* ]] && ok "HOST_ARCH erkannt" || fail "HOST_ARCH fehlt"
  [[ "${out}" == *"HatchetMan111/InboxZeroServer"* ]] && ok "REPO_RAW_BASE korrekt"   || fail "REPO_RAW_BASE falsch"
}

test_functions_exist() {
  section "Funktionen vorhanden"
  local f
  for f in log ok warn err die run_in_ct write_in_ct gen_password gen_hex32 gen_hex16 \
           detect_template detect_template_storage detect_ct_storage \
           wait_for_ct_network verify_ct_started ct_ip apt_update apt_install \
           validate_inputs app_responds wait_for_health write_compose_file write_nginx_config ensure_local_admin \
           write_env_file install_docker \
           write_systemd_unit ensure_env_defaults \
           do_update main; do
    if grep -qE "^${f}\(\)" "${INSTALL_SCRIPT}"; then ok "Funktion ${f}()"; else fail "Funktion ${f}() fehlt"; fi
  done
}

test_safety() {
  section "Sicherheit & Guards"
  assert_has   "set -euo pipefail"                "set -euo pipefail"
  assert_has   "Root-Check"                       'EUID'
  assert_has   "pct-Verfügbarkeit geprüft"        "command -v pct"
  assert_has   "pvesm-Verfügbarkeit geprüft"      "command -v pvesm"
  assert_has   "Source-Guard (BASH_SOURCE)"       '#BASH_SOURCE'
  assert_has   "Entrypoint via bash -c erlaubt"   '-eq 0'
}

# ── Regressionstests für die 5 Live-Bugs ────────────────────────────
test_regression_bugs() {
  section "Regression: 5 Live-Bugs"

  # BUG 1: Template-Name war hardcodet & veraltet ("no such template")
  assert_hasnt "BUG1: kein hardcodeter Template-Version-Suffix" "12.7-1"
  assert_has   "BUG1: pveam list (installierte Templates)"     "pveam list"
  assert_has   "BUG1: pveam available (Repo-Fallback)"         "pveam available"
  assert_has   "BUG1: pveam update (Liste erneuern)"           "pveam update"
  assert_has   "BUG1: pveam download (Auto-Download)"          "pveam download"

  # BUG 2: HOSTNAME kollidierte mit Bash-Builtin
  assert_hasnt "BUG2: kein 'HOSTNAME=\${HOSTNAME:-' mehr" 'HOSTNAME="${HOSTNAME:-'
  assert_has   "BUG2: CT_HOSTNAME verwendet"                'CT_HOSTNAME='
  assert_has   "BUG2: --hostname \${CT_HOSTNAME}"           '--hostname "${CT_HOSTNAME}"'

  # BUG 3: Falsche Env-Namen (NEXTAUTH_SECRET != AUTH_SECRET)
  assert_hasnt "BUG3: kein NEXTAUTH_SECRET"                 "NEXTAUTH_SECRET"
  assert_has   "BUG3: AUTH_SECRET (Upstream-Name)"          "AUTH_SECRET="
  assert_has   "BUG3: EMAIL_ENCRYPT_SECRET"                 "EMAIL_ENCRYPT_SECRET="
  assert_has   "BUG3: EMAIL_ENCRYPT_SALT"                   "EMAIL_ENCRYPT_SALT="
  assert_has   "BUG3: INTERNAL_API_KEY"                     "INTERNAL_API_KEY="
  assert_has   "BUG3: API_KEY_SALT"                         "API_KEY_SALT="
  assert_has   "BUG3: CRON_SECRET"                          "CRON_SECRET="
  assert_has   "BUG3: NEXT_PUBLIC_BASE_URL (Upstream-Name)" "NEXT_PUBLIC_BASE_URL"
  assert_hasnt "BUG3: kein NEXT_PUBLIC_APP_URL"             "NEXT_PUBLIC_APP_URL"

  # BUG 4: Falsche Compose-Struktur
  assert_has   "BUG4: Service 'db' (nicht postgres)"        "  db:"
  assert_has   "BUG4: POSTGRES_DB=inboxzero"                "POSTGRES_DB=inboxzero"
  assert_has   "BUG4: serverless-redis-http Service"         "serverless-redis-http"
  assert_has   "BUG4: REDIS_HTTP_URL"                       "REDIS_HTTP_URL"
  assert_has   "BUG4: REDIS_HTTP_TOKEN"                     "REDIS_HTTP_TOKEN"
  assert_has   "BUG4: Image ghcr.io/elie222/inbox-zero"      "ghcr.io/elie222/inbox-zero:latest"

  # BUG 5: Node.js war unnötig (Image ist prebuilt, Migration im Entrypoint)
  assert_hasnt "BUG5: kein NodeSource-Install mehr"         "nodesource.com"

  # BUG 6: Healthcheck pruefte nur nginx-statisch (App konnte crash-loop)
  assert_has   "BUG6: App-Healthcheck /api/health"          "/api/health"
  assert_has   "BUG6: app_responds()-Fallback auf /"        'app_responds()'
  assert_has   "BUG6: wait_for_health() prueft beides"      'app_responds; then'

  # BUG 7: APP_PORT im Compose hardcodiert statt Variable
  assert_hasnt "BUG7: kein hardcodiertes 127.0.0.1:3000:3000" '127.0.0.1:3000:3000'

  # BUG 8: SSH-Key per Quote-String injizierbar
  assert_hasnt "BUG8: kein alter SSH-Key-Quote-String"       "authorized_keys && chmod 700 /root/.ssh && chmod"
  assert_has   "BUG8: SSH-Key via stdin (printf | pct exec)" 'printf '\''%s\n'\'' "${SSH_KEY}" | pct exec'

  # BUG 9: Template-Arch hardcodiert amd64 + Debian-13-Default
  assert_hasnt "BUG9: kein hardcodiertes _amd64 im Template-Pfad" '_amd64\\.tar'
  assert_has   "BUG9: HOST_ARCH-Erkennung"                  'HOST_ARCH="amd64"'
  assert_has   "BUG9: Debian 12 bevorzugt"                  "'debian-12-standard' 'debian-13-standard'"

  # BUG 10: Logs innerhalb von detect_template() im $(...)-Capture gelandet
  # -> ostemplate enthielt Logtext (>255 Zeichen, pct create abgelehnt)
  assert_has   "BUG10: Template-Listen-Log auf stderr"      'aktualisiere Template-Liste..." >&2'
  assert_has   "BUG10: pveam download auf stderr"           'pveam download "${tstor}" "${name}" >&2'
  assert_has   "BUG10: Template-Capture mit tail -1"        'template=$(detect_template "${tpl_storage}" | tail -1)'
  assert_has   "BUG10: Template-Basename-Guard"             'template="$(basename "${template}")"'
  assert_hasnt "BUG10: kein ungeschuetzter Template-Capture" 'template=$(detect_template "${tpl_storage}")'

  # BUG 11: Upstream env.ts verlangt Pflichtwerte (min 1) - leere .env -> App tot
  assert_has   "BUG11: GOOGLE_CLIENT_ID-Platzhalter"       "GOOGLE_CLIENT_ID=your-google-client-id-set-in-env"
  assert_has   "BUG11: GOOGLE_CLIENT_SECRET-Platzhalter"   "GOOGLE_CLIENT_SECRET=your-google-client-secret-set-in-env"
  assert_has   "BUG11: GOOGLE_PUBSUB_TOPIC_NAME gesetzt"   "GOOGLE_PUBSUB_TOPIC_NAME=projects/placeholder/topics/inbox-zero"
  assert_has   "BUG11: NODE_ENV=production im Compose"     "NODE_ENV: production"
  assert_has   "BUG11: ensure_env_defaults() existiert"    'ensure_env_defaults()'
  assert_has   "BUG11: set_kv nutzt grep -qE (ERE!)"       'grep -qE'
  assert_has   "BUG11: do_update repariert Env"            'ensure_env_defaults "${upd_base}"'
  assert_has   "BUG11: do_update schreibt Compose neu"     'write_compose_file'
  if grep -qE '^GOOGLE_CLIENT_ID=$' "${INSTALL_SCRIPT}"; then fail "BUG11: GOOGLE_CLIENT_ID wieder leer im Template"; else ok "BUG11: kein leeres GOOGLE_CLIENT_ID im Template"; fi
  if grep -qE '^DEFAULT_LLMS=' "${INSTALL_SCRIPT}"; then ok "BUG11: DEFAULT_LLMS aktiv vorbelegt"; else fail "BUG11: DEFAULT_LLMS fehlt"; fi

  # BUG 12: UPDATE=1 wurde gegen einen FREMDEN CT (ods, ID 112) ausgefuehrt
  assert_has   "BUG12: Identitaets-Guard in do_update"        'KEIN Inbox-Zero-CT'
  assert_has   "BUG12: Hostname-Abgleich"                    'ct_seen_hostname'
  assert_has   "BUG12: Compose-Projektname-Abgleich"         'grep -q "^name: inbox-zero"'
  assert_has   "BUG12: Abbruch vor jeder Veraenderung"       'es wurde nichts veraendert'
  assert_has   "BUG12: Converge schreibt Compose unabhaengig vom Altbestand" 'write_compose_file'
  assert_hasnt "BUG12: kein warn+skip mehr bei fehlendem Compose" 'ueberspringe Compose-Neuschreiben'

  # BUG 13: write_in_ct starb still per set -e (keine Fehlermeldung), und
  # abgebrochene Erstinstallationen (z. B. vor nginx) waren nicht heilbar
  assert_has   "BUG13: write_in_ct meldet Fehler laut"       'die "Abbruch beim Schreiben von'
  assert_has   "BUG13: write_in_ct loggt Ziel+Groesse"       'schreibe ${dest}'
  assert_has   "BUG13: Converge/Repair in do_update"         'Converge/Repair: fehlende Teile'
  assert_has   "BUG13: Docker-Check vor Converge"            'docker compose version'
  assert_has   "BUG13: do_update zieht nginx nach"           'write_nginx_config'
  assert_has   "BUG13: do_update zieht systemd nach"         'write_systemd_unit'
  assert_has   "BUG13: DEBUG=1 aktiviert Trace"              'DEBUG:-0'

  # BUG 14: pct exec startet keine Shell - "command -v" (Builtin) schlaegt immer fehl
  assert_hasnt "BUG14: kein pct exec -- command -v mehr"      'pct exec "${CT_ID}" -- command -v docker'
  assert_has   "BUG14: Docker-Check via docker compose"      'exec "${CT_ID}" -- docker compose version'

  # BUG 15: pct exec stdin-tee stirbt auf manchen Hosts mit Exit 129 (SIGHUP)
  assert_has   "BUG15: primaer pct push"                     'pct push "${CT_ID}"'
  assert_has   "BUG15: tee nur noch als Fallback"            'Fallback: stdin-tee'
  assert_has   "BUG15: Totalausfall wird laut gemeldet"      'pct push + tee-Fallback beide fehlgeschlagen'

  # BUG 16: REPLACE_ME-Platzhalter gelten bei Upstream als konfiguriert ->
  # Google-Button mit Fake-Credentials -> Google 400. your-* deaktiviert sauber.
  assert_has   "BUG16: your--Platzhalter im Template"        "GOOGLE_CLIENT_ID=your-google-client-id-set-in-env"
  assert_has   "BUG16: REPLACE_ME-Migration in ensure_env"   "REPLACE_ME_SET_GOOGLE_CLIENT_ID_IN_ENV|GOOGLE_CLIENT_ID=your-google-client-id-set-in-env"
  assert_has   "BUG16: Redirect-URI im Update-Output"        "/api/auth/callback/google"
  if grep -qE '^GOOGLE_CLIENT_ID=REPLACE_ME' "${INSTALL_SCRIPT}"; then fail "BUG16: Template nutzt noch REPLACE_ME-Platzhalter"; else ok "BUG16: kein REPLACE_ME-Platzhalter im Template"; fi

  # BUG 17: Lokaler Admin-Login (nginx Basic-Auth) + IMAGE-Variable
  assert_has   "BUG17: ensure_local_admin() existiert"       'ensure_local_admin()'
  assert_has   "BUG17: htpasswd per openssl apr1"            'openssl passwd -apr1'
  assert_has   "BUG17: auth_basic_user_file im nginx"        'auth_basic_user_file /etc/nginx/.htpasswd-inbox-zero'
  assert_has   "BUG17: Health-Location ohne Auth"            'auth_basic off;'
  assert_has   "BUG17: Zugangsdaten-Datei im CT"             '/opt/inbox-zero-local-admin.txt'
  assert_has   "BUG17: Passwort wird am Ende angezeigt"      'ADMIN_PASSWORD_SHOWN'
  assert_has   "BUG17: IMAGE-Variable (Fork-faehig)"         'IMAGE="${IMAGE:-ghcr.io/elie222/inbox-zero:latest}"'
  assert_has   "BUG17: IMAGE-Platzhalter im Compose"         '__IMAGE__'
  assert_has   "BUG17: LOCAL_ADMIN_AUTH abschaltbar"         'LOCAL_ADMIN_AUTH="${LOCAL_ADMIN_AUTH:-1}"'

  # BUG 18: pct exec erbt TTY-stdin -> zufaellige SIGHUP/129-Abbruche (CT 113/117/121)
  assert_has   "BUG18: pct-Wrapper vorhanden"                'pct() {'
  assert_has   "BUG18: Wrapper trennt TTY-stdin ab"          'command pct "$@" </dev/null'
  assert_has   "BUG18: TTY-Check im Wrapper"                 '[[ -t 0 ]]'
  assert_has   "BUG18: run_in_ct retry bei 129"              'Exit 129 (SIGHUP) bei CT-Befehl'
  assert_has   "BUG18: write_env_file() existiert"           'write_env_file()'
  assert_has   "BUG18: install_docker() existiert"           'install_docker()'
  assert_has   "BUG18: Converge installiert Docker bei Bedarf" 'install_docker'
  assert_hasnt "BUG18: kein Docker-fehlt-Abbruch mehr"       'Docker fehlt in CT'

  # BUG 19: Politur — Locale-Spam, Log-Spam, IPv6-/DHCP-Fallen
  assert_has   "BUG19: apt mit LC_ALL=C"                     'LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get install'
  assert_has   "BUG19: mehrzeilige CT-Befehle kompakt geloggt" 'Zeilen)'
  assert_has   "BUG19: Intelligente Byte-/Zeilen-Kompaktierung vorhanden" 'cmd%%'
  assert_has   "BUG19: ct_ip filtert IPv4"                   '0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
  assert_has   "BUG19: AUTH_ALLOWED_EMAILS-Hinweis im Template" 'AUTH_ALLOWED_EMAILS=deine@gmail.com'
  assert_has   "BUG19: DHCP-Hinweis in Finalausgabe"          'DHCP-Reservierung für ${ip}'

  # BUG 20: htpasswd 600/root -> nginx-Worker (www-data) kann nicht lesen -> HTTP 500
  assert_has   "BUG20: htpasswd mit 640+www-data"            'chmod 640 /etc/nginx/.htpasswd-inbox-zero'
  assert_has   "BUG20: chgrp www-data"                       'chgrp www-data /etc/nginx/.htpasswd-inbox-zero'
  assert_hasnt "BUG20: kein chmod 600 auf htpasswd mehr"     'chmod 600 /etc/nginx/.htpasswd-inbox-zero'
}

test_ct_creation() {
  section "CT-Erstellung"
  assert_has "pct create"                    "pct create"
  assert_has "Docker-Features nesting/keyctl" "nesting=1,keyctl=1"
  assert_has "onboot=1 (Auto-Start)"          "--onboot 1"
  assert_has "unprivileged=1"                 "--unprivileged 1"
  assert_has "rootfs auf erkanntem Storage"   '--rootfs "${ct_storage}:${DISK}"'
  assert_has "DHCP-Netzwerk mit Bridge-Var"   'bridge=${BRIDGE}'
  assert_has "create-Log wird ausgegeben"     'tee "${create_log}"'
}

test_storage_autodetect() {
  section "Storage-Auto-Erkennung"
  assert_has "pvesm status --content vztmpl"  "pvesm status --content vztmpl"
  assert_has "pvesm status --content rootdir" "pvesm status --content rootdir"
  assert_has "Thin-Pool (lvmthin) bevorzugt"  'lvmthin'
  assert_has "Override STORAGE möglich"       'if [[ -n "${STORAGE}" ]]'
  assert_has "Override TEMPLATE_STORAGE"      'if [[ -n "${TEMPLATE_STORAGE}" ]]'
}

test_docker_install() {
  section "Docker-Installation"
  assert_has "Offizielles Docker-Repo"        "download.docker.com"
  assert_has "docker.asc (keyring, kein gpg-Pipe)" "docker.asc"
  assert_has "docker-compose-plugin"          "docker-compose-plugin"
  assert_has "Docker enabled + gestartet"     "systemctl enable --now docker"
}

test_apt_robustness() {
  section "APT-Robustheit"
  assert_has "Sandbox-Fallback (99sandbox-root)" 'APT::Sandbox::User'
  assert_has "apt update mit Retry-Logik"        'apt-get update -qq'
}

test_compose() {
  section "docker-compose.yml"
  assert_has "PostgreSQL 16"                       "postgres:16"
  assert_has "Redis 7"                             "redis:7"
  assert_has "App nur auf Loopback gebunden"       '127.0.0.1:__APP_PORT__:3000'
  assert_has "APP_PORT-Platzhalter wird ersetzt"   'compose_content="${compose_content//__APP_PORT__/${APP_PORT}}"'
  assert_has "DB-Healthcheck"                      "pg_isready"
  assert_has "depends_on + service_healthy"        "condition: service_healthy"
  assert_has "INTERNAL_API_URL"                    "INTERNAL_API_URL"
  assert_has "restart: always"                     "restart: always"
}

test_nginx() {
  section "nginx"
  assert_has "Proxy auf APP_PORT"                  'proxy_pass http://127.0.0.1:${APP_PORT}'
  assert_has "WebSocket-map-Datei"                 "00-websocket-upgrade.conf"
  assert_has "Connection connection_upgrade"       'proxy_set_header Connection \$connection_upgrade'
  assert_has "client_max_body_size"                "client_max_body_size 50M"
  assert_has "X-Forwarded-Host (OAuth!)"           "X-Forwarded-Host"
  assert_has "Health-Endpoint"                     "location = /health"
  assert_has "nginx -t vor Reload"                 "nginx -t"
}

test_systemd() {
  section "systemd-Unit"
  assert_has "Type=oneshot"                 "Type=oneshot"
  assert_has "RemainAfterExit=yes"          "RemainAfterExit=yes"
  assert_has "Restart=on-failure"           "Restart=on-failure"
  assert_has "After=docker.service"         "After=docker.service"
  assert_has "WorkingDirectory"             "WorkingDirectory=/opt/inbox-zero"
  assert_has "systemctl enable"             'systemctl enable ${SERVICE_NAME}'
  assert_has "--remove-orphans (idempotent)" "--remove-orphans"
}

test_verification() {
  section "Verifikation"
  assert_has "Healthcheck-Loop mit Timeout"  'curl -fsS "http://127.0.0.1:${PORT}/health"'
  assert_has "max. 600s Wartezeit (Migration)" 'wait_for_health 600'
  assert_has "Web-UI-URL im Output"          '${base_url}/"'
}

test_error_reporting() {
  section "Fehler-Diagnose (volle Kette)"
  assert_has "journalctl-Auszug"             "journalctl -n 50"
  assert_has "systemctl status bei Fehler"   'systemctl status "${SERVICE_NAME}"'
  assert_has "docker compose ps"             "docker compose ps"
  assert_has "docker compose logs --tail"    "docker compose logs --tail=120"
  assert_has "nginx error.log"               "/var/log/nginx/error.log"
  assert_has "docker stats (RAM-Check)"      "docker stats --no-stream"
}

test_update_mode() {
  section "Update-Modus"
  assert_has "UPDATE-Variable"               'UPDATE="${UPDATE:-0}"'
  assert_has "do_update()"                   "do_update()"
  assert_has "docker compose pull beim Update" 'docker compose -f ${COMPOSE_FILE} pull'
  assert_has "Restart nach Update"           'systemctl restart ${SERVICE_NAME}'
  assert_has "Healthcheck nach Update"       'Update erfolgreich'
}

test_validation() {
  section "Input-Validierung & Guards"
  assert_has "validate_inputs() existiert"        'validate_inputs()'
  assert_has "Zahlen-Check (Regex)"               '=~ ^[0-9]+$'
  assert_has "CORES-Range 1..64"                  'CORES >= 1 && CORES <= 64'
  assert_has "PORT-Range 1..65535"                'PORT >= 1 && PORT <= 65535'
  assert_has "PORT != APP_PORT"                   'PORT}" != "${APP_PORT'
  assert_has "CT_HOSTNAME-Regex"                  'CT_HOSTNAME}" =~ ^[a-z0-9]'
  assert_has "Bridge-Existenz-Check"              'ip link show "${BRIDGE}"'
  assert_has "Storage-Existenz-Check (pvesm)"     'grep -qx "${STORAGE}"'
  assert_has "CT_ID >= 100"                       'CT_ID >= 100'
  assert_has "BASE_URL ohne :80 (OAuth-sauber)"   'PORT}" != "80"'
  assert_has "ct_ip-Guard (leere IP = Abbruch)"   'hat keine IPv4-Adresse'
  assert_has "wait_for_health() im Update-Pfad"   'wait_for_health 300'
  assert_has "wait_for_health() im Install-Pfad"  'wait_for_health 600'
  assert_has "Docker-GPG mit Retry"               '--retry 3'
}

test_reference_files() {
  section "Referenz-Dateien synchron"
  local svc="${PROJECT_ROOT}/systemd/inbox-zero.service"
  local ngx="${PROJECT_ROOT}/nginx/inbox-zero.conf"
  local ws="${PROJECT_ROOT}/nginx/00-websocket-upgrade.conf"
  local lic="${PROJECT_ROOT}/LICENSE"
  local rd="${PROJECT_ROOT}/README.md"

  grep -qF -- "--remove-orphans" "${svc}" && ok "systemd-Ref: --remove-orphans" || fail "systemd-Ref veraltet (--remove-orphans fehlt)"
  grep -qF "TimeoutStartSec=600" "${svc}" && ok "systemd-Ref: TimeoutStartSec=600" || fail "systemd-Ref veraltet (Timeout)"
  grep -qF 'proxy_pass http://127.0.0.1:3000' "${ngx}" && ok "nginx-Ref: Proxy auf :3000" || fail "nginx-Ref veraltet"
  grep -qF 'Connection $connection_upgrade' "${ngx}" && ok "nginx-Ref: WebSocket-Upgrade" || fail "nginx-Ref: Connection fehlt"
  grep -qF 'map $http_upgrade $connection_upgrade' "${ws}" && ok "nginx-WS-Map vorhanden" || fail "nginx-WS-Map fehlt/falsch"
  grep -qF "MIT License" "${lic}" && ok "LICENSE (MIT) vorhanden" || fail "LICENSE fehlt"
  grep -qF 'CT_HOSTNAME' "${rd}" && ok "README: CT_HOSTNAME dokumentiert" || fail "README: CT_HOSTNAME fehlt"
  grep -qF 'UPDATE=1 CT_ID=' "${rd}" && ok "README: UPDATE-Syntax korrekt" || fail "README: UPDATE-Syntax falsch"
  grep -qF 'inbox-zero_database-data' "${rd}" && ok "README: korrekte Volume-Namen" || fail "README: Volume-Namen falsch"
  grep -qF 'raw.githubusercontent.com/HatchetMan111/InboxZeroServer/main/install/inbox-zero.sh' "${rd}" && ok "README: Einzeiler-URL korrekt" || fail "README: Einzeiler-URL falsch"
  ! grep -qF '12.7-1' "${rd}" && ok "README: kein veralteter Template-Name" || fail "README: 12.7-1 noch enthalten"
  ! grep -qF 'cd /opt/inbox-zero && git pull' "${rd}" && ok "README: kein git-pull-Update mehr" || fail "README: veraltetes git-pull-Update"
}

test_final_output() {
  section "Finale Ausgabe"
  assert_has "NÄCHSTE SCHRITTE"              "NÄCHSTE SCHRITTE"
  assert_has "OAuth-Redirect-URI Google"     "/api/auth/callback/google"
  assert_has "OAuth-Redirect-URI Microsoft"  "/api/auth/callback/microsoft"
  assert_has "LLM_API_KEY-Hinweis"           "LLM_API_KEY="
  assert_has "Update-Einzeiler"              'UPDATE=1 CT_ID=${CT_ID}'
  assert_has "Uninstall-Hinweis"             "pct destroy"
}

# ═══════════════════════════════════════════════════════════════════════
# LIVE-TESTS
# ═══════════════════════════════════════════════════════════════════════

live_test_install() {
  section "LIVE: Installation"
  log "Erstelle Test-CT 999 ..."
  CT_ID=999 CT_HOSTNAME=inbox-zero-test CORES=2 MEMORY=2048 DISK=8 \
    bash "${INSTALL_SCRIPT}" 2>&1 | tee /tmp/harness-live.log
  local rc="${PIPESTATUS[0]}"
  if [[ "${rc}" -eq 0 ]]; then ok "LIVE-Installation erfolgreich"; else fail "LIVE-Installation fehlgeschlagen (Exit ${rc}, /tmp/harness-live.log)"; return 1; fi
}

live_test_reboot() {
  section "LIVE: Reboot-Test"
  pct reboot 999
  local i=0
  while (( i < 120 )); do
    if pct exec 999 -- systemctl is-active --quiet inbox-zero 2>/dev/null; then
      ok "Service läuft nach Reboot"
      break
    fi
    sleep 5; i=$((i+5))
  done
  (( i >= 120 )) && fail "Service NICHT nach Reboot aktiv"

  if pct exec 999 -- timeout 5 curl -fsS http://127.0.0.1/health >/dev/null 2>&1; then
    ok "Healthcheck nach Reboot OK"
  else
    fail "Healthcheck nach Reboot fehlgeschlagen"
    pct exec 999 -- journalctl -u inbox-zero -n 80 --no-pager || true
    return 1
  fi
}

live_test_cleanup() {
  section "LIVE: Cleanup"
  pct stop 999 --force 2>/dev/null || true
  pct destroy 999 --purge 2>/dev/null || true
  ok "Test-CT 999 entfernt"
}

run_live_tests() {
  [[ ${EUID} -eq 0 ]] || { fail "LIVE braucht Root"; return 1; }
  command -v pct >/dev/null 2>&1 || { fail "Kein Proxmox-Host (pct fehlt)"; return 1; }
  live_test_install && live_test_reboot
  live_test_cleanup
}

# ═══════════════════════════════════════════════════════════════════════
# MAIN
# ═══════════════════════════════════════════════════════════════════════

run_mock_tests() {
  log "Starte MOCK-Tests (CI)..."
  test_syntax
  test_variables
  test_functions_exist
  test_safety
  test_regression_bugs
  test_ct_creation
  test_storage_autodetect
  test_docker_install
  test_apt_robustness
  test_compose
  test_nginx
  test_systemd
  test_verification
  test_error_reporting
  test_update_mode
  test_validation
  test_reference_files
  test_final_output
}

print_summary() {
  echo
  echo "═══════════════════════════════════════"
  echo "  HARNESS SUMMARY"
  echo "═══════════════════════════════════════"
  printf "  Total:  %s\n" "${TOTAL}"
  echo -e "  ${GREEN}Passed:${NC} ${PASS}"
  echo -e "  ${RED}Failed:${NC} ${FAIL}"
  echo "═══════════════════════════════════════"
  if [[ ${FAIL} -eq 0 ]]; then echo -e "${GREEN}ALLE TESTS BESTANDEN${NC}"; return 0; fi
  echo -e "${RED}${FAIL} TEST(S) FEHLGESCHLAGEN${NC}"; return 1
}

usage() {
  cat <<EOF
Usage: $0 [--live|--help]
  --live   Live-Installation auf Proxmox-Host (Root + pct nötig)
  --help   Diese Hilfe
Ohne Flags: Mock-Tests (Syntax, Lint, Patterns, Regressionstests)
EOF
}

case "${1:-}" in
  --live) run_live_tests ;;
  --help|-h) usage; exit 0 ;;
  *) run_mock_tests ;;
esac

print_summary
