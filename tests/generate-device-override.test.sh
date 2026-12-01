#!/usr/bin/env bash
# Unit test for generate-device-override.sh: a `kind: camera` requirement must
# mount the video/media/dri device nodes and bind-mount the /dev/dma_heap
# directory (libcamera fails with "Could not open any dmaHeap device" otherwise).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Fake /dev tree with the nodes a Pi 5 CSI camera exposes.
mkdir -p "$TMP/dev/dma_heap" "$TMP/dev/dri"
: > "$TMP/dev/video0"
: > "$TMP/dev/video1"
: > "$TMP/dev/media0"
: > "$TMP/dev/dma_heap/system"
: > "$TMP/dev/dri/card0"
: > "$TMP/dev/dri/renderD128"

printf '{"deviceRequirements":[{"id":"csi-camera","kind":"camera","consumer":"node"}]}' > "$TMP/req.json"

DEV_ROOT="$TMP/dev" "$ROOT/generate-device-override.sh" "$TMP/req.json" "$TMP/out.yml" >/dev/null

fail=0
check() {
  if ! grep -qF "$1" "$TMP/out.yml"; then
    echo "FAIL: expected '$1' in the override" >&2
    fail=1
  fi
}
check "/dev/video0:/dev/video0"
check "/dev/video1:/dev/video1"
check "/dev/media0:/dev/media0"
check "/dev/dri/card0:/dev/dri/card0"
check "/dev/dri/renderD128:/dev/dri/renderD128"
# /dev/dma_heap must be a bind-mounted directory (volumes:), not a devices: leaf.
check "/dev/dma_heap:/dev/dma_heap"
check "video"

if grep -qE '^\s+- /dev/dma_heap/system:/dev/dma_heap/system$' "$TMP/out.yml"; then
  echo "FAIL: /dev/dma_heap/system must not be a devices: entry (directory bind mount instead)" >&2
  fail=1
fi

if [[ "$fail" -ne 0 ]]; then
  echo "--- generated override ---" >&2
  cat "$TMP/out.yml" >&2
  exit 1
fi
echo "generate-device-override camera test: OK"
