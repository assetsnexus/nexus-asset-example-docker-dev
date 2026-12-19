#!/usr/bin/env bash
# Host-side kiosk launcher and supervisor for the blueprint web UI.
#
# The asset-node container serves the blueprint UI at /kiosk/<output>; the
# browser runs on the host because the container has no browser or X11. This
# script is the production launcher:
#
#   ./kiosk.sh --install     install deps + certs + CA trust + systemd unit,
#                            then start the supervisor (idempotent)
#   ./kiosk.sh --uninstall   stop/disable the unit and remove the trusted CA
#   ./kiosk.sh --supervise   run the supervisor loop (used by systemd)
#   ./kiosk.sh --once        launch once in the current graphical session
#   ./kiosk.sh --status      print the unit + display status
#   ./kiosk.sh --verify      check unit, CA trust, HTTPS, display, browser
#   ./kiosk.sh               same as --once
#
# The supervisor keeps the UI full-screen on the display the node selected
# (blueprint `displays`), restarts the browser if it is closed, and follows the
# node's dev-bar windowed/move controls through /kiosk/outputs.
#
# HTTPS: the node's internal API is plain HTTP on loopback. The supervisor runs
# a small TLS terminator on 127.0.0.1:$ANX_KIOSK_HTTPS_PORT with a self-signed
# certificate for localhost/127.0.0.1, and --install adds its CA to the OS trust
# store (and the user's NSS DB) so the browser accepts it without a warning.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

UNIT_NAME="anx-kiosk.service"
UNIT_PATH="/etc/systemd/system/${UNIT_NAME}"
STATE_DIR="$ROOT/data/kiosk"
CERT_DIR="$STATE_DIR/certs"
PROFILE_DIR="$STATE_DIR/profile"
PROXY_SCRIPT="$STATE_DIR/tls-proxy.py"

log() { printf '%s\n' "$*" >&2; }

# The container writes ./data as root, so the host user may not be able to create
# data/kiosk. Create it with sudo and hand it to the install user when needed.
ensure_state_dir() {
  if [[ -d "$STATE_DIR" && -w "$STATE_DIR" ]]; then return 0; fi
  if mkdir -p "$STATE_DIR" 2>/dev/null; then return 0; fi
  sudo mkdir -p "$STATE_DIR" && sudo chown -R "$(id -un)" "$STATE_DIR"
}

env_get() {
  [[ -f .env ]] || return 0
  grep -E "^$1=" .env 2>/dev/null | head -1 | cut -d= -f2- || true
}

INTERNAL_PORT="${INTERNAL_PORT:-$(env_get INTERNAL_PORT)}"; INTERNAL_PORT="${INTERNAL_PORT:-28481}"
HTTPS_PORT="${HTTPS_PORT:-$(env_get ANX_KIOSK_HTTPS_PORT)}"; HTTPS_PORT="${HTTPS_PORT:-28443}"
HTTPS_ENABLED_RAW="${HTTPS_ENABLED_RAW:-$(env_get ANX_KIOSK_HTTPS)}"; HTTPS_ENABLED_RAW="${HTTPS_ENABLED_RAW:-true}"
case "$(printf '%s' "$HTTPS_ENABLED_RAW" | tr '[:upper:]' '[:lower:]')" in
  0|false|no|off) HTTPS_ENABLED=0 ;;
  *) HTTPS_ENABLED=1 ;;
esac

BROWSER=""
resolve_browser() {
  if [[ -n "${ANX_KIOSK_BROWSER:-}" ]]; then BROWSER="$ANX_KIOSK_BROWSER"; return 0; fi
  local b
  for b in chromium chromium-browser google-chrome google-chrome-stable; do
    if command -v "$b" >/dev/null 2>&1; then BROWSER="$b"; return 0; fi
  done
  return 1
}

# --- dependency install ------------------------------------------------------

ensure_pkg() {
  local pkg="$1" bin="$2" ans
  if [[ -n "$bin" ]] && command -v "$bin" >/dev/null 2>&1; then return 0; fi
  if ! command -v apt-get >/dev/null 2>&1; then
    log "  missing $pkg (no apt-get to install it)"
    return 1
  fi
  if [[ -t 0 ]]; then
    read -r -p "Install $pkg (needed for the kiosk display)? [Y/n] " ans || true
    case "$ans" in n|N|no|NO) return 1 ;; esac
  fi
  log "  installing $pkg"
  sudo apt-get update >/dev/null 2>&1 || true
  sudo apt-get install -y "$pkg" >/dev/null 2>&1 || return 1
  return 0
}

ensure_deps() {
  local ok=0
  ensure_pkg chromium chromium || ensure_pkg chromium-browser chromium-browser || ok=1
  ensure_pkg cage cage || true
  ensure_pkg xdotool xdotool || true
  ensure_pkg wmctrl wmctrl || true
  ensure_pkg libnss3-tools certutil || true
  ensure_pkg openssl openssl || ok=1
  ensure_pkg python3 python3 || ok=1
  ensure_pkg curl curl || ok=1
  return "$ok"
}

# --- TLS certificate + CA trust ---------------------------------------------

gen_certs() {
  ensure_state_dir || return 1
  mkdir -p "$CERT_DIR"
  if [[ -f "$CERT_DIR/ca.crt" && -f "$CERT_DIR/kiosk.crt" && -f "$CERT_DIR/kiosk.key" ]]; then
    return 0
  fi
  command -v openssl >/dev/null 2>&1 || { log "  openssl missing; kiosk will use HTTP"; return 1; }
  log "  generating self-signed kiosk certificate"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$CERT_DIR/ca.key" -out "$CERT_DIR/ca.crt" \
    -subj "/CN=ANX Kiosk Local CA" >/dev/null 2>&1
  openssl req -newkey rsa:2048 -nodes \
    -keyout "$CERT_DIR/kiosk.key" -out "$CERT_DIR/kiosk.csr" \
    -subj "/CN=localhost" >/dev/null 2>&1
  cat > "$CERT_DIR/san.cnf" <<'EOF'
subjectAltName=DNS:localhost,IP:127.0.0.1
extendedKeyUsage=serverAuth
EOF
  openssl x509 -req -in "$CERT_DIR/kiosk.csr" \
    -CA "$CERT_DIR/ca.crt" -CAkey "$CERT_DIR/ca.key" -CAcreateserial \
    -days 825 -out "$CERT_DIR/kiosk.crt" -extfile "$CERT_DIR/san.cnf" >/dev/null 2>&1
  rm -f "$CERT_DIR/kiosk.csr"
  chmod 600 "$CERT_DIR/ca.key" "$CERT_DIR/kiosk.key" 2>/dev/null || true
}

trust_ca() {
  local ca="$CERT_DIR/ca.crt"
  [[ -f "$ca" ]] || return 1
  log "  trusting the kiosk CA"
  if command -v update-ca-certificates >/dev/null 2>&1; then
    sudo cp "$ca" /usr/local/share/ca-certificates/anx-kiosk.crt
    sudo update-ca-certificates >/dev/null 2>&1 || true
  elif command -v trust >/dev/null 2>&1; then
    sudo trust anchor "$ca" >/dev/null 2>&1 || true
  fi
  # Chromium on Linux verifies against the user's NSS DB as well.
  if command -v certutil >/dev/null 2>&1; then
    local db="$HOME/.pki/nssdb"
    mkdir -p "$db"
    [[ -f "$db/cert9.db" ]] || certutil -d "sql:$db" -N --empty-password >/dev/null 2>&1 || true
    certutil -d "sql:$db" -A -t "C,," -n "ANX Kiosk CA" -i "$ca" >/dev/null 2>&1 || true
  fi
}

untrust_ca() {
  if [[ -f /usr/local/share/ca-certificates/anx-kiosk.crt ]]; then
    sudo rm -f /usr/local/share/ca-certificates/anx-kiosk.crt
    command -v update-ca-certificates >/dev/null 2>&1 && sudo update-ca-certificates --fresh >/dev/null 2>&1 || true
  fi
  if command -v certutil >/dev/null 2>&1 && [[ -f "$HOME/.pki/nssdb/cert9.db" ]]; then
    certutil -d "sql:$HOME/.pki/nssdb" -D -n "ANX Kiosk CA" >/dev/null 2>&1 || true
  fi
}

write_proxy() {
  mkdir -p "$STATE_DIR"
  cat > "$PROXY_SCRIPT" <<'PY'
"""Minimal TLS terminator: https://127.0.0.1:<listen> -> http://127.0.0.1:<backend>.

Protocol-agnostic (HTTP, websockets) so the kiosk page and the OEM UI iframe
work unchanged. Standard library only.
"""
import socket
import ssl
import sys
import threading

listen_port = int(sys.argv[1])
backend_port = int(sys.argv[2])
cert = sys.argv[3]
key = sys.argv[4]

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)


def pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except Exception:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except Exception:
            pass


def handle(conn):
    try:
        tls = ctx.wrap_socket(conn, server_side=True)
    except Exception:
        conn.close()
        return
    try:
        up = socket.create_connection(("127.0.0.1", backend_port))
    except Exception:
        tls.close()
        return
    threading.Thread(target=pipe, args=(tls, up), daemon=True).start()
    pipe(up, tls)
    try:
        tls.close()
    except Exception:
        pass
    try:
        up.close()
    except Exception:
        pass


srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", listen_port))
srv.listen(64)
while True:
    conn, _ = srv.accept()
    threading.Thread(target=handle, args=(conn,), daemon=True).start()
PY
}

# --- graphical session detection --------------------------------------------

SESS_USER=""; SESS_DISPLAY=""; SESS_WAYLAND=""; SESS_XAUTHORITY=""; SESS_XDG=""

detect_session() {
  SESS_USER=""; SESS_DISPLAY=""; SESS_WAYLAND=""; SESS_XAUTHORITY=""; SESS_XDG=""
  if [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]]; then
    SESS_USER="$(id -un)"
    SESS_DISPLAY="${DISPLAY:-}"
    SESS_WAYLAND="${WAYLAND_DISPLAY:-}"
    SESS_XAUTHORITY="${XAUTHORITY:-}"
    SESS_XDG="${XDG_RUNTIME_DIR:-}"
    return 0
  fi
  command -v loginctl >/dev/null 2>&1 || return 1
  local sid type active name disp
  local fb_name="" fb_type="" fb_disp=""
  for sid in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
    type="$(loginctl show-session "$sid" -p Type --value 2>/dev/null || true)"
    case "$type" in x11|wayland) ;; *) continue ;; esac
    name="$(loginctl show-session "$sid" -p Name --value 2>/dev/null || true)"
    [[ -n "$name" ]] || continue
    disp="$(loginctl show-session "$sid" -p Display --value 2>/dev/null || true)"
    active="$(loginctl show-session "$sid" -p Active --value 2>/dev/null || true)"
    if [[ "$active" == "yes" ]]; then
      _apply_session "$name" "$type" "$disp"
      return 0
    fi
    # Remember the first graphical session even if it is not the active VT
    # (e.g. the user switched to a TTY); the browser still works there.
    if [[ -z "$fb_name" ]]; then fb_name="$name"; fb_type="$type"; fb_disp="$disp"; fi
  done
  if [[ -n "$fb_name" ]]; then
    _apply_session "$fb_name" "$fb_type" "$fb_disp"
    return 0
  fi
  return 1
}

_apply_session() {
  local name="$1" type="$2" disp="$3" uid home
  SESS_USER="$name"
  uid="$(id -u "$name" 2>/dev/null || echo 1000)"
  home="$(getent passwd "$name" 2>/dev/null | cut -d: -f6 || true)"
  [[ -n "$home" ]] || home="/home/$name"
  if [[ "$type" == "wayland" ]]; then
    SESS_WAYLAND="${disp:-wayland-0}"
    SESS_XDG="/run/user/$uid"
  else
    SESS_DISPLAY="${disp:-:0}"
    SESS_XAUTHORITY="$home/.Xauthority"
    local candidate
    for candidate in "$home/.Xauthority" "/run/user/$uid/gdm/Xauthority" "/run/user/$uid/sddm/Xauthority" "/run/user/$uid/lightdm/Xauthority"; do
      if [[ -f "$candidate" ]]; then SESS_XAUTHORITY="$candidate"; break; fi
    done
  fi
}

# Drop root to the graphical session user (the browser must own the seat).
drop_to_session() {
  detect_session || true
  if [[ "$(id -u)" == "0" && -n "$SESS_USER" && "$SESS_USER" != "root" ]]; then
    local home
    home="$(getent passwd "$SESS_USER" 2>/dev/null | cut -d: -f6 || true)"
    [[ -n "$home" ]] || home="/home/$SESS_USER"
    local -a envs=("HOME=$home" "INTERNAL_PORT=$INTERNAL_PORT" "HTTPS_PORT=$HTTPS_PORT" "HTTPS_ENABLED_RAW=$HTTPS_ENABLED_RAW")
    [[ -n "$SESS_DISPLAY" ]] && envs+=("DISPLAY=$SESS_DISPLAY")
    [[ -n "$SESS_WAYLAND" ]] && envs+=("WAYLAND_DISPLAY=$SESS_WAYLAND")
    [[ -n "$SESS_XAUTHORITY" ]] && envs+=("XAUTHORITY=$SESS_XAUTHORITY")
    [[ -n "$SESS_XDG" ]] && envs+=("XDG_RUNTIME_DIR=$SESS_XDG")
    if command -v runuser >/dev/null 2>&1; then
      exec runuser -u "$SESS_USER" -- env "${envs[@]}" "$0" "$@"
    fi
    exec su -s /bin/bash "$SESS_USER" -c "$(printf '%q ' "$0" "$@")"
  fi
  # Already the session user (or no session): export what we found.
  [[ -n "$SESS_DISPLAY" ]] && export DISPLAY="$SESS_DISPLAY"
  [[ -n "$SESS_WAYLAND" ]] && export WAYLAND_DISPLAY="$SESS_WAYLAND"
  [[ -n "$SESS_XAUTHORITY" ]] && export XAUTHORITY="$SESS_XAUTHORITY"
  [[ -n "$SESS_XDG" ]] && export XDG_RUNTIME_DIR="$SESS_XDG"
  return 0
}

# --- node state + browser control -------------------------------------------

kiosk_state() {
  curl -fsS --max-time 3 "http://127.0.0.1:${INTERNAL_PORT}/kiosk/outputs" 2>/dev/null \
    | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("|||")
    raise SystemExit
cur = d.get("current") or ""
win = "1" if d.get("windowed") else "0"
outs = d.get("outputs") or []
ids = ",".join(o.get("id", "") for o in outs if o.get("id"))
conn = ""
for o in outs:
    if o.get("id") == cur:
        conn = o.get("connector") or ""
        break
if not conn and outs:
    conn = outs[0].get("connector") or ""
print("%s|%s|%s|%s" % (cur, win, ids, conn))' 2>/dev/null || echo "|||"
}

# Geometry (x y w h) of a DRM connector from `xrandr --listmonitors`. Empty when
# xrandr is unavailable (Wayland) or the connector is not listed.
monitor_geometry() {
  local connector="$1"
  [[ -n "$connector" ]] || return 1
  command -v xrandr >/dev/null 2>&1 || return 1
  xrandr --listmonitors 2>/dev/null | awk -v c="$connector" '
    index($0, c) {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^[0-9]+\/[0-9]+x[0-9]+\/[0-9]+\+[0-9-]+\+[0-9-]+$/) {
          split($i, a, /[\/x+]/)
          # geometry is w/hx h/h+x+y; emit x y w h for the caller
          print a[5], a[6], a[1], a[3]
          exit
        }
      }
    }'
}

find_window() {
  command -v xdotool >/dev/null 2>&1 || return 1
  local w=""
  if [[ -n "${BROWSER_PID:-}" ]]; then
    w="$(xdotool search --pid "$BROWSER_PID" --onlyvisible 2>/dev/null | head -1 || true)"
    [[ -n "$w" ]] && { printf '%s' "$w"; return 0; }
  fi
  w="$(xdotool search --class chromium --onlyvisible 2>/dev/null | head -1 || true)"
  [[ -n "$w" ]] && { printf '%s' "$w"; return 0; }
  w="$(xdotool search --class google-chrome --onlyvisible 2>/dev/null | head -1 || true)"
  [[ -n "$w" ]] && { printf '%s' "$w"; return 0; }
  return 1
}

set_windowed_os() {
  local on="$1" win
  command -v wmctrl >/dev/null 2>&1 || return 1
  win="$(find_window)" || return 1
  if [[ "$on" == "1" ]]; then
    wmctrl -i -r "$win" -b remove,fullscreen >/dev/null 2>&1 || true
    wmctrl -i -r "$win" -e 0,80,80,1280,800 >/dev/null 2>&1 || true
  else
    wmctrl -i -r "$win" -b add,fullscreen >/dev/null 2>&1 || true
  fi
}

stop_browser() {
  if [[ -n "${BROWSER_PID:-}" ]] && kill -0 "$BROWSER_PID" 2>/dev/null; then
    kill "$BROWSER_PID" 2>/dev/null || true
    sleep 1
    kill -9 "$BROWSER_PID" 2>/dev/null || true
  fi
  BROWSER_PID=""
}

launch_browser() {
  local output="$1" windowed="$2" connector="${3:-}" url
  if [[ "$HTTPS_READY" == "1" ]]; then
    # The TLS terminator binds 127.0.0.1; `localhost` may resolve to ::1 first
    # on a Pi and fail. The cert SAN includes IP:127.0.0.1.
    url="https://127.0.0.1:${HTTPS_PORT}/kiosk/${output}"
  else
    url="http://127.0.0.1:${INTERNAL_PORT}/kiosk/${output}"
  fi
  local -a common=(
    --user-data-dir="$PROFILE_DIR"
    --no-first-run --no-default-browser-check
    --disable-infobars --disable-session-crashed-bubble
    --disable-features=TranslateUI --password-store=basic --noerrdialogs
  )
  [[ "$(id -u)" == "0" ]] && common+=(--no-sandbox)
  [[ -n "${WAYLAND_DISPLAY:-}" ]] && common+=(--ozone-platform=wayland)

  # Place the window on the blueprint-selected monitor when xrandr knows it.
  local geo="" mx="" my="" mw="" mh=""
  geo="$(monitor_geometry "$connector" || true)"
  if [[ -n "$geo" ]]; then
    read -r mx my mw mh <<< "$geo"
  fi
  local -a pos=()
  [[ -n "$mx" ]] && pos=(--window-position="$mx,$my")

  local -a args
  if [[ "$windowed" == "1" ]]; then
    args=(--app="$url" --window-size=1280,800 "${pos[@]}")
  elif [[ -n "$geo" ]] && command -v wmctrl >/dev/null 2>&1; then
    # Open on the target monitor, then fullscreen it there (wmctrl).
    args=(--app="$url" --window-size="${mw:-1280},${mh:-800}" "${pos[@]}")
  else
    args=(--kiosk --start-fullscreen "$url")
  fi
  mkdir -p "$PROFILE_DIR"
  if command -v cage >/dev/null 2>&1 && [[ -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]]; then
    cage -- "$BROWSER" "${common[@]}" "${args[@]}" >/dev/null 2>&1 &
  else
    "$BROWSER" "${common[@]}" "${args[@]}" >/dev/null 2>&1 &
  fi
  BROWSER_PID=$!
  if [[ "$windowed" != "1" && -n "$geo" ]] && command -v wmctrl >/dev/null 2>&1; then
    ( sleep 2; w="$(find_window)" && wmctrl -i -r "$w" -b add,fullscreen ) >/dev/null 2>&1 &
  fi
  log "kiosk: ${url} (${BROWSER}${windowed:+ windowed})"
}

start_proxy() {
  HTTPS_READY=0
  [[ "$HTTPS_ENABLED" == "1" ]] || return 0
  [[ -f "$CERT_DIR/kiosk.crt" && -f "$CERT_DIR/kiosk.key" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  if [[ ! -f "$PROXY_SCRIPT" ]]; then
    [[ -w "$STATE_DIR" ]] || return 0
    write_proxy
  fi
  python3 "$PROXY_SCRIPT" "$HTTPS_PORT" "$INTERNAL_PORT" "$CERT_DIR/kiosk.crt" "$CERT_DIR/kiosk.key" >/dev/null 2>&1 &
  PROXY_PID=$!
  sleep 1
  if kill -0 "$PROXY_PID" 2>/dev/null; then
    HTTPS_READY=1
  else
    log "kiosk: TLS proxy did not start; using HTTP"
  fi
}

stop_proxy() {
  if [[ -n "${PROXY_PID:-}" ]] && kill -0 "$PROXY_PID" 2>/dev/null; then
    kill "$PROXY_PID" 2>/dev/null || true
  fi
  PROXY_PID=""
}

# --- supervisor --------------------------------------------------------------

supervise() {
  # The desktop session may start after this service at boot. Wait for it (or
  # fall back to cage on the seat) instead of detecting once and launching with
  # no DISPLAY — that is why the kiosk only appeared when started by hand.
  local waited=0
  while true; do
    detect_session || true
    if [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]]; then break; fi
    if [[ -n "$SESS_USER" && "$SESS_USER" != "root" ]]; then break; fi
    if [[ "$waited" -ge 120 ]] && command -v cage >/dev/null 2>&1; then break; fi
    if [[ "$waited" -eq 0 ]]; then
      log "kiosk: waiting for a graphical session…"
    fi
    sleep 3
    waited=$((waited + 3))
  done
  drop_to_session --supervise
  log "kiosk: session user=${SESS_USER:-$(id -un)} display=${SESS_DISPLAY:-${WAYLAND_DISPLAY:-none}}"
  resolve_browser || { log "kiosk: no browser found (install chromium)"; exit 1; }
  start_proxy
  trap 'stop_browser; stop_proxy' EXIT INT TERM
  local last_output="" last_windowed="" state cur win ids conn desired
  while true; do
    state="$(kiosk_state)"
    IFS='|' read -r cur win ids conn <<< "$state"
    if [[ -z "$ids" ]]; then
      sleep 2
      continue
    fi
    if [[ -n "$cur" ]]; then
      desired="$cur"
    else
      desired="${ids%%,*}"
    fi
    if [[ -z "${BROWSER_PID:-}" ]] || ! kill -0 "$BROWSER_PID" 2>/dev/null; then
      launch_browser "$desired" "$win" "$conn"
      last_output="$desired"; last_windowed="$win"
    elif [[ "$desired" != "$last_output" ]]; then
      stop_browser
      launch_browser "$desired" "$win" "$conn"
      last_output="$desired"; last_windowed="$win"
    elif [[ "$win" != "$last_windowed" ]]; then
      if ! set_windowed_os "$win"; then
        stop_browser
        launch_browser "$desired" "$win" "$conn"
      fi
      last_windowed="$win"
    fi
    # Keep the TLS terminator alive.
    if [[ "$HTTPS_ENABLED" == "1" && "$HTTPS_READY" == "1" ]] && ! kill -0 "${PROXY_PID:-0}" 2>/dev/null; then
      start_proxy
    fi
    sleep 2
  done
}

once() {
  drop_to_session --once
  resolve_browser || { log "kiosk: no browser found (install chromium)"; exit 1; }
  start_proxy
  local state cur win ids conn desired
  state="$(kiosk_state)"
  IFS='|' read -r cur win ids conn <<< "$state"
  if [[ -z "$ids" ]]; then
    log "kiosk: the node has no display configured yet (start it once so it syncs the blueprint displays)"
    stop_proxy
    exit 1
  fi
  desired="${cur:-${ids%%,*}}"
  launch_browser "$desired" "$win" "$conn"
  log "kiosk: launched (Ctrl-C to stop; run ./kiosk.sh --install for autostart)"
  trap 'stop_browser; stop_proxy' EXIT INT TERM
  wait "$BROWSER_PID" 2>/dev/null || true
  stop_proxy
}

# --- install / uninstall / status -------------------------------------------

write_unit() {
  local exec
  exec="$(command -v bash) $ROOT/kiosk.sh --supervise"
  sudo tee "$UNIT_PATH" >/dev/null <<EOF
[Unit]
Description=ANX kiosk display (blueprint web UI)
After=multi-user.target graphical.target docker.service
Wants=docker.service
# Keep restarting even if the browser/session is not ready yet at boot.
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=$exec
Restart=always
RestartSec=3
# The supervisor drops to the graphical session user for the browser.

[Install]
WantedBy=multi-user.target
EOF
}

install_kiosk() {
  log "==> Kiosk display install"
  ensure_state_dir || log "  WARN: cannot create $STATE_DIR"
  ensure_deps || log "  WARN: some kiosk dependencies are missing"
  if gen_certs; then
    trust_ca || log "  WARN: could not add the kiosk CA to the OS trust store"
  fi
  # The supervisor runs as the graphical session user; let it write the browser
  # profile and read the certs even when that user differs from the installer.
  detect_session || true
  if [[ -n "$SESS_USER" && "$SESS_USER" != "$(id -un)" ]]; then
    sudo chown -R "$SESS_USER" "$STATE_DIR" 2>/dev/null || true
  fi
  write_proxy
  write_unit
  sudo systemctl daemon-reload
  sudo systemctl enable "$UNIT_NAME" >/dev/null 2>&1 || true
  sudo systemctl restart "$UNIT_NAME" || log "  WARN: could not start $UNIT_NAME"
  log "  kiosk supervisor: $(systemctl is-active "$UNIT_NAME" 2>/dev/null || echo unknown)"
  sleep 3
  if ! verify_kiosk; then
    # The cert/CA or the HTTPS proxy is broken (expired cert, missing CA after
    # an OS update, stale proxy). Regenerate and restart once, then re-check.
    log "  kiosk verification failed; regenerating the certificate and restarting"
    rm -rf "$CERT_DIR"
    gen_certs && trust_ca || log "  WARN: could not regenerate the kiosk CA"
    sudo systemctl restart "$UNIT_NAME" || true
    sleep 3
    verify_kiosk || log "  WARN: kiosk still failing (see ./kiosk.sh --status)"
  fi
  log "  the UI opens full-screen on the display the blueprint selects"
}

uninstall_kiosk() {
  log "==> Kiosk display uninstall"
  sudo systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
  sudo rm -f "$UNIT_PATH"
  sudo systemctl daemon-reload >/dev/null 2>&1 || true
  untrust_ca || true
  log "  removed $UNIT_NAME and the trusted CA"
}

status_kiosk() {
  local en ac
  en="$(systemctl is-enabled "$UNIT_NAME" 2>/dev/null || true)"; en="${en:-not-installed}"
  ac="$(systemctl is-active "$UNIT_NAME" 2>/dev/null || true)"; ac="${ac:-inactive}"
  log "unit:    ${en} / ${ac}"
  log "browser: ${BROWSER:-$(resolve_browser && echo "$BROWSER" || echo none)}"
  log "https:   $([[ "$HTTPS_ENABLED" == "1" ]] && echo "enabled on 127.0.0.1:${HTTPS_PORT}" || echo disabled)"
  log "node:    $(kiosk_state)"
}

# Check the installed kiosk end to end: unit, CA trust, HTTPS reachability,
# node display config, and a running browser. Returns non-zero on a hard
# failure (unit inactive / HTTPS unreachable / no display).
verify_kiosk() {
  local ok=0 state cur win ids conn
  log "==> Kiosk verify"
  if systemctl is-active --quiet "$UNIT_NAME" 2>/dev/null; then
    log "  ok   unit active"
  else
    log "  FAIL unit inactive (journalctl -u $UNIT_NAME -n 40)"
    ok=1
  fi
  if systemctl is-enabled --quiet "$UNIT_NAME" 2>/dev/null; then
    log "  ok   unit enabled (starts at boot)"
  else
    log "  WARN unit not enabled (systemctl enable $UNIT_NAME)"
  fi
  if [[ -f /usr/local/share/ca-certificates/anx-kiosk.crt ]]; then
    log "  ok   CA in the system trust store"
  else
    log "  WARN CA not in the system trust store (HTTPS may warn)"
  fi
  if [[ "$HTTPS_ENABLED" == "1" ]]; then
    if curl -fsS --max-time 3 --cacert "$CERT_DIR/ca.crt" "https://127.0.0.1:${HTTPS_PORT}/health" >/dev/null 2>&1; then
      log "  ok   kiosk HTTPS reachable (https://127.0.0.1:${HTTPS_PORT})"
    else
      log "  FAIL kiosk HTTPS not reachable (https://127.0.0.1:${HTTPS_PORT})"
      ok=1
    fi
  fi
  state="$(kiosk_state)"
  IFS='|' read -r cur win ids conn <<< "$state"
  if [[ -n "$ids" ]]; then
    log "  ok   node display: ${cur:-${ids%%,*}} (${conn:-?})"
  else
    # The supervisor waits for the blueprint `displays` sync; a missing display
    # is a warning, not a hard failure (the kiosk is optional).
    log "  WARN node has no display configured yet (blueprint displays / config sync)"
  fi
  if pgrep -f "kiosk/" >/dev/null 2>&1; then
    log "  ok   browser running"
  else
    log "  WARN browser not running (journalctl -u $UNIT_NAME -n 40)"
  fi
  return "$ok"
}

case "${1:---once}" in
  --install)   install_kiosk ;;
  --uninstall) uninstall_kiosk ;;
  --supervise) supervise ;;
  --once)      once ;;
  --status)    status_kiosk ;;
  --verify)    verify_kiosk ;;
  -h|--help)
    sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'
    ;;
  *)
    log "Unknown argument: $1 (try ./kiosk.sh --help)"
    exit 1
    ;;
esac
