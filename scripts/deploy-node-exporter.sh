#!/usr/bin/env bash
set -euo pipefail

# node_exporter deployment script for Proxmox VE hosts (Debian 12)
# Idempotent — safe to re-run.
#
# Check https://github.com/prometheus/node_exporter/releases for the latest version.
NODE_EXPORTER_VERSION="1.9.0"

# ---------------------------------------------------------------------------
# Color helpers
# ---------------------------------------------------------------------------
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'  # No Color

info()    { echo -e "${YELLOW}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
fail()    { echo -e "${RED}[FAIL]${NC}  $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Privilege escalation — use sudo only if we're not already root.
# Proxmox host root shells routinely don't have sudo installed at all.
# ---------------------------------------------------------------------------
if [[ ${EUID} -eq 0 ]]; then
  SUDO=""
else
  SUDO="sudo"
  command -v sudo >/dev/null || fail "sudo is required when running as a non-root user, but was not found in PATH."
fi

# ---------------------------------------------------------------------------
# Step 1 — Detect architecture
# ---------------------------------------------------------------------------
info "Detecting system architecture..."
MACHINE=$(uname -m)
case "${MACHINE}" in
  x86_64)  ARCH="amd64" ;;
  aarch64) ARCH="arm64" ;;
  armv7l)  ARCH="armv7" ;;
  *) fail "Unsupported architecture: ${MACHINE}. Only x86_64, aarch64, and armv7l are supported." ;;
esac
success "Architecture: ${MACHINE} → ${ARCH}"

# ---------------------------------------------------------------------------
# Step 2 — Check if already installed at the correct version
# ---------------------------------------------------------------------------
info "Checking for existing node_exporter installation..."
if [[ -x /usr/local/bin/node_exporter ]]; then
  INSTALLED_VERSION=$(/usr/local/bin/node_exporter --version 2>&1 | head -1 | awk '{print $3}')
  if [[ "${INSTALLED_VERSION}" == "${NODE_EXPORTER_VERSION}" ]]; then
    success "node_exporter ${NODE_EXPORTER_VERSION} is already installed — skipping download."
    SKIP_INSTALL=true
  else
    info "Found node_exporter ${INSTALLED_VERSION}, upgrading to ${NODE_EXPORTER_VERSION}."
    SKIP_INSTALL=false
  fi
else
  info "node_exporter not found — installing."
  SKIP_INSTALL=false
fi

# ---------------------------------------------------------------------------
# Step 3 — Download and install binary
# ---------------------------------------------------------------------------
if [[ "${SKIP_INSTALL}" == "false" ]]; then
  TARBALL="node_exporter-${NODE_EXPORTER_VERSION}.linux-${ARCH}.tar.gz"
  DOWNLOAD_URL="https://github.com/prometheus/node_exporter/releases/download/v${NODE_EXPORTER_VERSION}/${TARBALL}"

  info "Downloading ${TARBALL}..."
  curl -fsSL --output "/tmp/${TARBALL}" "${DOWNLOAD_URL}" \
    || fail "Failed to download node_exporter from ${DOWNLOAD_URL}"

  info "Extracting archive..."
  tar -xzf "/tmp/${TARBALL}" -C /tmp \
    || fail "Failed to extract ${TARBALL}"

  EXTRACTED_DIR="/tmp/node_exporter-${NODE_EXPORTER_VERSION}.linux-${ARCH}"

  info "Installing binary to /usr/local/bin/node_exporter..."
  ${SUDO:+sudo }install -m 0755 "${EXTRACTED_DIR}/node_exporter" /usr/local/bin/node_exporter \
    || fail "Failed to install node_exporter binary"

  info "Cleaning up temporary files..."
  rm -f "/tmp/${TARBALL}"
  rm -rf "${EXTRACTED_DIR}"

  success "node_exporter ${NODE_EXPORTER_VERSION} installed."
fi

# ---------------------------------------------------------------------------
# Step 4 — Create dedicated system user
# ---------------------------------------------------------------------------
info "Checking for node_exporter system user..."
if id -u node_exporter &>/dev/null; then
  success "System user 'node_exporter' already exists — skipping."
else
  info "Creating system user 'node_exporter'..."
  ${SUDO:+sudo }useradd --no-create-home --shell /bin/false --system node_exporter \
    || fail "Failed to create node_exporter system user"
  success "System user 'node_exporter' created."
fi

# ---------------------------------------------------------------------------
# Step 4b — LVM thin pool textfile collector
# node_exporter has no LVM collector. On hosts with lvm2, a root timer writes
# lvm_thin_pool_* and lvm_vg_free_bytes into the textfile directory every
# minute; the "On-prem storage" alert rules read them. Hosts without lvm2
# (neptune) get the empty directory only.
# ---------------------------------------------------------------------------
info "Creating textfile collector directory..."
${SUDO:+sudo }install -d -m 0755 /var/lib/node_exporter/textfile \
  || fail "Failed to create /var/lib/node_exporter/textfile"

if command -v lvs &>/dev/null; then
  info "Installing LVM thin pool textfile collector..."
  ${SUDO:+sudo }tee /usr/local/bin/lvm-thin-textfile > /dev/null <<'COLLECTOR_EOF'
#!/usr/bin/env bash
# Writes LVM thin pool usage for node_exporter's textfile collector.
# Deployed by drosera scripts/deploy-node-exporter.sh.
set -euo pipefail
out=/var/lib/node_exporter/textfile/lvm_thin.prom
tmp="${out}.$$"
{
  echo "# HELP lvm_thin_pool_data_percent Thin pool data space used, percent."
  echo "# TYPE lvm_thin_pool_data_percent gauge"
  echo "# HELP lvm_thin_pool_metadata_percent Thin pool metadata space used, percent."
  echo "# TYPE lvm_thin_pool_metadata_percent gauge"
  echo "# HELP lvm_thin_pool_size_bytes Thin pool data size."
  echo "# TYPE lvm_thin_pool_size_bytes gauge"
  lvs --noheadings --nosuffix --units b --separator ' ' -S 'segtype=thin-pool' \
      -o vg_name,lv_name,data_percent,metadata_percent,lv_size |
    awk '{ l = sprintf("vg=\"%s\",lv=\"%s\"", $1, $2)
           printf "lvm_thin_pool_data_percent{%s} %s\n", l, $3
           printf "lvm_thin_pool_metadata_percent{%s} %s\n", l, $4
           printf "lvm_thin_pool_size_bytes{%s} %s\n", l, $5 }'
  echo "# HELP lvm_vg_free_bytes Unallocated volume group space (autoextend headroom)."
  echo "# TYPE lvm_vg_free_bytes gauge"
  vgs --noheadings --nosuffix --units b -o vg_name,vg_free |
    awk '{ printf "lvm_vg_free_bytes{vg=\"%s\"} %s\n", $1, $2 }'
} > "$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$out"
COLLECTOR_EOF
  ${SUDO:+sudo }chmod 0755 /usr/local/bin/lvm-thin-textfile

  ${SUDO:+sudo }tee /etc/systemd/system/lvm-thin-textfile.service > /dev/null <<'UNIT_EOF'
[Unit]
Description=Write LVM thin pool metrics for node_exporter

[Service]
Type=oneshot
ExecStart=/usr/local/bin/lvm-thin-textfile
UNIT_EOF

  ${SUDO:+sudo }tee /etc/systemd/system/lvm-thin-textfile.timer > /dev/null <<'UNIT_EOF'
[Unit]
Description=Refresh LVM thin pool metrics every minute

[Timer]
OnBootSec=30s
OnUnitActiveSec=60s

[Install]
WantedBy=timers.target
UNIT_EOF

  ${SUDO:+sudo }systemctl daemon-reload \
    || fail "systemctl daemon-reload failed"
  ${SUDO:+sudo }systemctl enable --now lvm-thin-textfile.timer \
    || fail "Failed to enable lvm-thin-textfile.timer"
  ${SUDO:+sudo }systemctl start lvm-thin-textfile.service \
    || fail "lvm-thin-textfile collector failed — run 'journalctl -u lvm-thin-textfile' to diagnose."
  success "LVM thin pool collector installed."
else
  info "lvm2 not installed — skipping the LVM thin pool collector."
fi

# ---------------------------------------------------------------------------
# Step 4c — corosync quorum textfile collector (#356)
# node_exporter has no corosync collector. On cluster nodes (corosync-quorumtool
# present), a root timer parses `corosync-quorumtool -s` into corosync_* gauges
# every minute; the "On-prem availability" quorum and QDevice rules read them.
# Hosts without corosync (neptune runs corosync-qnetd, not corosync) skip it.
# ---------------------------------------------------------------------------
if command -v corosync-quorumtool &>/dev/null; then
  info "Installing corosync quorum textfile collector..."
  ${SUDO:+sudo }tee /usr/local/bin/corosync-quorum-textfile > /dev/null <<'COLLECTOR_EOF'
#!/usr/bin/env bash
# Writes this node's view of corosync quorum for node_exporter's textfile
# collector. Deployed by drosera scripts/deploy-node-exporter.sh (#356).
#
# corosync-quorumtool exits 0 when quorate, 2 when not quorate (output is still
# complete) and 1 when it can't reach corosync. On 1 the file says
# corosync_quorumtool_up 0 and corosync_quorum_quorate 0: a node whose corosync
# is down has no quorum, and pmxcfs on it is read-only.
#
# corosync_qdevice_votes is the Qdevice row of the membership table: the
# configured votes while this node's corosync-qdevice casts its vote, else 0
# (corosync-quorumtool then prints "(votes N)" after the name). No Qdevice row
# (corosync-qdevice stopped or not set up) also gives 0.
set -uo pipefail
out=${COROSYNC_TEXTFILE_OUT:-/var/lib/node_exporter/textfile/corosync.prom}
tmp="${out}.$$"
trap 'rm -f "$tmp"' EXIT

status=$(corosync-quorumtool -s 2>/dev/null)
rc=$?

{
  echo "# HELP corosync_quorumtool_up 1 if corosync-quorumtool could read quorum state from corosync."
  echo "# TYPE corosync_quorumtool_up gauge"
  echo "# HELP corosync_quorum_quorate 1 if this node's partition is quorate."
  echo "# TYPE corosync_quorum_quorate gauge"
  if [[ $rc -ne 0 && $rc -ne 2 ]]; then
    echo "corosync_quorumtool_up 0"
    echo "corosync_quorum_quorate 0"
  else
    awk '
      /^Nodes:/            { members = $2 }
      /^Quorate:/          { quorate = ($2 == "Yes") ? 1 : 0 }
      /^Expected votes:/   { expected = $3 }
      /^Total votes:/      { total = $3 }
      /^Quorum:/           { needed = $2 }
      /^Flags:/            { for (i = 2; i <= NF; i++) if ($i == "Qdevice") registered = 1 }
      /^Membership information/ { members_table = 1; next }
      members_table && ($1 ~ /^0x0+$/ || $1 == "0") && $2 ~ /^[0-9]+$/ {
        qd_votes = $2
        qd_configured = $2
        if (match($0, /\(votes [0-9]+\)/)) qd_configured = substr($0, RSTART + 7, RLENGTH - 8)
      }
      END {
        if (quorate == "") {
          print "corosync_quorumtool_up 0"
          print "corosync_quorum_quorate 0"
          exit
        }
        print "corosync_quorumtool_up 1"
        print "corosync_quorum_quorate " quorate
        print "# HELP corosync_quorum_members Nodes in this node'"'"'s corosync membership."
        print "# TYPE corosync_quorum_members gauge"
        if (members != "") print "corosync_quorum_members " members
        print "# HELP corosync_quorum_expected_votes Expected votes (nodes plus QDevice)."
        print "# TYPE corosync_quorum_expected_votes gauge"
        if (expected != "") print "corosync_quorum_expected_votes " expected
        print "# HELP corosync_quorum_total_votes Votes this node currently counts."
        print "# TYPE corosync_quorum_total_votes gauge"
        if (total != "") print "corosync_quorum_total_votes " total
        print "# HELP corosync_quorum_needed_votes Votes needed for quorum."
        print "# TYPE corosync_quorum_needed_votes gauge"
        if (needed != "") print "corosync_quorum_needed_votes " needed
        print "# HELP corosync_qdevice_registered 1 if a QDevice is registered with votequorum on this node."
        print "# TYPE corosync_qdevice_registered gauge"
        print "corosync_qdevice_registered " (registered ? 1 : 0)
        print "# HELP corosync_qdevice_votes Votes the QDevice casts for this node (0 when it casts none)."
        print "# TYPE corosync_qdevice_votes gauge"
        print "corosync_qdevice_votes " (qd_votes != "" ? qd_votes : 0)
        print "# HELP corosync_qdevice_configured_votes Votes the QDevice is configured to cast."
        print "# TYPE corosync_qdevice_configured_votes gauge"
        print "corosync_qdevice_configured_votes " (qd_configured != "" ? qd_configured : 0)
      }
    ' <<< "$status"
  fi
} > "$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$out"
COLLECTOR_EOF
  ${SUDO:+sudo }chmod 0755 /usr/local/bin/corosync-quorum-textfile

  ${SUDO:+sudo }tee /etc/systemd/system/corosync-quorum-textfile.service > /dev/null <<'UNIT_EOF'
[Unit]
Description=Write corosync quorum metrics for node_exporter

[Service]
Type=oneshot
ExecStart=/usr/local/bin/corosync-quorum-textfile
UNIT_EOF

  ${SUDO:+sudo }tee /etc/systemd/system/corosync-quorum-textfile.timer > /dev/null <<'UNIT_EOF'
[Unit]
Description=Refresh corosync quorum metrics every minute

[Timer]
OnBootSec=30s
OnUnitActiveSec=60s

[Install]
WantedBy=timers.target
UNIT_EOF

  ${SUDO:+sudo }systemctl daemon-reload \
    || fail "systemctl daemon-reload failed"
  ${SUDO:+sudo }systemctl enable --now corosync-quorum-textfile.timer \
    || fail "Failed to enable corosync-quorum-textfile.timer"
  ${SUDO:+sudo }systemctl start corosync-quorum-textfile.service \
    || fail "corosync-quorum-textfile collector failed — run 'journalctl -u corosync-quorum-textfile' to diagnose."
  success "corosync quorum collector installed."
else
  info "corosync-quorumtool not installed — skipping the corosync quorum collector."
fi

# ---------------------------------------------------------------------------
# Step 5 — Write systemd unit file
# ---------------------------------------------------------------------------
info "Writing /etc/systemd/system/node_exporter.service..."
${SUDO:+sudo }tee /etc/systemd/system/node_exporter.service > /dev/null <<'UNIT_EOF'
[Unit]
Description=Prometheus Node Exporter
Documentation=https://github.com/prometheus/node_exporter
After=network-online.target
Wants=network-online.target

[Service]
User=node_exporter
Group=node_exporter
Type=simple
ExecStart=/usr/local/bin/node_exporter \
  --collector.filesystem.mount-points-exclude="^/(sys|proc|dev|run)($|/)" \
  --collector.textfile.directory=/var/lib/node_exporter/textfile \
  --collector.netclass.ignored-devices="^(veth|docker|br-).*" \
  --web.listen-address=":9100"
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT_EOF
success "Systemd unit file written."

# ---------------------------------------------------------------------------
# Step 6 — Enable and start service
# ---------------------------------------------------------------------------
info "Reloading systemd daemon..."
${SUDO:+sudo }systemctl daemon-reload \
  || fail "systemctl daemon-reload failed"

info "Enabling and (re)starting node_exporter..."
# restart, not just `enable --now`: a re-run must pick up a changed unit
# (e.g. the textfile flag) on a host where node_exporter is already running.
${SUDO:+sudo }systemctl enable node_exporter \
  || fail "Failed to enable node_exporter service"
${SUDO:+sudo }systemctl restart node_exporter \
  || fail "Failed to (re)start node_exporter service"

success "node_exporter service enabled and started."

# ---------------------------------------------------------------------------
# Step 7 — Verify
# ---------------------------------------------------------------------------
info "Waiting for node_exporter to start..."
if ! ${SUDO:+sudo }systemctl is-active --quiet node_exporter; then
  sleep 1
  ${SUDO:+sudo }systemctl is-active --quiet node_exporter \
    || fail "node_exporter service is not active. Run 'journalctl -u node_exporter -n 50' to diagnose."
fi
success "Service is active."

info "Checking metrics endpoint..."
# node_exporter needs a few seconds after start before its collectors emit
# node_* series. Poll for up to 15s.
METRICS=""
for _ in $(seq 1 15); do
  METRICS=$(curl -fsSL http://localhost:9100/metrics 2>/dev/null || true)
  grep -q "node_cpu_seconds_total" <<< "${METRICS}" && break
  sleep 1
done

if grep -q "node_cpu_seconds_total" <<< "${METRICS}"; then
  success "Metrics endpoint is healthy — node_cpu_seconds_total confirmed."
else
  fail "Metrics endpoint reachable but node_cpu_seconds_total never appeared after 15s — check service logs."
fi

if command -v lvs &>/dev/null; then
  if grep -q "^lvm_thin_pool_data_percent" <<< "${METRICS}"; then
    success "LVM thin pool metrics are available — lvm_thin_pool_* series detected."
  else
    warn "lvm_thin_pool_data_percent is missing from /metrics — check /var/lib/node_exporter/textfile/lvm_thin.prom."
  fi
fi

if command -v corosync-quorumtool &>/dev/null; then
  if grep -q "^corosync_quorumtool_up 1" <<< "${METRICS}"; then
    success "corosync quorum metrics are available — corosync_* series detected."
  else
    warn "corosync_quorumtool_up is not 1 in /metrics — check /var/lib/node_exporter/textfile/corosync.prom and 'corosync-quorumtool -s'."
  fi
fi

if grep -q "node_zfs_" <<< "${METRICS}"; then
  success "ZFS metrics are available — node_zfs_* series detected."
else
  info "ZFS collector found no pools (node_zfs_* absent). This is expected on hosts without ZFS."
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN} node_exporter v${NODE_EXPORTER_VERSION} is running on port 9100.${NC}"
echo -e "${GREEN} Add this host's IP to your Prometheus scrape targets.${NC}"
echo -e "${GREEN}   Metrics: http://$(hostname -I | awk '{print $1}'):9100/metrics${NC}"
echo -e "${GREEN}============================================================${NC}"
