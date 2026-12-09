#!/usr/bin/env bash
# Install (or update) the Wi-Fi mesh status publisher. Idempotent. Run as root
# on a host that mounts the NAS web share at /mnt/neptune-lentago (pve4).
#
#   cd /path/to/drosera && sudo wifi-mesh-status/deploy.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SRC
readonly DEST="/opt/wifi-mesh-status"
readonly UNIT_DIR="/etc/systemd/system"

[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' ||
  { echo "python3 >= 3.10 required" >&2; exit 1; }
[[ -d /mnt/neptune-lentago/web ]] ||
  { echo "/mnt/neptune-lentago/web not mounted; pick a host that has it" >&2; exit 1; }

install -d -m 0755 "${DEST}" "${DEST}/wifi_mesh_status"
install -m 0644 "${SRC}"/wifi_mesh_status/*.py "${DEST}/wifi_mesh_status/"
install -m 0644 "${SRC}"/systemd/wifi-mesh-status.service "${SRC}"/systemd/wifi-mesh-status.timer "${UNIT_DIR}/"
systemctl daemon-reload
systemctl enable --now wifi-mesh-status.timer
systemctl start wifi-mesh-status.service
journalctl -u wifi-mesh-status -n 3 --no-pager
