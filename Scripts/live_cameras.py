#!/usr/bin/env python3
"""Packs Kova Web's live traffic camera lists into the one file the iPhone app bundles.

    python3 Scripts/live_cameras.py ../kova-web/public/live-cameras

Kova Web reads each agency's list and drops dead cameras (`npm run data:live-cameras`, see its
docs/traffic-cameras.md). Refresh it there first. London, Hong Kong and Iowa are left out until
their terms are confirmed: see docs/traffic-cameras.md here.
"""
import json
import pathlib
import sys

FEEDS = ["austin", "bc", "calgary", "caltrans", "finland", "kentucky", "singapore", "toronto", "york"]
OUT = pathlib.Path(__file__).resolve().parent.parent / "Waypoint/Resources/LiveTrafficCameras.json"


def main(source: pathlib.Path) -> None:
    lines = []
    for feed in FEEDS:
        data = json.loads((source / f"{feed}.json").read_text())
        rows = ",\n".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in data["cameras"])
        lines.append(f'"{feed}":{{"asOf":"{data["asOf"]}","cameras":[\n{rows}\n]}}')
        print(f'{feed}: {len(data["cameras"])} cameras as of {data["asOf"]}')
    OUT.write_text("{" + ",\n".join(lines) + "}\n")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(pathlib.Path(sys.argv[1]))
