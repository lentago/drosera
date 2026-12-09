# wifi-mesh-status: the Wi-Fi mesh as a status file (`pub.lan/status/wifi-mesh.json`)

**What it does:** every 5 minutes a systemd timer on **pve4** reads
[srm-exporter](../srm-exporter/README.md)'s `/metrics`
(`http://192.168.139.20:9811`, LXC 105), reduces it to one state per AP, and
writes `/mnt/neptune-lentago/web/status/wifi-mesh.json` by temp-file-then-rename.
pub's Caddy serves it at `http://pub.lan/status/wifi-mesh.json`. The consumer is
the Lab Status Networks lens (epigaea#674). Origin: #347.

**Why this route:** LXC 105 has no mount of the web share, and pub.lan's proxy
route belongs to kalmia. pve4 already mounts the share (and hosts pub), and
reading the exporter's own `/metrics` needs no SRM or Grafana credential.

The file is statuses and counts only: no client names, MACs, IPs, serials or
model strings. Only the node names in `--nodes` (default `Office-AP`,
`Upstairs-AP`) are ever named; a further node is counted in `summary` but not
listed.

## The document (schema 1)

```json
{
  "schema": 1,
  "generated_at": "2026-12-09T05:00:52Z",
  "source": "wifi-mesh",
  "nodes": [
    {"name": "Office-AP", "up": true, "backhaul": "none", "backhaul_quality": "none", "clients": 38},
    {"name": "Upstairs-AP", "up": true, "backhaul": "wired", "backhaul_quality": "good", "clients": 19}
  ],
  "summary": {"nodes_total": 2, "nodes_up": 2, "clients": 57}
}
```

| Field | Meaning |
|---|---|
| `schema` | always `1` |
| `generated_at` | ISO-8601 UTC time of the read; refreshed every 5 min |
| `nodes[].name` | SRM node name |
| `nodes[].up` | `srm_mesh_node_online == 1` |
| `nodes[].backhaul` | `none` for the primary, else `wired` or `wireless` |
| `nodes[].backhaul_quality` | `down` for any offline node (primary included), else `none` (primary), `good` or `degraded` (SRM `node_status` not good) |
| `nodes[].clients` | `srm_mesh_node_connected_devices` |
| `summary` | counts across **every** mesh node, listed or not |

SRM reports no signal strength for the backhaul, so `backhaul_quality` is
SRM's own node status, not a measurement.

**Failure behaviour.** An offline satellite that SRM reports with a parent of -1 is indistinguishable from a primary, so it shows `backhaul: none` with `backhaul_quality: down`; `up` is authoritative.

**Route record.** pve4 writes, pub's Caddy serves, epigaea#674 reads; the file contract is in #347.

**Failure behaviour (cont.).** If the exporter is unreachable, reports `srm_up 0`, or
shows no nodes, or omits a per-node series it should always emit (a missing value is never published as a default), or the share is not mounted or the write fails, the run exits 1 and leaves the previous file alone, so it goes
stale on its own `generated_at` instead of publishing a guess.

## Deploy

On pve4, from a checkout of this repo (`ssh root@pve.local ssh pve4`):

```bash
git pull --ff-only && wifi-mesh-status/deploy.sh
curl -s http://pub.lan/status/wifi-mesh.json
```

Re-running it refreshes the code and units. Logs: `journalctl -u wifi-mesh-status`.

## Tests

```bash
cd wifi-mesh-status && python3 -B -m unittest discover -s tests -t . -v
```

CI: `wifi-mesh-status-tests`.
