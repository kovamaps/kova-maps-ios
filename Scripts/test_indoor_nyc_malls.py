"""NYC mall overlay and offline bundle checks, without a network or osmium dependency."""
import copy
import json
import unittest

import indoor_bundle_core as core
import indoor_inventory as inv
import nyc_malls as malls


class MallTests(unittest.TestCase):
    def test_adjacent_cells(self):
        unique = {}
        cells = {}
        for rc in malls.FULL | malls.OVERLAY:
            name = "indoor_%s_%s.json" % rc
            data = (core.SRC / name).read_bytes()
            self.assertEqual(data, (core.OUT / name).read_bytes())
            rows = json.loads(data)["elements"]
            cells[rc] = {malls.key(e): e for e in rows}
            self.assertEqual(len(rows), len(cells[rc]))
            for k, e in cells[rc].items():
                self.assertEqual(unique.setdefault(k, e), e, k)
        for way in (246241924, 246241940, 246242250):
            for p in unique["way", way]["geometry"]:
                rc = malls.fv.cell(p["lat"], p["lon"])
                self.assertIn(("way", way), cells[rc])
        for way, direction in [(810082506, "backward"), (810082507, "forward"), (905143773, "reversible")]:
            tags = unique["way", way]["tags"]
            self.assertEqual(tags["conveying"], direction)
            self.assertEqual(len(inv.floors(tags)), 2)

    def test_overlay_is_additive_and_idempotent(self):
        rc = malls.SI_CENTER
        point = dict(type="node", id=1, lat=40.581, lon=-74.166,
                     tags=dict(indoor="yes", craft="electronics_repair", name="Repair", level="0"))
        way = dict(type="way", id=1, tags=dict(indoor="room", name="Existing", level="1"),
                   geometry=[dict(lat=40.581, lon=-74.166), dict(lat=40.582, lon=-74.166)])
        cells = {rc: {"elements": [way]}}
        missing = copy.deepcopy(point)
        missing["id"] = 2
        del missing["tags"]["level"]
        private = dict(point, id=3, tags=dict(point["tags"], access="private"))
        for _ in range(2):
            malls.merge(cells, [point, point, missing, private])
            self.assertEqual(cells[rc]["elements"], [way, point])
