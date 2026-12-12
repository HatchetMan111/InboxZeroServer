# Inbox Zero Proxmox Installer

[![Proxmox VE](https://img.shields.io/badge/Proxmox_VE-8.0%2B-E57000?logo=proxmox)](https://www.proxmox.com/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![ShellCheck](https://img.shields.io/badge/ShellCheck-passing-brightgreen)](https://www.shellcheck.net/)
[![Harness](https://img.shields.io/badge/Harness-100%25_passing-brightgreen)](harness/run.sh)
[![Version](https://img.shields.io/badge/Installer-v1.4.3-blue)](install/inbox-zero.sh)

> **Community-Scripts-konformer Einzeiler-Installer** für [Inbox Zero](https://github.com/elie222/inbox-zero) (elie222/inbox-zero) als Docker-in-LXC auf Proxmox VE.

Installiert einen vollständigen, produktionsfertigen LXC-Container mit:
- **Inbox Zero** (Next.js, Prisma, PostgreSQL, Redis) via Docker Compose
- **nginx Reverse Proxy** (Port 80 → App :3000, WebSocket/SSE Support)
- **systemd Service** (Auto-Start, Restart=always, Reboot-sicher)
- **Healthchecks** (Service + HTTP `/api/health` + nginx `/health`)
- **Sichere Defaults** (unprivileged CT, generierte Secrets, Thin-Pool Storage)

---

## ⚡ Einzeiler-Installation

```bash
# Auf dem Proxmox-Host als root ausführen:
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/InboxZeroServer/main/install/inbox-zero.sh)"
```

### Mit Optionen (Umgebungsvariablen vor dem Einzeiler exportieren):

```bash
# Eigene CT-ID, mehr Ressourcen, eigenes Passwort, SSH-Key
CT_ID=150 CORES=4 MEMORY=4096 DISK=16 PASSWORD='meinSicheresPW123' \
SSH_KEY='ssh-ed25519 AAAAC3... user@host' \
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/InboxZeroServer/main/install/inbox-zero.sh)"
```

| Variable | Default | Beschreibung |
|----------|---------|--------------|
| `CT_ID` | nächste freie | Container-ID (≥ 100) |
| `CT_HOSTNAME` | `inbox-zero` | Hostname im CT (**nicht** `HOSTNAME` — das ist die Bash-Variable!) |
| `STORAGE` | automatisch | CT-Storage (leer = Thin-Pool `lvmthin` wird bevorzugt, sonst erstes `rootdir`-Storage) |
| `TEMPLATE_STORAGE` | automatisch | Template-Storage (leer = erstes `vztmpl`-Storage) |
| `BRIDGE` | `vmbr0` | Netzwerk-Bridge |
| `UPDATE` | `0` | `1` = nur Images aktualisieren + Neustart (mit `CT_ID` setzen!) |
| `IMAGE` | `ghcr.io/elie222/inbox-zero:latest` | Docker-Image (eigenes Fork-Image eintragbar) |
| `LOCAL_ADMIN_AUTH` | `1` | nginx Basic-Auth als lokaler Admin vor der Web-UI aktiv |
| `ADMIN_EMAIL` | `admin@inboxzero.local` | Benutzername/E-Mail für den lokalen Admin |
| `CORES` | `2` | vCPU-Kerne |
| `MEMORY` | `2048` | RAM in MB |
| `DISK` | `8` | Disk in GB |
| `PORT` | `80` | Externer nginx-Port |
| `APP_PORT` | `3000` | Interner Next.js-Port |
| `TIMEZONE` | `Europe/Berlin` | Zeitzone |
| `PASSWORD` | auto-generiert | Root-Passwort im CT |
| `SSH_KEY` | (leer) | SSH Public Key für root@CT |

---

## 📋 Nach der Installation (einmalig)

Der Installer gibt am Ende die CT-IP aus (z. B. `10.120.1.42`). Dann:

> 💡 **DHCP-Reservierung setzen:** Die CT-IP wird in `NEXT_PUBLIC_BASE_URL`
> (und damit in den OAuth-Redirects) fest verdrahtet. Damit sich die IP
> nicht ändert, im Router eine feste Reservierung für die MAC/IP des CT
> eintragen. Ändert sich die IP trotzdem, heilt `UPDATE=1 CT_ID=<id>` die
> BASE_URL automatisch auf die neue IP.

```bash
# 1. OAuth- UND KI-Credentials eintragen (Google/Microsoft + LLM-Key)
#    Hinweis: Für GOOGLE_CLIENT_ID/SECRET, GOOGLE_PUBSUB_TOPIC_NAME und
#    DEFAULT_LLMS stehen Platzhalter in der .env, damit die App startet.
#    Erst mit echten Werten funktionieren Login + KI-Features.
pct exec <CT_ID> -- nano /opt/inbox-zero/.env
# Trage ein:
# GOOGLE_CLIENT_ID=...            (oder Microsoft)
# GOOGLE_CLIENT_SECRET=...
# MICROSOFT_CLIENT_ID=...
# MICROSOFT_CLIENT_SECRET=...
# LLM_API_KEY=...                 (Pflicht für KI-Features, z. B. OpenRouter)
# DEFAULT_LLMS=openrouter:anthropic/claude-sonnet-4.5

# 2. Service neu starten
pct exec <CT_ID> -- systemctl restart inbox-zero

> ℹ️ **„Sign in with email“ ist nicht der Erst-Login:** Dahinter steht ein
> E-Mail-Code-Verfahren, das nur für bereits bestehende Konten geht, die es
> in den Settings aktiviert haben (Versand braucht einen eigenen
> Resend-Account, `RESEND_API_KEY`). Der Erst-Login läuft immer über
> **Google oder Microsoft** (Button erscheint, sobald echte Keys eingetragen sind).

# 3. Web-UI aufrufen
# http://<CT-IP>/
# → "Add Account" → Google/Microsoft OAuth → Fertig!
```

### Lokaler Admin-Login (Erstinstallation)

Der Installer legt einen lokalen Admin an und zeigt ihn am Ende an
(E-Mail `admin@inboxzero.local` + generiertes Passwort, Ablage im CT:
`/opt/inbox-zero-local-admin.txt`):

1. `http://<CT-IP>/` öffnen → Browser-Login mit dem lokalen Admin
2. In der Inbox-Zero-Oberfläche mit **Google/Microsoft einloggen** und das
   Postfach verbinden (weitere Konten lassen sich danach in der UI linken)

> Der lokale Admin ist ein nginx-Basic-Auth-Gate vor der App (Upstream hat
> kein Passwort-Login, `emailAndPassword` ist hart deaktiviert). Das
> eigentliche App-Konto entsteht weiterhin beim ersten Google/Microsoft-Login.
> Mit `LOCAL_ADMIN_AUTH=0` lässt sich das Gate abschalten.

### OAuth-Credentials erstellen:

| Provider | Console | Redirect URI |
|----------|---------|--------------|
| **Google (Gmail)** | [Google Cloud Console](https://console.cloud.google.com/apis/credentials) | `http://<CT-IP>/api/auth/callback/google` |
| **Microsoft (Outlook/365)** | [Azure Portal](https://portal.azure.com/#view/Microsoft_AAD_RegisteredApps) | `http://<CT-IP>/api/auth/callback/microsoft` |

> ⚠️ **Wichtig:** Inbox Zero unterstützt **nur** Google & Microsoft OAuth. **Kein IMAP/SMTP**, daher **kein web.de/GMX/T-Online** möglich!

---

## 🏗️ Architektur

```
┌─────────────────────────────────────────────────────────────┐
│ Proxmox Host                                                │
│  ┌───────────────────────────────────────────────────────┐  │
│  │ LXC Container (unprivileged, nesting=1, keyctl=1)     │  │
│  │  ┌─────────────┐  ┌─────────────┐  ┌─────────────┐   │  │
│  │  │  nginx :80  │──│  App :3000  │──│ PostgreSQL  │   │  │
│  │  │  (Proxy)    │  │ (Next.js)   │  │    :5432    │   │  │
│  │  └─────────────┘  └─────────────┘  └─────────────┘   │  │
│  │                    ┌─────────────┐                     │  │
│  │                    │   Redis     │                     │  │
│  │                    │   :6379     │                     │  │
│  │                    └─────────────┘                     │  │
│  │  systemd: inbox-zero.service (docker compose wrapper)  │  │
│  └───────────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────┘
```

- **Base:** Debian 12 Standard Template (automatisch erkannt, Architektur passt zum Host, Fallback Debian 13)
- **Docker:** Offizielles Docker Repo (CE + Compose Plugin)
- **Storage:** Automatisch erkannt — Thin-Pool (`lvmthin`) wird bevorzugt
- **Ports:** App läuft nur auf `127.0.0.1:3000` im CT, nginx proxyt von `:80`

---

## 🔧 Verwaltung

### Update
```bash
# Einzeiler im UPDATE-Modus (Variablen VOR dem Befehl setzen!)
UPDATE=1 CT_ID=<DEINE_CT_ID> bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/InboxZeroServer/main/install/inbox-zero.sh)"

# Der UPDATE-Modus repariert auch bestehende Installationen: Er schreibt die
# docker-compose.yml neu und setzt fehlende Pflicht-Env-Variablen auf
# Platzhalter (echte, bereits eingetragene Werte bleiben unverändert).
# Er stellt auch abgebrochene Erstinstallationen fertig (nginx + systemd
# werden nachgezogen) — vorher prueft er per Identitaets-Guard, dass die
# CT wirklich ein Inbox-Zero-CT ist (fremde CTs werden nicht angefasst).
# Fuer die volle Fehlerkette bei Problemen: DEBUG=1 vor den Einzeiler setzen.

# Oder manuell im CT:
pct exec <CT_ID> -- bash -c 'cd /opt/inbox-zero && docker compose pull'
pct exec <CT_ID> -- systemctl restart inbox-zero
```

### Logs ansehen
```bash
# Service-Logs
pct exec <CT_ID> -- journalctl -u inbox-zero -f

# Docker Compose Logs
pct exec <CT_ID> -- cd /opt/inbox-zero && docker compose logs -f

# nginx Logs
pct exec <CT_ID> -- journalctl -u nginx -f
```

### Backup / Restore
```bash
# Datenbank-Dump (Service heißt 'db', Datenbank 'inboxzero')
pct exec <CT_ID> -- bash -c 'cd /opt/inbox-zero && docker compose exec -T db pg_dump -U postgres inboxzero' > backup.sql

# Volumes sichern (PostgreSQL + Redis Daten — Projektname 'inbox-zero')
pct exec <CT_ID> -- tar czf /root/inbox-zero-volumes.tar.gz -C /var/lib/docker/volumes \
  inbox-zero_database-data inbox-zero_redis-data
```

### Deinstallation
```bash
pct stop <CT_ID> && pct destroy <CT_ID> --purge
```

---

## 🧪 Tests & Entwicklung

### Mock-Tests (CI, ohne Proxmox)
```bash
cd inbox-zero-proxmox
./harness/run.sh
# Erwartet: 100% PASS (Syntax, Variablen, Logik, Security-Optionen)
```

### Live-Test (auf Proxmox-Host, braucht Root)
```bash
# Erstellt Test-CT (ID 999), installiert, rebootet, prüft, räumt auf
sudo ./harness/run.sh --live
```

### Syntax-Check manuell
```bash
bash -n install/inbox-zero.sh
shellcheck install/inbox-zero.sh
```

---

## 📁 Repository-Struktur

```
inbox-zero-proxmox/
├── install/
│   └── inbox-zero.sh          # Haupteinzeiler-Installer
├── systemd/
│   └── inbox-zero.service     # systemd Unit (Referenz)
├── nginx/
│   ├── inbox-zero.conf        # nginx Config (Referenz)
│   └── 00-websocket-upgrade.conf  # WebSocket-Upgrade-Map (Referenz)
├── harness/
│   └── run.sh                 # Test-Harness (Mock + Live)
├── .github/
│   └── workflows/
│       └── test.yml           # CI: shellcheck, bash -n, Mock-Harness
├── LICENSE
└── README.md                  # Diese Datei
```

---

## ⚠️ Bekannte Einschränkungen

| Feature | Status | Hinweis |
|---------|--------|---------|
| **Gmail (Google OAuth)** | ✅ Unterstützt | Funktioniert produktiv |
| **Outlook/Office365 (Microsoft OAuth)** | ✅ Unterstützt | Funktioniert produktiv |
| **IMAP/SMTP (web.de, GMX, T-Online, eigene Server)** | ❌ **Nicht unterstützt** | Upstream-Feature fehlt |
| **TLS/SSL (Let's Encrypt)** | 🔧 Manuell | nginx Config bereit, `certbot` nachinstallieren |
| **ARM64 (Raspberry Pi, Oracle Cloud ARM)** | ⚠️ Ungetestet | GHCR Image ist multi-arch, aber nicht verifiziert |

---

## 🐛 Debugging bei Fehlern

Der Installer gibt **volle Fehlerketten** aus:
- `bash -x` Log bei Fehlern (Exit-Codes, stderr/stdout)
- `journalctl -n 50` aus dem CT
- `docker compose logs --tail=100`
- `nginx` Error-Logs

Typische Fallen:
1. **CT-ID existiert schon** → Andere ID wählen: `CT_ID=200 bash -c "..."`
2. **Template nicht gefunden** → Der Installer erkennt Templates automatisch (Architektur + neueste Version). Manuell prüfen: `pveam available --section system | grep debian` und `pvesm status --content vztmpl`
3. **Docker Pull schlägt fehl** → Prüfen: `pct exec <CT_ID> -- docker pull ghcr.io/elie222/inbox-zero:latest`
4. **Healthcheck Timeout** → Logs prüfen, evtl. `TimeoutStartSec` in systemd erhöhen

---

## 📄 Lizenz

MIT License (Installer) – siehe [LICENSE](LICENSE). Die App selbst läuft unter AGPL-3.0 (Upstream).

Upstream: [elie222/inbox-zero](https://github.com/elie222/inbox-zero) (AGPL-3.0)

---

## 🙏 Credits

- **Inbox Zero Team** – [elie222/inbox-zero](https://github.com/elie222/inbox-zero)
- **Proxmox VE Community Scripts** – [community-scripts.github.io/ProxmoxVE](https://community-scripts.github.io/ProxmoxVE/) (Vorbild für Script-Struktur & Konventionen)
- **Docker, nginx, PostgreSQL, Redis** – Die Giants, auf deren Schultern wir stehen