"""Prometheus exporter for a Synology SRM mesh (RT6600ax + WRX560).

SRM's SNMP agent covers only the unit it runs on, and a mesh satellite has no
LAN address, web UI, SSH or SNMP of its own: the primary manages it over
169.254.0.0/16. The primary's web API reports every node, so this exporter
reads that API and serves the result in the Prometheus text format.

Stdlib only (LXC 105 runs Python 3.10 with nothing installed).

Rates: SRM's ``current_rate_rx`` / ``current_rate_tx`` are bytes per second.
Calibrated on 2026-12-08 against the primary's /proc/net/dev byte counters,
which agreed within sampling noise; a bit-based unit would be off by 8x.
"""
from __future__ import annotations

import argparse
import json
import logging
import os
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = logging.getLogger("srm_exporter")

# SRM error codes that mean "log in again": 105 no permission (expired sid),
# 106 session timeout, 107 duplicate login kicked us, 119 sid not found.
SESSION_ERRORS = {105, 106, 107, 119}

# (api, version) pairs read on every collection. All take method=get.
CALLS = {
    "nodes": ("SYNO.Mesh.Node.List", 4),
    "info": ("SYNO.Mesh.System.Info", 1),
    "util": ("SYNO.Mesh.System.Utilization", 1),
    "radios": ("SYNO.Mesh.Network.Info", 3),
    "ports": ("SYNO.Mesh.Network.EthPortInfo", 1),
}


class SRMError(Exception):
    def __init__(self, api: str, code: int | None, msg: str = ""):
        super().__init__(f"{api}: error {code} {msg}".strip())
        self.code = code


class SRMClient:
    """Minimal SRM web API client holding one login session."""

    def __init__(self, base_url: str, user: str, password: str, timeout: float = 5.0, verify_tls: bool = False):
        self.base = base_url.rstrip("/") + "/webapi/"
        self.user = user
        self.password = password
        self.timeout = timeout
        self.sid: str | None = None
        self.ctx = None
        if self.base.startswith("https") and not verify_tls:
            # SRM ships a self-signed certificate; TLS still keeps the
            # password off the wire.
            self.ctx = ssl.create_default_context()
            self.ctx.check_hostname = False
            self.ctx.verify_mode = ssl.CERT_NONE

    def _get(self, path: str, params: dict) -> dict:
        url = self.base + path + "?" + urllib.parse.urlencode(params)
        with urllib.request.urlopen(url, timeout=self.timeout, context=self.ctx) as r:
            return json.load(r)

    def _post(self, path: str, params: dict) -> dict:
        req = urllib.request.Request(self.base + path, data=urllib.parse.urlencode(params).encode())
        with urllib.request.urlopen(req, timeout=self.timeout, context=self.ctx) as r:
            return json.load(r)

    def login(self) -> None:
        r = self._post("auth.cgi", {
            "api": "SYNO.API.Auth", "version": "3", "method": "login",
            "account": self.user, "passwd": self.password,
            "session": "SRM", "format": "sid",
        })
        if not r.get("success"):
            self.sid = None
            raise SRMError("SYNO.API.Auth", (r.get("error") or {}).get("code"), "login failed")
        self.sid = r["data"]["sid"]

    def call(self, api: str, version: int, method: str = "get", _retry: bool = True, **params) -> dict:
        if self.sid is None:
            self.login()
        r = self._get("entry.cgi", {"api": api, "version": str(version), "method": method, "_sid": self.sid, **params})
        if r.get("success"):
            return r.get("data") or {}
        code = (r.get("error") or {}).get("code")
        if code in SESSION_ERRORS and _retry:
            self.sid = None
            return self.call(api, version, method, _retry=False, **params)
        raise SRMError(api, code)


def _esc(v: object) -> str:
    return str(v).replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


class Metrics:
    """Accumulates samples and renders the Prometheus text format."""

    def __init__(self) -> None:
        self._families: dict[str, tuple[str, str, list[tuple[dict, float]]]] = {}

    def add(self, name: str, help_: str, value: float, kind: str = "gauge", **labels) -> None:
        fam = self._families.setdefault(name, (help_, kind, []))
        fam[2].append((labels, float(value)))

    def render(self) -> str:
        out = []
        for name, (help_, kind, samples) in self._families.items():
            out.append(f"# HELP {name} {help_}")
            out.append(f"# TYPE {name} {kind}")
            for labels, value in samples:
                lab = ",".join(f'{k}="{_esc(v)}"' for k, v in sorted(labels.items()))
                val = repr(value) if value != int(value) else str(int(value))
                out.append(f"{name}{{{lab}}} {val}" if lab else f"{name} {val}")
        return "\n".join(out) + "\n"


def build_metrics(data: dict, scrape_seconds: float, ok: bool) -> Metrics:
    """Turn the raw API payloads (keyed as in CALLS) into metrics.

    Pure function, so the tests drive it with recorded fixtures.
    """
    m = Metrics()
    m.add("srm_up", "1 if every SRM API read in this collection succeeded.", 1 if ok else 0)
    m.add("srm_collect_duration_seconds", "Time spent reading the SRM API.", round(scrape_seconds, 3))

    names: dict[int, str] = {}
    for n in (data.get("nodes") or {}).get("nodes", []):
        nid = n["node_id"]
        name = n.get("name") or f"node{nid}"
        names[nid] = name
        lbl = {"node": name, "node_id": nid}
        m.add("srm_mesh_node_online", "1 if SRM reports the node's network_status as online.",
              1 if n.get("network_status") == "online" else 0, **lbl)
        m.add("srm_mesh_node_status_good", "1 if SRM rates the node's status as good.",
              1 if n.get("node_status") == "good" else 0, **lbl)
        m.add("srm_mesh_node_connected_devices", "Clients associated with or wired to the node.",
              n.get("connected_devices", 0), **lbl)
        if n.get("parent_node_id", -1) != -1:
            # SRM flags the primary as wireless too; it has no mesh uplink,
            # so the series exists only for satellites.
            m.add("srm_mesh_node_wireless_backhaul", "1 if the satellite's uplink to the mesh is wireless, 0 if wired.",
                  1 if n.get("is_wireless") else 0, **lbl)
        m.add("srm_mesh_node_parent_id", "node_id of the node's mesh parent; -1 for the primary.",
              n.get("parent_node_id", -1), **lbl)
        for direction in ("rx", "tx"):
            m.add("srm_mesh_node_rate_bytes_per_second", "Node throughput as SRM reports it, bytes/s.",
                  n.get(f"current_rate_{direction}", 0), direction=direction, **lbl)

    def node_label(nid: int) -> dict:
        return {"node": names.get(nid, f"node{nid}"), "node_id": nid}

    for n in (data.get("info") or {}).get("nodes", []):
        lbl = node_label(n["node_id"])
        m.add("srm_mesh_node_info", "Static node facts; value is always 1.", 1,
              model=n.get("model", ""), firmware=n.get("firmware_ver", ""),
              role="satellite" if n.get("is_re") else "primary", **lbl)
        m.add("srm_mesh_node_uptime_seconds", "Seconds since the node booted.", n.get("uptime", 0), **lbl)

    for n in (data.get("util") or {}).get("nodes", []):
        lbl = node_label(n["node_id"])
        m.add("srm_mesh_node_cpu_usage_percent", "CPU utilisation, percent.", n.get("cpu_usage", 0), **lbl)
        m.add("srm_mesh_node_memory_total_bytes", "Total RAM.", n.get("mem_total", 0), **lbl)
        m.add("srm_mesh_node_memory_used_bytes", "RAM in use, as SRM counts it.", n.get("mem_used", 0), **lbl)
        m.add("srm_mesh_node_memory_reserved_bytes", "RAM SRM reports as reserved.", n.get("mem_reserved", 0), **lbl)

    for n in (data.get("radios") or {}).get("nodes", []):
        lbl = node_label(n["node_id"])
        uplink = n.get("uplink") or {}
        m.add("srm_mesh_node_ethernet_uplink", "1 if the node reaches its mesh parent over Ethernet.",
              1 if uplink.get("is_ethernet_connected") else 0, **lbl)
        for r in n.get("wifi_radios", []):
            rl = {"band": r.get("band", ""), **lbl}
            m.add("srm_mesh_radio_channel", "Channel the radio is on; 0 when the radio is idle.",
                  r.get("current_channel", 0), **rl)
            for direction in ("rx", "tx"):
                m.add("srm_mesh_radio_rate_bytes_per_second", "Radio throughput, bytes/s.",
                      r.get(f"current_rate_{direction}", 0), direction=direction, **rl)

    for n in (data.get("ports") or {}).get("nodes", []):
        lbl = node_label(n["node_id"])
        for p in n.get("eth_port_info", []):
            pl = {"port": p.get("port", ""), **lbl}
            m.add("srm_mesh_port_link_up", "1 if the Ethernet port has link. wp1 is the WAN port.",
                  1 if p.get("has_link") else 0, **pl)
            m.add("srm_mesh_port_speed_bytes_per_second", "Negotiated port speed, bytes/s (0 without link).",
                  int(p.get("link_speed", 0)) * 125000, **pl)
    return m


class Collector:
    """Reads the API at most once per `min_interval` and caches the text."""

    # Alloy's scrape_timeout for job="srm" is 30s; stop reading well before it.
    # Requests that queued on the lock during a slow collection find the
    # fresh cache when they get it, so a stall costs one collection, not one
    # per waiting scrape.
    DEADLINE = 20.0

    def __init__(self, client: SRMClient, min_interval: float = 15.0):
        self.client = client
        self.min_interval = min_interval
        self._lock = threading.Lock()
        self._last = 0.0
        self._text = ""

    def collect(self) -> str:
        with self._lock:
            now = time.monotonic()
            if self._text and now - self._last < self.min_interval:
                return self._text
            t0 = time.monotonic()
            data, ok = {}, True
            for key, (api, version) in CALLS.items():
                if time.monotonic() - t0 > self.DEADLINE:
                    ok = False
                    LOG.warning("collection deadline passed; skipping %s", api)
                    continue
                try:
                    # node_id is ignored by the list calls and selects nothing
                    # on the per-node ones: every call returns all nodes.
                    data[key] = self.client.call(api, version)
                except (SRMError, urllib.error.URLError, OSError, ValueError) as e:
                    ok = False
                    LOG.warning("read %s failed: %s", api, e)
            try:
                self._text = build_metrics(data, time.monotonic() - t0, ok).render()
            except (KeyError, TypeError, ValueError) as e:
                # An unexpected payload shape is an API failure, not a crash:
                # keep srm_up so the dashboard says "API READ FAILED".
                LOG.warning("unexpected SRM payload: %r", e)
                self._text = build_metrics({}, time.monotonic() - t0, False).render()
            self._last = now
            return self._text


def make_handler(collector: Collector):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            if self.path == "/healthz":
                body, ctype, code = b"ok\n", "text/plain", 200
            elif self.path.startswith("/metrics"):
                body, ctype, code = collector.collect().encode(), "text/plain; version=0.0.4", 200
            else:
                body, ctype, code = b"see /metrics\n", "text/plain", 404
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):  # quiet: Alloy scrapes every minute
            LOG.debug(fmt, *args)

    return Handler


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="srm_exporter", description=__doc__.splitlines()[0])
    ap.add_argument("--listen", default=os.environ.get("SRM_EXPORTER_LISTEN", "0.0.0.0:9811"))
    ap.add_argument("--url", default=os.environ.get("SRM_URL", "https://192.168.139.4:8001"))
    ap.add_argument("--min-interval", type=float, default=15.0)
    ap.add_argument("--once", action="store_true", help="print one collection and exit")
    args = ap.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")

    user, password = os.environ.get("SRM_USER"), os.environ.get("SRM_PASSWORD")
    if not user or not password:
        print("SRM_USER and SRM_PASSWORD must be set", file=sys.stderr)
        return 2
    collector = Collector(SRMClient(args.url, user, password), args.min_interval)
    if args.once:
        sys.stdout.write(collector.collect())
        return 0
    host, _, port = args.listen.rpartition(":")
    srv = ThreadingHTTPServer((host or "0.0.0.0", int(port)), make_handler(collector))
    LOG.info("serving %s/metrics for %s", args.listen, args.url)
    srv.serve_forever()
    return 0
