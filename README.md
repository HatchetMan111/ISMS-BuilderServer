# 🛡️ ISMS-BuilderServer

One-Click-Installer für **[ISMS Builder](https://github.com/coolstartnow/isms-builder)** (AGPL-3.0) auf Proxmox VE.
Erstellt einen unprivilegierten LXC-Container (Debian 13) und installiert darin ein selbstgehostetes
**Information Security Management System** für ISO 27001, NIS2, DSGVO und BSI IT-Grundschutz
(Node.js/Express, JSON-Datenspeicher, Web-UI auf Port 3000).

## Installation

Auf dem **Proxmox-Host als root** (Shell oder `sudo -i`):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ISMS-BuilderServer/main/install/isms-builder.sh)"
```

Das Script lädt `install/isms-builder.sh` (Installer v1.0.0) direkt aus diesem Repository, legt den
Container an, lädt das offizielle ISMS-Builder-Release-Archiv von GitHub (SHA-256 geprüft), installiert
Node.js 22 LTS und die Abhängigkeiten und richtet den systemd-Dienst ein. Es werden **keine** Daten an
Dritte gesendet; die App läuft vollständig im eigenen Container.

Mit Optionen (direkt hinter dem schließenden Anführungszeichen):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ISMS-BuilderServer/main/install/isms-builder.sh)" --id 100 --cores 4 --memory 4096 --disk 12 --port 3000
```

## Was das Script tut

1. Prüft Root-Rechte, `pct`/`pveam`/`pvesm`, Eingaben (ID, CPU, RAM, Disk, Port, IP) und wählt einen Storage
   (Thin-Pools `lvmthin`/`zfspool`/`btrfs` vor `dir`/`lvm`).
2. Lädt falls nötig das Debian-13-Standard-Template (`pveam download local`).
3. Erstellt einen **unprivilegierten** LXC-Container (`--unprivileged 1`, `nesting=1,keyctl=1`,
   `--onboot 1`, Hostname `isms-builder`) und wartet auf Start + IPv4.
4. Installiert im Container: Node.js 22 LTS (NodeSource), Build-Tools, Dienstbenutzer `isms`,
   Datenverzeichnis `/var/lib/isms-builder/data`.
5. Lädt das **neueste offizielle Release** `isms-builder-v<version>.tar.gz` von GitHub, prüft
   `SHA256SUMS`, entpackt nach `/opt/isms-builder` und führt `npm ci --omit=dev` aus.
6. Erzeugt `/opt/isms-builder/.env` (`NODE_ENV=production`, `PORT`, zufälliges `JWT_SECRET` mit
   64 Hex-Zeichen, `STORAGE_BACKEND=json`, `DATA_DIR=/var/lib/isms-builder/data`,
   `DEV_HEADER_AUTH=false`).
7. Härtet Rechte (App `root:isms` lesbar, `.env` `640`, Daten `isms:isms` `700`) und schreibt die
   systemd-Unit `isms-builder.service` (`User=isms`, `ProtectSystem=strict`, `ReadWritePaths=/var/lib/isms-builder`).
8. Startet den Dienst und verifiziert `systemctl is-active`, `GET /api/version` und `GET /ui/login.html` (HTTP 200).

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| leicht (wenige Nutzer, JSON, wenig Dokumente) | 1–2 | 2048 MB | 8 GB |
| mittel (Team, PDF-Berichte, Uploads) | 2–4 | 4096 MB | 12–16 GB |
| schwer (viele Nutzer/Dokumente, + optional Ollama) | 4+ | 8192 MB+ | 20 GB+ |

Default: **2 vCPU, 2048 MB RAM, 512 MB Swap, 8 GB Disk**. Ollama (optionale semantische Suche)
ist nicht installiert und würde separat weitere ~4 GB + Modellgröße benötigen.

## Optionen

| Option | Bedeutung | Default |
|---|---|---|
| `--id N` | Container-ID | nächste freie ID (`pvesh get /cluster/nextid`) |
| `--cores N` | vCPU | 2 |
| `--memory MB` | RAM | 2048 |
| `--disk GB` | Disk | 8 |
| `--port N` | Web-Port im Container | 3000 |
| `--ip CIDR` | statische IP, z. B. `192.168.1.50/24` | `dhcp` |
| `--gateway IP` | Gateway (Pflicht bei statischer IP) | – |
| `--bridge NAME` | Netzwerk-Bridge | `vmbr0` |
| `--storage NAME` | Rootfs-Storage | automatisch (Thin-Pool zuerst) |
| `--password PW` | Root-Passwort des CT | generiert |
| `--version V` | Release-Version pinnen | neueste von GitHub |
| `--update` | Update über Upstream `scripts/update.sh` | – |
| `--status` | Status/Version/URL anzeigen | – |
| `--uninstall` | Container löschen (Rückfrage, außer `--yes`) | – |
| `--yes`, `-y`, `--non-interactive` | keine Rückfragen | – |
| `--debug` | `bash -x`-Trace | – |

Umgebungsvariablen: `CT_ID`, `CT_CORES`, `CT_MEMORY`, `CT_DISK`, `CT_BRIDGE`, `CT_IP`,
`CT_GATEWAY`, `CT_STORAGE`, `CT_PASSWORD`, `APP_PORT`, `APP_VERSION`.

## Schritt für Schritt nach dem Paste

1. **Abfragen/Zusammenfassung:** Installer wählt Storage + Template und zeigt ID/Ressourcen an.
2. **Template:** `pveam update`, ggf. Download von `debian-13-standard_*_amd64.tar.zst`.
3. **Container:** `pct create … --unprivileged 1 --features nesting=1,keyctl=1 --onboot 1 --start 1`.
4. **Installation im CT:** Node.js 22 LTS, Release-Download mit SHA-256-Prüfung, `npm ci --omit=dev`,
   `.env`, Rechte, systemd-Unit (`isms-builder`).
5. **Verifikation:** Dienst aktiv, `/api/version` liefert `1.84.1`, `/ui/login.html` antwortet mit 200.
6. **URL:** `http://<CT-IP>:3000/ui/login.html` – Zugangsdaten siehe unten.

## Erster Login & Wechsel in den Produktivbetrieb (wichtig!)

Der Erststart ist – wie beim offiziellen Image – der **Demo-Modus** mit öffentlich bekannten Konten:

| Konto | E-Mail | Passwort |
|---|---|---|
| admin | `admin@example.com` | `adminpass` |
| alice | `alice@it.example` | `alicepass` |
| bob | `bob@hr.example` | `bobpass` |
| carla | `carla@security.example` | `carlapass` |
| dana | `dana@privacy.example` | `danapass` |

Nach der ersten Anmeldung:

1. **Admin-Passwort sofort ändern** (Profil/Passwort ändern).
2. **Administration → Wartung → Demo-Reset** ausführen: löscht alle Demo-Konten außer `admin`, leert
   die Demodaten und markiert die Instanz dauerhaft als Produktivbetrieb (Demo-Passwörter sind dann gesperrt).
   Alternativ auf der Kommandozeile (Dienst vorher stoppen, danach wieder starten):
   `pct exec <ID> -- systemctl stop isms-builder`
   `pct exec <ID> -- runuser -u isms -- env HOME=/var/lib/isms-builder DATA_DIR=/var/lib/isms-builder/data bash -c 'cd /opt/isms-builder && node scripts/prepare-production.js'`
   `pct exec <ID> -- systemctl start isms-builder` (interaktiv, mit Backup).
3. Eigene Administratoren/Benutzer anlegen.
4. Die **ISO-27001/9000/9001-Kontrolltexte sind urheberrechtlich geschützt und nicht enthalten** –
   eigene, lizenzierte Texte unter Administration importieren (siehe Upstream-README, Abschnitt
   „ISO Controls Require Manual Installation“). BSI IT-Grundschutz, NIS2, EUCS, EU AI Act und CRA sind eingebaut.

Notfall-Passwort setzen (wenn der Admin ausgesperrt ist):

```bash
pct exec 112 -- bash -c 'cd /opt/isms-builder && DATA_DIR=/var/lib/isms-builder/data node scripts/set-password.js admin'
```

## Update

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ISMS-BuilderServer/main/install/isms-builder.sh)" --update --id 112
```

Das nutzt das **Upstream-Update-Skript** `/opt/isms-builder/scripts/update.sh --apply --yes` im Container:
Es sichert `data/` und `.env` nach `/var/backups/isms-builder/` (Pflicht), entpackt das neue Release
neben die Anwendung, prüft das Archiv, läuft `npm ci`, stoppt/startet den Dienst, prüft Version und
Datensatzanzahl und schaltet bei Fehlern automatisch auf die vorige Version zurück. `--version V`
pinnt eine Zielversion. Kein `git pull` und kein ZIP über die Installation entpacken (Startschutz bricht
bei Demo-Dateien über Echtdaten ab).

## Status / Uninstall

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ISMS-BuilderServer/main/install/isms-builder.sh)" --status --id 112
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ISMS-BuilderServer/main/install/isms-builder.sh)" --uninstall --id 112
```

`--uninstall` fragt nach (außer `--yes`) und löscht den Container mit allen Daten. Vorher Backup/Snapshot!

## Daten, Backup, Logs

| Was | Wo |
|---|---|
| Daten (JSON + Uploads) | `/var/lib/isms-builder/data` im Container (Owner `isms`, `700`) |
| Konfiguration | `/opt/isms-builder/.env` (`root:isms`, `640`) |
| App-Code | `/opt/isms-builder` (`root:isms`, gelesen vom Dienst `isms`) |
| Logs | `pct exec 112 -- journalctl -u isms-builder -f` |
| Upstream-Backups | `/var/backups/isms-builder/` (nach Updates) |

Daten-Backup vom Host:

```bash
pct exec 112 -- tar -czf /root/isms-data-$(date +%F).tgz -C /var/lib/isms-builder data
pct pull 112 /root/isms-data-$(date +%F).tgz ./isms-data-$(date +%F).tgz
```

Besser vorher Snapshot/`vzdump 112` des Containers. Bei `STORAGE_BACKEND=sqlite|mariadb|postgres`
(möglich, aber nicht Installer-Default) muss die Datenbank separat gesichert werden.

## Konfiguration (`.env`)

| Variable | Wert im Installer | Hinweis |
|---|---|---|
| `NODE_ENV` | `production` | erzwingt JWT_SECRET-Prüfung |
| `PORT` | `3000` | Web-UI/API |
| `JWT_SECRET` | zufällig, 64 Hex | `openssl rand -hex 32`; nicht ändern ohne Sitzungs-Reset |
| `STORAGE_BACKEND` | `json` | empfohlen; `sqlite`/`mariadb`/`postgres` optional |
| `DATA_DIR` | `/var/lib/isms-builder/data` | außerhalb des App-Verzeichnisses |
| `DEV_HEADER_AUTH` | `false` | nie in Produktion aktivieren |

Optional: `TRUST_PROXY=1` + `PUBLIC_URL=https://isms.example.com` hinter einem HTTPS-Reverse-Proxy;
`SSL_CERT_FILE`/`SSL_KEY_FILE` für direktes HTTPS; `SMTP_*` für E-Mail-Benachrichtigungen;
`OLLAMA_URL` für semantische Suche (Ollama extern); `HEALTH_CHECK=true` für `GET /health`.

## Bekannte Stolpersteine (LXC)

- **Demo-Konten sind öffentlich bekannt:** Nicht ohne Passwortwechsel + Demo-Reset ins LAN stellen;
  erst recht nicht ins Internet.
- **HTTP ohne TLS:** Der Server läuft standardmäßig auf HTTP und warnt im Log. Für Produktion einen
  HTTPS-Reverse-Proxy (Caddy/nginx/Traefik) davorsetzen und `TRUST_PROXY=1` setzen oder eigene
  Zertifikate (`SSL_CERT_FILE`/`SSL_KEY_FILE`) hinterlegen. Kein direkter Internet-Zugang.
- **ISO-27001-Texte fehlen absichtlich:** lizenzierte Texte selbst importieren.
- **Erstinstallation braucht Internet:** GitHub-Release, NodeSource und npm-Registry.
- **`npm ci` dauert einige Minuten** (better-sqlite3-Native-Modul; Build-Tools sind installiert).
- **Update nur über `--update`:** Upstream-`update.sh` erwartet systemd, `User=isms`, `.env` im
  App-Verzeichnis – der Installer legt genau dieses Layout an. `git clone`/ZIP-Überbügeln vermeiden.
- **Unprivileged LXC:** keine Kernel-Module/GPU; für ISMS Builder nicht nötig. SQL-Datenbanken könnten
  als separate Container/VM laufen, sind aber nicht Teil dieses Installers.
- **Datenverzeichnis außerhalb der App:** `/var/lib/isms-builder/data`; Backups müssen diesen Pfad sichern.
- **Zeitzone:** Container wird nicht umgestellt; bei Bedarf `pct exec <ID> -- timedatectl set-timezone Europe/Berlin`.

## Sicherheitshinweis

Vor der Installation **Backup/Snapshot** der bestehenden Container/VMs bzw. der Proxmox-Konfiguration
anlegen. Root-Passwort des Containers wird einmal in der Zusammenfassung angezeigt – danach ändern.
Betrieb nur im eigenen LAN/VPN; für externe Erreichbarkeit HTTPS-Reverse-Proxy und Firewall.

## Repository-Aufbau

```
ISMS-BuilderServer/
├── install/isms-builder.sh          # Host-Installer (One-Liner-Ziel)
├── deploy/isms-builder.service      # Referenz-systemd-Unit (identisch zum Installer)
├── harness/run.sh                   # Mock-Harness (87 Prüfungen, ohne Proxmox)
└── README.md
```

Tests: `bash -n`, `shellcheck -S warning`, `harness/run.sh` (87/87 grün). Live getestet auf
Proxmox VE 9.1.1 (ProxSmartHome) **per GitHub-One-Liner**: frischer Lauf → CT 113
(`http://10.120.1.233:3000/ui/login.html`), ISMS Builder v1.84.1, Login-API (HTTP 200),
Reboot-Test (`onboot: 1`), `--status` und `--update` über denselben One-Liner
(erkennt Layout, „Bereits auf 1.84.1 – nichts zu tun“).

## Lizenz

Installer-Code: MIT. ISMS Builder selbst: **AGPL-3.0** –
<https://github.com/coolstartnow/isms-builder>. Dieses Repository ist nicht mit dem Upstream-Projekt
verbunden; es automatisiert lediglich dessen offizielles Release.
