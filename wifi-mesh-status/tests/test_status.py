"""Run: cd wifi-mesh-status && python3 -B -m unittest discover -s tests -t . -v"""
import json
import os
import tempfile
import unittest
from datetime import datetime, timezone

from wifi_mesh_status import status

NOW = datetime(2026, 12, 9, 1, 2, 3, tzinfo=timezone.utc)

SCRAPE = """# HELP x
srm_up 1
srm_mesh_node_online{node="Office-AP",node_id="0"} 1
srm_mesh_node_online{node="Upstairs-AP",node_id="1"} 1
srm_mesh_node_status_good{node="Office-AP",node_id="0"} 1
srm_mesh_node_status_good{node="Upstairs-AP",node_id="1"} 1
srm_mesh_node_connected_devices{node="Office-AP",node_id="0"} 38
srm_mesh_node_connected_devices{node="Upstairs-AP",node_id="1"} 19
srm_mesh_node_parent_id{node="Office-AP",node_id="0"} -1
srm_mesh_node_parent_id{node="Upstairs-AP",node_id="1"} 0
srm_mesh_node_wireless_backhaul{node="Upstairs-AP",node_id="1"} 0
srm_mesh_node_info{node="Office-AP",node_id="0",model="RT6600ax",firmware="x",role="primary"} 1
"""


class BuildStatusTest(unittest.TestCase):
    def test_healthy_mesh(self):
        d = status.build_status(SCRAPE, NOW)
        self.assertEqual(d["schema"], 1)
        self.assertEqual(d["generated_at"], "2026-12-09T01:02:03Z")
        self.assertEqual(d["nodes"], [
            {"name": "Office-AP", "up": True, "backhaul": "none", "backhaul_quality": "none", "clients": 38},
            {"name": "Upstairs-AP", "up": True, "backhaul": "wired", "backhaul_quality": "good", "clients": 19},
        ])
        self.assertEqual(d["summary"], {"nodes_total": 2, "nodes_up": 2, "clients": 57})

    def test_satellite_offline(self):
        t = SCRAPE.replace('online{node="Upstairs-AP",node_id="1"} 1', 'online{node="Upstairs-AP",node_id="1"} 0')
        d = status.build_status(t, NOW)
        sat = d["nodes"][1]
        self.assertFalse(sat["up"])
        self.assertEqual(sat["backhaul_quality"], "down")
        self.assertEqual(d["summary"]["nodes_up"], 1)

    def test_degraded_wireless(self):
        t = SCRAPE.replace('status_good{node="Upstairs-AP",node_id="1"} 1', 'status_good{node="Upstairs-AP",node_id="1"} 0')
        t = t.replace('wireless_backhaul{node="Upstairs-AP",node_id="1"} 0', 'wireless_backhaul{node="Upstairs-AP",node_id="1"} 1')
        sat = status.build_status(t, NOW)["nodes"][1]
        self.assertEqual((sat["backhaul"], sat["backhaul_quality"]), ("wireless", "degraded"))

    def test_unlisted_node_counted_not_named(self):
        t = SCRAPE + 'srm_mesh_node_online{node="Garage-AP",node_id="2"} 1\nsrm_mesh_node_connected_devices{node="Garage-AP",node_id="2"} 5\n'
        d = status.build_status(t, NOW)
        self.assertNotIn("Garage-AP", json.dumps(d))
        self.assertEqual(d["summary"]["nodes_total"], 3)
        self.assertEqual(d["summary"]["clients"], 62)

    def test_untrusted_scrape_raises(self):
        with self.assertRaises(ValueError):
            status.build_status(SCRAPE.replace("srm_up 1", "srm_up 0"), NOW)
        with self.assertRaises(ValueError):
            status.build_status("srm_up 1\n", NOW)

    def test_no_identifying_fields(self):
        out = json.dumps(status.build_status(SCRAPE, NOW))
        for bad in ("RT6600ax", "firmware", "mac", "192.168"):
            self.assertNotIn(bad, out)


class WriteTest(unittest.TestCase):
    def test_atomic_replace_leaves_no_temp(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "status", "wifi-mesh.json")
            status.write_atomic(p, {"a": "long content here"})
            status.write_atomic(p, {"a": 1})
            self.assertEqual(json.load(open(p)), {"a": 1})
            self.assertEqual(os.listdir(os.path.dirname(p)), ["wifi-mesh.json"])
