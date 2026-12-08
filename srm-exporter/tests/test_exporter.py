"""Unit tests for srm_exporter against a recorded fixture and a fake SRM API.

Run: cd srm-exporter && python3 -B -m unittest discover -s tests -t . -v
"""
import json
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from srm_exporter import exporter

FIXTURE = json.loads((Path(__file__).parent / "fixtures" / "mesh.json").read_text())
API_TO_KEY = {api: key for key, (api, _v) in exporter.CALLS.items()}


def sample(text: str, name: str, **labels) -> float:
    """Value of the one sample of `name` whose labels include `labels`."""
    hits = []
    for line in text.splitlines():
        if line.startswith("#") or not line.startswith(name):
            continue
        head, value = line.rsplit(" ", 1)
        if head != name and not head.startswith(name + "{"):
            continue
        if all(f'{k}="{v}"' in head for k, v in labels.items()):
            hits.append(float(value))
    if len(hits) != 1:
        raise AssertionError(f"{name}{labels}: {len(hits)} matches")
    return hits[0]


class BuildMetricsTest(unittest.TestCase):
    def setUp(self):
        self.text = exporter.build_metrics(FIXTURE, 0.25, True).render()

    def test_up_and_both_nodes_named(self):
        self.assertEqual(sample(self.text, "srm_up"), 1)
        self.assertEqual(sample(self.text, "srm_mesh_node_online", node="Office-AP"), 1)
        self.assertEqual(sample(self.text, "srm_mesh_node_online", node="Upstairs-AP"), 1)

    def test_satellite_is_wired_child_of_primary(self):
        self.assertEqual(sample(self.text, "srm_mesh_node_parent_id", node="Upstairs-AP"), 0)
        self.assertEqual(sample(self.text, "srm_mesh_node_wireless_backhaul", node="Upstairs-AP"), 0)
        self.assertEqual(sample(self.text, "srm_mesh_node_ethernet_uplink", node="Upstairs-AP"), 1)
        self.assertEqual(sample(self.text, "srm_mesh_node_info", node="Upstairs-AP", model="WRX560", role="satellite"), 1)
        self.assertEqual(sample(self.text, "srm_mesh_node_info", node="Office-AP", model="RT6600ax", role="primary"), 1)

    def test_util_and_radios_join_by_node_id(self):
        util = {n["node_id"]: n for n in FIXTURE["util"]["nodes"]}
        self.assertEqual(sample(self.text, "srm_mesh_node_memory_total_bytes", node="Upstairs-AP"), util[1]["mem_total"])
        radio = FIXTURE["radios"]["nodes"][0]["wifi_radios"][0]
        self.assertEqual(
            sample(self.text, "srm_mesh_radio_rate_bytes_per_second", node="Office-AP", band=radio["band"], direction="tx"),
            radio["current_rate_tx"])

    def test_primary_has_no_backhaul_series(self):
        self.assertNotIn('srm_mesh_node_wireless_backhaul{node="Office-AP"', self.text)

    def test_port_speed_in_bytes(self):
        self.assertEqual(sample(self.text, "srm_mesh_port_link_up", node="Upstairs-AP", port="wp1"), 1)
        self.assertEqual(sample(self.text, "srm_mesh_port_speed_bytes_per_second", node="Upstairs-AP", port="wp1"), 125_000_000)
        self.assertEqual(sample(self.text, "srm_mesh_port_speed_bytes_per_second", node="Upstairs-AP", port="lp1"), 0)

    def test_no_serials_exported(self):
        self.assertNotIn("REDACTED", self.text)
        self.assertNotIn("sn=", self.text)

    def test_empty_payload_still_renders_up(self):
        text = exporter.build_metrics({}, 0.0, False).render()
        self.assertEqual(sample(text, "srm_up"), 0)
        self.assertNotIn("srm_mesh_node_online", text)


class FakeSRM(BaseHTTPRequestHandler):
    sids_issued = 0
    valid_sid = None
    fail_api = None
    logins = 0

    def _send(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):  # login
        n = int(self.headers["Content-Length"])
        q = urllib.parse.parse_qs(self.rfile.read(n).decode())
        if q.get("passwd") != ["right"]:
            return self._send({"success": False, "error": {"code": 400}})
        FakeSRM.logins += 1
        FakeSRM.sids_issued += 1
        FakeSRM.valid_sid = f"sid{FakeSRM.sids_issued}"
        self._send({"success": True, "data": {"sid": FakeSRM.valid_sid}})

    def do_GET(self):
        q = {k: v[0] for k, v in urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).items()}
        if q.get("_sid") != FakeSRM.valid_sid:
            return self._send({"success": False, "error": {"code": 119}})
        if q["api"] == FakeSRM.fail_api:
            return self._send({"success": False, "error": {"code": 103}})
        self._send({"success": True, "data": FIXTURE[API_TO_KEY[q["api"]]]})

    def log_message(self, *a):
        pass


class CollectorTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = ThreadingHTTPServer(("127.0.0.1", 0), FakeSRM)
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.srv.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def setUp(self):
        FakeSRM.fail_api = None
        FakeSRM.logins = 0

    def test_collect_logs_in_once_and_caches(self):
        c = exporter.Collector(exporter.SRMClient(self.url, "monitor", "right"), min_interval=60)
        first = c.collect()
        self.assertEqual(sample(first, "srm_up"), 1)
        self.assertIs(c.collect(), first)
        self.assertEqual(FakeSRM.logins, 1)

    def test_expired_session_relogs(self):
        client = exporter.SRMClient(self.url, "monitor", "right")
        c = exporter.Collector(client, min_interval=0)
        c.collect()
        FakeSRM.valid_sid = "rotated"  # server forgets our sid
        self.assertEqual(sample(c.collect(), "srm_up"), 1)
        self.assertEqual(FakeSRM.logins, 2)

    def test_one_failed_api_marks_down_keeps_rest(self):
        FakeSRM.fail_api = "SYNO.Mesh.System.Utilization"
        text = exporter.Collector(exporter.SRMClient(self.url, "monitor", "right"), 0).collect()
        self.assertEqual(sample(text, "srm_up"), 0)
        self.assertNotIn("srm_mesh_node_cpu_usage_percent", text)
        self.assertEqual(sample(text, "srm_mesh_node_online", node="Office-AP"), 1)

    def test_malformed_payload_is_down_not_500(self):
        client = exporter.SRMClient(self.url, "monitor", "right")
        client.call = lambda api, version: {"nodes": [{"name": "x"}]}  # no node_id
        text = exporter.Collector(client, 0).collect()
        self.assertEqual(sample(text, "srm_up"), 0)

    def test_deadline_skips_remaining_calls(self):
        client = exporter.SRMClient(self.url, "monitor", "right")
        calls = []
        client.call = lambda api, version: calls.append(api) or {}
        c = exporter.Collector(client, 0)
        c.DEADLINE = -1  # already past
        self.assertEqual(sample(c.collect(), "srm_up"), 0)
        self.assertEqual(calls, [])

    def test_bad_password_is_down_not_crash(self):
        text = exporter.Collector(exporter.SRMClient(self.url, "monitor", "wrong"), 0).collect()
        self.assertEqual(sample(text, "srm_up"), 0)


if __name__ == "__main__":
    unittest.main()
