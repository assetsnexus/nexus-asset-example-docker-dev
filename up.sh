#!/usr/bin/env bash
# OEM shippable edge: secrets, Mosquitto, asset node. Stops at "waiting for pairing".
#   ./up.sh      start and wait until every service is up
#   ./up.sh -r   docker compose down (containers and networks only), then start
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

# shellcheck source=require-docker.sh
source "${ROOT}/require-docker.sh"

RECREATE=0
KIOSK_RECONFIGURE=0
NODERED_RECONFIGURE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -r|--recreate)
      RECREATE=1
      shift
      ;;
    -K|--reconfigure|-k)
      KIOSK_RECONFIGURE=1
      shift
      ;;
    -N|--nodered)
      NODERED_RECONFIGURE=1
      shift
      ;;
    -h|--help)
      echo "Usage: ./up.sh [-r] [-K] [-N]"
      echo "  -r, --recreate     Remove containers and networks (docker compose down), then start."
      echo "                     Bind-mounted ./data and ./volumes are kept."
      echo "  -K, --reconfigure  Re-ask the kiosk-display question (current value is the default)."
      echo "  -N, --nodered      Re-ask the Node-RED question (container / native / disabled)."
      exit 0
      ;;
    *)
      echo "Unknown argument: $1 (try ./up.sh -h)" >&2
      exit 1
      ;;
  esac
done

if [[ ! -f .env ]]; then
  cp .env.example .env
  echo "  created .env from .env.example"
fi

ensure_profile() {
  local add="$1"
  local cur
  cur="$(grep -E '^COMPOSE_PROFILES=' .env | head -1 | cut -d= -f2- || true)"
  if echo ",${cur}," | grep -q ",${add},"; then
    return
  fi
  if [[ -z "$cur" ]]; then
    cur="$add"
  else
    cur="${cur},${add}"
  fi
  if grep -qE '^COMPOSE_PROFILES=' .env; then
    sed -i "s|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES=${cur}|" .env
  else
    echo "COMPOSE_PROFILES=${cur}" >> .env
  fi
  echo "  COMPOSE_PROFILES=${cur}"
}

# Single-asset edge and on-device inference. The MQTT broker / Node-RED
# profiles are decided by ask_nodered() below (the broker may be needed even
# when Node-RED is disabled, e.g. the cluster hub's MQTT telemetry rail).
ensure_profile registry-db
ensure_profile inference

set_if_empty() {
  local key="$1"
  local val="$2"
  if grep -qE "^${key}=$" .env 2>/dev/null || ! grep -qE "^${key}=" .env 2>/dev/null; then
    if grep -qE "^${key}=" .env 2>/dev/null; then
      sed -i "s|^${key}=.*|${key}=${val}|" .env
    else
      echo "${key}=${val}" >> .env
    fi
  fi
}

# Set a key unconditionally (used for the kiosk answer, which may be re-asked).
set_env() {
  local key="$1"
  local val="$2"
  if grep -qE "^${key}=" .env 2>/dev/null; then
    sed -i "s|^${key}=.*|${key}=${val}|" .env
  else
    echo "${key}=${val}" >> .env
  fi
}

# Append a compose file to COMPOSE_FILE unless it is already listed.
append_compose_file() {
  local add="$1"
  local cur
  cur="$(grep -E '^COMPOSE_FILE=' .env | head -1 | cut -d= -f2- || true)"
  case ":${cur}:" in
    *":${add}:"*) return ;;
  esac
  if [[ -z "$cur" ]]; then
    cur="$add"
  else
    cur="${cur}:${add}"
  fi
  if grep -qE '^COMPOSE_FILE=' .env; then
    sed -i "s|^COMPOSE_FILE=.*|COMPOSE_FILE=${cur}|" .env
  else
    echo "COMPOSE_FILE=${cur}" >> .env
  fi
  echo "  COMPOSE_FILE=${cur}"
}

# The tokio_modbus RTU codec logs one WARN per undecodable byte. A wrong port /
# baud / auto-reporting device on the bus can emit hundreds per second, which
# fills the node's 2k log ring and hides the real errors. Append the directive
# to an existing RUST_LOG (compose default already carries it for fresh .env).
ensure_rust_log_quiet() {
  local directive='tokio_modbus::codec::rtu=error' cur
  grep -qE '^RUST_LOG=' .env || return 0
  cur="$(grep -E '^RUST_LOG=' .env | head -1 | cut -d= -f2- || true)"
  case ",${cur}," in
    *",${directive},"*) return 0 ;;
  esac
  if [[ -z "$cur" ]]; then
    sed -i "s|^RUST_LOG=.*|RUST_LOG=${directive}|" .env
    echo "  RUST_LOG=${directive}"
  else
    sed -i "s|^RUST_LOG=.*|RUST_LOG=${cur},${directive}|" .env
    echo "  RUST_LOG=${cur},${directive}"
  fi
}

# Summarise the serial adapters the blueprint expects versus what is present.
# ttyACM numbering is not stable, so a missing/garbled bus is usually solved by
# assigning its /dev/serial/by-id/... path in the portal bus setup wizard.
serial_preflight() {
  [[ -f data/config/hardware-io.json ]] || return 0
  python3 - data/config/hardware-io.json <<'PY' || true
import glob, json, os, sys
try:
    doc = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit(0)
reqs = doc.get("deviceRequirements") or doc.get("device_requirements") or []
expected = []
for r in reqs:
    if not isinstance(r, dict):
        continue
    if r.get("kind") == "usb-serial" and r.get("consumer") in ("node", "service"):
        dev = (r.get("match") or {}).get("device")
        if dev:
            expected.append((str(r.get("id") or dev), dev))
if not expected:
    raise SystemExit(0)
present = sorted(glob.glob("/dev/ttyACM*") + glob.glob("/dev/ttyUSB*"))
by_id = sorted(glob.glob("/dev/serial/by-id/*"))
print("  serial adapters present: " + (", ".join(present) if present else "none"))
for p in present:
    stable = [b for b in by_id if os.path.realpath(b) == os.path.realpath(p)]
    if stable:
        print(f"    {p} -> {stable[0]}")
missing = [f"{i} ({d})" for i, d in expected if not os.path.exists(d)]
if missing:
    print("  WARN: blueprint expects serial adapter(s) not present on this host:", file=sys.stderr)
    for m in missing:
        print(f"        - {m}", file=sys.stderr)
    print("        Plug the adapter in, or assign its /dev/serial/by-id/... path in the portal", file=sys.stderr)
    print("        bus setup wizard (ttyACM numbering swaps across reboots), then re-run ./up.sh.", file=sys.stderr)
PY
}

# Drop a compose file from COMPOSE_FILE (a stale generated override must not
# keep referencing devices from a previous host / unplugged hardware).
remove_compose_file() {
  local drop="$1" cur new
  cur="$(grep -E '^COMPOSE_FILE=' .env | head -1 | cut -d= -f2- || true)"
  [[ -z "$cur" ]] && return 0
  new="$(printf '%s' "$cur" | awk -v d="$drop" -F: '{
    n=0; out=""
    for (i=1; i<=NF; i++) {
      if ($i == "" || $i == d) continue
      out = (n++ ? out ":" : "") $i
    }
    print out
  }')"
  if [[ "$new" != "$cur" ]]; then
    if [[ -z "$new" ]]; then
      # Let compose fall back to its default docker-compose.yml discovery.
      sed -i '/^COMPOSE_FILE=/d' .env
    else
      sed -i "s|^COMPOSE_FILE=.*|COMPOSE_FILE=${new}|" .env
    fi
    echo "  COMPOSE_FILE=${new:-<default>} (dropped ${drop})"
  fi
}

# Host publishes only. Containers still listen on 8428 and 1880.
# 8428 and 1880 are often already taken on a robot.
if grep -qE '^VICTORIAMETRICS_PORT=8428$' .env; then
  sed -i 's|^VICTORIAMETRICS_PORT=8428$|VICTORIAMETRICS_PORT=38428|' .env
  echo "  VICTORIAMETRICS_PORT=38428 (host 8428 is left for whatever already holds it)"
fi
if grep -qE '^NODERED_PORT=1880$' .env; then
  sed -i 's|^NODERED_PORT=1880$|NODERED_PORT=31880|' .env
  echo "  NODERED_PORT=31880 (host 1880 is left for whatever already holds it)"
fi
if grep -qE '^NODERED_IO_PORT=1881$' .env; then
  sed -i 's|^NODERED_IO_PORT=1881$|NODERED_IO_PORT=31881|' .env
  echo "  NODERED_IO_PORT=31881 (host 1881 is left for whatever already holds it)"
fi

set_if_empty SINGLE_ASSET_MODE true
set_if_empty SINGLE_ASSET_DIR asset-local
set_if_empty OPERATION_MODE single_asset
set_if_empty COMPOSE_FILE "docker-compose.yml:docker-compose.inference.yml"
ensure_rust_log_quiet

# Drop a profile from COMPOSE_PROFILES (used when Node-RED is disabled).
remove_profile() {
  local drop="$1" cur new
  cur="$(grep -E '^COMPOSE_PROFILES=' .env | head -1 | cut -d= -f2- || true)"
  [[ -z "$cur" ]] && return 0
  new="$(printf '%s' "$cur" | awk -v d="$drop" -F, '{
    n=0; out=""
    for (i=1; i<=NF; i++) {
      if ($i == "" || $i == d) continue
      out = (n++ ? out "," : "") $i
    }
    print out
  }')"
  if [[ "$new" != "$cur" ]]; then
    if [[ -z "$new" ]]; then
      sed -i '/^COMPOSE_PROFILES=/d' .env
    else
      sed -i "s|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES=${new}|" .env
    fi
    echo "  COMPOSE_PROFILES=${new:-<default>} (dropped ${drop})"
  fi
}

# True when the synced blueprint has an MQTT binding (the node needs the broker
# even when Node-RED is disabled).
blueprint_uses_mqtt() {
  [[ -f data/config/component_protocol_bindings.json ]] || return 1
  grep -q '"protocolFamily"[[:space:]]*:[[:space:]]*"mqtt' data/config/component_protocol_bindings.json 2>/dev/null
}

# Copy the Grid Relais flow into a native Node-RED userDir. The flow is the
# bootstrap copy; the blueprint's `node_red` slot remains the source of truth.
copy_native_flows() {
  local src="${ROOT}/flows/grid-relais.json"
  local dir="${HOME}/.node-red"
  local port
  if [[ ! -f "$src" ]]; then
    echo "  WARN: ${src} not found; import the flow manually" >&2
    return 0
  fi
  mkdir -p "$dir"
  if [[ -f "$dir/flows.json" ]]; then
    cp "$dir/flows.json" "$dir/flows.json.bak.$(date +%s)"
    echo "  backed up ~/.node-red/flows.json"
  fi
  port="$(grep -E '^MQTT_TLS_PORT=' .env 2>/dev/null | head -1 | cut -d= -f2- || true)"
  port="${port:-28883}"
  # Native Node-RED runs on the host: reach the compose broker on its host
  # port and use the host CA path instead of the container /certs path.
  sed -e 's|"broker": "$(MQTT_BROKER_HOST)"|"broker": "127.0.0.1"|' \
      -e "s|\"port\": \"\$(MQTT_BROKER_PORT)\"|\"port\": \"${port}\"|" \
      -e "s|\"ca\": \"/certs/ca.crt\"|\"ca\": \"${ROOT}/data/mqtt/certs/ca.crt\"|" \
      "$src" > "$dir/flows.json"
  echo "  wrote ~/.node-red/flows.json (broker 127.0.0.1:${port}); restart the native Node-RED to load it"
  echo "  set MQTT_USERNAME/MQTT_PASSWORD in the native Node-RED environment (or the flow broker node)"
}

# Ask once whether this host should run Node-RED, and in which mode. The
# answer is remembered in .env; `./up.sh -N` re-asks with the current value as
# the default. Modes:
#   container — compose `nodered` service (oem profile), broker on mqtt:8883
#   native    — an already-running Node-RED on 127.0.0.1:1880
#   disabled  — no Node-RED; the broker still runs when the blueprint uses MQTT
ask_nodered() {
  local cur def ans mode native copy
  cur="$(grep -E '^ANX_NODERED_ENABLED=' .env 2>/dev/null | head -1 | cut -d= -f2- || true)"
  def="false"
  [[ "$cur" == "true" ]] && def="true"
  if [[ -z "$cur" || "$NODERED_RECONFIGURE" -eq 1 ]]; then
    if [[ -t 0 ]]; then
      read -r -p "Enable Node-RED on this host (grid relay / OEM flows)? [${def}] " ans || true
      ans="${ans:-$def}"
      case "$ans" in
        y|Y|yes|YES|true|1) ans=true ;;
        *) ans=false ;;
      esac
      set_env ANX_NODERED_ENABLED "$ans"
      cur="$ans"
    elif [[ -z "$cur" ]]; then
      set_env ANX_NODERED_ENABLED false
      cur=false
    fi
  fi

  if [[ "$cur" != "true" ]]; then
    set_env ANX_NODERED_MODE ""
    set_env ANX_NODERED_ADMIN_URL ""
    set_env ANX_NODERED_ADMIN_ALLOW ""
    set_env ANX_NODERED_COPY_FLOWS false
    remove_profile oem
    if blueprint_uses_mqtt; then
      ensure_profile mqtt
    else
      remove_profile mqtt
    fi
    return
  fi

  native=0
  if curl -fsS --max-time 2 http://127.0.0.1:1880/settings >/dev/null 2>&1; then
    native=1
  fi
  mode="$(grep -E '^ANX_NODERED_MODE=' .env 2>/dev/null | head -1 | cut -d= -f2- || true)"
  if [[ -z "$mode" || "$NODERED_RECONFIGURE" -eq 1 ]]; then
    if [[ -t 0 ]]; then
      if [[ "$native" -eq 1 ]]; then
        read -r -p "A native Node-RED answers on 127.0.0.1:1880. Use it instead of the local container? [Y/n] " ans || true
        case "${ans:-y}" in
          n|N|no|NO) mode=container ;;
          *) mode=native ;;
        esac
      else
        read -r -p "Node-RED mode: container (compose service) or native (already running on 127.0.0.1:1880)? [container] " ans || true
        case "${ans:-container}" in
          native|NATIVE|n|N) mode=native ;;
          *) mode=container ;;
        esac
      fi
      set_env ANX_NODERED_MODE "$mode"
    else
      mode="${mode:-container}"
      set_env ANX_NODERED_MODE "$mode"
    fi
  fi

  if [[ "$mode" == "native" ]]; then
    # The node container reaches the host loopback via host.docker.internal;
    # the allowlist keeps the admin API from accepting arbitrary remote hosts.
    set_env ANX_NODERED_ADMIN_URL "http://host.docker.internal:1880"
    set_env ANX_NODERED_ADMIN_ALLOW "host.docker.internal,nodered"
    ensure_profile mqtt
    remove_profile oem
    copy="$(grep -E '^ANX_NODERED_COPY_FLOWS=' .env 2>/dev/null | head -1 | cut -d= -f2- || true)"
    if [[ -z "$copy" || "$NODERED_RECONFIGURE" -eq 1 ]]; then
      if [[ -t 0 ]]; then
        read -r -p "Copy the Grid Relais flow into ~/.node-red/flows.json (backup first)? [Y/n] " ans || true
        case "${ans:-y}" in
          n|N|no|NO) copy=false ;;
          *) copy=true ;;
        esac
      else
        copy="${copy:-false}"
      fi
      set_env ANX_NODERED_COPY_FLOWS "$copy"
    fi
    if [[ "$copy" == "true" ]]; then
      copy_native_flows
    fi
  else
    ensure_profile oem
    set_env ANX_NODERED_ADMIN_URL "http://nodered:1880"
    set_env ANX_NODERED_ADMIN_ALLOW "host.docker.internal,nodered"
    set_env ANX_NODERED_COPY_FLOWS false
    set_env MQTT_BROKER_HOST "mqtt"
    set_env MQTT_BROKER_PORT "8883"
  fi
}

# Ask once whether this host should show the blueprint UI full-screen. The
# answer is remembered in .env; `./up.sh -K` re-asks with the current value as
# the default. When enabled, the node is told not to spawn a browser itself and
# the host supervisor is installed after the stack is up.
ask_kiosk() {
  local cur def ans
  cur="$(grep -E '^ANX_KIOSK_ENABLED=' .env 2>/dev/null | head -1 | cut -d= -f2- || true)"
  def="false"
  [[ "$cur" == "true" ]] && def="true"
  if [[ -z "$cur" || "$KIOSK_RECONFIGURE" -eq 1 ]]; then
    if [[ -t 0 ]]; then
      read -r -p "Enable the kiosk display (full-screen blueprint UI on this host)? [${def}] " ans || true
      ans="${ans:-$def}"
      case "$ans" in
        y|Y|yes|YES|true|1) ans=true ;;
        *) ans=false ;;
      esac
      set_env ANX_KIOSK_ENABLED "$ans"
      cur="$ans"
    elif [[ -z "$cur" ]]; then
      set_env ANX_KIOSK_ENABLED false
      cur=false
    fi
  fi
  if [[ "$cur" == "true" ]]; then
    set_env ANX_KIOSK_HOST_LAUNCH 1
  else
    set_env ANX_KIOSK_HOST_LAUNCH ""
  fi
}

# Install/refresh the host supervisor once the stack is healthy.
install_kiosk_if_enabled() {
  local cur
  cur="$(grep -E '^ANX_KIOSK_ENABLED=' .env 2>/dev/null | head -1 | cut -d= -f2- || true)"
  if [[ "$cur" == "true" ]]; then
    ./kiosk.sh --install || echo "WARN: kiosk install failed (run ./kiosk.sh --install to see why)" >&2
  fi
}

# Ask the kiosk and Node-RED questions before the stack starts so the node
# container boots with the right env (host-launch mode, Node-RED admin URL).
ask_kiosk
ask_nodered

# Mount only the devices the blueprint named (cameras, i2c, spi, gpiochip). The
# node writes the synced hardware_io config to data/config/hardware-io.json.
#
# The override is regenerated on every run and mounts only nodes that exist on
# THIS host. A device path that is absent (e.g. a gpiochip that only exists in
# sysfs with no /dev node, or a camera that is currently unplugged) makes
# Docker refuse to start the whole container, so the generator auto-detects and
# skips it. Re-run ./up.sh after changing hardware.
DEVICES_OVERRIDE=docker-compose.devices.yml
rm -f "$DEVICES_OVERRIDE"
if [[ -f data/config/hardware-io.json ]]; then
  if ! ./generate-device-override.sh data/config/hardware-io.json "$DEVICES_OVERRIDE"; then
    echo "WARN: could not generate $DEVICES_OVERRIDE — starting without extra devices." >&2
    rm -f "$DEVICES_OVERRIDE"
  fi
else
  echo "WARN: data/config/hardware-io.json not found — cameras/i2c/spi/gpiochip are not mounted." >&2
  echo "      Generating a host-detected override (rfkill only for now); start the node once" >&2
  echo "      so it syncs hardware_io, then re-run ./up.sh." >&2
  ./generate-device-override.sh - "$DEVICES_OVERRIDE" || rm -f "$DEVICES_OVERRIDE"
fi
if [[ -f "$DEVICES_OVERRIDE" ]]; then
  append_compose_file "$DEVICES_OVERRIDE"
else
  remove_compose_file "$DEVICES_OVERRIDE"
fi
serial_preflight

require_docker
./prepare.sh

if [[ "$RECREATE" -eq 1 ]]; then
  echo "==> Recreate: docker compose down (containers and networks only)"
  "$DOCKER" compose down
fi

dump_bad_logs() {
  local svc status
  while IFS=$'\t' read -r svc status; do
    [[ -z "$svc" ]] && continue
    case "$status" in
      Up*)
        [[ "$status" == *unhealthy* ]] || continue
        ;;
      "Exited (0)"*)
        continue
        ;;
    esac
    echo "----- logs: ${svc} (${status}) -----" >&2
    "$DOCKER" compose logs --tail 40 "$svc" >&2 || true
  done < <("$DOCKER" compose ps -a --format $'{{.Service}}\t{{.Status}}')
}

check_stack() {
  local svc status failed=0
  declare -A seen=()
  while IFS=$'\t' read -r svc status; do
    [[ -z "$svc" ]] && continue
    seen["$svc"]=1
    case "$status" in
      Up*)
        if [[ "$status" == *unhealthy* ]]; then
          echo "FAIL ${svc}: ${status}" >&2
          failed=1
        else
          echo "  ok ${svc}: ${status}"
        fi
        ;;
      "Exited (0)"*)
        echo "  ok ${svc}: ${status}"
        ;;
      *)
        echo "FAIL ${svc}: ${status}" >&2
        failed=1
        ;;
    esac
  done < <("$DOCKER" compose ps -a --format $'{{.Service}}\t{{.Status}}')

  while IFS= read -r svc; do
    [[ -z "$svc" ]] && continue
    if [[ -z "${seen[$svc]:-}" ]]; then
      echo "FAIL ${svc}: not created" >&2
      failed=1
    fi
  done < <("$DOCKER" compose config --services)

  [[ "$failed" -eq 0 ]]
}

echo "==> Starting stack"
# Pull every image in the active profiles (node, inference, bridge, mqtt, ...).
# Pulling only named services left the node image stale on the Pi. `--ignore-buildable`
# skips any locally-built service; `--ignore-pull-failures` keeps the stack startable
# when one image is temporarily unavailable (a stale local copy is used instead), but
# compose reports each failure. `up -d --wait` below still fails if a required image
# is missing entirely.
"$DOCKER" compose pull --ignore-buildable --ignore-pull-failures \
  || echo "  WARN: image pull reported failures; using local copies where present" >&2
# prepare.sh regenerates data/mqtt/passwd and the broker's .env password on every
# run. A broker that started before the passwd existed — or with an older
# MQTT_PASSWORD — only reads the file at startup and stays unhealthy forever.
# Recreate it when it is not healthy so it picks up the current passwd/certs.
mqtt_status="$("$DOCKER" compose ps mqtt --format '{{.Status}}' 2>/dev/null || true)"
if [[ -n "$mqtt_status" && "$mqtt_status" != *"(healthy)"* ]]; then
  echo "  recreating mqtt (status: ${mqtt_status})"
  "$DOCKER" compose up -d --force-recreate --no-deps mqtt >/dev/null 2>&1 || true
fi
# Redis 7 AOF corruption after an unclean Pi shutdown leaves the container
# unhealthy with "Bad file format reading the append only file". Back up the
# AOF dir and run redis-check-aof --fix; if that fails, move the AOF aside so
# Redis starts fresh (the node rebuilds its state).
repair_redis_aof() {
  local dir="volumes/redis/appendonlydir" manifest backup
  [[ -d "$dir" ]] || return 0
  manifest="$(find "$dir" -maxdepth 1 -name '*.manifest' | head -1 || true)"
  [[ -n "$manifest" ]] || return 0
  backup="${dir}.bak.$(date +%s)"
  echo "  redis AOF repair: backing up ${dir} -> ${backup}"
  cp -a "$dir" "$backup" || return 1
  if "$DOCKER" run --rm -v "$PWD/volumes/redis:/data" redis:7-alpine \
      redis-check-aof --fix "/data/appendonlydir/$(basename "$manifest")" >/tmp/anx-redis-aof-fix.log 2>&1; then
    echo "  redis AOF repaired (backup: ${backup})"
    return 0
  fi
  echo "  WARN: redis-check-aof --fix failed; moving the AOF aside so Redis starts fresh" >&2
  echo "        (backup: ${backup}; recent Redis state is lost, the node rebuilds it)" >&2
  mv "$dir" "${dir}.corrupt.$(date +%s)" || return 1
  return 0
}
# Redis reads REDIS_PASSWORD only at start. A .env password change (or a stale
# container from before prepare.sh wrote the password) leaves it unhealthy and
# blocks the node/inference. Recreate it when it is not healthy. A corrupted
# AOF (unclean Pi shutdown) is repaired first, with a backup.
redis_status="$("$DOCKER" compose ps redis --format '{{.Status}}' 2>/dev/null || true)"
if [[ -n "$redis_status" && "$redis_status" != *"(healthy)"* ]]; then
  echo "  recreating redis (status: ${redis_status})"
  "$DOCKER" compose stop redis >/dev/null 2>&1 || true
  repair_redis_aof
  "$DOCKER" compose up -d --force-recreate --no-deps redis >/dev/null 2>&1 || true
fi
if [[ "$(cat /proc/sys/vm/overcommit_memory 2>/dev/null || echo 0)" != "1" ]]; then
  echo "  WARN: vm.overcommit_memory is not 1; Redis background saves may fail." >&2
  echo "        Run: sudo sysctl vm.overcommit_memory=1  (persist in /etc/sysctl.conf)" >&2
fi
if ! "$DOCKER" compose up -d --wait --wait-timeout 180; then
  # `--wait` treats a one-shot init container that exits 0 (e.g. minio-init) as
  # "not running". Fall back to the service check: if every long-running
  # service is up/healthy, the stack is fine.
  echo "Compose --wait did not settle; checking the long-running services..." >&2
  "$DOCKER" compose ps -a >&2 || true
  if ! check_stack; then
    echo "One or more services are not up." >&2
    dump_bad_logs
    install_kiosk_if_enabled
    exit 1
  fi
fi

# Install/refresh the host kiosk supervisor before the stack check: the
# supervisor waits for the node, so it is useful even if a service is still
# settling (and a stack check failure must not skip the kiosk install).
install_kiosk_if_enabled

if ! check_stack; then
  echo "One or more services are not up." >&2
  dump_bad_logs
  exit 1
fi

# Start the host-side kiosk browser if the blueprint configured a display. The
# node container has no browser/X11, so the browser runs on the host.
# (installed above, before the stack check)

# True when the node reports the asset is already paired/registered.
asset_paired() {
  local port
  port="$(grep -E '^INTERNAL_PORT=' .env 2>/dev/null | head -1 | cut -d= -f2- || true)"
  port="${port:-28481}"
  curl -fsS --max-time 3 "http://127.0.0.1:${port}/kiosk/pairing/status" 2>/dev/null \
    | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("0")
    raise SystemExit
print("1" if d.get("paired") else "0")' 2>/dev/null || echo 0
}

echo ""
if [[ "$(asset_paired)" == "1" ]]; then
  echo "Edge node is up. This asset is already registered and paired."
  echo "No pairing step is needed."
else
  echo "Edge node is up. Services are running and waiting for pairing."
  echo "Next, on this machine: start the robot sidecar (../asset-demo-pirobot-sidecar/up.sh)."
  echo "Then pair with any one method: 1 manual ZIP, 2 USB, 3 Bluetooth, 4 pairing link."
  echo "Pairing link (token and registry public HTTPS origin from the portal, not the registry listen port):"
  echo "  ./pair.sh '<pairing-link-or-token>'"
  echo "  # or manually (the REST API is HTTPS; -k skips the self-signed loopback cert):"
  echo "  curl -k -sS -X POST https://127.0.0.1:\${SERVER_PORT:-28480}/command/anx.asset.pairing.redeem \\"
  echo "    -H 'content-type: application/json' \\"
  echo "    -d '{\"command\":\"anx.asset.pairing.redeem\",\"payload\":{\"url\":\"https://REGISTRY_URL/api/public/asset-pairing/redeem\",\"token\":\"TOKEN\",\"role\":\"primary\"}}'"
  echo "  Optional, private registry CA (file on the host: data/certs/registry-ca.crt):"
  echo "    add \"caFile\":\"/app/local_data/certs/registry-ca.crt\" to payload"
  echo "  Or skip TLS verification: add \"ignoreSslErrors\":true to payload"
fi
