#!/usr/bin/env bash
# Restart the edge stack safely.
#
# `docker restart anx-assets-node-ipc` reuses the last generated
# docker-compose.devices.yml, which can reference a device that moved (ttyACM
# numbering swaps across reboots) and then fails with
# "error gathering device information ... no such file or directory".
#
# This regenerates the device override and recreates the containers, which is
# what ./up.sh already does. Use it instead of `docker restart`.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$ROOT/up.sh" "$@"
