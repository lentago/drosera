#!/usr/bin/env bash
# Offline test for the corosync quorum textfile collector that
# scripts/deploy-node-exporter.sh installs (#356). Extracts the collector from
# the deploy script's heredoc, puts a fake corosync-quorumtool first on PATH,
# and checks the .prom output for each fixture.
#
# Fixtures follow the output format in corosync's tools/corosync-quorumtool.c
# (v3.1.x): a Qdevice row in the membership table only while a QDevice is
# registered, and its votes printed as 0 with "(votes N)" while this node's
# qdevice casts no vote. Exit codes: 0 quorate, 2 not quorate, 1 error.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

awk '/<<.COLLECTOR_EOF.$/ && /corosync-quorum-textfile/ { on = 1; next }
     on && /^COLLECTOR_EOF$/ { exit }
     on' "$repo/scripts/deploy-node-exporter.sh" > "$work/collector"
chmod +x "$work/collector"
[[ -s "$work/collector" ]] || { echo "FAIL: could not extract the collector"; exit 1; }

mkdir "$work/bin"
cat > "$work/bin/corosync-quorumtool" <<'EOF'
#!/usr/bin/env bash
cat "$FIXTURE"
exit "$FIXTURE_RC"
EOF
chmod +x "$work/bin/corosync-quorumtool"

header() {
  cat <<EOF
Quorum information
------------------
Date:             Wed Dec  9 19:00:00 2026
Quorum provider:  corosync_votequorum
Nodes:            $1
Node ID:          0x00000001
Ring ID:          1.2c
Quorate:          $2

Votequorum information
----------------------
Expected votes:   5
Highest expected: 5
Total votes:      $3
Quorum:           3 $4
Flags:            $5

Membership information
----------------------
    Nodeid      Votes    Qdevice Name
EOF
}

fail=0
check() { # name rc expected-lines...
  local name=$1 rc=$2; shift 2
  local out="$work/$name.prom"
  FIXTURE="$work/$name.txt" FIXTURE_RC=$rc COROSYNC_TEXTFILE_OUT="$out" \
    PATH="$work/bin:$PATH" "$work/collector"
  local want
  for want in "$@"; do
    if ! grep -qxF "$want" "$out"; then
      echo "FAIL [$name]: missing '$want'"; fail=1
    fi
  done
  # Every sample line must be "<name> <number>".
  if grep -v '^#' "$out" | grep -qvE '^[a-z_]+ [0-9]+$'; then
    echo "FAIL [$name]: malformed sample line"; grep -v '^#' "$out"; fail=1
  fi
}

# 1. Healthy: 3 nodes + QDevice casting its 2 votes (kalmia#445, 2026-12-09).
{ header 3 Yes 5 " " "Quorate Qdevice"
  cat <<'EOF'
0x00000001          1    A,V,NMW 192.168.139.55 (local)
0x00000002          1    A,V,NMW 192.168.139.210
0x00000003          1    A,V,NMW 192.168.139.230
0x00000000          2            Qdevice
EOF
} > "$work/healthy.txt"
check healthy 0 \
  "corosync_quorumtool_up 1" "corosync_quorum_quorate 1" "corosync_quorum_members 3" \
  "corosync_quorum_expected_votes 5" "corosync_quorum_total_votes 5" \
  "corosync_quorum_needed_votes 3" "corosync_qdevice_registered 1" \
  "corosync_qdevice_votes 2" "corosync_qdevice_configured_votes 2"

# 2. qnetd down: still registered, casts no vote, still quorate on 3 of 5.
{ header 3 Yes 3 " " "Quorate Qdevice"
  cat <<'EOF'
0x00000001          1   NA,NV,NMW 192.168.139.55 (local)
0x00000002          1   NA,NV,NMW 192.168.139.210
0x00000003          1   NA,NV,NMW 192.168.139.230
0x00000000          0            Qdevice (votes 2)
EOF
} > "$work/qnetd-down.txt"
check qnetd-down 0 \
  "corosync_quorum_quorate 1" "corosync_quorum_total_votes 3" \
  "corosync_qdevice_registered 1" "corosync_qdevice_votes 0" \
  "corosync_qdevice_configured_votes 2"

# 3. corosync-qdevice stopped on this node: no Qdevice flag, column or row.
{ header 3 Yes 3 " " "Quorate"
  cat <<'EOF'
0x00000001          1 192.168.139.55 (local)
0x00000002          1 192.168.139.210
0x00000003          1 192.168.139.230
EOF
} | sed 's/^    Nodeid      Votes    Qdevice Name$/    Nodeid      Votes Name/' > "$work/unregistered.txt"
check unregistered 0 \
  "corosync_quorum_quorate 1" "corosync_qdevice_registered 0" \
  "corosync_qdevice_votes 0" "corosync_qdevice_configured_votes 0"

# 4. Lost quorum: one node left, QDevice not voting (exit 2, output complete).
{ header 1 No 1 "Activity blocked" "Qdevice"
  cat <<'EOF'
0x00000001          1   NA,NV,NMW 192.168.139.55 (local)
0x00000000          0            Qdevice (votes 2)
EOF
} > "$work/not-quorate.txt"
check not-quorate 2 \
  "corosync_quorumtool_up 1" "corosync_quorum_quorate 0" "corosync_quorum_members 1" \
  "corosync_quorum_total_votes 1" "corosync_qdevice_votes 0"

# 5. corosync down: quorumtool can't connect (exit 1, nothing on stdout).
: > "$work/corosync-down.txt"
check corosync-down 1 "corosync_quorumtool_up 0" "corosync_quorum_quorate 0"
if grep -q '^corosync_qdevice_votes' "$work/corosync-down.prom"; then
  echo "FAIL [corosync-down]: wrote corosync_qdevice_votes without data"; fail=1
fi

if [[ $fail -ne 0 ]]; then exit 1; fi
echo "corosync-quorum-test: all fixtures passed"
