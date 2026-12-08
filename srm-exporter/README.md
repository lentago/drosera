# srm-exporter: the Synology Wi-Fi mesh as Prometheus metrics

**What it does:** reads the Synology SRM web API on the mesh primary every
scrape and serves the result on `:9811/metrics`, so both access points land in
Grafana Cloud Mimir through the central Alloy (`prometheus.scrape "srm"`,
`job="srm"`, every 60 s). The dashboard is **On-prem — Wi-Fi Mesh**
([`dashboards/wifi-mesh.json`](../dashboards/wifi-mesh.json)).

**Why an API exporter and not SNMP:** the mesh is two units.

| Node | Model | Role | Address |
|---|---|---|---|
| Office-AP | RT6600ax | primary (AP mode) | 192.168.139.4 |
| Upstairs-AP | WRX560 | satellite, wired to Office-AP's WAN port (`wp1`) | link-local only (169.254.x) |

A satellite has no LAN address, web UI, SSH or SNMP of its own; the primary
manages it over 169.254.0.0/16. SRM's SNMP agent would describe the primary
only. The primary's `SYNO.Mesh.*` API reports every node, so one exporter
covers both, and a third unit added to the mesh shows up with no change here.

Stdlib-only Python 3.10, matching LXC 105 (`grafana-stack`), and installed the
same way as [`sites-live`](../sites-live/README.md).

## Metrics

Every per-node series carries `node` (the SRM node name) and `node_id`.

| Metric | Meaning |
|---|---|
| `srm_up` | 1 when every API read in the collection succeeded |
| `srm_collect_duration_seconds` | time spent reading the API |
| `srm_mesh_node_online` / `srm_mesh_node_status_good` | SRM's `network_status == online` / `node_status == good` |
| `srm_mesh_node_connected_devices` | clients on the node |
| `srm_mesh_node_parent_id` | mesh parent; -1 for the primary |
| `srm_mesh_node_wireless_backhaul` | satellites only: 1 wireless, 0 wired |
| `srm_mesh_node_ethernet_uplink` | 1 if the node reaches its parent over Ethernet |
| `srm_mesh_node_rate_bytes_per_second{direction}` | node throughput |
| `srm_mesh_node_info{model,firmware,role}` | always 1 |
| `srm_mesh_node_uptime_seconds` | since boot |
| `srm_mesh_node_cpu_usage_percent` | CPU |
| `srm_mesh_node_memory_{total,used,reserved}_bytes` | RAM as SRM counts it |
| `srm_mesh_radio_channel{band}` | 0 when the radio is idle or absent |
| `srm_mesh_radio_rate_bytes_per_second{band,direction}` | per-radio throughput |
| `srm_mesh_port_link_up{port}` / `srm_mesh_port_speed_bytes_per_second{port}` | Ethernet links; `wp1` is WAN, `lp1`–`lp4` LAN |

About 70 series in total. Serial numbers are never exported.

**Units.** SRM does not label `current_rate_*`. It is bytes per second: on
2026-12-08 the primary's summed radio rates read about 37 KB/s in the API
against about 50 KB/s in its own `/proc/net/dev` counters over the same window,
which is sampling noise. A bit-based unit would be off by 8x.

**WRX560 quirk.** The WRX560 has one 5 GHz radio. SRM lists it as both `5G-1`
and `5G-2` with identical rates and channel 0 on `5G-2`. Read `5G-1` for
Upstairs-AP; summing both double-counts.

## Credentials

The `SYNO.Mesh.*` APIs are admin-only in SRM. The exporter logs in with the
account in `SRM_USER` / `SRM_PASSWORD`, over HTTPS (`SRM_URL`, default
`https://192.168.139.4:8001`; SRM's certificate is self-signed, so it is not
verified, but the password stays off the wire). The session is reused across
scrapes and renewed on SRM's session-expiry codes (105/106/107/119).

The values live only in a 0600 `/etc/default/srm-exporter` on LXC 105 and in
Bitwarden; never in git.

## Deploy

On LXC 105, from the gitops checkout, with the password in the environment
(never as an argument):

```bash
cd /opt/drosera && git pull --ff-only
SRM_USER=<account> SRM_PASSWORD=<from Bitwarden> srm-exporter/deploy.sh
curl -s localhost:9811/metrics | grep '^srm_up'
```

A plain re-run of `srm-exporter/deploy.sh` (no variables) refreshes the code
and unit and keeps the existing credentials. One collection by hand, without
the service: `SRM_USER=… SRM_PASSWORD=… python3 -m srm_exporter --once` from
this directory.

## Logs

The same primary forwards its Log Center to Alloy: SRM **Log Center → Send
logs to a syslog server**, IETF format over TCP to `192.168.139.20:1514`. Alloy
(`loki.source.syslog "srm"`) labels the stream `log_source="srm_syslog"` with
`host`, `app` and `level`, and the dashboard's last row shows it.

The listener is plain TCP with no authentication and is published on every
interface of LXC 105, so any device on the LAN can write lines into that
stream, and `host` is taken from the message header unverified. Treat it as
LAN-grade evidence, like the rest of the on-prem logs. SRM can also send TLS
syslog; switching to it would need a certificate on the Alloy side.

## Tests

```bash
cd srm-exporter && python3 -B -m unittest discover -s tests -t . -v
```

The suite drives the metric builder with a recorded API payload
(`tests/fixtures/mesh.json`, serials redacted) and runs the collector against an
in-process fake SRM: login reuse, re-login after an expired session, one failed
API, a bad password. CI: `srm-exporter-tests`.
