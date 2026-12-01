"""Select 900 additional AMASS takes with planar forward stepping for the scaling study."""
import argparse
from collections import defaultdict
import csv
import hashlib
import itertools
import json
import re
from pathlib import Path

import numpy as np
from references import PANEL, catalog, motion, policy, project

# These collections include useful locomotion inside numerically named or activity-labeled takes.
SCAN_BY_MOTION = {"CMU", "EKUT", "MPI_HDM05", "BMLmovi", "LARa", "KIT", "Eyes_Japan_Dataset",
            "ACCAD", "TotalCapture", "SFU", "BioMotionLab_NTroje", "Transitions_mocap", "GRAB"}
WALK_TITLES = {"HumanEva", "SOMA"}


def alternate(groups):
    active = [iter(group) for group in groups]
    while active:
        remaining = []
        for group in active:
            item = next(group, None)
            if item is not None:
                yield item
                remaining.append(group)
        active = remaining


def candidates(store, original):
    performers = {row["performer"] for row in original if row["split"] == "holdout"}
    reserved = {row["uid"] for row in original}
    groups = defaultdict(lambda: defaultdict(list))
    with catalog.open_index(store/catalog.INDEX) as (table, size):
        for index in range(size):
            e = catalog.index_entry(table, size, index)
            if e.source != "amass" or e.uid in reserved or e.seconds < 4.6:
                continue
            raw = json.loads(e.raw)
            member = raw["member"]
            collection = member.split("/")[0]
            performer = member.rsplit("/", 1)[0]
            if performer in performers or not raw["fit"].startswith("smplh/"):
                continue
            if collection == "LARa" and "/OMoCap_data_raw___c3d/" not in member:
                continue
            if collection not in SCAN_BY_MOTION and (collection not in WALK_TITLES or "walk" not in e.title.lower()):
                continue
            if re.search("treadmill|stair|handrail|with_support|circle|running|backward|ladder|jump|beam", e.title, re.I):
                continue
            groups[collection][performer].append((e, performer, member))
    # Catalog order is by stable ID. Interleave collections and performers.
    return alternate(alternate([by_person[k] for k in sorted(by_person)])
                     for _, by_person in sorted(groups.items()))


def stepping(points):
    """Screen forward travel, lateral drift, alternating foot placement and upright height."""
    p = points[:136]
    if len(p) < 136:
        return False
    side = p[0,6] - p[0,2]
    side[1] = 0
    side /= max(np.linalg.norm(side), 1e-8)
    forward = np.cross(side, [0,1,0])
    travel = p[:,0] - p[0,0]
    x = travel @ forward
    if not (.6 <= x[90] and .9 <= x[-1] <= 8.1 and np.ptp(travel @ side) <= .45):
        return False
    if np.min(x[15:]-x[:-15]) < -.12 or np.max(x[15:]-x[:-15]) > 1.3:
        return False
    foot_lead = (p[:,4]-p[:,8]) @ forward
    signs = np.sign(foot_lead[np.abs(foot_lead) > .05])
    if np.count_nonzero(np.diff(signs)) < 3:
        return False
    support_height = np.minimum(p[:,5,1], p[:,9,1])
    low, high = np.quantile(support_height, [.05,.95])
    if high-low > .12 or np.ptp(support_height) > .22:
        return False
    height = p[:,0,1]-support_height
    return bool(np.all((height > .56) & (height < 1.3)))


def select_window(store, e):
    source = motion.path_for(store, e)
    if not source.is_file():
        return None
    clip = motion.read(source)
    # Prefer nonoverlapping windows; try all intervening whole seconds when needed.
    stop = min(120, int(e.seconds)-3)
    for offset in itertools.chain.from_iterable(range(i, stop, 5) for i in (0,2,1,3,4)):
        try:
            points, _, _ = policy.excerpt(clip, offset)
            if not stepping(points):
                continue
            projected = project(points)
            # These are the seven-link simulator's existing fall thresholds.
            target = np.frombuffer(projected, dtype="<f4", offset=8).reshape(136,14)
            if np.any(np.abs(target[:,8]) > .95) or np.any(target[:,9] < .59):
                continue
            return offset, hashlib.sha256(projected).hexdigest()
        except ValueError:
            continue
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("store", type=Path)
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    with PANEL.open() as stream:
        original = list(csv.DictReader(stream, delimiter="\t"))
    fit = [r for r in original if r["split"] != "holdout"]
    held = [r for r in original if r["split"] == "holdout"]
    hashes = {r["sha256"] for r in original}
    members = {json.loads(catalog.lookup(args.store/catalog.INDEX,r["uid"]).raw)["member"] for r in original}
    for e, performer, member in candidates(args.store, original):
        if member in members:
            continue
        window = select_window(args.store,e)
        if window is None or window[1] in hashes:
            continue
        start, digest = window
        fit.append(dict(uid=e.uid,start_s=start,split="train",performer=performer,sha256=digest))
        members.add(member)
        hashes.add(digest)
        if len(fit)%100 == 0:
            print(len(fit), "distinct training captures", flush=True)
        if len(fit)==1000:
            break
    if len(fit)!=1000:
        raise SystemExit(f"Only {len(fit)} distinct fitting takes passed the filters")
    with args.manifest.open("w") as stream:
        writer=csv.DictWriter(stream,list(original[0]),delimiter="\t",lineterminator="\n")
        writer.writeheader()
        writer.writerows(fit+held)


if __name__ == "__main__":
    main()
