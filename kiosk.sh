#!/usr/bin/env bash
# Host-side kiosk launcher.
#
# The asset node container serves the blueprint web UI at /kiosk/<output>; this
# script opens it full-screen on the host display. The node image has no browser
# or X11, so the browser runs on the host (which owns the display).
#
# Reads data/config/displays.json (synced from the blueprint, or overwritten by
# the operator). Honours strategy `main` / `smallest` / `mirror`.
#
#   ./kiosk.sh            launch the configured output
#   ./kiosk.sh <output>   launch a specific output id
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

PORT="${INTERNAL_PORT:-28481}"
if [[ -f .env ]]; then
  PORT="$(grep -E '^INTERNAL_PORT=' .env | head -1 | cut -d= -f2- || true)"
  PORT="${PORT:-28481}"
fi

CONFIG="data/config/displays.json"
if [[ ! -f "$CONFIG" ]]; then
  echo "No $CONFIG yet — start the node once so it syncs the blueprint displays." >&2
  exit 1
fi

# Pick the output id(s) from the config.
OUTPUTS="$(python3 - "$CONFIG" "${1:-}" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
want = sys.argv[2] if len(sys.argv) > 2 else ""
outputs = [o for o in (doc.get("outputs") or []) if o.get("mode") != "external"]
strategy = doc.get("strategy") or "smallest"
main = doc.get("main")
if want:
    print(want)
elif strategy == "mirror":
    print(" ".join(o.get("id", "") for o in outputs if o.get("id")))
elif strategy == "main" and main:
    print(main)
elif outputs:
    print(outputs[0].get("id"))
PY
)"
if [[ -z "${OUTPUTS// /}" ]]; then
  echo "No display output configured in $CONFIG" >&2
  exit 1
fi

BROWSER="${ANX_KIOSK_BROWSER:-}"
if [[ -z "$BROWSER" ]]; then
  for b in chromium chromium-browser google-chrome google-chrome-stable; do
    if command -v "$b" >/dev/null 2>&1; then BROWSER="$b"; break; fi
  done
fi
if [[ -z "$BROWSER" ]]; then
  echo "No browser found (install chromium or google-chrome)." >&2
  exit 1
fi

for OUTPUT in $OUTPUTS; do
  URL="http://127.0.0.1:${PORT}/kiosk/${OUTPUT}"
  pkill -f "kiosk/${OUTPUT}" 2>/dev/null || true
  if command -v cage >/dev/null 2>&1; then
    setsid nohup cage -- "$BROWSER" --kiosk --start-fullscreen "$URL" >/dev/null 2>&1 < /dev/null &
  else
    setsid nohup "$BROWSER" --kiosk --start-fullscreen "$URL" >/dev/null 2>&1 < /dev/null &
  fi
  echo "Kiosk UI: $URL ($BROWSER)"
done
