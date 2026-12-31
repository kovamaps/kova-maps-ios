#!/usr/bin/env python3
"""Counts what the OpenStreetMap changesets behind a batch of indoor cells say about their sources.

    python3 Scripts/indoor_sources.py objects.json history.jsonl changesets.json

objects.json    ["way/123", ...], the objects in the cells
history.jsonl   one ["way/123", [version, ...]] per line, as the OSM API's /history.json gives them
changesets.json {"456": changeset, ...}, as /changesets.json gives them

A changeset states its source in `source`, `imagery_used`, both or neither. Batch 28's report called only the
"neither" ones unsourced, which hid the many that name nothing but the aerial imagery the editor recorded.
"""
import collections
import json
import sys


def stated(changeset):
    """'source', 'imagery only' or 'neither': the best a changeset says about where its data came from."""
    tags = changeset.get("tags") or {}
    if (tags.get("source") or "").strip():
        return "source"
    return "imagery only" if (tags.get("imagery_used") or "").strip() else "neither"


def changesets_of(objects, history):
    """Changeset id -> the objects it touched, over every version of each object, its corners, its members and their corners."""
    keys, queue = set(), list(objects)
    while queue:
        key = queue.pop()
        if key in keys:
            continue
        keys.add(key)
        for version in history.get(key) or []:
            queue += [f"node/{n}" for n in version.get("nodes", [])]
            queue += [f"{m['type']}/{m['ref']}" for m in version.get("members", [])]
    touched = collections.defaultdict(set)
    for key in keys:
        for version in history.get(key) or []:
            touched[str(version["changeset"])].add(key)
    return touched, sorted(k for k in keys if not history.get(k))


def report(objects, history, changesets):
    touched, unread = changesets_of(objects, history)
    unknown = sorted(c for c in touched if c not in changesets)
    counts = collections.Counter(stated(changesets[c]) for c in touched if c in changesets)
    return {"changesets": len(touched), "source": counts["source"], "imagery only": counts["imagery only"],
            "neither": counts["neither"], "no source tag": counts["imagery only"] + counts["neither"],
            "no history": unread, "not read": unknown}


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    with open(sys.argv[1]) as a, open(sys.argv[2]) as b, open(sys.argv[3]) as c:
        found = report(json.load(a), dict(json.loads(line) for line in b), json.load(c))
    print("\n".join(f"{name}: {value}" for name, value in found.items()))
    sys.exit(1 if found["no history"] or found["not read"] else 0)
