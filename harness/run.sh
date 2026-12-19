#!/usr/bin/env bash
# =============================================================================
#  ISMSBuilder-Proxmox Mock-Harness (kein Proxmox-Host nötig)
#
#  Prüft den Host-Installer und das eingebettete In-Container-Setup:
#   • Hilfe, Options-Fallback, Eingabevalidierung, statische Checks
#   • frischer Installationslauf (pct create, pveam, Storage, Push, inneres Setup)
#   • erzeugte Artefakte: .env, Unit, Verzeichnisse, JWT_SECRET, Rechte
#   • statische IP, Auto-ID, Template-Download
#   • Update-/Status-/Uninstall-Pfade, belegte IDs, Checksum-Fehler
#
#  Aufruf: harness/run.sh
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HERE")"
FAKEBIN="$HERE/fakebin"
INSTALLER="$REPO/install/isms-builder.sh"

WORK="$(mktemp -d /tmp/isms-builder-harness.XXXXXX)"
STATE="$WORK/state"
export HARNESS_STATE="$STATE"
export HARNESS_RELEASE_FILE="$WORK/release/isms-builder-v1.84.1.tar.gz"
export HARNESS_RELEASE_SUMS="SHA256SUMS"
export HARNESS_UPDATE_VERSION="1.84.2"
mkdir -p "$STATE" "$WORK/release"

PATH="$FAKEBIN:$PATH"; export PATH

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf 'OK   %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
assert_eq() { [ "$1" = "$2" ] && ok "$3" || bad "$3 (got=[$1] want=[$2])"; }
assert_contains() { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3 (fehlt: $2)"; }
assert_not_contains() { grep -qF -- "$2" <<<"$1" && bad "$3 (unerwartet: $2)" || ok "$3"; }
assert_file() { [ -e "$1" ] && ok "$2" || bad "$2 (fehlt: $1)"; }
assert_no_file() { [ ! -e "$1" ] && ok "$2" || bad "$2 (existiert: $1)"; }
assert_mode() {
  local got; got="$(stat -c '%a' "$1" 2>/dev/null || echo '?')"
  [ "$got" = "$2" ] && ok "$3" || bad "$3 (mode $got, want $2)"
}

build_release() {
  local src="$WORK/release-src" out="$WORK/release"
  rm -rf "$src" "$out"; mkdir -p "$src/server" "$src/scripts" "$src/data/demo-bundles" "$out"
  cat > "$src/package.json" <<'EOF'
{"name":"isms-build","version":"1.84.1","scripts":{"start":"node server/index.js"}}
EOF
  echo '{}' > "$src/package-lock.json"
  echo '// mock server' > "$src/server/index.js"
  echo '#!/usr/bin/env node' > "$src/scripts/set-password.js"
  echo '#!/usr/bin/env bash' > "$src/scripts/update.sh"
  echo '{"lang":"de"}' > "$src/data/demo-bundles/de.json"
  tar -czf "$out/isms-builder-v1.84.1.tar.gz" -C "$src" .
  ( cd "$out" && sha256sum isms-builder-v1.84.1.tar.gz > SHA256SUMS )
}

reset_state() {
  rm -rf "$STATE"; mkdir -p "$STATE" "$STATE/fakehome"
  echo "1.84.1" > "$STATE/version"
}

run_installer() {
  OUT=$(env ISMS_INSTALLER_TEST=1 HARNESS_STATE="$STATE" \
    HARNESS_RELEASE_FILE="${REL_FILE:-$HARNESS_RELEASE_FILE}" \
    HARNESS_RELEASE_SUMS="${REL_SUMS:-$HARNESS_RELEASE_SUMS}" \
    HARNESS_UPDATE_VERSION="${HARNESS_UPDATE_VERSION:-1.84.2}" \
    HARNESS_NEED_DOWNLOAD="${NEED_DOWNLOAD:-0}" \
    bash "$INSTALLER" "$@" 2>&1)
  RC=$?
  printf '%s' "$OUT" > "$WORK/last.out"
}

case_static() {
  bash -n "$INSTALLER" && ok "bash -n" || bad "bash -n"
  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S warning "$INSTALLER" >/dev/null 2>&1 && ok "shellcheck -S warning" || bad "shellcheck"
  fi
  local s; s="$(cat "$INSTALLER")"
  assert_contains "$s" "raw.githubusercontent.com/HatchetMan111/ISMSBuilder-Proxmox/main/install/isms-builder.sh" "Raw-URL im Script"
  assert_contains "$s" '--update' "Script nennt --update"
  assert_contains "$s" 'ISMS_TEST' "Testmodus-Haken im Inner-Script"
}

case_help() {
  reset_state
  run_installer --help
  assert_eq "$RC" 0 "--help Exit 0"
  assert_contains "$OUT" "--update" "Hilfe nennt --update"
  assert_contains "$OUT" "ISMSBuilder-Proxmox/main/install/isms-builder.sh" "Hilfe zeigt One-Liner"
  OUT2=$(env PATH="$FAKEBIN:$PATH" bash -c "$(cat "$INSTALLER")" --help 2>&1) || true
  assert_contains "$OUT2" "--uninstall" "Optionen hinter bash -c werden geparst"
  run_installer --bogus
  [ "$RC" -ne 0 ] && ok "Unbekannte Option → Fehler" || bad "Unbekannte Option akzeptiert"
}

case_fresh_install() {
  reset_state
  run_installer --id 100 --cores 2 --memory 2048 --disk 8 --port 3000
  assert_eq "$RC" 0 "Install-Exit 0"
  assert_contains "$OUT" "http://10.0.0.50:3000" "Summary: URL"
  assert_contains "$OUT" "admin@example.com / adminpass" "Summary: Demo-Login"
  assert_contains "$OUT" "DEMO-MODUS" "Summary: Demo-Warnung"

  local c; c="$(cat "$STATE/pct-create.args" 2>/dev/null || true)"
  assert_contains "$c" "--hostname isms-builder" "CT-Hostname"
  assert_contains "$c" "--cores 2" "2 vCPU"
  assert_contains "$c" "--memory 2048" "2048 MB RAM"
  assert_contains "$c" "--swap 512" "Swap 512"
  assert_contains "$c" "--rootfs local-lvm:8" "Thin-Pool zuerst (local-lvm)"
  assert_contains "$c" "--unprivileged 1" "unprivileged"
  assert_contains "$c" "--features nesting=1,keyctl=1" "Features"
  assert_contains "$c" "--onboot 1" "onboot"
  assert_contains "$c" "debian-13-standard" "Debian-13-Template"
  assert_contains "$c" "bridge=vmbr0,ip=dhcp" "Netzwerk DHCP"

  assert_file "$STATE/app/server/index.js" "App entpackt"
  assert_file "$STATE/app/node_modules" "node_modules via npm ci"
  assert_file "$STATE/app/data/demo-bundles/de.json" "Demo-Bundles aus Release"
  assert_file "$STATE/app/.env" ".env erzeugt"
  assert_mode "$STATE/app/.env" 640 ".env Mode 640"
  local e; e="$(cat "$STATE/app/.env")"
  assert_contains "$e" "NODE_ENV=production" ".env NODE_ENV"
  assert_contains "$e" "PORT=3000" ".env PORT"
  assert_contains "$e" "STORAGE_BACKEND=json" ".env Storage json"
  assert_contains "$e" "DATA_DIR=$STATE/state/data" ".env DATA_DIR"
  assert_contains "$e" "DEV_HEADER_AUTH=false" ".env kein Dev-Header"
  local secret; secret="$(sed -n 's/^JWT_SECRET=//p' "$STATE/app/.env")"
  [[ "$secret" =~ ^[0-9a-f]{64}$ ]] && ok "JWT_SECRET 64 Hex" || bad "JWT_SECRET ungültig ($secret)"

  assert_file "$STATE/state/data/gdpr/files" "Datenverzeichnis gdpr/files"
  assert_file "$STATE/state/data/guidance/files" "Datenverzeichnis guidance/files"
  assert_file "$STATE/state/data/template-files" "Datenverzeichnis template-files"
  assert_file "$STATE/state/data/legal/files" "Datenverzeichnis legal/files"

  local unit; unit="$(cat "$STATE/systemd/isms-builder.service" 2>/dev/null || true)"
  assert_contains "$unit" "User=isms" "Unit User=isms"
  assert_contains "$unit" "Group=isms" "Unit Group=isms"
  assert_contains "$unit" "WorkingDirectory=$STATE/app" "Unit WorkingDirectory"
  assert_contains "$unit" "EnvironmentFile=$STATE/app/.env" "Unit EnvironmentFile"
  assert_contains "$unit" "ExecStart=/usr/bin/node server/index.js" "Unit ExecStart"
  assert_contains "$unit" "ProtectSystem=strict" "Unit ProtectSystem=strict"
  assert_contains "$unit" "ReadWritePaths=$STATE/state" "Unit ReadWritePaths"
  assert_contains "$unit" "Restart=always" "Unit Restart=always"
  assert_contains "$unit" "After=network-online.target" "Unit network-online"

  local n; n="$(cat "$STATE/npm.log" 2>/dev/null || true)"
  assert_contains "$n" "npm ci --omit=dev --no-fund --no-audit" "npm ci --omit=dev"
  local sy; sy="$(cat "$STATE/systemctl.log" 2>/dev/null || true)"
  assert_contains "$sy" "systemctl daemon-reload" "systemctl daemon-reload"
  assert_contains "$sy" "systemctl enable isms-builder" "systemctl enable"
  assert_contains "$sy" "systemctl restart isms-builder" "systemctl restart"
  local pl; pl="$(cat "$STATE/pct.log" 2>/dev/null || true)"
  assert_contains "$pl" "pct push 100" "Setup-Skript per pct push"
  assert_contains "$pl" "bash /tmp/isms-builder-setup.sh" "Setup-Skript ausgeführt"
}

case_update_status_uninstall() {
  reset_state
  run_installer --id 100
  assert_eq "$RC" 0 "Basis-Installation für Update"
  run_installer --update --id 100
  assert_eq "$RC" 0 "Update-Exit 0"
  local u; u="$(cat "$STATE/update.log" 2>/dev/null || true)"
  assert_contains "$u" "--apply --yes" "Upstream update.sh mit --apply --yes"
  assert_contains "$OUT" "1.84.2" "Update-Summary zeigt neue Version"
  assert_contains "$OUT" "http://10.0.0.50:3000" "Update-Summary zeigt URL"

  run_installer --status --id 100
  assert_eq "$RC" 0 "Status-Exit 0"
  assert_contains "$OUT" "CTID      : 100" "Status zeigt CTID"
  assert_contains "$OUT" "Version   : 1.84.2" "Status zeigt Version"
  assert_contains "$OUT" "Dienst    : active" "Status zeigt Dienst"

  run_installer --uninstall --id 100 --yes
  assert_eq "$RC" 0 "Uninstall-Exit 0"
  assert_no_file "$STATE/ct-100" "Container entfernt"
  assert_contains "$OUT" "wurde gelöscht" "Uninstall-Meldung"
}

case_existing_ct() {
  reset_state
  touch "$STATE/ct-105"; echo running > "$STATE/ct-105"
  printf 'hostname: other-app\n' > "$STATE/ct-105.conf"
  run_installer --id 105
  [ "$RC" -ne 0 ] && ok "fremde belegte ID → Abbruch" || bad "fremde belegte ID akzeptiert"
  assert_contains "$OUT" "bereits belegt" "klare Belegungs-Meldung"

  reset_state
  touch "$STATE/ct-106"; echo running > "$STATE/ct-106"
  printf 'hostname: isms-builder\n' > "$STATE/ct-106.conf"
  mkdir -p "$STATE/app/scripts"; touch "$STATE/app/scripts/update.sh"
  run_installer --id 106
  assert_eq "$RC" 0 "bestehende ISMS-Installation → Auto-Update"
  assert_contains "$(cat "$STATE/update.log" 2>/dev/null || true)" "--apply --yes" "Auto-Update nutzt update.sh"
}

case_static_ip_options() {
  reset_state
  run_installer --id 101 --cores 4 --memory 4096 --disk 12 \
    --ip 192.168.1.50/24 --gateway 192.168.1.1 --port 8088
  assert_eq "$RC" 0 "Install mit statischer IP Exit 0"
  local c; c="$(cat "$STATE/pct-create.args" 2>/dev/null || true)"
  assert_contains "$c" "--cores 4" "4 vCPU"
  assert_contains "$c" "--memory 4096" "4096 MB RAM"
  assert_contains "$c" "--rootfs local-lvm:12" "12 GB Disk"
  assert_contains "$c" "bridge=vmbr0,ip=192.168.1.50/24,gw=192.168.1.1" "statische IP + Gateway"
  assert_contains "$(cat "$STATE/app/.env" 2>/dev/null || true)" "PORT=8088" "Port in .env"
  assert_contains "$OUT" "http://10.0.0.50:8088" "Summary mit eigenem Port"
}

case_auto_id_and_download() {
  reset_state
  NEED_DOWNLOAD=1 run_installer --cores 1 --memory 1024 --disk 6
  assert_eq "$RC" 0 "Install ohne --id (Auto-ID + Template-Download)"
  assert_contains "$(cat "$STATE/pct-create.args" 2>/dev/null || true)" "100 local:vztmpl/debian-13-standard" "nextid 100 + geladenes Template"
  assert_contains "$(cat "$STATE/pveam.log" 2>/dev/null || true)" "pveam download local" "Template download aufgerufen"
}

case_invalid_inputs() {
  reset_state
  run_installer --id 99; [ "$RC" -ne 0 ] && ok "CTID < 100 abgelehnt" || bad "CTID 99 akzeptiert"
  reset_state
  run_installer --id 100 --port 99999; [ "$RC" -ne 0 ] && ok "Port 99999 abgelehnt" || bad "Port 99999 akzeptiert"
  reset_state
  run_installer --id 100 --ip 192.168.1.50/24; [ "$RC" -ne 0 ] && ok "statische IP ohne Gateway abgelehnt" || bad "IP ohne Gateway akzeptiert"
  reset_state
  run_installer --id 100 --disk 2; [ "$RC" -ne 0 ] && ok "Disk < 4 GB abgelehnt" || bad "Disk 2 GB akzeptiert"
}

case_bad_checksum() {
  reset_state
  mkdir -p "$WORK/badrelease"
  cp "$HARNESS_RELEASE_FILE" "$WORK/badrelease/isms-builder-v1.84.1.tar.gz"
  echo "0000000000000000000000000000000000000000000000000000000000000000  isms-builder-v1.84.1.tar.gz" > "$WORK/badrelease/SHA256SUMS"
  REL_FILE="$WORK/badrelease/isms-builder-v1.84.1.tar.gz" REL_SUMS="SHA256SUMS" run_installer --id 102
  [ "$RC" -ne 0 ] && ok "falsche Checksumme → Abbruch" || bad "falsche Checksumme akzeptiert"
  assert_contains "$OUT" "SHA-256" "Checksum-Fehlermeldung"
  assert_no_file "$STATE/app/server/index.js" "nichts entpackt bei Checksum-Fehler"
}

main() {
  build_release
  printf 'ISMSBuilder-Proxmox Harness\n\n'
  case_static
  case_help
  case_fresh_install
  case_update_status_uninstall
  case_existing_ct
  case_static_ip_options
  case_auto_id_and_download
  case_invalid_inputs
  case_bad_checksum
  printf '\n%d bestanden, %d fehlgeschlagen\n' "$PASS" "$FAIL"
  rm -rf "$WORK"
  [ "$FAIL" -eq 0 ]
}

main "$@"
