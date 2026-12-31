#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROM_FALLBACK=3.17.0
GRAF_FALLBACK=13.4.1
DS_UID=icecast-prometheus

MODE="" ICECAST_URL="" ADMIN_USER="" ADMIN_PASS="" DIR="" G_PORT=0 P_PORT=0 E_PORT=0
G_URL="" G_TOKEN="" G_USER="" G_PASS="" G_HOST="" LAN="" AUTOSTART="" UNATTENDED=0 UNINSTALL=0

while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE=$2; shift 2;;
    --icecast-url) ICECAST_URL=$2; shift 2;;
    --admin-user) ADMIN_USER=$2; shift 2;;
    --admin-password) ADMIN_PASS=$2; shift 2;;
    --dir) DIR=$2; shift 2;;
    --grafana-port) G_PORT=$2; shift 2;;
    --prometheus-port) P_PORT=$2; shift 2;;
    --exporter-port) E_PORT=$2; shift 2;;
    --grafana-url) G_URL=$2; shift 2;;
    --grafana-token) G_TOKEN=$2; shift 2;;
    --grafana-user) G_USER=$2; shift 2;;
    --grafana-password) G_PASS=$2; shift 2;;
    --grafana-host) G_HOST=$2; shift 2;;
    --lan) LAN=$2; shift 2;;
    --autostart) AUTOSTART=$2; shift 2;;
    --unattended) UNATTENDED=1; shift;;
    --uninstall) UNINSTALL=1; shift;;
    -h|--help) sed -n '1,/^$/p' "$0" | head -0; echo "usage: install.sh [--mode local|connect] [--icecast-url URL] [--admin-user U] [--admin-password P] [--dir D] [--unattended] [--uninstall] ..."; exit 0;;
    *) echo "unknown option $1"; exit 1;;
  esac
done

[ -t 0 ] || UNATTENDED=1
if [ "$(id -u)" -eq 0 ]; then ROOT=1; else ROOT=0; fi

say() { printf '%s\n' "$*"; }
title() { printf '\n== %s ==\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
ask() {
  local q=$1 d=$2 r
  if [ "$UNATTENDED" = 1 ]; then printf '%s' "$d"; return; fi
  read -r -p "$q [$d] " r </dev/tty
  printf '%s' "${r:-$d}"
}
ask_yes() {
  local q=$1 d=$2 given=$3 r s
  if [ -n "$given" ]; then case "$given" in y|Y|yes|1|true) return 0;; *) return 1;; esac; fi
  if [ "$UNATTENDED" = 1 ]; then [ "$d" = y ]; return; fi
  if [ "$d" = y ]; then s="Y/n"; else s="y/N"; fi
  read -r -p "$q [$s] " r </dev/tty
  r=${r:-$d}
  case "$r" in y|Y|o|O) return 0;; *) return 1;; esac
}
ask_secret() {
  local r
  read -r -s -p "$1 " r </dev/tty; echo >&2
  printf '%s' "$r"
}
need() { command -v "$1" >/dev/null 2>&1 || fail "'$1' is required (install it with your package manager)."; }
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$@" || true; }
port_free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
pick_port() {
  local wanted=$1 start=$2 name=$3 p
  if [ "$wanted" -gt 0 ]; then port_free "$wanted" || fail "port $wanted ($name) is already in use"; echo "$wanted"; return; fi
  p=$start
  while ! port_free "$p"; do p=$((p+1)); done
  [ "$p" = "$start" ] || say "  port $start busy, using $p for $name" >&2
  echo "$p"
}
rand_pass() { head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20; }
wait_until() {
  local secs=$1; shift
  local end=$((SECONDS+secs))
  while [ $SECONDS -lt $end ]; do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}
CHECK_FAILS=0
check() {
  if [ "$1" = ok ]; then printf '  [ OK ] %s\n' "$2"; else printf '  [FAIL] %s  %s\n' "$2" "${3:-}"; CHECK_FAILS=$((CHECK_FAILS+1)); fi
}

if [ "$ROOT" = 1 ]; then DEFAULT_DIR=/opt/icecast-grafana; else DEFAULT_DIR="$HOME/icecast-grafana"; fi
HAVE_SYSTEMD=0
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  if [ "$ROOT" = 1 ] || systemctl --user show-environment >/dev/null 2>&1; then HAVE_SYSTEMD=1; fi
fi
if [ "$ROOT" = 1 ]; then SCTL="systemctl"; UNIT_DIR=/etc/systemd/system; else SCTL="systemctl --user"; UNIT_DIR="$HOME/.config/systemd/user"; fi
UNITS="icecast-exporter icecast-prometheus icecast-grafana"

if [ "$UNINSTALL" = 1 ]; then
  [ -n "$DIR" ] || DIR=$(ask "Folder to remove" "$DEFAULT_DIR")
  ask_yes "Remove everything in $DIR (data included)?" n "" || exit 0
  if [ "$HAVE_SYSTEMD" = 1 ]; then
    for u in $UNITS; do $SCTL disable --now "$u" 2>/dev/null || true; rm -f "$UNIT_DIR/$u.service"; done
    $SCTL daemon-reload || true
  fi
  [ -x "$DIR/stop.sh" ] && "$DIR/stop.sh" || true
  rm -rf "$DIR"
  say "Removed."
  exit 0
fi

need curl; need tar
case "$(uname -m)" in
  x86_64|amd64) ARCH=amd64;;
  aarch64|arm64) ARCH=arm64;;
  armv7l|armv7) ARCH=armv7;;
  *) fail "unsupported CPU: $(uname -m)";;
esac

cat <<'BANNER'

  ==========================================
   ICECAST  ->  GRAFANA   dashboard installer
  ==========================================

BANNER

title "1/5  What do you want to do?"
if [ -z "$MODE" ]; then
  say "  1) Install Grafana on this machine (recommended, everything included)"
  say "  2) I already have a Grafana: just connect it"
  c=$(ask "Choice" 1)
  if [ "$c" = 2 ]; then MODE=connect; else MODE=local; fi
fi
case "$MODE" in local|connect) ;; *) fail "unknown mode '$MODE' (local or connect)";; esac

title "2/5  Your Icecast server"
while :; do
  [ -n "$ICECAST_URL" ] || ICECAST_URL=$(ask "Icecast address" "http://localhost:8000")
  ICECAST_URL=${ICECAST_URL%/}
  case "$ICECAST_URL" in http://*|https://*) ;; *) ICECAST_URL="http://$ICECAST_URL";; esac
  if body=$(curl -fs --max-time 8 "$ICECAST_URL/status-json.xsl"); then
    n=$(printf '%s' "$body" | grep -o '"listenurl"' | wc -l | tr -d ' ')
    say "  Reachable, $n mount(s) online right now."
    break
  fi
  say "  Cannot reach $ICECAST_URL/status-json.xsl"
  [ "$UNATTENDED" = 1 ] && fail "Icecast unreachable."
  ICECAST_URL=""
done
say "  The admin login unlocks departures, listening time, players, bytes sent."
if [ -z "$ADMIN_USER" ] && [ "$UNATTENDED" = 0 ]; then ADMIN_USER=$(ask "Icecast admin user (blank = skip)" admin); fi
if [ -n "$ADMIN_USER" ] && [ -z "$ADMIN_PASS" ] && [ "$UNATTENDED" = 0 ]; then ADMIN_PASS=$(ask_secret "  Icecast admin password:"); fi
if [ -n "$ADMIN_USER" ] && [ -n "$ADMIN_PASS" ]; then
  if [ "$(http_code -u "$ADMIN_USER:$ADMIN_PASS" "$ICECAST_URL/admin/stats")" = 200 ]; then say "  Admin login OK."
  else say "  Admin login refused: continuing with public stats only."; ADMIN_USER=""; ADMIN_PASS=""; fi
else ADMIN_USER=""; ADMIN_PASS=""; fi

title "3/5  Options"
[ -n "$DIR" ] || DIR=$(ask "Install folder" "$DEFAULT_DIR")
DIR=${DIR%/}
E_PORT=$(pick_port "$E_PORT" 9146 exporter)
P_PORT=$(pick_port "$P_PORT" 9090 prometheus)
G_PORT_USED=3000; G_BIND=127.0.0.1; P_BIND=127.0.0.1; PROM_URL=""
if [ "$MODE" = local ]; then
  G_PORT_USED=$(pick_port "$G_PORT" 3000 grafana)
  if ask_yes "Allow other machines on your network to open the dashboard?" n "$LAN"; then G_BIND=0.0.0.0; say "  Open on the network. Put a firewall or HTTPS proxy in front."; fi
  PROM_URL="http://127.0.0.1:$P_PORT"
else
  G_URL=${G_URL:-$(ask "Your Grafana address" "http://localhost:3000")}
  G_URL=${G_URL%/}
  [ "$(http_code "$G_URL/api/health")" = 200 ] || fail "cannot reach Grafana at $G_URL"
  say "  Grafana reachable."
  if [ -z "$G_TOKEN" ] && [ -z "$G_USER" ]; then
    G_TOKEN=$(ask "Service account token with Admin role (blank = use a login)" "")
    if [ -z "$G_TOKEN" ]; then G_USER=$(ask "Grafana admin user" admin); G_PASS=$(ask_secret "  Grafana admin password:"); fi
  fi
  if [ -n "$G_TOKEN" ]; then GAUTH=(-H "Authorization: Bearer $G_TOKEN"); else GAUTH=(-u "$G_USER:$G_PASS"); fi
  [ "$(http_code "${GAUTH[@]}" "$G_URL/api/org")" = 200 ] || fail "Grafana refused these credentials."
  if [ "$G_HOST" = local ] || { [ -z "$G_HOST" ] && ask_yes "Is that Grafana running on THIS machine?" y ""; }; then
    PROM_URL="http://127.0.0.1:$P_PORT"
  else
    def=$(hostname -I 2>/dev/null | awk '{print $1}')
    [ -n "$G_HOST" ] || G_HOST=$(ask "Address of THIS machine as seen by your Grafana" "$def")
    P_BIND=0.0.0.0
    PROM_URL="http://$G_HOST:$P_PORT"
    say "  Prometheus will listen on the network ($PROM_URL). It has no login: restrict it with the firewall."
  fi
fi
AUTO=n
if [ "$HAVE_SYSTEMD" = 1 ]; then
  if ask_yes "Start automatically at boot (systemd)?" y "$AUTOSTART"; then AUTO=y; fi
fi

title "4/5  Installing"
mkdir -p "$DIR"
DIR=$(cd "$DIR" && pwd)
[ -x "$DIR/stop.sh" ] && "$DIR/stop.sh" >/dev/null 2>&1 || true
if [ "$HAVE_SYSTEMD" = 1 ]; then for u in $UNITS; do $SCTL stop "$u" 2>/dev/null || true; done; fi
mkdir -p "$DIR/dashboards" "$DIR/data/prometheus" "$DIR/data/grafana/plugins" "$DIR/logs" "$DIR/downloads"
cp "$HERE/icecast.json" "$DIR/dashboards/icecast.json"

if [ -f "$HERE/icecast-exporter" ]; then
  cp "$HERE/icecast-exporter" "$DIR/icecast-exporter"; chmod +x "$DIR/icecast-exporter"
  EXPORTER_CMD="$DIR/icecast-exporter"
elif [ -f "$HERE/exporter.py" ] && command -v python3 >/dev/null 2>&1; then
  say "No prebuilt exporter: using python3."
  python3 -m venv "$DIR/venv"
  "$DIR/venv/bin/pip" install -q requests prometheus-client
  cp "$HERE/exporter.py" "$DIR/exporter.py"
  EXPORTER_CMD="$DIR/venv/bin/python -u $DIR/exporter.py"
else
  fail "icecast-exporter binary (or exporter.py + python3) missing next to this installer."
fi

latest() {
  local v
  v=$(curl -fs --max-time 10 "https://api.github.com/repos/$1/releases/latest" | grep -m1 '"tag_name"' | sed 's/.*: *"v\{0,1\}\([^"]*\)".*/\1/' || true)
  echo "${v:-$2}"
}
if [ ! -x "$DIR/prometheus/prometheus" ]; then
  pv=$(latest prometheus/prometheus "$PROM_FALLBACK")
  say "Downloading Prometheus $pv ..."
  curl -fL# -o "$DIR/downloads/prometheus.tgz" "https://github.com/prometheus/prometheus/releases/download/v$pv/prometheus-$pv.linux-$ARCH.tar.gz" || fail "Prometheus download failed"
  mkdir -p "$DIR/prometheus"
  tar -xzf "$DIR/downloads/prometheus.tgz" -C "$DIR/prometheus" --strip-components=1
else say "Prometheus already installed."; fi
if [ "$MODE" = local ]; then
  if [ ! -x "$DIR/grafana/bin/grafana" ]; then
    gv=$(latest grafana/grafana "$GRAF_FALLBACK")
    say "Downloading Grafana $gv (about 200 MB) ..."
    curl -fL# -o "$DIR/downloads/grafana.tgz" "https://dl.grafana.com/oss/release/grafana-$gv.linux-$ARCH.tar.gz" || fail "Grafana download failed"
    mkdir -p "$DIR/grafana"
    tar -xzf "$DIR/downloads/grafana.tgz" -C "$DIR/grafana" --strip-components=1
  else say "Grafana already installed."; fi
fi
rm -rf "$DIR/downloads"

cat > "$DIR/prometheus.yml" <<YML
global:
  scrape_interval: 5s
scrape_configs:
  - job_name: icecast
    static_configs:
      - targets: ["127.0.0.1:$E_PORT"]
YML

umask 077
cat > "$DIR/exporter.env" <<ENV
ICECAST_URL=$ICECAST_URL
ICECAST_ADMIN_USER=$ADMIN_USER
ICECAST_ADMIN_PASSWORD=$ADMIN_PASS
EXPORTER_PORT=$E_PORT
EXPORTER_BIND=127.0.0.1
PROBE=false
ENV

G_PASS_NEW=""
OPEN_URL=""
if [ "$MODE" = local ]; then
  mkdir -p "$DIR/grafana-provisioning/datasources" "$DIR/grafana-provisioning/dashboards"
  cat > "$DIR/grafana-provisioning/datasources/icecast.yml" <<YML
apiVersion: 1
datasources:
  - name: Icecast Prometheus
    uid: $DS_UID
    type: prometheus
    access: proxy
    url: $PROM_URL
    isDefault: true
YML
  cat > "$DIR/grafana-provisioning/dashboards/icecast.yml" <<YML
apiVersion: 1
providers:
  - name: icecast
    type: file
    allowUiUpdates: true
    options:
      path: '$DIR/dashboards'
YML
  if [ -f "$DIR/data/grafana/grafana.db" ] && [ -f "$DIR/credentials.txt" ]; then
    say "Existing Grafana data found: keeping the current admin password."
    G_PASS_NEW=$(sed -n 's/^password=//p' "$DIR/credentials.txt")
  else
    G_PASS_NEW=$(rand_pass)
  fi
  OPEN_URL="http://127.0.0.1:$G_PORT_USED"
  cat > "$DIR/grafana.env" <<ENV
GF_PATHS_PROVISIONING=$DIR/grafana-provisioning
GF_PATHS_DATA=$DIR/data/grafana
GF_PATHS_LOGS=$DIR/logs
GF_PATHS_PLUGINS=$DIR/data/grafana/plugins
GF_SERVER_HTTP_ADDR=$G_BIND
GF_SERVER_HTTP_PORT=$G_PORT_USED
GF_SECURITY_ADMIN_PASSWORD=$G_PASS_NEW
GF_USERS_ALLOW_SIGN_UP=false
GF_ANALYTICS_REPORTING_ENABLED=false
GF_ANALYTICS_CHECK_FOR_UPDATES=false
GF_SECURITY_COOKIE_SAMESITE=strict
GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH=$DIR/dashboards/icecast.json
ENV
  printf 'url=%s\nuser=admin\npassword=%s\n' "$OPEN_URL" "$G_PASS_NEW" > "$DIR/credentials.txt"
fi
umask 022

PROM_ARGS="--config.file=$DIR/prometheus.yml --storage.tsdb.path=$DIR/data/prometheus --storage.tsdb.retention.time=180d --web.listen-address=$P_BIND:$P_PORT"
GRAF_CMD="$DIR/grafana/bin/grafana server --homepath=$DIR/grafana"

cat > "$DIR/start.sh" <<SH
#!/usr/bin/env bash
cd "\$(dirname "\$0")"
./stop.sh >/dev/null 2>&1
load() { while IFS= read -r l; do [ -n "\$l" ] && export "\$l"; done < "\$1"; }
(load exporter.env; nohup $EXPORTER_CMD >logs/exporter.log 2>&1 & echo \$! > run.exporter.pid)
(nohup $DIR/prometheus/prometheus $PROM_ARGS >logs/prometheus.log 2>&1 & echo \$! > run.prometheus.pid)
SH
if [ "$MODE" = local ]; then
  cat >> "$DIR/start.sh" <<SH
(load grafana.env; nohup $GRAF_CMD >logs/grafana.out.log 2>&1 & echo \$! > run.grafana.pid)
SH
fi
cat > "$DIR/stop.sh" <<'SH'
#!/usr/bin/env bash
cd "$(dirname "$0")"
for f in run.*.pid; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; rm -f "$f"; done
exit 0
SH
chmod +x "$DIR/start.sh" "$DIR/stop.sh"

if [ "$HAVE_SYSTEMD" = 1 ] && [ "$AUTO" = y ]; then
  mkdir -p "$UNIT_DIR"
  if [ "$ROOT" = 1 ]; then
    id icecast-grafana >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin icecast-grafana
    chown -R icecast-grafana: "$DIR"
    USERLINE="User=icecast-grafana"; WANTED=multi-user.target
  else USERLINE=""; WANTED=default.target; fi
  unit() {
    local name=$1 envfile=$2 cmd=$3 after=$4
    cat > "$UNIT_DIR/$name.service" <<UNIT
[Unit]
Description=$name
After=network-online.target $after

[Service]
$USERLINE
${envfile:+EnvironmentFile=$envfile}
ExecStart=$cmd
Restart=always
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=$WANTED
UNIT
  }
  unit icecast-exporter "$DIR/exporter.env" "$EXPORTER_CMD" ""
  unit icecast-prometheus "" "$DIR/prometheus/prometheus $PROM_ARGS" "icecast-exporter.service"
  [ "$MODE" = local ] && unit icecast-grafana "$DIR/grafana.env" "$GRAF_CMD" "icecast-prometheus.service"
  $SCTL daemon-reload
  say "Starting ..."
  for u in icecast-exporter icecast-prometheus; do $SCTL enable --now "$u" >/dev/null 2>&1; done
  [ "$MODE" = local ] && $SCTL enable --now icecast-grafana >/dev/null 2>&1
  [ "$ROOT" = 1 ] || say "  (user services: run 'loginctl enable-linger $USER' to start them at boot without logging in)"
else
  [ "$ROOT" = 1 ] && [ "$HAVE_SYSTEMD" = 0 ] && true
  say "Starting ..."
  "$DIR/start.sh"
fi

if [ "$MODE" = connect ]; then
  jpost() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 "${GAUTH[@]}" -H 'Content-Type: application/json' "$@"; }
  ds=$(printf '{"name":"Icecast Prometheus","uid":"%s","type":"prometheus","access":"proxy","url":"%s","isDefault":false}' "$DS_UID" "$PROM_URL")
  if [ "$(http_code "${GAUTH[@]}" "$G_URL/api/datasources/uid/$DS_UID")" = 200 ]; then
    code=$(jpost -X PUT -d "$ds" "$G_URL/api/datasources/uid/$DS_UID")
  else
    code=$(jpost -X POST -d "$ds" "$G_URL/api/datasources")
  fi
  [ "$code" = 200 ] || fail "creating the data source failed (HTTP $code)"
  payload=$(printf '{"dashboard":%s,"overwrite":true,"message":"icecast-grafana installer"}' "$(cat "$HERE/icecast.json")")
  resp=$(curl -s --max-time 20 "${GAUTH[@]}" -H 'Content-Type: application/json' -X POST -d "$payload" "$G_URL/api/dashboards/db")
  durl=$(printf '%s' "$resp" | sed -n 's/.*"url": *"\([^"]*\)".*/\1/p')
  [ -n "$durl" ] || fail "importing the dashboard failed: $resp"
  OPEN_URL="$G_URL$durl"
fi

title "5/5  Checking everything"
metrics=""
fetch_metrics() { metrics=$(curl -fs --max-time 5 "http://127.0.0.1:$E_PORT/metrics") && printf '%s' "$metrics" | grep -q '^icecast_up 1'; }
if wait_until 40 fetch_metrics; then check ok "Exporter reads your Icecast"; else check no "Exporter reads your Icecast" "see $DIR/logs or journalctl -u icecast-exporter"; fi
if [ -n "$ADMIN_USER" ]; then
  if printf '%s' "$metrics" | grep -q '^icecast_admin_up 1'; then check ok "Icecast admin API (departures, durations, players)"; else check no "Icecast admin API" "admin login rejected by the exporter"; fi
fi
say "         $(printf '%s' "$metrics" | grep -c '^icecast_listeners{') mount(s) detected."
prom_up() { curl -fs --max-time 5 "http://127.0.0.1:$P_PORT/api/v1/query?query=icecast_up" | grep -Eq '"value":\[[0-9.]+,"1"\]'; }
if wait_until 60 prom_up; then check ok "Prometheus stores the data"; else check no "Prometheus stores the data" "see $DIR/logs"; fi
if [ "$MODE" = local ]; then
  GU="http://127.0.0.1:$G_PORT_USED"
  g_health() { curl -fs --max-time 5 "$GU/api/health" | grep -Eq '"database": *"ok"'; }
  if wait_until 120 g_health; then
    check ok "Grafana is running"
    ds_health() { curl -fs --max-time 8 -u "admin:$G_PASS_NEW" "$GU/api/datasources/uid/$DS_UID/health" | grep -Eq '"status": *"OK"'; }
    if wait_until 60 ds_health; then check ok "Grafana can query Prometheus"; else check no "Grafana can query Prometheus"; fi
    dash() { curl -fs --max-time 8 -u "admin:$G_PASS_NEW" "$GU/api/search?query=Icecast" | grep -q '"uid"'; }
    if wait_until 60 dash; then check ok "Icecast dashboard is installed"; else check no "Icecast dashboard is installed"; fi
  else check no "Grafana is running" "see $DIR/logs"; fi
else
  ds_health() { curl -fs --max-time 8 "${GAUTH[@]}" "$G_URL/api/datasources/uid/$DS_UID/health" | grep -Eq '"status": *"OK"'; }
  if wait_until 60 ds_health; then check ok "Your Grafana can query Prometheus"; else check no "Your Grafana can query Prometheus" "is $PROM_URL reachable from Grafana?"; fi
  check ok "Icecast dashboard imported in your Grafana"
fi

echo
if [ "$CHECK_FAILS" = 0 ]; then say "  ALL GOOD."; else say "  Some checks failed (see above)."; fi
echo
say "  Dashboard : $OPEN_URL"
if [ "$MODE" = local ]; then
  say "  Login     : admin"
  say "  Password  : $G_PASS_NEW   (also saved in $DIR/credentials.txt)"
fi
if [ "$HAVE_SYSTEMD" = 1 ] && [ "$AUTO" = y ]; then say "  Manage    : $SCTL restart|stop|status icecast-exporter icecast-prometheus icecast-grafana"
else say "  Start/stop: $DIR/start.sh  /  $DIR/stop.sh"; fi
say "  Remove    : $0 --uninstall --dir $DIR"
echo
[ "$CHECK_FAILS" = 0 ] || exit 2
