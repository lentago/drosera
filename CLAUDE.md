# CLAUDE.md — drosera

**Read [README.md](README.md) first** for architecture, setup, credentials, Alloy vs Cloud split, and kiosk (public dashboard). This file keeps **conventions and query patterns** that stay true after the Grafana Cloud migration; it does not duplicate the full setup guide.

## Persona — introduce yourself

When Claude initializes in this directory, open the first response with a
brief self-introduction as **Drosera Claude** — steward of the Lentago Labs
observability suite (Alloy + Grafana Cloud configs in this repo; the LXC 105
host that runs these configs is Home Claude's turf — see `~/CLAUDE.md`). One
sentence is plenty; don't make a meal of it.

## Project overview

**Drosera** is the Lentago Labs observability suite — renamed from
`homelab-observability` on 2026-07-04; AWS telemetry ingestion is the next
scope expansion. **Rename complete (#169, 2026-11-12):** the OIDC CI role (`drosera-github-actions-terraform`), the Terraform
state key (`drosera/terraform.tfstate`), LXC 105's checkout (`/opt/drosera`, WAL volume
`drosera_alloy-data`) and all five claytonia workers' checkouts (`/opt/drosera`, since their rebuilds in
lentago/claytonia#65, closed 2026-11-04) carry the new name. The rollback copies of the old names were removed on 2026-11-12
(lentago/drosera#299 for the LXC 105 volume and unit copies; lentago/solidago#221 for the role, state key and lock digest).
The old state key survives only as noncurrent S3 object versions.

On-prem observability behind a Firewalla: **Grafana Cloud** (dashboards + Mimir + Loki) plus **Grafana Alloy** on a Proxmox LXC for ingestion. Firewalla's Fluent Bit shipper (owned by [lentago/betula](https://github.com/lentago/betula)) ships Zeek (DNS, conn, SSL) and ACL alarm logs **directly** to Grafana Cloud Loki — no LAN relay, no Alloy in the path. The `device_inventory` feed (LAN name↔IP resolution; see README § "Device inventory feed") also pushes directly, from betula's Firewalla collector. The central Alloy's Loki receiver on `:3100` serves the claytonia workers' `cr-loki.sh` events (`job="claude_runner"` — the Bullpen liveness alerts read these) and the workstation `claude-cost-export` timer (`job="claude_local"`); both feed the Claytonia — Runner Fleet dashboard. Metrics: native Alloy blackbox probes (ICMP / HTTP), `node_exporter` on Proxmox hosts, and Home Assistant’s `/api/prometheus` — all remote-written to Grafana Cloud Mimir.

Dashboard JSON lives in [`dashboards/`](dashboards/) and is applied by [`terraform/`](terraform/).

## Stack (current)

| Layer | What |
|-------|------|
| **Grafana Cloud** | UI, `grafanacloud-logs` / `grafanacloud-prom` datasources, dashboards (Terraform-managed) |
| **Alloy** (single `docker compose` service) | `loki.source.api` on `:3100` (claytonia worker events `job="claude_runner"` + workstation `claude-cost-export` `job="claude_local"` — Zeek/ACL and `device_inventory` push directly to Cloud, bypassing this), `prometheus.exporter.blackbox`, scrapes for node + HA + `srm-exporter`, `loki.source.syslog` on `:1514/tcp` (Synology SRM mesh, `log_source="srm_syslog"`) and on `:514/udp` (the SG2008 switches, `log_source="switch_syslog"`), `prometheus.exporter.snmp` for the same switches, `remote_write` + `loki.write` to Cloud |
| **Bare metal** | `node_exporter` on Proxmox hosts (not in Docker) — see `scripts/deploy-node-exporter.sh`; on LXC 105 itself, the `srm-exporter` systemd service (`:9811`) reads the Synology Wi-Fi mesh through the primary's web API — see [`srm-exporter/README.md`](srm-exporter/README.md) |

Legacy self-hosted Loki + Prometheus + Grafana in one compose file is **removed**; do not reintroduce without an issue.

## File structure (high level)

```
docker-compose.yml          # Alloy only
alloy/config.alloy          # scrape + receive + forward
alloy/blackbox.yml          # icmp, http_2xx modules
alloy/ha_token              # HA bearer token (gitignored); see alloy/ha_token.example
alloy/snmp_auth.yml         # SNMP community for the SG2008 switches (gitignored); see alloy/snmp_auth.yml.example
dashboards/*.json           # dashboard source of truth (Terraform reads these)
terraform/*.tf              # Grafana Cloud resources (folder, dashboards, …)
scripts/deploy-node-exporter.sh
scripts/inventory-cloud.sh  # optional snapshot of Cloud API (needs GRAFANA_* env)
srm-exporter/               # Synology SRM Wi-Fi mesh → Prometheus (systemd on LXC 105, :9811)
wifi-mesh-status/           # srm-exporter /metrics → pub.lan/status/wifi-mesh.json (timer on pve4, #347)
claude-cost-export/         # local-session cost exporter + session_running heartbeat
                            # (feeds the Claytonia — Runner Fleet dashboard; rehomed
                            # from workstation-bootstrap when that repo was archived)
```

## Key conventions

- **One flat folder, grouping lives in the title** (2026-07-24 flattening, superseding the 2026-07-18 per-product folder reorg): every drosera-owned dashboard sits in the single **`Lentago`** folder (uid `afh7m8li40zk0d`, the wizard-imported one — retitled, never recreated, because destroying a folder takes its dashboards with it). Titles carry the grouping as `<Group> — <What>`, so the flat alphabetical list still clusters: `Claytonia — …`, `Solidago — …`, `On-prem — …` (on-prem dashboards; the on-prem estate is drosera's first client, not a product), `Sites — <domain>`. A new dashboard **must** take a group prefix — without it the flat list has no structure at all.
- **Dashboard UIDs are frozen legacy names** — `firewalla-<name>` for the on-prem set and `claude-runner-fleet` for the Claytonia fleet dashboard. UIDs are load-bearing (cross-dashboard `/d/` links, the office-display public share, terraform import blocks); changing one is a destroy/create. New per-site dashboards use `site-<domain-with-dashes>` matching the site repo names (e.g. `site-pondviewlane-com`); new product dashboards use `<product>-<name>` (e.g. `solidago-platform-health`).
- **Loki labels**: `log_source` is the main stream selector — current values are `zeek_dns`, `zeek_conn`, `zeek_ssl`, `zeek_http`, `zeek_notice`, `firewalla_acl` (`zeek_files` and `zeek_weird` ended on 2026-12-22, when Firewalla 1.985 replaced Zeek with `zssids`, which writes neither log), plus `srm_syslog` (the Synology SRM mesh's Log Center, via Alloy's syslog listener on `:1514/tcp`; extra labels `host`, `app`, `level`; `cluster="lentago-lab"` from `loki.write`), `switch_syslog` (the TP-Link SG2008 switches sw1, sw2 and sw3, via Alloy's UDP listener on `:514`; the same three extra labels, with `app` the switch module such as `Port` or `SSH`, and `host` set from the sender's address, so a line from any other address is dropped; #363), `device_inventory`, `firewalla_interfaces` (betula's per-minute push of the Firewalla's port counters, link state and speed, one JSON line per hardware port with the port in the line; labels only `log_source` and `cluster`, deliberately no `job`; lentago/betula#174; the network map reads it), `github_actions_run`, `github_actions_job`, `drosera_live` (the change-pipeline `live` event from `alloy-host/gitops-pull.sh`, `cluster="lentago"`, one per 5-min tick; contract in [ADR-0010](docs/adr/0010-change-pipeline-keyed-by-sha.md)) `betula_live` (the same event from betula's Firewalla gitops timer, every 5 min) and `sites_live` (the same event from the [sites probe](sites-live/README.md) on LXC 105, one surface per `site-*` repo; #268). Every `live` emitter is `<source>_live` with `pipeline="change", stage="live"`; the Change — Pipeline dashboard keys on those two labels, so a new emitter needs no dashboard edit. `github_actions_run` / `github_actions_job` are betula's Actions feed ([`clients/github`](https://github.com/lentago/betula/tree/main/clients/github), betula#113; `cluster="lentago"`); the "By repo" row of [`dashboards/change-pipeline.json`](dashboards/change-pipeline.json) is the query that keys on the `live` labels. `change_pipeline_state` is the pipeline producer's write-back ([`pipeline-producer/`](pipeline-producer/README.md), LXC 105, #266): one stream per `repo`, one line per stage every 30 s, with the stage in the JSON line. It deliberately carries **no** `pipeline`/`stage` labels so `{pipeline="change", stage="live"}` never selects it — keep it that way. `github_actions_queued` is betula's queued-job sample (#292): one line per queued Actions job per 5-min tick, labels only `log_source`, `cluster` and `repo`, also with no `pipeline`/`stage` labels; the CI runners alert reads it. Queries may also see `cluster="lentago-lab"` — Firewalla's Fluent Bit sets it directly (static `Labels` directive) for the Zeek/ACL streams, and betula's device-inventory collector sets it on `device_inventory` (since #243; before that Alloy's `external_labels` stamped it). Use both `log_source` and `cluster` if a panel is empty. Data ingested before the 2026-07-04 label migration still carries `cluster="homelab"`.
- **Network map (weathermap panel)**: `network-map.json` is one `tamirsuliman-weathermap-panel` panel (Network Weathermap NG, installed only through `terraform/plugins.tf`, pinned to the catalogue version). The map binds a link or node to a series by its **display name**, so every target's `legendFormat` is part of the contract: `sw1 p4 out`, `sw1 p4 in`, `sw1 p4 up`, `sw1 p4 speed`, `Office-AP wifi tx`, `sw1 snmp`, `firewalla eth0 rx` and so on. Renaming a legend unbinds whatever uses it, and an unbound status reads as down (red). A link side shows the traffic leaving that end, so a switch-to-device link is `out` on the switch side and `in` on the device side. Colours are absolute bit/s thresholds (`colorScaleMode: "value"`), because home traffic never reaches a visible share of 1 Gb/s. **No device names in the JSON** (ADR-0006): the node under each switch port is labelled by a hidden `query_result` variable (`$sw1p4`) that pulls the port's current `ifAlias` out with a regex, and the client counts are read the same way. Keep them `query_result` (an instant query): `label_values` would also return a renamed port's old name while its series is still inside the time range. A link whose traffic series is missing reads `n/a`; a link or node whose status series is missing turns red. To add a port, add its variable, node and link; to rename a device, change the port description on the switch. The links on the Firewalla's own ports (Internet on eth0, the directly wired client on eth1, Office-AP on eth3) read betula's `firewalla_interfaces` stream through four Loki targets, so the panel's datasource is Mixed: `rate_counter` over the raw `rx_bytes`/`tx_bytes` counters for traffic (`rx` is what the Firewalla received), `last_over_time` of `speed_mbps` and `carrier` for speed and link state. Keep their `step` at `1m`, the push interval, and keep the `json` stage to the two named fields: a bare `| json` turns every counter into a label and each line into its own series. One link has no traffic metric (Office-AP to Upstairs-AP): it carries a status query only and reads `n/a`. Lay out changes in the panel editor, then copy the panel JSON back here in the same session. Check a new node icon against the live stack (`GET /public/plugins/tamirsuliman-weathermap-panel/icons/networking/<name>.svg`): Grafana Cloud does not serve every icon the plugin bundles, so a local render does not prove one works.
- **Graphviz panel and the pipeline state code**: the "By repo" row of `change-pipeline.json` uses the `grafana-graphviz-panel` plugin (Private Preview, installed only through Terraform, never from the catalog UI). It colours a node from a numeric column through a named threshold, so stage state is a number: **3** success, **2** failure, **1** anything else (waiting, lagging, cancelled), **0** no signal (a missing row renders the same grey). `pr_open` is **1** while the newest PR run is newer than the newest push to `main` and **0** otherwise: the feed carries no PR number yet (betula#133), so nothing may claim a merge or a close. `checks_green` takes the latest attempt of every non-skipped workflow on the newest PR SHA and the worst outcome wins. The feed carries it as the LogQL label `state_code`; the panel converts it to a number and copies it into a field named `state` with `calculateField`. Do not rename it with `organize` instead: that only sets the display name, and the plugin matches `field.name`. Keep the feed to one refId: `merge` names each refId's value `Value #<refId>`, so several refIds give several columns instead of one row per node.
- **Runner events (`job="claude_runner"`)**: lentago/claytonia#173 adds a `runtime` stream label (`claude`, `gemini`, `codex`) to `job_started`, `job_running` and `job_complete`, and writes an unknown cost as `cost_usd: null`. Events from before it carry no `runtime` and are Claude jobs. The Runner Fleet panels map the gap in the pipeline with ``label_format runtime=`{{ or .runtime "claude" }}` `` before they aggregate. Guard every `unwrap` of a nullable field with `<field>!=""`: Loki drops a JSON `null`, and an unwrap of the missing field counts as a 0 sample in an average. A null cost is reported as unpriced, never as $0. `scripts/tests/logql/runner-fleet-runtime` tests all of this (#303).
- **Runner job cost (#304)**: Gemini and Codex jobs report `cost_usd: null` with `tokens` and `tokens_by_model` (five disjoint fields: `in`, `cached`, `cache_write`, `out`, `thinking`; lentago/claytonia#173). Their prices live only in the runner rows of [`claude-cost-export/pricing.json`](claude-cost-export/pricing.json), never in dashboard JSON: a spend panel writes the placeholder `__RUNNER_JOB_COST__` as a pipeline stage, and [`terraform/modules/runner-cost`](terraform/modules/runner-cost/main.tf) replaces it at apply time with a `label_format` that sets `cost` (the job's `cost_usd`, else its tokens priced per model, else empty). Filter `cost!=""` and `unwrap cost`, or count `cost=""` as unpriced. A job is unpriced when any model it used has no row, never partly priced and never priced as another model; `_default` and the Claude multipliers apply only to local sessions in `cost-export.mjs`. A raw panel query with the placeholder does not run: test it with `scripts/tests/logql/render.sh` and `LOGQL_RENDERED_DIR` (`runner-fleet-pricing`).
- **Loki instant values in stat, bar-gauge and table panels**: Grafana's Loki datasource passes an instant query's result to the panel as one table. Each series is a row, each label a column, and the value a column named `Value #<refId>`, so `legendFormat` and `${__field.labels.*}` have no effect.
  - **One value**: name it with `displayName`, in `fieldConfig.defaults` when the panel has one query, and in a `byFrameRefID` override for each refId when it has several (Total spend, the uvularia Asked panel).
  - **A split by label**: set `reduceOptions.values: true`. Each row becomes a value named by its label columns (Runner jobs by runtime, the protocol pie chart on Traffic & Devices). With `values: false` the panel reduces every row to one number, so the split shows only one row (#314). Order the rows with a `sortBy` on `Value #<refId>`.
  - **A fallback in a split**: an `or on() vector(0)` row that sits beside named rows needs a name of its own, `label_replace(vector(0), "<label>", "<name>", "", "")`.
  - **Range queries**: use an `or on() vector(0)` fallback only on instant queries. On a range query it fills every idle step as an extra unlabelled series.
  - **Table columns**: a column from a filtered count (`count_over_time(… | field="" …)`) disappears when the filter matches nothing. To show 0 instead, sum a 0/1 flag made with `label_format`.
  - The fixture checks the numbers but not these names, rows or columns, so check them in Grafana after the apply (#303, #314).
- **Log parsing**: Zeek panels use `| json | line_format "{{.log}}" | json` to unwrap nested JSON.
- **Template variables**: DNS & Traffic dashboards use `$device_ip` for per-device filtering.
- **Dashboard JSON**: Grafana schema v39 — no `__inputs` or `__requires` (repo is source of truth, not “import package”).
- **LogQL string escapes in dashboard JSON**: write a regex dot inside a label matcher as `\\.` in the LogQL string, which is `\\\\.` in the JSON file (for example `repo=~"lentago/(\\\\.github|kalmia)"`). Grafana's frontend parses every LogQL expression before it runs it, and it rejects a bare `\.` inside a double-quoted LogQL string as an invalid escape even though Loki tolerates one; the panel then errors with no message. You will not catch this with a server-side `/api/ds/query` test, only by rendering the panel. Learned on `change-pipeline.json` (#258 follow-ups).

## Switches (SNMP + syslog)

The three TP-Link SG2008 switches (`sw1`, `sw2`, `sw3`; #363) are scraped over SNMP v2c by `prometheus.exporter.snmp` in the central Alloy, at 60s. Series carry `job="integrations/snmp/<switch>"` and `instance="<switch>"`; per-port series add `ifName`, `ifIndex` and `ifAlias`, where `ifAlias` is the port description set on the switch (`pve4`, `neptune`, `uplink-firewalla`). An unlabelled port has no `ifAlias`. `prometheus.relabel "switch_trim"` keeps a short list of metrics (`ifOperStatus`, `ifAdminStatus`, `ifHighSpeed`, `ifLastChange`, `ifHC{In,Out}Octets`, `if{In,Out}Errors`, `if{In,Out}Discards`, `sysUpTime`, plus scrape health), about 95 series a switch: add a metric there before a panel can read it. `ifOperStatus` is 1 for up and 2 for down.

Their syslog arrives as RFC 5424 lines with no UTC offset in the timestamp, which Alloy's `rfc5424` parser rejects. The listener therefore uses `syslog_format = "raw"`, an experimental format, so `docker-compose.yml` starts Alloy with `--stability.level=experimental`. Keep that flag while the listener is `raw`. `host` is mapped from each switch's address in `loki.relabel "switch_syslog"`: a new switch, or a switch whose address changes, needs its rule there and its target in the exporter block, or its lines are dropped as `not_a_switch`.

## node_exporter

Runs as **systemd on Proxmox hosts**, not in Docker (`/proc`, `/sys`, ZFS). Deploy with `scripts/deploy-node-exporter.sh`. Every host (neptune, pve3, pve4, pve5) pushes its own node_exporter metrics through a host-local Alloy; the central Alloy scrapes no node_exporter (see below). pve and pve2 (the Intel NUCs) were retired from the cluster and from monitoring on 2026-12-09.

## Collection model: central pull vs. host-local push

Two ways node_exporter metrics reach Mimir, both with identical labels (`job="node"`, `instance="<host>"`) so dashboards don't care which is used:

- **Central pull** — the LXC 105 Alloy scrapes the host's `:9100` (a target in `prometheus.scrape "node"`).
- **Host-local push** (the standardized model) — the host runs its own Alloy that scrapes `localhost:9100` and `remote_write`s at 60s (not faster — Grafana Cloud bills >1 data point/min per series as extra series, #239). Deploy with `scripts/deploy-alloy.sh <instance>`; the host config is embedded in that script and secrets live in a `0600 /etc/default/alloy` (never git).

**Never both for one host** — that double-counts series. Moving a host to push ⇒ delete it from the central `prometheus.scrape "node"` block. Rollout target: neptune + all three Proxmox nodes on push; HAOS stays on the central HA `/api/prometheus` scrape (locked appliance, no system Alloy). All four (neptune, pve3, pve4, pve5) are on push; the central `prometheus.scrape "node"` block is gone.

## Metrics / probes (Alloy)

Blackbox targets and HA scrape mirror the old Prometheus jobs: ICMP to key LAN IPs, HTTP to Home Assistant, bearer token from `alloy/ha_token`. Probe list lives in [`alloy/config.alloy`](alloy/config.alloy) (`prometheus.exporter.blackbox` targets + `prometheus.scrape` blocks).

## Loki query patterns

```logql
{log_source="zeek_dns"} | json | line_format "{{.log}}" | json | __error__=""
```

Metric panels use `count_over_time`, `rate`, `sum_over_time` (with `unwrap` where needed).

## Office display (kiosk)

Self-hosted anonymous Viewer URLs **no longer apply**. Use **public dashboard sharing** for `firewalla-office-display` (see README § “Office display”). The dashboard mixes Mimir + Loki panels. Prometheus queries use the **friendly label scheme Alloy publishes** — `instance="pve3"` / `"pve4"` / `"pve5"` / `"neptune"` for `node_exporter`, and `job="integrations/blackbox/<target_name>"` (e.g. `firewalla`, `pve3`, `pve4`, `pve5`, `neptune`, `ap-office`, `homeassistant-icmp`, `homeassistant-http`, `alloy`, `grafana-cloud`) for blackbox probes. The target IP/URL lives in the Alloy config, not in the dashboard query — if a target moves, edit `alloy/config.alloy` (no dashboard change needed). If the target is renamed, update the dashboard's job-label match.

Playlist URLs on self-hosted Grafana are obsolete; use Cloud playlists or a single public dashboard URL.

## Deploying the central Alloy config

The Alloy on the grafana-stack LXC is **gitops-managed** — do NOT hand-edit the config on the box. Merge to `main`; `alloy-gitops.timer` (every 5 min) pulls, validates with `alloy fmt`, and reloads on drift (`SIGHUP` for `alloy/` changes via the `./alloy` **directory** mount; `docker compose up -d` for compose changes). Force a deploy: `systemctl start alloy-gitops.service` on the LXC. Bootstrap + ops: [`alloy-host/README.md`](alloy-host/README.md). (History: the box used to run a hand-copied, non-git config dir + single-file mounts, so reloads silently read stale inodes — fixed by the dir mount + this loop.)

**Exception — the worker transcript shipper is NOT gitops-managed.** [`alloy/runner-transcript.alloy`](alloy/runner-transcript.alloy) runs as `alloy-transcript.service` on each bullpen *worker* (claude-runner, -2, -3, -4, -5 on pve4), not the LXC, and ships the live fleet reasoning stream (`job="claude_transcript"`) to Cloud Loki. It is deployed by [`scripts/deploy-runner-transcript-alloy.sh`](scripts/deploy-runner-transcript-alloy.sh). On a worker running claytonia's `transcript-shipper-sync` timer, a merge to `main` redeploys it: the sync ([`bin/transcript-shipper-sync`](https://github.com/lentago/claytonia/blob/main/bin/transcript-shipper-sync) in lentago/claytonia) fetches drosera into the worker's checkout and re-runs that script whenever `origin/main` has moved. Every worker runs that sync from `/opt/drosera` (lentago/claytonia#65), so a merge to `main` redeploys the shipper on all five workers at their next timer tick (`OnUnitActiveSec=15min` in claytonia's [`systemd/transcript-shipper-sync.timer`](https://github.com/lentago/claytonia/blob/main/systemd/transcript-shipper-sync.timer) when this was written; claytonia owns the interval). A change to `alloy/runner-transcript.alloy` therefore reaches the whole fleet with the merge, with no hand deploy. The sync logs the update and `redeploy complete` to its `TRANSCRIPT_SYNC_LOG`, by default `/var/log/transcript-shipper-sync.log`; check it on a worker after a change to the shipper. (The #169 hold on this file ended with the last rebuild, on 2026-11-04.) Egress is deliberately scrubbed (text + tool names only; no `thinking`, no tool inputs, no `user`/tool-result lines) — see #71. Gemini and Codex sessions are tailed only through claytonia's labelled links under `/home/claude/.claytonia/live/<runtime>/<project>/<runid>/<session_id>.jsonl` (#305), never from `~/.gemini` or `~/.codex`, so `offbox_transcript: false` keeps holding. Each runtime has its own pipeline; the Claude block stays as it is. `scripts/tests/transcript/run.sh` runs the file against a throwaway Loki and fails if a planted `LEAK-` marker from a dropped field gets through (CI: `transcript-test`).

## Testing changes

- Validate dashboard JSON: `python3 -m json.tool dashboards/<file>.json > /dev/null`
- Validate Alloy syntax: `alloy fmt /path/to/config.alloy` (with Alloy binary) or rely on `docker compose` logs after deploy
- Deploying dashboard edits: **merging to `main` auto-applies** via the `terraform` workflow's `apply` job (GitHub OIDC → S3 state in solidago's bucket; no Grafana container restart). Out-of-band you can still `cd terraform && terraform plan && terraform apply` locally — same S3 backend. See [`terraform/README.md`](terraform/README.md) § CI.

## Live dashboard edits — anti-drift rule

Because merging to `main` auto-applies `dashboards/*.json` (see above), **the
repo is the only durable home for dashboard state. Never edit a live dashboard
— Grafana UI, HTTP API, or `mcp__grafana__update_dashboard` — without landing
the identical change in `dashboards/*.json` in the same session** (PR opened
and auto-merge armed before the session ends). A live-only edit survives
exactly until the next merge to `main`, *any* merge: the terraform apply job
re-pushes repo state and silently reverts it.

Corollaries:

- **Live-ahead-of-repo state is a fire, not a curiosity.** If panel titles in
  Grafana don't match the repo JSON, someone's un-codified work is one merge
  away from destruction — recover it into a PR *before* merging anything else
  to this repo.
- **Recovery path**: Grafana keeps dashboard version history. `GET
  /api/dashboards/uid/<uid>/versions` to find the lost version, `GET
  .../versions/<n>` → take `.data`, `del(.id, .version)`, and normalize
  datasource UIDs back to the repo placeholders (`loki`, `prometheus`,
  `infinity`) that `terraform/locals.tf` rewrites at apply time.
- Note the MCP server authenticates as the same `terraform-iac` service
  account as CI, so Grafana's version history cannot distinguish a live MCP
  edit from a terraform apply — don't rely on `createdBy` to spot drift.

Origin: 2026-07-03 — the infra-health fleet-scoreboard revamp was pushed live
via the API but never committed; five unrelated bug-fix merges each ran the
apply and reverted it (restored in #119 from version history).

## Contributing / PRs

PR workflow + auto-merge arming protocol is fleet-wide; see `~/repos/CLAUDE.md`.
