#!/usr/bin/env bash
# =============================================================================
#  🛡️  ISMS Builder – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/ISMSBuilder-Proxmox
#
#  Erstellt einen unprivilegierten LXC-Container (Debian) und installiert darin
#  ISMS Builder (https://github.com/coolstartnow/isms-builder, AGPL-3.0):
#  ein selbstgehostetes Information Security Management System für ISO 27001,
#  NIS2, DSGVO und BSI IT-Grundschutz (Node.js/Express, JSON-Datenspeicher
#  unter /var/lib/isms-builder/data, Web-UI auf Port 3000).
#
#  Architektur im Container:
#    - offizielles Release-Archiv von GitHub (SHA-256 geprüft), kein git clone
#    - Node.js 22 LTS (NodeSource), Abhängigkeiten via `npm ci --omit=dev`
#    - systemd-Dienst `isms-builder` (User isms, /opt/isms-builder gehärtet)
#    - Daten unter /var/lib/isms-builder/data (DATA_DIR in .env)
#    - Upstream-Update-Skript /opt/isms-builder/scripts/update.sh bleibt nutzbar
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/ISMSBuilder-Proxmox/main/install/isms-builder.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 100 --cores 4 --memory 4096 --disk 12 --port 3000
#
#  Update / Status / Deinstall / Debug:
#    ... " --update | ... " --status | ... " --uninstall | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# Options-Fallback für `bash -c "$(curl …)" --update`: dann ist $0 = "--update".
if [[ "${0:-}" == --* ]]; then
  set -- "$0" "$@"
fi

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="isms-builder"
APP_TITLE="ISMS Builder"
# shellcheck disable=SC2034  # wird im In-Container-Skript (heredoc) genutzt
UPSTREAM_OWNER="coolstartnow"
# shellcheck disable=SC2034
UPSTREAM_REPO="isms-builder"
REPO_OWNER="HatchetMan111"
REPO_NAME="ISMSBuilder-Proxmox"
REPO_REF="main"
RAW_URL="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF}/install/${APP_NAME}.sh"
ONE_LINER="bash -c \"\$(wget -qLO - ${RAW_URL})\""

CT_ID="${CT_ID:-}"                     # leer = nächste freie ID (pvesh get /cluster/nextid)
CT_HOSTNAME="isms-builder"
CT_STORAGE="${CT_STORAGE:-}"           # leer = automatisch (Thin-Pools vor dir/lvm)
CT_DISK="${CT_DISK:-8}"                # GB – Node-Module, App, Daten (JSON + Uploads)
CT_CORES="${CT_CORES:-2}"              # vCPU – Express + PDF-Erzeugung
CT_MEMORY="${CT_MEMORY:-2048}"         # MB – Node-Prozess, npm ci braucht Luft
CT_SWAP="${CT_SWAP:-512}"              # MB Puffer für npm ci
CT_BRIDGE="${CT_BRIDGE:-vmbr0}"
CT_IP="${CT_IP:-dhcp}"                 # oder statisch: 192.168.1.50/24
CT_GATEWAY="${CT_GATEWAY:-}"           # nur bei statischer IP erforderlich
CT_PASSWORD="${CT_PASSWORD:-}"         # leer = automatisch generieren
APP_PORT="${APP_PORT:-3000}"           # ISMS-Builder-Web-UI (Upstream-Default)
APP_VERSION="${APP_VERSION:-}"         # leer = neueste GitHub-Release-Version; z. B. 1.84.1
UPDATE=false
UNINSTALL=false
STATUS_CHECK=false
ASSUME_YES=false
TMP_DIR=""
INNER_SCRIPT=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"

# ── Farben & Logging ────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'
if [ ! -t 1 ]; then RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; NC=''; BOLD=''; fi

info()  { echo -e "${BLUE}ℹ${NC}  $*"; }
ok()    { echo -e "${GREEN}✔${NC}  $*"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $*"; }
err()   { echo -e "${RED}✘${NC}  $*" >&2; }
die()   { err "$*"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $* ━━━${NC}"; }

# ── Vollständiges Log mitschneiden ──────────────────────────────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ───────────────────────────────────────────────────
cleanup() {
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
  sleep 0.2 2>/dev/null || true
}
trap cleanup EXIT

on_error() {
  local ec=$1 line=$2 cmd=$3
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$ec"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "${CURRENT_STAGE:-unbekannt}"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf '================================================\n'
    printf 'Für den vollen Trace erneut mit --debug starten (Log: %s).\n' "$LOG_FILE"
  } >&2
  if [ -n "${CT_ID:-}" ] && command -v pct >/dev/null 2>&1 && pct status "$CT_ID" >/dev/null 2>&1; then
    {
      echo "---- systemctl status ${APP_NAME} ----"
      pct exec "$CT_ID" -- systemctl status "${APP_NAME}" --no-pager -l 2>&1 | tail -n 40 || true
      echo "---- journalctl -u ${APP_NAME} (letzte 80 Zeilen) ----"
      pct exec "$CT_ID" -- journalctl -u "${APP_NAME}" -n 80 --no-pager 2>&1 | tail -n 80 || true
    } >&2
  fi
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

usage() {
  cat <<EOF
${APP_TITLE}-Installer für Proxmox VE (Installer v${INSTALLER_VERSION})

  ${ONE_LINER}

Optionen (hinter dem schließenden Anführungszeichen):
  --id N             Container-ID (Default: nächste freie ID)
  --cores N          vCPU (Default: ${CT_CORES})
  --memory MB        RAM in MB (Default: ${CT_MEMORY})
  --disk GB          Disk in GB (Default: ${CT_DISK})
  --port N           Web-Port im Container (Default: ${APP_PORT})
  --ip CIDR          statische IP, z. B. 192.168.1.50/24 (Default: dhcp)
  --gateway IP       Gateway (nur bei statischer IP)
  --bridge NAME      Bridge (Default: ${CT_BRIDGE})
  --storage NAME     Rootfs-Storage (Default: automatisch, Thin-Pool zuerst)
  --password PW      Root-Passwort des Containers (Default: generiert)
  --version V        Release-Version pinnen (Default: neueste von GitHub)
  --update           Vorhandene Installation aktualisieren (Upstream update.sh)
  --status           Status der Installation anzeigen
  --uninstall        Container entfernen (mit Rückfrage, außer --yes)
  --yes, -y          Keine Rückfragen (auch --non-interactive)
  --debug            Bash-Trace (set -x)
  -h, --help         Diese Hilfe

Umgebungsvariablen: CT_ID CT_CORES CT_MEMORY CT_DISK CT_BRIDGE CT_IP CT_GATEWAY
                    CT_STORAGE CT_PASSWORD APP_PORT APP_VERSION
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
while (($#)); do
  case "$1" in
    --id|--ctid)       CT_ID="${2:?--id braucht einen Wert}"; shift ;;
    --cores|--cpu)     CT_CORES="${2:?--cores braucht einen Wert}"; shift ;;
    --memory|--ram)    CT_MEMORY="${2:?--memory braucht einen Wert}"; shift ;;
    --disk)            CT_DISK="${2:?--disk braucht einen Wert}"; shift ;;
    --port)            APP_PORT="${2:?--port braucht einen Wert}"; shift ;;
    --ip)              CT_IP="${2:?--ip braucht einen Wert}"; shift ;;
    --gateway|--gw)    CT_GATEWAY="${2:?--gateway braucht einen Wert}"; shift ;;
    --bridge)          CT_BRIDGE="${2:?--bridge braucht einen Wert}"; shift ;;
    --storage)         CT_STORAGE="${2:?--storage braucht einen Wert}"; shift ;;
    --password)        CT_PASSWORD="${2:?--password braucht einen Wert}"; shift ;;
    --version)         APP_VERSION="${2:?--version braucht einen Wert}"; shift ;;
    --update)          UPDATE=true ;;
    --uninstall)       UNINSTALL=true ;;
    --status)          STATUS_CHECK=true ;;
    --yes|-y)          ASSUME_YES=true ;;
    --non-interactive) ASSUME_YES=true ;;
    --debug|-x)        set -x ;;
    -h|--help)         usage; exit 0 ;;
    *)                 err "Unbekannte Option: $1"; usage; exit 2 ;;
  esac
  shift
done

CURRENT_STAGE="Initialisierung"

# ── Basisprüfungen ──────────────────────────────────────────────────────────
require_root_and_pve() {
  if [ "${ISMS_INSTALLER_TEST:-0}" != 1 ]; then
    [ "$(id -u)" -eq 0 ] || die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
  fi
  command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
  for c in pvesh pveam pvesm curl tar awk sed grep sha256sum openssl; do
    command -v "$c" >/dev/null 2>&1 || die "Benötigtes Programm fehlt: $c"
  done
}

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
validate_numbers() {
  is_uint "$CT_CORES" && [ "$CT_CORES" -ge 1 ] && [ "$CT_CORES" -le 64 ] || die "Ungültige Core-Anzahl: $CT_CORES"
  is_uint "$CT_MEMORY" && [ "$CT_MEMORY" -ge 512 ] || die "Ungültiges RAM (MB): $CT_MEMORY"
  is_uint "$CT_DISK" && [ "$CT_DISK" -ge 4 ] || die "Ungültige Disk-Größe (GB): $CT_DISK (mindestens 4)"
  is_uint "$APP_PORT" && [ "$APP_PORT" -ge 1 ] && [ "$APP_PORT" -le 65535 ] || die "Ungültiger Port: $APP_PORT"
  is_uint "$CT_SWAP" || die "Ungültiger Swap-Wert: $CT_SWAP"
  if [ "$CT_IP" != "dhcp" ]; then
    [[ "$CT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "Ungültige statische IP (CIDR erwartet, z. B. 192.168.1.50/24): $CT_IP"
    [ -n "$CT_GATEWAY" ] || die "Bei statischer IP bitte --gateway angeben."
    [[ "$CT_GATEWAY" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Ungültiges Gateway: $CT_GATEWAY"
  fi
}

ct_exists() { pct status "$1" >/dev/null 2>&1; }
qm_exists() { qm status "$1" >/dev/null 2>&1; }

next_free_id() {
  local id
  id="$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)"
  is_uint "$id" || id=100
  while ct_exists "$id" || qm_exists "$id"; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}

validate_ctid() {
  local id="$1"
  is_uint "$id" || { err "CTID muss numerisch sein: $id"; return 1; }
  [ "$id" -ge 100 ] && [ "$id" -le 999999999 ] || { err "CTID muss zwischen 100 und 999999999 liegen: $id"; return 1; }
  if ct_exists "$id" || qm_exists "$id"; then
    err "ID $id ist bereits belegt (CT oder VM)."
    return 1
  fi
  return 0
}

find_existing_ct() {
  if [ -n "$CT_ID" ]; then
    if ct_exists "$CT_ID"; then printf '%s\n' "$CT_ID"; return 0; fi
    return 1
  fi
  local id
  while read -r id; do
    [ -n "$id" ] || continue
    if pct config "$id" 2>/dev/null | grep -Eq '^hostname:[[:space:]]*isms-builder[[:space:]]*$'; then
      printf '%s\n' "$id"; return 0
    fi
  done < <(pct list 2>/dev/null | awk 'NR>1 {print $1}')
  return 1
}

# ── Storage: Thin-Pools zuerst, Host-Root vermeiden ─────────────────────────
select_storage() {
  CURRENT_STAGE="Storage-Auswahl"
  if [ -n "$CT_STORAGE" ]; then
    pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE" || \
      die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir (pvesm status --content rootdir)."
    return 0
  fi
  local -a thin=() other=()
  local name type
  while read -r name type; do
    [ -n "$name" ] || continue
    case "$type" in
      lvmthin|zfspool|btrfs) thin+=("$name") ;;
      dir|lvm)               other+=("$name") ;;
    esac
  done < <(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1, $2}')
  if ((${#thin[@]})); then
    CT_STORAGE="${thin[0]}"
    info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool)"
  elif ((${#other[@]})); then
    CT_STORAGE="${other[0]}"
    warn "Kein Thin-Pool verfügbar – nutze '${CT_STORAGE}'. Bitte freien Platz prüfen!"
  else
    die "Kein Storage mit rootdir-Unterstützung gefunden (pvesm status --content rootdir)."
  fi
}

# ── Template ────────────────────────────────────────────────────────────────
select_template() {
  CURRENT_STAGE="Template"
  local store tpl vol
  store="$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 {print $1}' | grep -x 'local' || true)"
  if [ -z "$store" ]; then
    store="$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 {print $1}' | head -n1 || true)"
  fi
  [ -n "$store" ] || die "Kein Storage mit vztmpl-Inhalt gefunden (pvesm status --content vztmpl)."

  info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – nutze vorhandene Liste"

  tpl="$(pveam available --section system 2>/dev/null | awk '{print $2}' \
    | grep -E '^debian-13-standard_.*_amd64\.tar\.zst$' | sort -V | tail -n1 || true)"
  if [ -z "$tpl" ]; then
    tpl="$(pveam available --section system 2>/dev/null | awk '{print $2}' \
      | grep -E '^debian-12-standard_.*_amd64\.tar\.zst$' | sort -V | tail -n1 || true)"
  fi
  [ -n "$tpl" ] || die "Kein Debian-12/13-Standard-Template verfügbar (pveam available --section system)."

  vol="$(pveam list "$store" 2>/dev/null | awk '{print $1}' | grep -F "$tpl" | head -n1 || true)"
  if [ -z "$vol" ]; then
    info "Lade Template ${tpl} nach ${store}"
    pveam download "$store" "$tpl" >/dev/null 2>&1 || die "Template-Download fehlgeschlagen: $tpl"
    vol="$(pveam list "$store" 2>/dev/null | awk '{print $1}' | grep -F "$tpl" | head -n1 || true)"
  fi
  [ -n "$vol" ] || die "Template ${tpl} wurde in ${store} nicht gefunden."
  TEMPLATE_VOLID="$vol"
  ok "Template: ${TEMPLATE_VOLID}"
}

# ── Container ───────────────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${CT_BRIDGE}"
  if [ "$CT_IP" != "dhcp" ]; then
    net+=",ip=${CT_IP},gw=${CT_GATEWAY}"
  else
    net+=",ip=dhcp"
  fi
  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "$CT_HOSTNAME"
    --ostype debian
    --cores "$CT_CORES"
    --memory "$CT_MEMORY"
    --swap "$CT_SWAP"
    --rootfs "${CT_STORAGE}:${CT_DISK}"
    --net0 "$net"
    --unprivileged 1
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "ISMS Builder – https://github.com/coolstartnow/isms-builder"
  )
  if [ -n "$CT_PASSWORD" ]; then
    args+=(--password "$CT_PASSWORD")
  fi
  info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_DISK} GB Disk, ${CT_STORAGE}"
  pct create "${args[@]}"
  ok "Container ${CT_ID} erstellt und gestartet"
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  for _ in $(seq 1 60); do
    pct status "$CT_ID" 2>/dev/null | grep -q running && break
    sleep 1
  done
  pct status "$CT_ID" 2>/dev/null | grep -q running || die "Container ${CT_ID} läuft nach 60 s nicht."

  CT_IP_ADDR=""
  for _ in $(seq 1 120); do
    CT_IP_ADDR="$(pct exec "$CT_ID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
    [ -n "$CT_IP_ADDR" ] && break
    sleep 1
  done
  [ -n "$CT_IP_ADDR" ] || {
    err "Container ${CT_ID} hat keine IPv4-Adresse erhalten."
    pct exec "$CT_ID" -- ip addr || true
    die "Kein IPv4 in eth0 – Netzwerk/Bridge prüfen."
  }
  ok "Container-IP: ${CT_IP_ADDR}"
}

# ── In-Container-Setup (wird per pct push in den CT kopiert) ────────────────
write_inner_script() {
  INNER_SCRIPT="${TMP_DIR}/isms-builder-setup.sh"
  cat > "$INNER_SCRIPT" <<'INNER_EOF'
#!/usr/bin/env bash
# ISMS Builder – In-Container-Setup (wird vom Host-Installer nach /tmp gepusht)
set -Eeuo pipefail

APP_NAME="ISMS Builder"
SERVICE_NAME="isms-builder"
SERVICE_USER="isms"
SERVICE_GROUP="isms"
APP_DIR="${ISMS_APP_DIR:-/opt/isms-builder}"
STATE_DIR="${ISMS_STATE_DIR:-/var/lib/isms-builder}"
DATA_DIR="${ISMS_DATA_DIR:-${STATE_DIR}/data}"
UNIT_DIR="${ISMS_UNIT_DIR:-/etc/systemd/system}"
PORT="${ISMS_PORT:-3000}"
VERSION="${ISMS_VERSION:-}"
RELEASE_FILE="${ISMS_RELEASE_FILE:-}"
RELEASE_SUMS="${ISMS_RELEASE_SUMS:-}"
TEST_MODE="${ISMS_TEST:-0}"
# shellcheck disable=SC2034  # wird im In-Container-Skript (heredoc) genutzt
UPSTREAM_OWNER="coolstartnow"
# shellcheck disable=SC2034
UPSTREAM_REPO="isms-builder"
ARCHIVE=""

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'
if [ ! -t 1 ]; then RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; NC=''; BOLD=''; fi
info()  { echo -e "${BLUE}ℹ${NC}  $*"; }
ok()    { echo -e "${GREEN}✔${NC}  $*"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $*"; }
err()   { echo -e "${RED}✘${NC}  $*" >&2; }
die()   { err "$*"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $* ━━━${NC}"; }
CURRENT_STAGE="Initialisierung"

on_error() {
  local ec=$1 line=$2 cmd=$3
  {
    echo
    echo "==================== FEHLER (Container-Setup) ===================="
    echo "Exit-Code : $ec"
    echo "Zeile     : $line"
    echo "Befehl    : $cmd"
    echo "Phase     : $CURRENT_STAGE"
    echo "================================================================"
  } >&2
  if [ "$TEST_MODE" != 1 ] && command -v systemctl >/dev/null 2>&1; then
    {
      echo "---- systemctl status ${SERVICE_NAME} ----"
      systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 30 || true
      echo "---- journalctl -u ${SERVICE_NAME} ----"
      journalctl -u "$SERVICE_NAME" -n 60 --no-pager 2>&1 | tail -n 60 || true
    } >&2
  fi
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "Ungültiger Port: $PORT"
if [ "$TEST_MODE" != 1 ] && [ "$(id -u)" -ne 0 ]; then
  die "In-Container-Setup muss als root laufen."
fi

prepare_system() {
  CURRENT_STAGE="Pakete & Node.js"
  if [ "$TEST_MODE" = 1 ]; then
    info "Testmodus: Paketinstallation übersprungen"
    return 0
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends \
    curl ca-certificates gnupg openssl xz-utils tar build-essential python3
  local major=0
  if command -v node >/dev/null 2>&1; then
    major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  fi
  if [ "$major" -lt 22 ]; then
    info "Installiere Node.js 22 LTS (NodeSource)"
    curl -fsSL --retry 3 --max-time 60 https://deb.nodesource.com/setup_22.x -o /tmp/nodesource_setup.sh
    bash /tmp/nodesource_setup.sh
    apt-get install -y -qq nodejs
  fi
  major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  [ "$major" -ge 20 ] || die "Node.js-Installation fehlgeschlagen (Version: $(node -v 2>/dev/null || echo keine))"
  command -v npm >/dev/null 2>&1 || die "npm nicht gefunden."
  ok "Node.js $(node -v), npm $(npm -v)"
}

resolve_release() {
  CURRENT_STAGE="Release ermitteln"
  if [ -n "$RELEASE_FILE" ]; then
    ARCHIVE="$RELEASE_FILE"
    [ -f "$ARCHIVE" ] || die "Release-Archiv nicht gefunden: $ARCHIVE"
    if [ -n "$RELEASE_SUMS" ]; then
      ( cd "$(dirname "$ARCHIVE")" && sha256sum -c --ignore-missing "$RELEASE_SUMS" >/dev/null 2>&1 ) \
        || die "SHA-256-Prüfsumme stimmt nicht – Abbruch."
      ok "SHA-256-Prüfsumme bestätigt"
    fi
    info "Release-Archiv: $ARCHIVE"
    return 0
  fi
  if [ -z "$VERSION" ]; then
    local loc tag
    loc="$(curl -fsSI --max-time 20 "https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
      | tr -d '\r' | awk 'tolower($1)=="location:" {print $2}' | tail -n1 || true)"
    tag="${loc##*/}"
    if [ -z "$tag" ] || [ "$tag" = "latest" ]; then
      tag="$(curl -fsSL --max-time 20 "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
    fi
    [ -n "$tag" ] || die "Aktuelle Release-Version konnte nicht ermittelt werden (GitHub nicht erreichbar?)."
    VERSION="${tag#v}"
  fi
  VERSION="${VERSION#v}"
  [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]] || die "Ungültige Version: $VERSION"

  local work name base
  work="$(mktemp -d /tmp/isms-release.XXXXXX)"
  name="isms-builder-v${VERSION}.tar.gz"
  base="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/download/v${VERSION}"
  info "Lade ISMS Builder v${VERSION} von GitHub"
  curl -fsSL --retry 3 --max-time 600 -o "${work}/${name}" "${base}/${name}" \
    || die "Download fehlgeschlagen: ${base}/${name}"
  curl -fsSL --retry 3 --max-time 60 -o "${work}/SHA256SUMS" "${base}/SHA256SUMS" \
    || die "SHA256SUMS nicht ladbar – Abbruch aus Sicherheitsgründen."
  ( cd "$work" && sha256sum -c --ignore-missing SHA256SUMS >/dev/null 2>&1 ) \
    || die "SHA-256-Prüfsumme stimmt nicht – Abbruch."
  ok "SHA-256-Prüfsumme bestätigt (${name})"
  ARCHIVE="${work}/${name}"
}

install_archive() {
  CURRENT_STAGE="Release entpacken"
  if [ -d "$APP_DIR" ] && [ -n "$(ls -A "$APP_DIR" 2>/dev/null || true)" ]; then
    die "Zielverzeichnis ${APP_DIR} ist nicht leer – bestehende Installation wird nicht überschrieben."
  fi
  local entries
  entries="$(tar -tzf "$ARCHIVE")" || die "Archiv nicht lesbar: $ARCHIVE"
  grep -qE '^(\./)?server/index\.js$' <<<"$entries" || die "Archiv enthält kein server/index.js – kein gültiges ISMS-Builder-Release."
  grep -qE '^(\./)?package\.json$' <<<"$entries" || die "Archiv enthält keine package.json."
  grep -qE '^(\./)?package-lock\.json$' <<<"$entries" || die "Archiv enthält keine package-lock.json."
  mkdir -p "$APP_DIR"
  tar -xzf "$ARCHIVE" -C "$APP_DIR" --no-same-owner
  [ -f "$APP_DIR/server/index.js" ] || die "server/index.js fehlt nach dem Entpacken."
  local ver
  ver="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$APP_DIR/package.json" | head -n1)"
  ok "ISMS Builder v${ver:-unbekannt} entpackt nach ${APP_DIR}"
}

ensure_state() {
  CURRENT_STAGE="Dienstbenutzer & Datenverzeichnis"
  if [ "$TEST_MODE" = 1 ]; then
    info "Testmodus: Benutzer ${SERVICE_USER} wird nicht angelegt"
  else
    if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
      useradd --system --home-dir "$STATE_DIR" --create-home --shell /usr/sbin/nologin "$SERVICE_USER"
      ok "Dienstbenutzer ${SERVICE_USER} angelegt"
    else
      usermod --home "$STATE_DIR" "$SERVICE_USER" >/dev/null 2>&1 || true
    fi
    SERVICE_GROUP="$(id -gn "$SERVICE_USER")"
    [ -n "$SERVICE_GROUP" ] || die "Gruppe von ${SERVICE_USER} nicht ermittelbar."
  fi
  mkdir -p "$STATE_DIR" "$STATE_DIR/.config" \
    "$DATA_DIR/gdpr/files" "$DATA_DIR/guidance/files" "$DATA_DIR/template-files" "$DATA_DIR/legal/files"
  if [ "$TEST_MODE" != 1 ]; then
    chown -R "${SERVICE_USER}:${SERVICE_GROUP}" "$STATE_DIR"
    chmod 700 "$DATA_DIR"
  fi
  ok "Datenverzeichnis: ${DATA_DIR}"
}

setup_env() {
  CURRENT_STAGE="Konfiguration (.env)"
  if [ -f "$APP_DIR/.env" ]; then
    warn ".env existiert bereits – bleibt unverändert erhalten"
    return 0
  fi
  local secret
  secret="$(openssl rand -hex 32)"
  cat > "$APP_DIR/.env" <<ENV
# ISMS Builder – erzeugt vom ISMSBuilder-Proxmox-Installer
NODE_ENV=production
PORT=${PORT}
JWT_SECRET=${secret}
JWT_EXPIRES_IN=8h
DEV_HEADER_AUTH=false
STORAGE_BACKEND=json
DATA_DIR=${DATA_DIR}
ENV
  chmod 640 "$APP_DIR/.env"
  ok ".env erzeugt (JWT_SECRET zufällig, 64 Hex-Zeichen)"
}

run_as_service() {
  if [ "$TEST_MODE" = 1 ] || [ "$(id -u)" -ne 0 ]; then
    env HOME="$STATE_DIR" PATH="$PATH" "$@"
  else
    runuser -u "$SERVICE_USER" -- env HOME="$STATE_DIR" \
      PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" "$@"
  fi
}

install_deps() {
  CURRENT_STAGE="Abhängigkeiten (npm ci)"
  if [ "$TEST_MODE" != 1 ]; then
    chown -R "${SERVICE_USER}:${SERVICE_GROUP}" "$APP_DIR" "$STATE_DIR"
  fi
  info "npm ci --omit=dev (kann einige Minuten dauern)"
  if ! ( cd "$APP_DIR" && run_as_service npm ci --omit=dev --no-fund --no-audit ) > /tmp/isms-npm-install.log 2>&1; then
    tail -n 30 /tmp/isms-npm-install.log >&2 || true
    die "npm ci fehlgeschlagen (Log: /tmp/isms-npm-install.log)"
  fi
  [ -d "$APP_DIR/node_modules" ] || die "node_modules fehlt nach npm ci."
  ok "Abhängigkeiten installiert"
}

harden_permissions() {
  CURRENT_STAGE="Rechte & systemd-Unit"
  if [ "$TEST_MODE" != 1 ]; then
    chown -R "root:${SERVICE_GROUP}" "$APP_DIR"
    chmod -R u=rwX,g=rX,o= "$APP_DIR"
    chown "root:${SERVICE_GROUP}" "$APP_DIR/.env"
    chown -R "${SERVICE_USER}:${SERVICE_GROUP}" "$STATE_DIR"
    chmod 700 "$DATA_DIR"
  fi
  chmod 640 "$APP_DIR/.env"
  ok "Rechte gehärtet (App root:${SERVICE_GROUP}, Daten ${SERVICE_USER})"
}

write_unit() {
  mkdir -p "$UNIT_DIR"
  cat > "${UNIT_DIR}/${SERVICE_NAME}.service" <<UNIT
[Unit]
Description=${APP_NAME} – Information Security Management System
Documentation=https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_GROUP}
WorkingDirectory=${APP_DIR}
EnvironmentFile=${APP_DIR}/.env
ExecStart=/usr/bin/node server/index.js
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${STATE_DIR}
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT
  ok "systemd-Unit ${SERVICE_NAME}.service geschrieben"
}

start_and_wait() {
  CURRENT_STAGE="Dienst starten & prüfen"
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || systemctl enable "$SERVICE_NAME"
  systemctl restart "$SERVICE_NAME"
  local api=""
  for _ in $(seq 1 60); do
    if api="$(curl -fsS --max-time 3 "http://127.0.0.1:${PORT}/api/version" 2>/dev/null)"; then
      break
    fi
    api=""
    sleep 1
  done
  [ -n "$api" ] || die "ISMS Builder antwortet nach 60 s nicht auf http://127.0.0.1:${PORT}/api/version"

  if ! curl -fsS --max-time 5 -o /dev/null "http://127.0.0.1:${PORT}/ui/login.html" 2>/dev/null; then
    die "Login-Seite http://127.0.0.1:${PORT}/ui/login.html nicht erreichbar."
  fi
  local displayed
  displayed="$(printf '%s' "$api" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  ok "Dienst aktiv – ISMS Builder v${displayed:-unbekannt} auf Port ${PORT}"
}

header "${APP_NAME}-Setup im Container"
prepare_system
resolve_release
install_archive
ensure_state
setup_env
install_deps
harden_permissions
write_unit
start_and_wait
ok "In-Container-Setup fertig"
INNER_EOF
  chmod 700 "$INNER_SCRIPT"
}

install_app() {
  CURRENT_STAGE="App-Installation"
  local -a env_args=("ISMS_PORT=${APP_PORT}")
  if [ -n "$APP_VERSION" ]; then
    env_args+=("ISMS_VERSION=${APP_VERSION#v}")
  fi
  info "Kopiere Setup-Skript in den Container und starte Installation (Node.js 22, npm ci, systemd)"
  pct push "$CT_ID" "$INNER_SCRIPT" /tmp/isms-builder-setup.sh --perms 700
  pct exec "$CT_ID" -- env "${env_args[@]}" bash /tmp/isms-builder-setup.sh
}

# ── Verifikation & Zusammenfassung ──────────────────────────────────────────
verify() {
  CURRENT_STAGE="Verifikation"
  local active=0 api="" login_ok=0
  if pct exec "$CT_ID" -- systemctl is-active --quiet isms-builder; then
    active=1
  fi
  for _ in $(seq 1 45); do
    if api="$(curl -fsS --max-time 5 "http://${CT_IP_ADDR}:${APP_PORT}/api/version" 2>/dev/null)"; then
      break
    fi
    api=""
    sleep 1
  done
  if curl -fsS --max-time 5 -o /dev/null "http://${CT_IP_ADDR}:${APP_PORT}/ui/login.html" 2>/dev/null; then
    login_ok=1
  fi
  if [ "$active" = 1 ] && [ -n "$api" ] && [ "$login_ok" = 1 ]; then
    ok "Service isms-builder ist aktiv"
    ok "API: ${api}"
    ok "Login-Seite erreichbar: http://${CT_IP_ADDR}:${APP_PORT}/ui/login.html"
    return 0
  fi
  err "Verifikation fehlgeschlagen (service_active=${active}, api=${api:-leer}, login_ok=${login_ok})"
  {
    echo "---- systemctl status isms-builder ----"
    pct exec "$CT_ID" -- systemctl status isms-builder --no-pager -l 2>&1 | tail -n 40 || true
    echo "---- journalctl -u isms-builder (letzte 100 Zeilen) ----"
    pct exec "$CT_ID" -- journalctl -u isms-builder -n 100 --no-pager 2>&1 | tail -n 100 || true
  } >&2
  die "Installation unvollständig – Ausgabe oben."
}

summary() {
  local ver=""
  ver="$(curl -fsS --max-time 5 "http://${CT_IP_ADDR}:${APP_PORT}/api/version" 2>/dev/null \
    | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  printf '\n'
  ok "${APP_TITLE} wurde erfolgreich installiert."
  printf '  URL        : http://%s:%s  (Login: http://%s:%s/ui/login.html)\n' "$CT_IP_ADDR" "$APP_PORT" "$CT_IP_ADDR" "$APP_PORT"
  printf '  Version    : %s\n' "${ver:-unbekannt}"
  printf '  CTID       : %s\n' "$CT_ID"
  printf '  Hostname   : %s\n' "$CT_HOSTNAME"
  printf '  Ressourcen : %s vCPU, %s MB RAM, %s GB Disk\n' "$CT_CORES" "$CT_MEMORY" "$CT_DISK"
  printf '  Daten      : /var/lib/isms-builder/data (im Container, Sicherung: pct exec %s -- tar ...)\n' "$CT_ID"
  printf '  Dienst     : isms-builder (systemd, User isms, App unter /opt/isms-builder)\n'
  if [ -n "$CT_PASSWORD" ]; then
    printf '  Root-PW    : %s (wird im Klartext angezeigt – danach ändern!)\n' "$CT_PASSWORD"
  fi
  printf '  Update     : %s --update --id %s\n' "$ONE_LINER" "$CT_ID"
  printf '  Status     : %s --status --id %s\n' "$ONE_LINER" "$CT_ID"
  printf '  Konsole    : pct enter %s\n' "$CT_ID"
  printf '\n'
  warn "ERSTSTART = DEMO-MODUS mit öffentlich bekannten Konten:"
  echo "    admin@example.com / adminpass   (Administrator, CISO + DPO)"
  echo "    alice@it.example / alicepass, bob@hr.example / bobpass,"
  echo "    carla@security.example / carlapass, dana@privacy.example / danapass"
  echo "    Sofort nach der ersten Anmeldung:"
  echo "      1. Admin-Passwort ändern (Profil/Passwort ändern)"
  echo "      2. Administration → Wartung → Demo-Reset ausführen"
  echo "         (löscht alle Demo-Konten außer admin und leert die Demodaten,"
  echo "          markiert die Instanz dauerhaft als Produktivbetrieb)"
  echo "    Die ISO-27001-Kontrolltexte sind urheberrechtlich geschützt und nicht"
  echo "    enthalten – eigene, lizenzierte Texte unter Administration importieren."
  echo "    Betrieb nur im LAN oder hinter einem HTTPS-Reverse-Proxy (TRUST_PROXY),"
  echo "    nicht direkt ins Internet stellen."
}

# ── Update (nutzt upstream scripts/update.sh mit Backup + Rollback) ─────────
update_ct() {
  CURRENT_STAGE="Update"
  local id
  id="$(find_existing_ct)" || die "Keine ISMS-Builder-Installation gefunden (ggf. --id angeben)."
  CT_ID="$id"
  if ! pct status "$CT_ID" 2>/dev/null | grep -q running; then
    info "Starte Container ${CT_ID}"
    pct start "$CT_ID"
  fi
  wait_for_container
  if ! pct exec "$CT_ID" -- test -f /opt/isms-builder/scripts/update.sh; then
    die "Upstream-Update-Skript /opt/isms-builder/scripts/update.sh fehlt im Container – bitte Release >= 1.84.1 installieren."
  fi
  info "Starte Upstream-Update im Container (sichert data/ + .env, npm ci, Selbstprüfung, Rollback)"
  local -a uargs=(--apply --yes)
  if [ -n "$APP_VERSION" ]; then
    uargs+=(--version "${APP_VERSION#v}")
  fi
  pct exec "$CT_ID" -- bash /opt/isms-builder/scripts/update.sh "${uargs[@]}"
  verify
  summary
}

status_ct() {
  CURRENT_STAGE="Status"
  local id st ip svc ver
  id="$(find_existing_ct)" || die "Keine ISMS-Builder-Installation gefunden (ggf. --id angeben)."
  CT_ID="$id"
  st="$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}' || true)"
  ip="$(pct exec "$CT_ID" -- ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
  svc="$(pct exec "$CT_ID" -- systemctl is-active isms-builder 2>/dev/null || true)"
  ver="$(curl -fsS --max-time 5 "http://${ip}:${APP_PORT}/api/version" 2>/dev/null || true)"
  printf '\n%s – Status\n' "$APP_TITLE"
  printf '  CTID      : %s\n' "$CT_ID"
  printf '  Container : %s\n' "${st:-unbekannt}"
  printf '  IP        : %s\n' "${ip:-unbekannt}"
  printf '  Dienst    : %s\n' "${svc:-unbekannt}"
  printf '  Version   : %s\n' "$(printf '%s' "$ver" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  if [ -n "$ip" ]; then
    printf '  URL       : http://%s:%s/ui/login.html\n' "$ip" "$APP_PORT"
  fi
}

uninstall_ct() {
  CURRENT_STAGE="Deinstallation"
  local id
  id="$(find_existing_ct)" || die "Keine ISMS-Builder-Installation gefunden (ggf. --id angeben)."
  CT_ID="$id"
  if [ "$ASSUME_YES" != true ]; then
    local answer=""
    read -r -p "Container ${CT_ID} (${CT_HOSTNAME}) mit allen Daten wirklich löschen? Daten gehen verloren! [j/N]: " answer
    case "$answer" in
      j|J|ja|Ja|y|Y|yes) ;;
      *) info "Abgebrochen – nichts gelöscht."; exit 0 ;;
    esac
  fi
  if pct status "$CT_ID" 2>/dev/null | grep -q running; then
    pct stop "$CT_ID" || true
  fi
  pct destroy "$CT_ID"
  ok "Container ${CT_ID} wurde gelöscht."
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
  require_root_and_pve
  validate_numbers

  if [ "$STATUS_CHECK" = true ]; then
    status_ct
    exit 0
  fi
  if [ "$UNINSTALL" = true ]; then
    uninstall_ct
    exit 0
  fi
  if [ "$UPDATE" = true ]; then
    update_ct
    exit 0
  fi

  TMP_DIR="$(mktemp -d /tmp/isms-builder-installer.XXXXXX)"
  write_inner_script

  if [ -z "$CT_ID" ]; then
    CT_ID="$(next_free_id)"
  fi
  if ct_exists "$CT_ID"; then
    if pct config "$CT_ID" 2>/dev/null | grep -Eq '^hostname:[[:space:]]*isms-builder[[:space:]]*$'; then
      warn "Container ${CT_ID} enthält bereits eine ISMS-Builder-Installation – starte Update."
      update_ct
      exit 0
    fi
    die "ID ${CT_ID} ist bereits belegt (kein ISMS Builder). Bitte andere ID mit --id wählen."
  fi
  if qm_exists "$CT_ID"; then
    die "ID ${CT_ID} ist bereits durch eine VM belegt. Bitte andere ID mit --id wählen."
  fi
  validate_ctid "$CT_ID" || exit 1

  if [ -z "$CT_PASSWORD" ]; then
    CT_PASSWORD="$(openssl rand -base64 12 | tr -d '/+=' | cut -c1-14)"
  fi

  header "${APP_TITLE}-Installation startet"
  info "Installer v${INSTALLER_VERSION} · Ziel: CT ${CT_ID} (${CT_HOSTNAME}) · Port ${APP_PORT}"

  select_storage
  select_template
  create_container
  wait_for_container
  install_app
  verify
  summary
}

main "$@"
