"""Publish the Wi-Fi mesh state as a schema-1 status file (drosera#347).

Reads srm-exporter's /metrics (the exporter already holds the SRM session, so
no credential is needed here), reduces it to up/down, backhaul and a client
count per AP, and writes ``<out>/wifi-mesh.json`` by temp-file-then-rename.
Counts and states only: no client names, MACs, IPs or serials.

Stdlib only; the host that runs it is not LXC 105.
"""
from __future__ import annotations

import argparse
import json
import logging
import os
import re
import sys
import tempfile
import urllib.request
from datetime import datetime, timezone

LOG = logging.getLogger("wifi_mesh_status")

SCHEMA = 1
SOURCE = "wifi-mesh"
# Nodes the file may name (the issue names these two). Anything else the mesh
# grows is counted in the summary but never named.
DEFAULT_NODES = ("Office-AP", "Upstairs-AP")

_LINE = re.compile(r'^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{(.*)\})?\s+(\S+)$')
_LABEL = re.compile(r'(\w+)="((?:[^"\\]|\\.)*)"')


def parse_metrics(text: str) -> dict[str, list[tuple[dict[str, str], float]]]:
    out: dict[str, list[tuple[dict[str, str], float]]] = {}
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        m = _LINE.match(line)
        if not m:
            continue
        try:
            value = float(m.group(3))
        except ValueError:
            continue
        labels = dict(_LABEL.findall(m.group(2) or ""))
        out.setdefault(m.group(1), []).append((labels, value))
    return out


def _by_id(series, name) -> dict[str, float]:
    return {lb.get("node_id", ""): v for lb, v in series.get(name, [])}


def build_status(text: str, now: datetime, allowed=DEFAULT_NODES) -> dict:
    """Reduce an exporter scrape to the status document.

    Raises ValueError when the scrape cannot be trusted (exporter reports
    srm_up 0, or no nodes): the caller then leaves the old file to go stale
    rather than publishing a guess.
    """
    s = parse_metrics(text)
    up = s.get("srm_up")
    if not up or up[0][1] != 1:
        raise ValueError("srm_up is not 1")
    names = {lb.get("node_id", ""): lb.get("node", "") for lb, _ in s.get("srm_mesh_node_online", [])}
    if not names:
        raise ValueError("no mesh nodes in scrape")
    online = _by_id(s, "srm_mesh_node_online")
    good = _by_id(s, "srm_mesh_node_status_good")
    clients = _by_id(s, "srm_mesh_node_connected_devices")
    parent = _by_id(s, "srm_mesh_node_parent_id")
    wireless = _by_id(s, "srm_mesh_node_wireless_backhaul")

    def need(series: dict, nid: str, name: str) -> float:
        if nid not in series:
            raise ValueError(f"{name} missing for a node")
        return series[nid]

    nodes = []
    for nid, name in sorted(names.items(), key=lambda kv: kv[1]):
        # A series the exporter should always emit but did not is a bad scrape,
        # never a healthy-looking default.
        is_up = need(online, nid, "online") == 1
        good_v = need(good, nid, "status_good")
        n_clients = need(clients, nid, "connected_devices")
        primary = need(parent, nid, "parent_id") == -1
        if primary:
            link = "none"
        else:
            link = "wireless" if need(wireless, nid, "wireless_backhaul") == 1 else "wired"
        if not is_up:
            quality = "down"
        elif primary:
            quality = "none"
        else:
            quality = "good" if good_v == 1 else "degraded"
        if name not in allowed:
            continue
        nodes.append({
            "name": name,
            "up": is_up,
            "backhaul": link,
            "backhaul_quality": quality,
            "clients": int(n_clients),
        })
    return {
        "schema": SCHEMA,
        "generated_at": now.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "source": SOURCE,
        "nodes": nodes,
        "summary": {
            "nodes_total": len(names),
            "nodes_up": sum(1 for nid in names if online[nid] == 1),
            "clients": int(sum(clients[nid] for nid in names)),
        },
    }


def write_atomic(path: str, doc: dict) -> None:
    """Temp file in the same directory, then rename (CIFS in-place writes are unreliable)."""
    d = os.path.dirname(path) or "."
    # mkdir, not makedirs: with the share unmounted the parent is absent and
    # this must fail instead of writing a local copy under the mount point.
    if not os.path.isdir(d):
        os.mkdir(d)
    fd, tmp = tempfile.mkstemp(prefix=".wifi-mesh.", suffix=".tmp", dir=d)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(doc, f, indent=2)
            f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--metrics-url", default=os.environ.get("SRM_METRICS_URL", "http://192.168.139.20:9811/metrics"))
    ap.add_argument("--out", default=os.environ.get("STATUS_DIR", "/mnt/neptune-lentago/web/status"))
    ap.add_argument("--nodes", default=",".join(DEFAULT_NODES), help="comma-separated node names the file may name")
    args = ap.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    try:
        with urllib.request.urlopen(args.metrics_url, timeout=10) as r:
            text = r.read().decode()
        doc = build_status(text, datetime.now(timezone.utc), tuple(n for n in args.nodes.split(",") if n))
    except (OSError, ValueError) as e:
        # Leave the last file in place: it goes stale on its own generated_at.
        LOG.error("not publishing: %s", e)
        return 1
    try:
        write_atomic(os.path.join(args.out, "wifi-mesh.json"), doc)
    except OSError as e:
        LOG.error("not publishing: write failed: %s", e)
        return 1
    LOG.info("wrote %s/wifi-mesh.json (%d nodes up of %d)", args.out, doc["summary"]["nodes_up"], doc["summary"]["nodes_total"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
