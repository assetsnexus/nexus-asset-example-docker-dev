#!/bin/sh
# Write a compose override that mounts only devices that actually exist on THIS
# host, derived from the blueprint's deviceRequirements. The base compose has no
# host-specific devices, so this file is what makes gpiochip/i2c/spi/video/
# usb-serial/rfkill work on whichever board the stack runs on.
# consumer "external" is skipped. USB serial mounts the present adapter nodes
# (/dev/ttyACM*, /dev/ttyUSB*) plus /dev/serial/by-id for stable names.
#
#   ./generate-device-override.sh requirements.json [out.yml]
#   ./generate-device-override.sh - [out.yml]     # no requirements (rfkill only)
#   SYSFS_GPIO=/sys/class/gpio DEV_ROOT=/dev
#
# A sysfs gpiochip without a /dev/gpiochipN character node is skipped: Docker
# fails with "no such file or directory" for a device path that is not present.
set -u
req_file=${1:--}
out_file=${2:-docker-compose.devices.yml}
sysfs=${SYSFS_GPIO:-/sys/class/gpio}
if [ -n "$req_file" ] && [ "$req_file" != "-" ] && [ ! -f "$req_file" ]; then
  echo "usage: $0 [requirements.json|-] [out.yml]" >&2
  exit 2
fi

python3 - "$req_file" "$out_file" "$sysfs" <<'PY'
import glob, json, os, stat as stat_mod, sys

req_path, out_path, sysfs = sys.argv[1], sys.argv[2], sys.argv[3]
dev_root = (os.environ.get("DEV_ROOT", "/dev").rstrip("/") or "/dev")

if req_path and req_path != "-":
    doc = json.load(open(req_path))
    reqs = doc.get("deviceRequirements") or doc.get("device_requirements") or doc
    if isinstance(reqs, dict):
        reqs = reqs.get("deviceRequirements") or []
else:
    reqs = []

devices = []
volumes = []
groups = []
cgroup_rules = []
skipped = []


def host_source(path):
    """Host path for a node, resolved under DEV_ROOT when it is /dev-relative.

    Docker `devices:` needs a real character node: skip symlinks (their target
    is mounted under its own name) and names the kernel never materialised in
    /dev (e.g. a sysfs gpiochip with no udev node).
    """
    if not path:
        return None
    if os.path.isabs(path):
        rel = path[len("/dev/"):] if path.startswith("/dev/") else path
        host = rel if os.path.isabs(rel) else os.path.join(dev_root, rel)
    else:
        host = os.path.join(dev_root, path)
    if os.path.islink(host) or not os.path.exists(host):
        return None
    return host


def add_device(path):
    host = host_source(path)
    target = path if os.path.isabs(path) else f"/dev/{path}"
    if not host:
        skipped.append(target)
        return
    devices.append(f"{host}:{target}")


def add_camera_stack():
    """Mount the CSI/libcamera stack: video/media/DRM nodes + dma_heap + video group.

    libcamera needs /dev/dma_heap to allocate buffers; a devices: entry only
    creates the leaf, so the directory must be bind-mounted or rpicam-vid fails
    with "Could not open any dmaHeap device". Bind-mounting the directory makes
    the nodes visible, but Docker's device cgroup still denies open() unless the
    heap's char major is allowed — so emit a device_cgroup_rules entry too.
    """
    for pattern in ("video*", "media*", "v4l-subdev*", "dri/card*", "dri/render*", "i2c-*"):
        for host_dev in sorted(glob.glob(os.path.join(dev_root, pattern))):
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
    # device properties and reports "No cameras available!".
    volumes.append("/run/udev:/run/udev:ro")
    groups.append("video")


# /dev/rfkill is optional (BLE). Only mount it when the host exposes it.
add_device("rfkill")

for req in reqs:
    if req.get("consumer") not in ("node", "service"):
        continue
    kind = req.get("kind")
    match = req.get("match") or {}
    if kind == "i2c":
        bus = match.get("busName") or "i2c-1"
        add_device(bus)
    elif kind == "spi":
        for node in ("spidev0.0", "spidev0.1"):
            add_device(node)
    elif kind == "video":
        node = match.get("device")
        if node:
            # A specific video node (e.g. a USB camera) plus the video group so
            # the container can open a root:video device.
            add_device(node)
            groups.append("video")
        else:
            # No explicit node = "the camera stack" (CSI/libcamera). Mounting
            # nothing here is what left the Pi with no /dev/dma_heap.
            add_camera_stack()
    elif kind == "camera":
        add_camera_stack()
    elif kind == "usb-serial":
        # USB-RS485/USB-serial adapters. The blueprint names one path per bus
        # (e.g. /dev/ttyACM1), but enumeration swaps ttyACM0/ttyACM1 across
        # reboots, so mount every adapter node that is present plus the stable
        # /dev/serial/by-id directory. The node's port matcher probes the
        # adapters and picks the one that answers its slave ids.
        serial_dir = os.path.join(dev_root, "serial/by-id")
        if os.path.isdir(serial_dir):
            volumes.append(f"{serial_dir}:/dev/serial/by-id:ro")
        else:
            skipped.append("/dev/serial/by-id")
        for pattern in ("ttyACM*", "ttyUSB*"):
            for host_dev in sorted(glob.glob(os.path.join(dev_root, pattern))):
                if os.path.islink(host_dev):
                    continue
                rel = os.path.relpath(host_dev, dev_root)
                devices.append(f"{host_dev}:/dev/{rel}")
        # A non-standard path the blueprint explicitly named (e.g. /dev/ttyRS485).
        node = match.get("device")
        if node:
            add_device(node)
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
                # `host_source` skips a sysfs chip whose /dev node is absent.
                add_device(name)

lines = [
    "# Generated from host devices and the blueprint deviceRequirements.",
    "# Only nodes that exist on this host are mounted; re-run to refresh.",
    "services:",
    "  anx-assets-node:",
]
if devices:
    lines.append("    devices:")
    for dev in dict.fromkeys(devices):
        lines.append(f"      - {dev}")
else:
    lines.append("    devices: []")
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
if skipped:
    print(
        "generate-device-override: skipped (not present on this host): "
        + ", ".join(dict.fromkeys(skipped)),
        file=sys.stderr,
    )
PY
