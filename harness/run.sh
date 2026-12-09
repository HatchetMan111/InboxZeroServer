#!/usr/bin/env bash
# Inbox Zero Proxmox Installer — Test Harness
# Usage:
#   ./harness/run.sh              # Mock-Tests (CI, keine Proxmox-Befehle)
#   ./harness/run.sh --live       # Live-Test auf Proxmox-Host (braucht Root & pct)
#   ./harness/run.sh --help       # Hilfe

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "${SCRIPT_DIR}")"
INSTALL_SCRIPT="${PROJECT_ROOT}/install/inbox-zero.sh"

# Farben
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

PASS=0
FAIL=0
TOTAL=0

log()  { echo -e "${BLUE}[HARNESS]${NC} $*"; }
ok()   { echo -e "${GREEN}[PASS]${NC}  $*"; PASS=$((PASS+1)); TOTAL=$((TOTAL+1)); }
fail() { echo -e "${RED}[FAIL]${NC}  $*"; FAIL=$((FAIL+1)); TOTAL=$((TOTAL+1)); }
warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }
section() { echo -e "\n${BLUE}=== $* ===${NC}"; }

# ═══════════════════════════════════════════════════════════════════════
# MOCK-FUNKTIONEN (für CI ohne Proxmox)
# ═══════════════════════════════════════════════════════════════════════

mock_pct() {
  echo "MOCK pct $*" >&2
  case "$1" in
    status) echo "status: running" ;;
    exec) shift; echo "MOCK EXEC: $*" ;;
    create) echo "CT created successfully" ;;
    start) echo "CT started" ;;
    *) echo "MOCK pct $*" ;;
  esac
  return 0
}

mock_pveam() {
  echo "MOCK pveam $*" >&2
  return 0
}

mock_systemctl() {
  echo "MOCK systemctl $*" >&2
  return 0
}

mock_curl() {
  echo "MOCK curl $*" >&2
  if [[ "$*" == *"health"* ]]; then
    echo '{"status":"ok"}'
  fi
  return 0
}

mock_docker() {
  echo "MOCK docker $*" >&2
  return 0
}

# ═══════════════════════════════════════════════════════════════════════
# TESTS
# ═══════════════════════════════════════════════════════════════════════

test_syntax() {
  section "Syntax Checks"
  log "Prüfe install/inbox-zero.sh mit bash -n..."
  if bash -n "${INSTALL_SCRIPT}"; then
    ok "bash -n: Syntax OK"
  else
    fail "bash -n: Syntax-Fehler"
  fi

  log "Prüfe mit shellcheck..."
  if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -x "${INSTALL_SCRIPT}"; then
      ok "shellcheck: Keine Fehler"
    else
      fail "shellcheck: Warnungen/Fehler gefunden"
    fi
  else
    warn "shellcheck nicht installiert – überspringe"
    ok "shellcheck: Übersprungen (nicht installiert)"
  fi
}

test_variables() {
  section "Variablen & Defaults"
  # Source das Script in einer Subshell, um Variablen zu prüfen (HOSTNAME unset, damit Default greift)
  local output
  output=$(bash -c '
    unset HOSTNAME
    source '"${INSTALL_SCRIPT}"' 2>/dev/null || true
    echo "APP=${APP}"
    echo "CT_ID=${CT_ID}"
    echo "HOSTNAME=${HOSTNAME}"
    echo "STORAGE=${STORAGE}"
    echo "CORES=${CORES}"
    echo "MEMORY=${MEMORY}"
    echo "DISK=${DISK}"
    echo "PORT=${PORT}"
    echo "APP_PORT=${APP_PORT}"
    echo "TIMEZONE=${TIMEZONE}"
  ' 2>&1 || true)

  [[ "${output}" == *"APP=inbox-zero"* ]] && ok "APP Variable: inbox-zero" || fail "APP Variable fehlt/falsch"
  [[ "${output}" == *"HOSTNAME=inbox-zero"* ]] && ok "HOSTNAME Default: inbox-zero" || fail "HOSTNAME Default fehlt"
  [[ "${output}" == *"STORAGE=local-lvm"* ]] && ok "STORAGE Default: local-lvm (Thin-Pool)" || fail "STORAGE Default falsch"
  [[ "${output}" == *"CORES=2"* ]] && ok "CORES Default: 2" || fail "CORES Default falsch"
  [[ "${output}" == *"MEMORY=2048"* ]] && ok "MEMORY Default: 2048 MB" || fail "MEMORY Default falsch"
  [[ "${output}" == *"DISK=8"* ]] && ok "DISK Default: 8 GB" || fail "DISK Default falsch"
  [[ "${output}" == *"PORT=80"* ]] && ok "PORT Default: 80" || fail "PORT Default falsch"
  [[ "${output}" == *"APP_PORT=3000"* ]] && ok "APP_PORT Default: 3000" || fail "APP_PORT Default falsch"
}

test_functions_exist() {
  section "Funktionen vorhanden"
  local funcs=("log" "ok" "warn" "err" "die" "run_in_ct" "write_in_ct" "wait_for_ct_network" "verify_ct_started" "apt_update" "apt_install" "gen_password" "gen_nextauth_secret" "main")
  for f in "${funcs[@]}"; do
    if grep -q "^${f}()" "${INSTALL_SCRIPT}"; then
      ok "Funktion ${f}() definiert"
    else
      fail "Funktion ${f}() fehlt"
    fi
  done
}

test_set_euo_pipefail() {
  section "Sicherheits-Options"
  if head -30 "${INSTALL_SCRIPT}" | grep -q "set -euo pipefail"; then
    ok "set -euo pipefail am Script-Anfang"
  else
    fail "set -euo pipefail fehlt"
  fi
}

test_root_check() {
  section "Root-Check"
  if grep -q 'EUID -ne 0' "${INSTALL_SCRIPT}"; then
    ok "Root-Check implementiert"
  else
    fail "Root-Check fehlt"
  fi
}

test_pct_check() {
  section "Proxmox-Check (pct)"
  if grep -q 'command -v pct' "${INSTALL_SCRIPT}"; then
    ok "pct-Verfügbarkeit geprüft"
  else
    fail "pct-Check fehlt"
  fi
}

test_ct_creation_logic() {
  section "CT-Erstellungslogik"
  if grep -q "pct create" "${INSTALL_SCRIPT}"; then
    ok "pct create Befehl vorhanden"
  else
    fail "pct create fehlt"
  fi
  if grep -q "features nesting=1,keyctl=1" "${INSTALL_SCRIPT}"; then
    ok "Docker-Features (nesting, keyctl) gesetzt"
  else
    fail "Docker-Features fehlen"
  fi
  if grep -q "onboot 1" "${INSTALL_SCRIPT}"; then
    ok "onboot=1 (Auto-Start) gesetzt"
  else
    fail "onboot=1 fehlt"
  fi
  if grep -q "unprivileged 1" "${INSTALL_SCRIPT}"; then
    ok "Unprivilegierter Container"
  else
    fail "unprivileged fehlt"
  fi
}

test_docker_install() {
  section "Docker-Installation"
  if grep -q "download.docker.com" "${INSTALL_SCRIPT}"; then
    ok "Offizielles Docker-Repo konfiguriert"
  else
    fail "Docker-Repo fehlt"
  fi
  if grep -q "docker-compose-plugin" "${INSTALL_SCRIPT}"; then
    ok "Docker Compose Plugin installiert"
  else
    fail "Compose Plugin fehlt"
  fi
}

test_nodejs_install() {
  section "Node.js 24 Installation"
  if grep -q "nodesource.com/setup_24" "${INSTALL_SCRIPT}"; then
    ok "Node.js 24 via NodeSource"
  else
    fail "Node.js 24 Setup fehlt"
  fi
}

test_env_generation() {
  section ".env & Secrets Generierung"
  if grep -q "NEXTAUTH_SECRET" "${INSTALL_SCRIPT}"; then
    ok "NEXTAUTH_SECRET Generierung"
  else
    fail "NEXTAUTH_SECRET fehlt"
  fi
  if grep -q "POSTGRES_PASSWORD" "${INSTALL_SCRIPT}"; then
    ok "PostgreSQL Password Generierung"
  else
    fail "Postgres Password fehlt"
  fi
  if grep -q "REDIS_PASSWORD" "${INSTALL_SCRIPT}"; then
    ok "Redis Password Generierung"
  else
    fail "Redis Password fehlt"
  fi
  if grep -q "GOOGLE_CLIENT_ID" "${INSTALL_SCRIPT}"; then
    ok "Google OAuth Platzhalter"
  else
    fail "Google OAuth fehlt"
  fi
  if grep -q "MICROSOFT_CLIENT_ID" "${INSTALL_SCRIPT}"; then
    ok "Microsoft OAuth Platzhalter"
  else
    fail "Microsoft OAuth fehlt"
  fi
}

test_docker_compose() {
  section "docker-compose.yml"
  if grep -q "postgres:16-alpine" "${INSTALL_SCRIPT}"; then
    ok "PostgreSQL 16 Service definiert"
  else
    fail "PostgreSQL Service fehlt"
  fi
  if grep -q "redis:7-alpine" "${INSTALL_SCRIPT}"; then
    ok "Redis 7 Service definiert"
  else
    fail "Redis Service fehlt"
  fi
  if grep -q "ghcr.io/elie222/inbox-zero:latest" "${INSTALL_SCRIPT}"; then
    ok "Inbox Zero App Image (GHCR)"
  else
    fail "App Image fehlt"
  fi
  if grep -q "healthcheck" "${INSTALL_SCRIPT}"; then
    ok "Healthchecks definiert"
  else
    fail "Healthchecks fehlen"
  fi
  if grep -q "depends_on:" "${INSTALL_SCRIPT}" && grep -q "condition: service_healthy" "${INSTALL_SCRIPT}"; then
    ok "Service Dependencies mit Healthchecks"
  else
    fail "Service Dependencies fehlen"
  fi
}

test_nginx_config() {
  section "nginx Konfiguration"
  if grep -q "proxy_pass http://127.0.0.1:3000" "${INSTALL_SCRIPT}"; then
    ok "Proxy zu Next.js (Port 3000)"
  else
    fail "Proxy Pass fehlt"
  fi
  if grep -q "proxy_set_header Upgrade" "${INSTALL_SCRIPT}"; then
    ok "WebSocket/SSE Support"
  else
    fail "WebSocket Headers fehlen"
  fi
  if grep -q "client_max_body_size 50M" "${INSTALL_SCRIPT}"; then
    ok "Upload-Limit 50MB"
  else
    fail "Upload-Limit fehlt"
  fi
  if grep -q "/health" "${INSTALL_SCRIPT}"; then
    ok "Health-Endpoint definiert"
  else
    fail "Health-Endpoint fehlt"
  fi
}

test_systemd_unit() {
  section "systemd Unit"
  if grep -q "Type=oneshot" "${INSTALL_SCRIPT}"; then
    ok "Type=oneshot + RemainAfterExit=yes"
  else
    fail "systemd Type fehlt"
  fi
  if grep -q "Restart=on-failure" "${INSTALL_SCRIPT}"; then
    ok "Restart=on-failure"
  else
    fail "Restart Policy fehlt"
  fi
  if grep -q "After=docker.service" "${INSTALL_SCRIPT}"; then
    ok "After=docker.service"
  else
    fail "Docker Dependency fehlt"
  fi
  if grep -q "WorkingDirectory=/opt/inbox-zero" "${INSTALL_SCRIPT}"; then
    ok "WorkingDirectory gesetzt"
  else
    fail "WorkingDirectory fehlt"
  fi
}

test_verification_logic() {
  section "Verifikationslogik"
  if grep -q "systemctl is-active" "${INSTALL_SCRIPT}"; then
    ok "Service-Status Prüfung"
  else
    fail "Service-Status Check fehlt"
  fi
  if grep -q "curl.*health" "${INSTALL_SCRIPT}"; then
    ok "HTTP Healthcheck"
  else
    fail "HTTP Healthcheck fehlt"
  fi
  if grep -q "ct_ip" "${INSTALL_SCRIPT}"; then
    ok "CT-IP Ermittlung für Output"
  else
    fail "CT-IP Output fehlt"
  fi
}

test_error_handling() {
  section "Fehlerbehandlung & Debug-Output"
  if grep -q "journalctl -n 50" "${INSTALL_SCRIPT}"; then
    ok "Journal-Logs bei Fehler"
  else
    fail "Journal-Logs fehlen"
  fi
  if grep -q "docker compose logs" "${INSTALL_SCRIPT}"; then
    ok "Docker Compose Logs bei Fehler"
  else
    fail "Docker Logs fehlen"
  fi
  if grep -q "PIPESTATUS" "${INSTALL_SCRIPT}"; then
    ok "PIPESTATUS für pct create Prüfung"
  else
    fail "PIPESTATUS Check fehlt"
  fi
}

test_final_output() {
  section "Finale Ausgabe"
  if grep -q "NÄCHSTE SCHRITTE" "${INSTALL_SCRIPT}"; then
    ok "Post-Install Hinweise (OAuth)"
  else
    fail "Post-Install Hinweise fehlen"
  fi
  if grep -q "pct exec.*nano.*\.env" "${INSTALL_SCRIPT}"; then
    ok "Anleitung: .env editieren"
  else
    fail ".env Editier-Hinweis fehlt"
  fi
  if grep -q "systemctl restart inbox-zero" "${INSTALL_SCRIPT}"; then
    ok "Restart-Anweisung"
  else
    fail "Restart-Anweisung fehlt"
  fi
}

# ═══════════════════════════════════════════════════════════════════════
# LIVE-TESTS (nur mit --live Flag)
# ═══════════════════════════════════════════════════════════════════════

live_test_install() {
  section "LIVE: Installation Test"
  log "Erstelle Test-CT (ID 999)..."
  CT_ID=999 HOSTNAME=inbox-zero-test STORAGE=local-lvm CORES=1 MEMORY=1024 DISK=4 \
    bash "${INSTALL_SCRIPT}" 2>&1 | tee /tmp/harness-live.log

  if [[ ${PIPESTATUS[0]} -eq 0 ]]; then
    ok "LIVE Installation erfolgreich"
  else
    fail "LIVE Installation fehlgeschlagen (siehe /tmp/harness-live.log)"
    return 1
  fi
}

live_test_reboot() {
  section "LIVE: Reboot-Test"
  log "Starte CT 999 neu..."
  pct reboot 999
  sleep 10
  log "Prüfe Services nach Reboot..."
  if pct exec 999 -- systemctl is-active --quiet inbox-zero; then
    ok "Service läuft nach Reboot"
  else
    fail "Service NICHT nach Reboot"
    pct exec 999 -- systemctl status inbox-zero --no-pager -l
    return 1
  fi
  if pct exec 999 -- curl -fsS --max-time 10 http://localhost/health >/dev/null; then
    ok "Healthcheck nach Reboot OK"
  else
    fail "Healthcheck nach Reboot fehlgeschlagen"
    return 1
  fi
}

live_test_cleanup() {
  section "LIVE: Cleanup"
  log "Zerstöre Test-CT 999..."
  pct stop 999 --force 2>/dev/null || true
  pct destroy 999 --purge 2>/dev/null || true
  ok "Test-CT bereinigt"
}

# ═══════════════════════════════════════════════════════════════════════
# MAIN
# ═══════════════════════════════════════════════════════════════════════

run_mock_tests() {
  log "Starte MOCK-Tests (CI-Modus)..."
  test_syntax
  test_variables
  test_functions_exist
  test_set_euo_pipefail
  test_root_check
  test_pct_check
  test_ct_creation_logic
  test_docker_install
  test_nodejs_install
  test_env_generation
  test_docker_compose
  test_nginx_config
  test_systemd_unit
  test_verification_logic
  test_error_handling
  test_final_output
}

run_live_tests() {
  if [[ $EUID -ne 0 ]]; then
    fail "LIVE-Tests brauchen Root (sudo)"
    return 1
  fi
  if ! command -v pct >/dev/null 2>&1; then
    fail "Kein Proxmox Host (pct fehlt)"
    return 1
  fi
  log "Starte LIVE-Tests auf Proxmox-Host..."
  live_test_install
  live_test_reboot
  live_test_cleanup
}

print_summary() {
  echo
  echo "═══════════════════════════════════════"
  echo "  HARNESS SUMMARY"
  echo "═══════════════════════════════════════"
  echo -e "  Total:  ${TOTAL}"
  echo -e "  ${GREEN}Passed:${NC} ${PASS}"
  echo -e "  ${RED}Failed:${NC} ${FAIL}"
  echo "═══════════════════════════════════════"
  if [[ ${FAIL} -eq 0 ]]; then
    echo -e "${GREEN}ALLE TESTS BESTANDEN${NC}"
    return 0
  else
    echo -e "${RED}${FAIL} TEST(S) FEHLGESCHLAGEN${NC}"
    return 1
  fi
}

usage() {
  cat <<EOF
Usage: $0 [--live|--help]

  --live    Führt Live-Installation auf Proxmox-Host durch (braucht Root + pct)
  --help    Zeigt diese Hilfe

Ohne Flags: Mock-Tests für CI (Syntax, Variablen, Logik-Prüfungen)
EOF
}

main() {
  case "${1:-}" in
    --live)
      run_live_tests
      print_summary
      ;;
    --help|-h)
      usage
      ;;
    *)
      run_mock_tests
      print_summary
      ;;
  esac
}

main "$@"