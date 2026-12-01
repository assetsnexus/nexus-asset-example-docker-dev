#!/bin/sh
# Write a compose override that mounts only devices the blueprint named.
# Base docker-compose.yml stays on /dev/rfkill. consumer "external" is skipped.
# USB serial is mounted from /dev/serial/by-id, never ttyUSB or ttyACM.
#
#   ./generate-device-override.sh requirements.json [out.yml]
#   SYSFS_GPIO=/sys/class/gpio
set -u
req_file=${1:-}
out_file=${2:-docker-compose.devices.yml}
sysfs=${SYSFS_GPIO:-/sys/class/gpio}
if [ -z "$req_file" ] || [ ! -f "$req_file" ]; then
  echo "usage: $0 requirements.json [out.yml]" >&2
  exit 2
fi

python3 - "$req_file" "$out_file" "$sysfs" <<'PY'
import json, os, sys
req_path, out_path, sysfs = sys.argv[1], sys.argv[2], sys.argv[3]
doc = json.load(open(req_path))
reqs = doc.get("deviceRequirements") or doc.get("device_requirements") or doc
if isinstance(reqs, dict):
    reqs = reqs.get("deviceRequirements") or []
devices = ["/dev/rfkill:/dev/rfkill"]
volumes = []
groups = []
cgroup_rules = []


def add_camera_stack():
    """Mount the CSI/libcamera stack: video/media/DRM nodes + dma_heap + video group.

    libcamera needs /dev/dma_heap to allocate buffers; a devices: entry only
    creates the leaf, so the directory must be bind-mounted or rpicam-vid fails
    with "Could not open any dmaHeap device". Bind-mounting the directory makes
    the nodes visible, but Docker's device cgroup still denies open() unless the
    heap's char major is allowed — so emit a device_cgroup_rules entry too.
    """
    import glob
    import stat as stat_mod
    dev_root = os.environ.get("DEV_ROOT", "/dev").rstrip("/") or "/dev"
    for pattern in ("video*", "media*", "v4l-subdev*", "dri/card*", "dri/render*", "i2c-*"):
        for host_dev in sorted(glob.glob(os.path.join(dev_root, pattern))):
            # Skip symlinks (e.g. /dev/i2c-6 -> i2c-10): Docker devices: wants a
            # real node, and the target is mounted under its own name.
            if os.path.islink(host_dev):
                continue
            rel = os.path.relpath(host_dev, dev_root)
            devices.append(f"{host_dev}:/dev/{rel}")
    heap_dir = os.path.join(dev_root, "dma_heap")
    if os.path.isdir(heap_dir):
        volumes.append(f"{heap_dir}:/dev/dma_heap")
        for heap in sorted(glob.glob(os.path.join(heap_dir, "*"))):
            try:
                st = os.stat(heap)
            except OSError:
                continue
            if stat_mod.S_ISCHR(st.st_mode):
                cgroup_rules.append(f"c {os.major(st.st_rdev)}:* rwm")
                break
    # libcamera enumerates cameras through udev; without /run/udev it reads no
    # device properties and reports "No cameras available!" (the strace shows
    # openat("/run/udev/data/c235:*") -> ENOENT).
    volumes.append("/run/udev:/run/udev:ro")
    groups.append("video")


for req in reqs:
    if req.get("consumer") not in ("node", "service"):
        continue
    kind = req.get("kind")
    match = req.get("match") or {}
    if kind == "i2c":
        bus = match.get("busName") or "i2c-1"
        devices.append(f"/dev/{bus}:/dev/{bus}")
    elif kind == "spi":
        devices.append("/dev/spidev0.0:/dev/spidev0.0")
        devices.append("/dev/spidev0.1:/dev/spidev0.1")
    elif kind == "video":
        node = match.get("device")
        if node:
            # A specific video node (e.g. a USB camera) plus the video group so
            # the container can open a root:video device.
            devices.append(f"{node}:{node}")
            groups.append("video")
        else:
            # No explicit node = "the camera stack" (CSI/libcamera). Mounting
            # nothing here is what left the Pi with no /dev/dma_heap.
            add_camera_stack()
    elif kind == "camera":
        add_camera_stack()
    elif kind == "usb-serial":
        volumes.append("/dev/serial/by-id:/dev/serial/by-id:ro")
    elif kind == "gpiochip":
        labels = []
        if match.get("chipLabel"):
            labels.append(match["chipLabel"])
        labels.extend(match.get("chipLabels") or [])
        if not os.path.isdir(sysfs):
            continue
        for name in sorted(os.listdir(sysfs)):
            if not name.startswith("gpiochip"):
                continue
            label_path = os.path.join(sysfs, name, "label")
            try:
                label = open(label_path).read().strip()
            except OSError:
                continue
            if label in labels:
                devices.append(f"/dev/{name}:/dev/{name}")
lines = [
    "# Generated from blueprint deviceRequirements. Do not mount unused buses.",
    "services:",
    "  anx-assets-node:",
    "    devices:",
]
for dev in dict.fromkeys(devices):
    lines.append(f"      - {dev}")
if volumes:
    lines.append("    volumes:")
    for vol in dict.fromkeys(volumes):
        lines.append(f"      - {vol}")
if groups:
    lines.append("    group_add:")
    for grp in dict.fromkeys(groups):
        lines.append(f"      - {grp}")
if cgroup_rules:
    lines.append("    device_cgroup_rules:")
    for rule in dict.fromkeys(cgroup_rules):
        lines.append(f"      - '{rule}'")
open(out_path, "w").write("\n".join(lines) + "\n")
print(out_path)
PY
