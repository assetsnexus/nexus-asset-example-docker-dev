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
: > "$TMP/dev/v4l-subdev0"
: > "$TMP/dev/i2c-10"
ln -s i2c-10 "$TMP/dev/i2c-6"
: > "$TMP/dev/dri/card0"
: > "$TMP/dev/dri/renderD128"
# dma_heap/system must be a char device so the generator emits a
# device_cgroup_rules entry. mknod needs root; fall back to a regular file and
# skip the cgroup assertion when we cannot create one.
HAVE_CHAR_HEAP=0
if mknod "$TMP/dev/dma_heap/system" c 252 0 2>/dev/null; then
  HAVE_CHAR_HEAP=1
else
  : > "$TMP/dev/dma_heap/system"
fi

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
check "/dev/v4l-subdev0:/dev/v4l-subdev0"
check "/dev/i2c-10:/dev/i2c-10"
check "/dev/dri/card0:/dev/dri/card0"
# libcamera enumerates cameras via udev; /run/udev must be mounted.
check "/run/udev:/run/udev:ro"
check "/dev/dri/renderD128:/dev/dri/renderD128"
# /dev/dma_heap must be a bind-mounted directory (volumes:), not a devices: leaf.
check "/dev/dma_heap:/dev/dma_heap"
check "video"

if grep -qE '^\s+- /dev/dma_heap/system:/dev/dma_heap/system$' "$TMP/out.yml"; then
  echo "FAIL: /dev/dma_heap/system must not be a devices: entry (directory bind mount instead)" >&2
  fail=1
fi

# Symlinked i2c aliases must not be mounted as devices (Docker wants real nodes).
if grep -qF "/dev/i2c-6:/dev/i2c-6" "$TMP/out.yml"; then
  echo "FAIL: symlinked /dev/i2c-6 must not be a devices: entry" >&2
  fail=1
fi

# The bind-mounted heap directory is visible but Docker's device cgroup still
# denies open() unless the heap char major is allowed.
if [[ "$HAVE_CHAR_HEAP" -eq 1 ]]; then
  if ! grep -qF "device_cgroup_rules:" "$TMP/out.yml"; then
    echo "FAIL: expected device_cgroup_rules for /dev/dma_heap" >&2
    fail=1
  fi
  if ! grep -qF "c 252:* rwm" "$TMP/out.yml"; then
    echo "FAIL: expected 'c 252:* rwm' cgroup rule" >&2
    fail=1
  fi
fi

if [[ "$fail" -ne 0 ]]; then
  echo "--- generated override ---" >&2
  cat "$TMP/out.yml" >&2
  exit 1
fi
echo "generate-device-override camera test: OK"

# Regression: a `kind: video` requirement with NO explicit `device` means "the
# camera stack" (this is what the Pi's synced hardware_io actually ships). It
# must mount the same video/media/dri nodes + /dev/dma_heap + video group, not
# silently mount nothing (which left the Pi with no /dev/dma_heap).
printf '{"deviceRequirements":[{"id":"csi-camera","kind":"video","consumer":"node","purpose":"CSI camera (libcamera)"}]}' > "$TMP/req-video.json"
DEV_ROOT="$TMP/dev" "$ROOT/generate-device-override.sh" "$TMP/req-video.json" "$TMP/out-video.yml" >/dev/null

fail=0
check_video() {
  if ! grep -qF "$1" "$TMP/out-video.yml"; then
    echo "FAIL (kind:video): expected '$1' in the override" >&2
    fail=1
  fi
}
check_video "/dev/video0:/dev/video0"
check_video "/dev/media0:/dev/media0"
check_video "/dev/dri/card0:/dev/dri/card0"
check_video "/dev/dma_heap:/dev/dma_heap"
check_video "video"
if [[ "$fail" -ne 0 ]]; then
  echo "--- generated override (kind:video) ---" >&2
  cat "$TMP/out-video.yml" >&2
  exit 1
fi
echo "generate-device-override kind:video (no device) test: OK"

# A `kind: video` requirement WITH an explicit device mounts only that node
# (plus the video group) — e.g. a USB camera at /dev/video2.
: > "$TMP/dev/video2"
printf '{"deviceRequirements":[{"id":"usb-cam","kind":"video","consumer":"node","match":{"device":"/dev/video2"}}]}' > "$TMP/req-usb.json"
DEV_ROOT="$TMP/dev" "$ROOT/generate-device-override.sh" "$TMP/req-usb.json" "$TMP/out-usb.yml" >/dev/null
if ! grep -qF "/dev/video2:/dev/video2" "$TMP/out-usb.yml"; then
  echo "FAIL (usb video): expected /dev/video2 device" >&2
  cat "$TMP/out-usb.yml" >&2
  exit 1
fi
if grep -qF "/dev/dma_heap:/dev/dma_heap" "$TMP/out-usb.yml"; then
  echo "FAIL (usb video): a specific video node must not pull the whole camera stack" >&2
  cat "$TMP/out-usb.yml" >&2
  exit 1
fi
echo "generate-device-override kind:video (explicit device) test: OK"

# Regression: a gpiochip that exists only in sysfs (no /dev/gpiochipN node)
# must NOT be emitted — Docker fails with "error gathering device information
# while adding custom device ... no such file or directory" and the whole
# stack refuses to start. Only chips whose /dev node exists are mounted.
mkdir -p "$TMP/sys-gpio/gpiochip0" "$TMP/sys-gpio/gpiochip569"
echo "pinctrl-bcm2711" > "$TMP/sys-gpio/gpiochip0/label"
echo "sysfs-only-chip" > "$TMP/sys-gpio/gpiochip569/label"
: > "$TMP/dev/gpiochip0"
printf '{"deviceRequirements":[{"id":"gpio","kind":"gpiochip","consumer":"node","match":{"chipLabels":["pinctrl-bcm2711","sysfs-only-chip"]}}]}' > "$TMP/req-gpio.json"
SYSFS_GPIO="$TMP/sys-gpio" DEV_ROOT="$TMP/dev" \
  "$ROOT/generate-device-override.sh" "$TMP/req-gpio.json" "$TMP/out-gpio.yml" >/dev/null
if ! grep -qF "/dev/gpiochip0:/dev/gpiochip0" "$TMP/out-gpio.yml"; then
  echo "FAIL (gpiochip): expected /dev/gpiochip0 mount" >&2
  cat "$TMP/out-gpio.yml" >&2
  exit 1
fi
if grep -qF "/dev/gpiochip569" "$TMP/out-gpio.yml"; then
  echo "FAIL (gpiochip): sysfs-only chip without a /dev node must be skipped" >&2
  cat "$TMP/out-gpio.yml" >&2
  exit 1
fi
echo "generate-device-override gpiochip (skip missing /dev node) test: OK"

# With no requirements and no host devices, the override must still be valid
# compose (an empty device list), never a dangling `devices:` with no items.
mkdir -p "$TMP/empty-dev"
DEV_ROOT="$TMP/empty-dev" "$ROOT/generate-device-override.sh" - "$TMP/out-empty.yml" >/dev/null
if ! grep -qE '^    devices: \[\]$' "$TMP/out-empty.yml"; then
  echo "FAIL (empty): expected an empty devices list, not a dangling key" >&2
  cat "$TMP/out-empty.yml" >&2
  exit 1
fi
echo "generate-device-override empty-host test: OK"

# usb-serial: every present adapter node is mounted (enumeration swaps
# ttyACM0/ttyACM1 across reboots, so the blueprint's path is only a hint) plus
# /dev/serial/by-id for stable names. A named path the host does not have must
# not be emitted, or Docker refuses to start the container.
mkdir -p "$TMP/dev/serial/by-id"
: > "$TMP/dev/ttyACM0"
: > "$TMP/dev/ttyUSB0"
ln -s ../../ttyACM0 "$TMP/dev/serial/by-id/usb-Test_Adapter-if00"
printf '{"deviceRequirements":[{"id":"batt","kind":"usb-serial","consumer":"node","match":{"device":"/dev/ttyACM1"}}]}' > "$TMP/req-serial.json"
DEV_ROOT="$TMP/dev" "$ROOT/generate-device-override.sh" "$TMP/req-serial.json" "$TMP/out-serial.yml" >/dev/null
if ! grep -qF "/dev/ttyACM0:/dev/ttyACM0" "$TMP/out-serial.yml"; then
  echo "FAIL (usb-serial): expected the present /dev/ttyACM0 adapter" >&2
  cat "$TMP/out-serial.yml" >&2
  exit 1
fi
if ! grep -qF "/dev/ttyUSB0:/dev/ttyUSB0" "$TMP/out-serial.yml"; then
  echo "FAIL (usb-serial): expected the present /dev/ttyUSB0 adapter" >&2
  cat "$TMP/out-serial.yml" >&2
  exit 1
fi
if ! grep -qF "/dev/serial/by-id:/dev/serial/by-id:ro" "$TMP/out-serial.yml"; then
  echo "FAIL (usb-serial): expected /dev/serial/by-id volume" >&2
  cat "$TMP/out-serial.yml" >&2
  exit 1
fi
if grep -qF "/dev/ttyACM1" "$TMP/out-serial.yml"; then
  echo "FAIL (usb-serial): absent /dev/ttyACM1 must be skipped" >&2
  cat "$TMP/out-serial.yml" >&2
  exit 1
fi
echo "generate-device-override usb-serial (mount present adapters) test: OK"
