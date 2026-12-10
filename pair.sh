#!/usr/bin/env bash
# Pair this asset with the registry/region.
#
#   ./pair.sh '<pairing-link-or-token>'
#   ./pair.sh                 # prompts for the link/token
#
# The node's REST API is HTTPS on SERVER_PORT (default 28480) with a
# self-signed loopback certificate, so the request uses -k (loopback only).
# A pairing link is the registry redeem URL with the token, e.g.
#   https://1.west.eu.region.sandbox.assetsnexus.org/api/public/asset-pairing/redeem?token=XYZ
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

PORT="${SERVER_PORT:-28480}"
if [[ -f .env ]]; then
  p="$(grep -E '^SERVER_PORT=' .env | head -1 | cut -d= -f2- || true)"
  PORT="${p:-$PORT}"
fi

input="${1:-}"
if [[ -z "$input" ]]; then
  read -r -p "Pairing link or token: " input || true
fi
[[ -n "$input" ]] || { echo "No pairing link/token given." >&2; exit 1; }

url=""
token=""
if [[ "$input" == http* ]]; then
  url="${input%%[?#]*}"
  token="$(printf '%s' "$input" | sed -n 's/.*[?&#]token=\([^&]*\).*/\1/p')"
  if [[ -z "$token" ]]; then
    token="$(printf '%s' "$input" | sed -n 's#.*/redeem/\([^/?#]*\).*#\1#p')"
  fi
else
  token="$input"
fi
[[ -n "$token" ]] || { echo "Could not find a token in the pairing link." >&2; exit 1; }

payload="{\"command\":\"anx.asset.pairing.redeem\",\"payload\":{\"token\":\"${token}\",\"role\":\"primary\""
if [[ -n "$url" ]]; then
  payload="${payload},\"url\":\"${url}\""
fi
payload="${payload}}}"

echo "==> Pairing (${url:-default registry redeem URL})"
resp="$(curl -k -sS -X POST "https://127.0.0.1:${PORT}/command/anx.asset.pairing.redeem" \
  -H 'content-type: application/json' -d "$payload")"
echo "$resp"

code="$(printf '%s' "$resp" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("")
    raise SystemExit
print(d.get("response_code", ""))' 2>/dev/null || true)"
if [[ "$code" == "200" ]]; then
  echo "==> Paired."
else
  echo "==> Pairing did not report success (response_code=${code:-?})." >&2
  exit 1
fi
