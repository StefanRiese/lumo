#!/usr/bin/env bash
# Installs or updates lumo on Debian/Ubuntu with systemd
# (e.g. a Proxmox LXC container). Run as root.
#
#   install.sh                       install/update to the latest GitHub release
#   install.sh --version v1.2.0      install a specific release
#   install.sh --from FILE.tar.gz    install from a local release archive
#   install.sh --configure           (re)enter credentials in config.env
#   install.sh --https [NAME]        HTTPS with an own certificate (needed for notifications
#                                    on phones); NAME: default <hostname>.local
#   install.sh --https-off           remove HTTPS again
#   install.sh --rollback            switch back to the previously installed version
#   install.sh --uninstall [--purge] remove the program (--purge: also config + data)
#   install.sh --sync-port           point nginx and the announcement (mDNS) to the port the
#                                    server uses (run by lumo-port.service)
#   install.sh --auto-update         install the version requested in the web UI
#                                    (run by lumo-update.service)
#
# Options: --non-interactive (never prompt), -h/--help

set -euo pipefail

APP=lumo
REPO=${REPO:-StefanRiese/lumo}
SERVICE_USER=${SERVICE_USER:-lumo}
PREFIX=${PREFIX:-/opt/$APP}
CONFIG_DIR=${CONFIG_DIR:-/etc/$APP}
CONFIG_FILE="$CONFIG_DIR/config.env"
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
UNIT_FILE="$UNIT_DIR/$APP.service"
AVAHI_SERVICE_FILE=${AVAHI_SERVICE_FILE:-/etc/avahi/services/$APP.service}
UPDATE_UNITS=("$APP-update.path" "$APP-update.service" "$APP-port.path" "$APP-port.service")
DROPIN_DIR="$UNIT_DIR/$APP.service.d"
STATE_DIR=${STATE_DIR:-/var/lib/$APP}
TLS_DIR=${TLS_DIR:-/etc/ssl/$APP}
CERT_TOOL=${CERT_TOOL:-/usr/local/sbin/$APP-cert}
NGINX_DIR=${NGINX_DIR:-/etc/nginx}
NGINX_SITE="$NGINX_DIR/sites-available/$APP"
NGINX_LINK="$NGINX_DIR/sites-enabled/$APP"
# For testing the script without root/systemd (not for normal use).
SKIP_SYSTEMD=${SKIP_SYSTEMD:-0}
SKIP_USER=${SKIP_USER:-0}

action=install
from=""
version=latest
interactive=1
purge=0
https_name=""
[[ -t 0 ]] || interactive=0

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mWarnung:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31mFehler:\033[0m %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from) from=${2:?--from needs a file}; shift 2 ;;
    --version) version=${2:?--version needs a tag}; shift 2 ;;
    --configure) action=configure; shift ;;
    --https)
      action=https
      shift
      if [[ $# -gt 0 && $1 != -* ]]; then https_name=$1; shift; fi
      ;;
    --https-off) action=https-off; shift ;;
    --rollback) action=rollback; shift ;;
    --uninstall) action=uninstall; shift ;;
    --auto-update) action=auto-update; interactive=0; shift ;;
    --sync-port) action=sync-port; interactive=0; shift ;;
    --purge) purge=1; shift ;;
    --non-interactive) interactive=0; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "Unbekannte Option: $1 (siehe --help)" ;;
  esac
done

# ---------------------------------------------------------------------------
# helpers

need_root() {
  [[ $SKIP_SYSTEMD == 1 || $EUID -eq 0 ]] || die "Bitte als root ausführen (z. B. mit sudo)."
}

systemd() {
  [[ $SKIP_SYSTEMD == 1 ]] && return 0
  systemctl "$@"
}

# STATE_DIR belongs to the unprivileged service user, who could put links to
# other files there: root reads and writes files in it only as that user.
as_service() {
  if [[ $SKIP_USER == 1 || $EUID -ne 0 ]]; then "$@"; else runuser -u "$SERVICE_USER" -- "$@"; fi
}

state_read() { # name → at most 200 characters, empty if missing
  as_service head -c 200 "$STATE_DIR/$1" 2>/dev/null | tr -d '\0' || true
}

state_write() { # name, content from stdin
  rm -f "$STATE_DIR/$1" # may still belong to root (older versions)
  # shellcheck disable=SC2016 # expanded by the inner shell
  as_service sh -c 'umask 022; cat > "$1"' sh "$STATE_DIR/$1"
}

fetch() { # url dest
  if command -v curl >/dev/null; then
    curl -fsSL --retry 3 -o "$2" "$1"
  elif command -v wget >/dev/null; then
    wget -q -O "$2" "$1"
  else
    die "curl oder wget wird benötigt: apt install curl"
  fi
}

http_ok() { # url
  if command -v curl >/dev/null; then
    curl -fsS -o /dev/null --max-time 3 "$1" 2>/dev/null
  elif command -v wget >/dev/null; then
    wget -q -O /dev/null --timeout=3 "$1" 2>/dev/null
  else
    return 2
  fi
}

config_get() { # key → value (unquoted) or empty
  [[ -f $CONFIG_FILE ]] || return 0
  local line
  line=$(grep -E "^[[:space:]]*$1=" "$CONFIG_FILE" | tail -n1 || true)
  line=${line#*=}
  if [[ $line == \'*\' || $line == \"*\" ]]; then line=${line:1:${#line}-2}; fi
  printf '%s' "$line"
}

# Sets KEY=value in config.env, quoted so systemd's EnvironmentFile reads it
# literally (single quotes; double quotes with escaping if needed).
config_set() { # key value
  local key=$1 value=$2 quoted tmp
  [[ $value != *$'\n'* ]] || die "Wert für $key darf keinen Zeilenumbruch enthalten."
  if [[ $value != *"'"* ]]; then
    quoted="'$value'"
  else
    quoted=${value//\\/\\\\}
    quoted=${quoted//\"/\\\"}
    quoted="\"$quoted\""
  fi
  tmp=$(mktemp "$CONFIG_DIR/.config.XXXXXX")
  # Values are passed via the environment: awk -v would interpret backslashes.
  CFG_KEY=$key CFG_LINE="$key=$quoted" awk '
    BEGIN { key = ENVIRON["CFG_KEY"]; line = ENVIRON["CFG_LINE"]; done = 0 }
    index($0, key "=") == 1 { if (!done) { print line; done = 1 }; next }
    { print }
    END { if (!done) print line }
  ' "$CONFIG_FILE" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$CONFIG_FILE"
}

# HOST or PORT the server uses: it writes them to STATE_DIR when it starts,
# because settings of the web UI are only in its database. Before the first
# start (or with an older version): config.env.
listen_get() { # HOST|PORT
  local value pattern='^[0-9]{1,5}$'
  [[ $1 == PORT ]] || pattern='^[0-9A-Za-z.:-]{1,100}$'
  value=$(state_read listen-address | sed -n "s/^$1=//p" | head -n1)
  [[ $value =~ $pattern ]] || value=$(config_get "$1")
  if [[ $1 == PORT && ! $value =~ $pattern ]]; then value=8080; fi
  printf '%s' "$value"
}

ask() { # prompt default → answer
  local answer
  read -r -p "$1${2:+ [$2]}: " answer
  printf '%s' "${answer:-$2}"
}

ask_secret() { # prompt → answer
  local answer
  read -r -s -p "$1: " answer
  echo >&2
  printf '%s' "$answer"
}

# ---------------------------------------------------------------------------
# steps

download_release() { # → path of archive
  local dir=$1 base name
  local arch
  case "$(uname -m)" in
    x86_64 | amd64) arch=x64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *) die "Nicht unterstützte Architektur: $(uname -m)" ;;
  esac
  name="$APP-linux-$arch.tar.gz"
  if [[ -n ${RELEASE_BASE_URL:-} ]]; then # for testing with a local mirror
    base=$RELEASE_BASE_URL
  elif [[ $version == latest ]]; then
    base="https://github.com/$REPO/releases/latest/download"
  else
    base="https://github.com/$REPO/releases/download/$version"
  fi
  say "Lade $name ($version) von GitHub …" >&2
  fetch "$base/$name" "$dir/$name" || die "Download fehlgeschlagen: $base/$name"
  fetch "$base/$name.sha256" "$dir/$name.sha256" || die "Prüfsumme nicht gefunden: $base/$name.sha256"
  (cd "$dir" && sha256sum -c --quiet "$name.sha256") || die "Prüfsumme stimmt nicht – Download beschädigt?"
  printf '%s' "$dir/$name"
}

ensure_user() {
  [[ $SKIP_USER == 1 ]] && return 0
  if ! getent passwd "$SERVICE_USER" >/dev/null; then
    say "Lege Systembenutzer '$SERVICE_USER' an"
    useradd --system --user-group --home-dir "$STATE_DIR" --no-create-home \
      --shell /usr/sbin/nologin "$SERVICE_USER"
  fi
}

install_files() { # archive workdir
  local archive=$1 work=$2 src
  mkdir -p "$work/extract"
  tar -xzf "$archive" -C "$work/extract" 2>/dev/null || die "Archiv ist beschädigt oder kein Release-Archiv: $archive"
  src="$work/extract/$APP"
  [[ -x $src/bin/server && -f $src/web/index.html && -f $src/deploy/$APP.service ]] ||
    die "Archiv hat nicht den erwarteten Inhalt: $archive"

  say "Installiere Version $(cat "$src/VERSION" 2>/dev/null || echo '?') nach $PREFIX"
  rm -rf "$PREFIX.new"
  mkdir -p "$(dirname "$PREFIX")"
  cp -a "$src" "$PREFIX.new"
  chown -R root:root "$PREFIX.new" 2>/dev/null || true
  chmod -R go-w "$PREFIX.new"
  if [[ -d $PREFIX ]]; then
    rm -rf "$PREFIX.old"
    replaced=1 # from here on a failure brings the old version back
    mv "$PREFIX" "$PREFIX.old"
  fi
  mv "$PREFIX.new" "$PREFIX"

  install_units
}

install_units() {
  local unit
  mkdir -p "$UNIT_DIR"
  install -m 644 "$PREFIX/deploy/$APP.service" "$UNIT_FILE"
  for unit in "${UPDATE_UNITS[@]}"; do
    if [[ -f $PREFIX/deploy/$unit ]]; then install -m 644 "$PREFIX/deploy/$unit" "$UNIT_DIR/$unit"; fi
  done
}

# The new version could not be installed or does not start: back to the one before.
restore_previous() {
  [[ -d $PREFIX.old ]] || return 0
  warn "Die neue Version läuft nicht – die vorherige wird wiederhergestellt."
  rm -rf "$PREFIX"
  mv "$PREFIX.old" "$PREFIX"
  install_units
  (start_service) || warn "Auch die vorherige Version startet nicht."
}

ensure_config() {
  mkdir -p "$CONFIG_DIR"
  chmod 755 "$CONFIG_DIR"
  if [[ ! -f $CONFIG_FILE ]]; then
    say "Erzeuge $CONFIG_FILE"
    install -m 600 "$PREFIX/config.env.example" "$CONFIG_FILE"
    config_set SPH_USERNAME ''
    config_set HOST 0.0.0.0
    config_set WEB_DIR "$PREFIX/web"
    return 0
  fi
  # Keep WEB_DIR pointing at the installed web UI.
  [[ -n $(config_get WEB_DIR) ]] || config_set WEB_DIR "$PREFIX/web"
  chmod 600 "$CONFIG_FILE"
}

config_complete() {
  [[ -n $(config_get SPH_USERNAME) && -n $(config_get SPH_PASSWORD) && -n $(config_get APP_PASSWORD_HASH) ]]
}

# Set up in the web UI: settings are in the database, no setup token left.
web_configured() {
  [[ -f $STATE_DIR/lumo.db && ! -f $STATE_DIR/setup-token ]]
}

configure() { # force
  local force=${1:-0}
  if [[ $force == 0 ]] && { config_complete || web_configured; }; then return 0; fi
  if [[ $interactive == 0 ]]; then
    say "Zugangsdaten fehlen: Einrichtung im Browser (Link folgt nach dem Start)"
    return 0
  fi
  if [[ $force == 0 ]] && [[ $(ask "Jetzt im Terminal einrichten? Sonst im Browser (j/n)" "n") != [jJyY]* ]]; then
    return 0
  fi

  echo
  say "Einrichtung"
  local school user pw app1 app2 hash
  # The Schulportal accounts are managed in the web UI. Only a new installation
  # (no database yet) takes the first one from here, once, on its first start.
  local with_account=1
  [[ -f $STATE_DIR/lumo.db ]] && with_account=0
  if [[ $with_account == 1 ]]; then
    school=$(ask "Schulnummer (Schulportal Hessen)" "$(config_get SPH_SCHOOL_ID)")
    [[ $school =~ ^[0-9]+$ ]] || die "Schulnummer muss eine Zahl sein."
    user=$(ask "Schulportal-Benutzername (z. B. vorname.nachname)" "$(config_get SPH_USERNAME)")
    [[ -n $user ]] || die "Benutzername fehlt."
    local has_pw=0
    [[ -n $(config_get SPH_PASSWORD) ]] && has_pw=1
    if [[ $has_pw == 1 ]]; then
      pw=$(ask_secret "Schulportal-Passwort (leer = unverändert)")
    else
      pw=$(ask_secret "Schulportal-Passwort")
      [[ -n $pw ]] || die "Passwort fehlt."
    fi
  else
    echo "Die Schulportal-Konten (Kinder) werden in der Web-Oberfläche verwaltet (Einstellungen)."
  fi

  echo "Passwort für die Web-Oberfläche (mind. 8 Zeichen; leer = unverändert, falls schon gesetzt)."
  app1=$(ask_secret "Neues Web-Passwort")
  if [[ -n $app1 ]]; then
    app2=$(ask_secret "Wiederholen")
    [[ $app1 == "$app2" ]] || die "Die Passwörter stimmen nicht überein."
    [[ ${#app1} -ge 8 ]] || die "Bitte mindestens 8 Zeichen verwenden."
    hash=$(printf '%s' "$app1" | "$PREFIX/bin/hash_password" --stdin | sed -n 's/^APP_PASSWORD_HASH=//p')
    [[ -n $hash ]] || die "Passwort-Hash konnte nicht erzeugt werden."
    config_set APP_PASSWORD_HASH "$hash"
  elif [[ -z $(config_get APP_PASSWORD_HASH) ]]; then
    die "Ein Web-Passwort ist erforderlich."
  fi

  if [[ $with_account == 1 ]]; then
    config_set SPH_SCHOOL_ID "$school"
    config_set SPH_USERNAME "$user"
    [[ -z $pw ]] || config_set SPH_PASSWORD "$pw"
  fi
  say "Einstellungen gespeichert in $CONFIG_FILE (nur für root lesbar)"
}

# avahi-daemon announces the machine as <hostname>.local (mDNS), so the web UI
# is reachable as http://lumo.local:8080 in a container named lumo.
# Best effort: without it only the IP address works. SKIP_AVAHI=1 skips it.
ensure_avahi() {
  [[ $SKIP_SYSTEMD == 1 || ${SKIP_AVAHI:-0} == 1 ]] && return 0
  command -v apt-get >/dev/null 2>&1 || return 0
  if ! dpkg -s avahi-daemon >/dev/null 2>&1; then
    say "Installiere avahi-daemon (Name $(hostname).local im Netzwerk)"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q avahi-daemon >/dev/null 2>&1 ||
      { apt-get update -q >/dev/null 2>&1 &&
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q avahi-daemon >/dev/null 2>&1; } ||
      { warn "avahi-daemon konnte nicht installiert werden – erreichbar nur über die IP-Adresse"; return 0; }
  fi
  systemctl enable --now avahi-daemon >/dev/null 2>&1 ||
    warn "avahi-daemon läuft nicht – erreichbar nur über die IP-Adresse"
}

# The identity of the server (UUID): kept in config.env so that the announcement (mDNS, `id=`)
# and GET /healthz (`id`) agree. Created once, never changed.
ensure_server_id() {
  local id
  id=$(config_get SERVER_ID)
  if [[ -z $id ]]; then
    id=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || true)
    [[ -z $id ]] || config_set SERVER_ID "$id"
  fi
  printf '%s' "$id"
}

# Announces the server as a service (_lumo._tcp, mDNS) so clients such as the Home Assistant
# integration find it without typing an address.
announce_service() {
  [[ $SKIP_SYSTEMD == 1 || ${SKIP_AVAHI:-0} == 1 ]] && return 0
  [[ -d $(dirname "$AVAHI_SERVICE_FILE") ]] || return 0
  local port
  port=$(listen_get PORT)
  local id id_record=''
  id=$(ensure_server_id)
  [[ -z $id ]] || id_record="
    <txt-record>id=$id</txt-record>"
  cat > "$AVAHI_SERVICE_FILE" <<EOF
<?xml version="1.0" standalone='no'?>
<!DOCTYPE service-group SYSTEM "avahi-service.dtd">
<!-- Written by install.sh -->
<service-group>
  <name replace-wildcards="yes">Lumo (%h)</name>
  <service>
    <type>_lumo._tcp</type>
    <port>$port</port>
    <txt-record>app=lumo</txt-record>$id_record
  </service>
</service-group>
EOF
}

# --- HTTPS -------------------------------------------------------------------
# nginx in front of the server, with a certificate from an own CA that every
# device has to trust once (page on port 80). The HTTP port of the server stays
# as it is, e.g. for Home Assistant.

https_enabled() { [[ -e $NGINX_LINK && -f $TLS_DIR/hosts ]]; }

https_host() { sed -n '1s/^[A-Z]*://p' "$TLS_DIR/hosts"; }

ca_fingerprint() { openssl x509 -in "$TLS_DIR/ca.crt" -noout -fingerprint -sha256 | cut -d= -f2; }

# Certificate, page and nginx site from the installed version (also after an update).
write_https() {
  local port name names fingerprint
  port=$(listen_get PORT)
  install -m 755 "$PREFIX/deploy/$APP-cert" "$CERT_TOOL"
  install -m 644 "$PREFIX/deploy/$APP-cert.service" "$PREFIX/deploy/$APP-cert.timer" "$UNIT_DIR/"
  TLS_DIR=$TLS_DIR SKIP_SYSTEMD=$SKIP_SYSTEMD "$CERT_TOOL" || return 1
  name=$(https_host)
  names=$(sed 's/^[A-Z]*://' "$TLS_DIR/hosts" | paste -sd' ')
  fingerprint=$(ca_fingerprint)
  sed -e "s/@NAME@/$name/g" -e "s/@FINGERPRINT@/$fingerprint/g" "$PREFIX/deploy/https.html" > "$TLS_DIR/index.html"
  chmod 644 "$TLS_DIR/index.html"
  cat > "$NGINX_SITE" <<EOF
# Written by install.sh --https (overwritten by updates)
server {
    listen 80;
    listen [::]:80;
    server_name $names;
    # Only the page that explains how to trust the certificate.
    location = / { root $TLS_DIR; try_files /index.html =404; }
    location = /ca.crt { root $TLS_DIR; types { } default_type application/x-x509-ca-cert; }
    location / { return 302 https://\$host\$request_uri; }
}
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $names;
    ssl_certificate $TLS_DIR/server.crt;
    ssl_certificate_key $TLS_DIR/server.key;
    location / {
        proxy_pass http://127.0.0.1:$port;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Connection "";
        proxy_set_header X-Forwarded-For \$remote_addr;
        # Live updates (Server-Sent Events)
        proxy_buffering off;
        proxy_read_timeout 1h;
    }
}
EOF
}

# An update must not fail because of HTTPS: it only warns.
refresh_https() {
  https_enabled || return 0
  if [[ ! -f $PREFIX/deploy/$APP-cert ]]; then return 0; fi # older version (--version)
  if write_https && systemd daemon-reload && { [[ $SKIP_SYSTEMD == 1 ]] || nginx -t -q; }; then
    systemd reload nginx || warn "nginx konnte nicht neu geladen werden (HTTPS)"
  else
    warn "HTTPS konnte nicht aktualisiert werden: bash $PREFIX/deploy/install.sh --https"
  fi
}

https_summary() {
  local name
  name=$(https_host)
  echo "  HTTPS:          https://$name"
  echo "  Geräte einrichten (Handy, PC – einmal pro Gerät): http://$name"
  echo "  Fingerabdruck des Zertifikats (SHA-256):"
  echo "    $(ca_fingerprint)"
}

# Unprivileged LXC without "nesting" cannot set up the sandbox namespaces.
relax_sandbox() {
  mkdir -p "$DROPIN_DIR"
  cat > "$DROPIN_DIR/no-namespaces.conf" <<'EOF'
# Added by install.sh: this container does not support the namespace-based
# sandboxing (enable "Nesting" in Proxmox and delete this file to restore it).
[Service]
ProtectSystem=no
ProtectHome=no
PrivateTmp=no
PrivateDevices=no
ProtectKernelTunables=no
ProtectKernelModules=no
ProtectKernelLogs=no
ProtectControlGroups=no
ProtectClock=no
ProtectHostname=no
RestrictNamespaces=no
EOF
  systemd daemon-reload
}

start_service() {
  [[ $SKIP_SYSTEMD == 1 ]] && { say "(SKIP_SYSTEMD) Dienst nicht gestartet"; return 0; }
  systemctl daemon-reload
  systemctl enable "$APP" >/dev/null 2>&1
  if [[ -f $UNIT_DIR/$APP-port.path ]]; then
    systemctl enable --now "$APP-port.path" >/dev/null 2>&1 || warn "$APP-port.path läuft nicht: nach einer Änderung des Ports install.sh --sync-port ausführen"
  fi
  # Updates from the web UI (Einstellungen → Update).
  if [[ -f $UNIT_DIR/$APP-update.path ]]; then
    systemctl enable --now "$APP-update.path" >/dev/null 2>&1 ||
      warn "Update aus der Web-Oberfläche nicht verfügbar ($APP-update.path)"
  fi

  say "Starte Dienst"
  rm -f "$STATE_DIR/listen-address" # written again by the server
  systemctl restart "$APP" || true
  if wait_healthy; then return 0; fi

  local status
  status=$(systemctl show -p ExecMainStatus --value "$APP" 2>/dev/null || echo "")
  if [[ $status == 226 ]] || journalctl -u "$APP" -n 20 --no-pager 2>/dev/null | grep -q "226/NAMESPACE"; then
    warn "Der Container unterstützt die Sandbox-Funktionen nicht (Proxmox: Optionen → Features → Nesting)."
    warn "Starte mit reduzierter Sandbox."
    relax_sandbox
    systemctl restart "$APP" || true
    if wait_healthy; then return 0; fi
  fi

  journalctl -u "$APP" -n 30 --no-pager 2>/dev/null || true
  if [[ $(systemctl show -p ExecMainStatus --value "$APP" 2>/dev/null) == 78 ]]; then
    die "Ungültige Konfiguration – siehe Meldungen oben. Danach: bash $PREFIX/deploy/install.sh --configure"
  fi
  die "Dienst läuft nicht. Details: journalctl -u $APP"
}

wait_healthy() {
  local url rc
  for _ in $(seq 1 30); do
    url="http://127.0.0.1:$(listen_get PORT)/healthz"
    if http_ok "$url"; then return 0; else rc=$?; fi
    if [[ $rc -eq 2 ]]; then # neither curl nor wget: fall back to the unit state
      sleep 3
      systemctl is-active --quiet "$APP"
      return
    fi
    if systemctl is-failed --quiet "$APP"; then return 1; fi
    sleep 0.5
  done
  return 1
}

summary() {
  local port host ip
  port=$(listen_get PORT)
  host=$(listen_get HOST)
  ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  echo
  say "Fertig."
  if [[ $host == 127.0.0.1 || $host == localhost ]]; then
    echo "  Erreichbar nur lokal: http://127.0.0.1:${port:-8080}  (HOST in $CONFIG_FILE)"
  else
    echo "  Web-Oberfläche: http://${ip:-<container-ip>}:${port:-8080}"
    if systemctl is-active --quiet avahi-daemon 2>/dev/null; then
      echo "                  http://$(hostname).local:${port:-8080}"
    fi
  fi
  if https_enabled; then https_summary; fi
  local token
  token=$(state_read setup-token)
  if [[ -n $token ]]; then
    local base="http://${ip:-<container-ip>}:${port:-8080}"
    [[ $host == 127.0.0.1 || $host == localhost ]] && base="http://127.0.0.1:${port:-8080}"
    echo
    say "Einrichtung im Browser öffnen (Schule, Zugangsdaten, Passwort):"
    echo "  $base/einrichtung?token=$token"
    echo
  fi
  echo "  Status:         systemctl status $APP"
  echo "  Logs:           journalctl -u $APP -f"
  echo "  Konfiguration:  $CONFIG_FILE"
  echo "  Update:         bash $PREFIX/deploy/install.sh"
}

# ---------------------------------------------------------------------------
# actions

WORK_DIR=""
replaced=0
cleanup() {
  local status=$?
  [[ -z $WORK_DIR ]] || rm -rf "$WORK_DIR"
  if [[ $status -ne 0 && $replaced == 1 ]]; then
    replaced=0
    set +e
    restore_previous
  fi
  exit "$status"
}
trap cleanup EXIT

do_install() {
  need_root
  local tmp archive
  WORK_DIR=$(mktemp -d)
  tmp=$WORK_DIR
  if [[ -n $from ]]; then
    [[ -f $from ]] || die "Datei nicht gefunden: $from"
    archive=$from
  else
    archive=$(download_release "$tmp")
  fi
  ensure_user
  install_files "$archive" "$tmp"
  ensure_config
  configure 0
  ensure_avahi
  start_service
  replaced=0
  announce_service # after the start: the server tells its port
  refresh_https
  summary
  if ! https_enabled; then
    echo "  HTTPS (nötig für Benachrichtigungen aufs Handy):"
    echo "                  bash $PREFIX/deploy/install.sh --https"
  fi
}

do_https() {
  need_root
  [[ -f $PREFIX/deploy/$APP-cert ]] || die "$APP ist nicht installiert oder zu alt: zuerst install.sh ausführen."
  local ip own
  own="$(hostname).local"
  own=${own,,}
  https_name=${https_name,,}
  if [[ -f $TLS_DIR/hosts ]]; then
    if [[ -n $https_name && $https_name != "$(https_host)" ]]; then
      die "HTTPS ist schon für $(https_host) eingerichtet. Für einen anderen Namen zuerst --https-off (danach müssen alle Geräte dem neuen Zertifikat vertrauen)."
    fi
  else
    https_name=${https_name:-$own}
    [[ ${#https_name} -le 50 && $https_name =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]$ ]] ||
      die "Ungültiger Name: $https_name (Beispiel: lumo.local)"
  fi

  if [[ $SKIP_SYSTEMD != 1 ]]; then
    local busy
    busy=$(ss -Hltnp '( sport = :80 or sport = :443 )' 2>/dev/null | grep -v '"nginx"' || true)
    [[ -z $busy ]] || die "Port 80 oder 443 ist schon belegt: $busy"
    if ! command -v nginx >/dev/null || ! command -v openssl >/dev/null; then
      say "Installiere nginx und openssl"
      { apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q nginx openssl; } >/dev/null 2>&1 ||
        die "nginx konnte nicht installiert werden: apt install nginx openssl"
    fi
  fi
  ensure_avahi

  say "Richte HTTPS ein"
  mkdir -p "$TLS_DIR"
  chmod 755 "$TLS_DIR"
  if [[ ! -f $TLS_DIR/hosts ]]; then
    ip=$(hostname -I 2>/dev/null | awk '{ for (i = NF; i > 0; i--) if ($i ~ /^[0-9.]+$/) ip = $i } END { print ip }')
    {
      echo "DNS:$https_name"
      [[ $https_name == "$own" || ! $own =~ ^[a-z0-9-]+\.local$ ]] || echo "DNS:$own"
      [[ -z $ip ]] || echo "IP:$ip"
    } > "$TLS_DIR/hosts"
  fi
  write_https || die "Das Zertifikat konnte nicht erzeugt werden."
  ln -sfn "$NGINX_SITE" "$NGINX_LINK"
  if [[ $SKIP_SYSTEMD != 1 ]]; then
    if ! nginx -t -q; then
      rm -f "$NGINX_LINK"
      die "nginx nimmt die Konfiguration nicht an (siehe oben)."
    fi
    systemctl daemon-reload
    systemctl enable --now "$APP-cert.timer" >/dev/null 2>&1 || warn "$APP-cert.timer läuft nicht: das Zertifikat wird nicht erneuert"
    systemctl enable nginx >/dev/null 2>&1 || true
    systemctl reload-or-restart nginx || die "nginx startet nicht: journalctl -u nginx"
    if command -v curl >/dev/null; then
      curl -fsS -o /dev/null --max-time 5 --retry 5 --retry-connrefused --cacert "$TLS_DIR/ca.crt" \
        --resolve "$(https_host):443:127.0.0.1" "https://$(https_host)/healthz" ||
        die "HTTPS antwortet nicht. Läuft der Dienst? systemctl status $APP nginx"
    fi
  fi
  echo
  say "HTTPS ist eingerichtet."
  https_summary
}

remove_https() {
  systemd disable --now "$APP-cert.timer" >/dev/null 2>&1 || true
  rm -f "$UNIT_DIR/$APP-cert.service" "$UNIT_DIR/$APP-cert.timer" "$CERT_TOOL"
  if [[ -e $NGINX_SITE || -L $NGINX_LINK ]]; then
    rm -f "$NGINX_LINK" "$NGINX_SITE"
    systemd reload nginx >/dev/null 2>&1 || true
  fi
}

do_https_off() {
  need_root
  remove_https
  rm -rf "$TLS_DIR"
  systemd daemon-reload || true
  say "HTTPS entfernt (das Paket nginx bleibt installiert). Benachrichtigungen aufs Handy brauchen HTTPS."
}

# Run by lumo-port.service after every start of the server: PORT can be
# changed in the web UI, nginx and the announcement have to follow.
do_sync_port() {
  need_root
  local port
  # Missing while install.sh restarts the server: it updates both itself.
  [[ -n $(state_read listen-address) ]] || return 0
  port=$(listen_get PORT)
  if [[ -f $AVAHI_SERVICE_FILE ]] && ! grep -q "<port>$port</port>" "$AVAHI_SERVICE_FILE"; then
    say "Port $port: Ankündigung im Netzwerk angepasst"
    announce_service
  fi
  if https_enabled && ! grep -q "proxy_pass http://127.0.0.1:$port;" "$NGINX_SITE"; then
    say "Port $port: nginx angepasst"
    refresh_https
  fi
}

# Run by lumo-update.service when the web UI asked for an update
# (file $STATE_DIR/update-request with the version, written by the server).
do_auto_update() {
  need_root
  local request="$STATE_DIR/update-request"
  local requested installed newest
  [[ -e $request || -L $request ]] || exit 0
  requested=$(state_read update-request | tr -d '[:space:]')
  rm -f "$request" # first: a failing run must not trigger again
  fail() {
    printf 'failed: %s\n' "$1" | state_write update-result
    die "$1"
  }
  [[ $requested =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Ungültige Version angefordert"
  installed=$(cat "$PREFIX/VERSION" 2>/dev/null || echo v0.0.0)
  installed=${installed%%-*}
  newest=$(printf '%s\n%s\n' "${installed#v}" "${requested#v}" | sort -V | tail -1)
  if [[ ${installed#v} == "${requested#v}" || $newest != "${requested#v}" ]]; then
    fail "$requested ist nicht neuer als die installierte Version $installed"
  fi
  say "Update von $installed auf $requested (angefordert in der Web-Oberfläche)"
  rm -f "$STATE_DIR/update-result"
  # An own process: in a subshell inside `if`, bash would ignore errors
  # (set -e) and continue with a half-installed version.
  if ! bash "${BASH_SOURCE[0]}" --version "$requested" --non-interactive; then
    fail "Installation von $requested fehlgeschlagen – Details: journalctl -u $APP-update"
  fi
}

do_configure() {
  need_root
  [[ -x $PREFIX/bin/hash_password ]] || die "$APP ist nicht installiert."
  [[ $interactive == 1 ]] || die "--configure braucht ein Terminal."
  ensure_config
  configure 1
  # Settings made in the web UI take precedence over config.env: let the
  # server forget them for the keys just entered (applied on its next start).
  if [[ -d $STATE_DIR ]]; then
    local keys=(APP_PASSWORD_HASH) default=n
    if [[ $SKIP_SYSTEMD != 1 ]] && ! systemctl is-active --quiet "$APP"; then default=j; fi
    echo "Adresse und Port laut $CONFIG_FILE: $(config_get HOST):$(config_get PORT)"
    if [[ $(ask "In der Web-Oberfläche geänderte Adresse und Port darauf zurücksetzen? (j/n)" "$default") == [jJyY]* ]]; then
      keys+=(HOST PORT)
    fi
    printf '%s\n' "${keys[@]}" | state_write reset-web-settings
  fi
  if [[ $SKIP_SYSTEMD != 1 ]] && systemctl is-enabled --quiet "$APP" 2>/dev/null; then
    start_service
    announce_service
    refresh_https
  fi
}

do_rollback() {
  need_root
  [[ -d $PREFIX.old ]] || die "Keine vorherige Version vorhanden ($PREFIX.old)."
  say "Wechsle zurück zu Version $(cat "$PREFIX.old/VERSION" 2>/dev/null || echo '?')"
  rm -rf "$PREFIX.new"
  mv "$PREFIX" "$PREFIX.new"
  mv "$PREFIX.old" "$PREFIX"
  mv "$PREFIX.new" "$PREFIX.old"
  install_units
  start_service
  summary
}

do_uninstall() {
  need_root
  say "Entferne $APP"
  systemd disable --now "$APP" "$APP-update.path" "$APP-port.path" >/dev/null 2>&1 || true
  rm -f "$UNIT_FILE" "${UPDATE_UNITS[@]/#/$UNIT_DIR/}"
  rm -f "$AVAHI_SERVICE_FILE"
  remove_https
  rm -rf "$DROPIN_DIR" "$PREFIX" "$PREFIX.old" "$PREFIX.new"
  systemd daemon-reload || true
  if [[ $purge == 1 ]]; then
    rm -rf "$CONFIG_DIR" "$STATE_DIR" "$TLS_DIR"
    if [[ $SKIP_USER != 1 ]] && getent passwd "$SERVICE_USER" >/dev/null; then
      userdel "$SERVICE_USER" || true
    fi
    say "Konfiguration, Daten und Benutzer entfernt."
  else
    say "Konfiguration ($CONFIG_DIR) und Daten ($STATE_DIR) bleiben erhalten (--purge entfernt sie)."
  fi
}

case $action in
  install) do_install ;;
  configure) do_configure ;;
  https) do_https ;;
  https-off) do_https_off ;;
  rollback) do_rollback ;;
  uninstall) do_uninstall ;;
  sync-port) do_sync_port ;;
  auto-update) do_auto_update ;;
esac
