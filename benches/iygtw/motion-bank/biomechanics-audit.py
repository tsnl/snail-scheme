"""Validate compact biomechanics inventories against their local sampled arrays."""

import argparse
from collections import defaultdict
import json
import math
from pathlib import Path

import numpy as np

from biomechanics_pose import sha256


def audit_row(root, row):
    assert row["accepted"] is True
    fps = row["fps"]
    assert math.isfinite(fps) and fps > 0
    asset = (root / row["asset"]).resolve()
    assert asset.is_relative_to(root) and asset.is_file()
    assert sha256(asset) == row["pose_sha256"]
    with np.load(asset, allow_pickle=False) as pose:
        count = row["end_frame_exclusive"]
        assert pose["positions"].shape == (count, len(pose["names"]), 3)
        assert len(set(pose["names"].tolist())) == len(pose["names"])
        assert float(pose["fps"]) == fps
        assert pose["pose_valid"].shape == (count,)
        assert np.all(np.diff(pose["native_frame"]) == 1)
        retained = 0
        end = 0
        for first, stop in row["valid_spans"]:
            assert isinstance(first, int) and isinstance(stop, int)
            assert end <= first < stop <= count
            assert pose["pose_valid"][first:stop].all()
            retained += stop-first
            end = stop
        assert math.isclose(retained/fps, row["duration_s"], rel_tol=1e-12)
        if "parents" in pose:
            assert pose["parents"][0] == -1
            assert all(0 <= parent < index for index, parent in
                       enumerate(pose["parents"]) if index)
        if "reported_grf_available" in pose:
            force = pose["reported_grf_available"]
            for first, stop in row["physics_valid_spans"]:
                assert force[first:stop].all() and pose["pose_valid"][first:stop].all()
    return asset.stat().st_size


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    root = args.root.resolve()
    seconds, sizes = defaultdict(float), defaultdict(int)
    counts, groups = defaultdict(int), defaultdict(set)
    families, representations = defaultdict(float), defaultdict(float)
    seen = set()
    for line in (root / "inventory.jsonl").read_text().splitlines():
        row = json.loads(line)
        clip_id = row["clip_id"]
        assert clip_id not in seen, f"Duplicate clip id {clip_id}"
        seen.add(clip_id)
        study = row["study"]
        try:
            sizes[study] += audit_row(root, row)
        except (AssertionError, ValueError, KeyError) as error:
            raise ValueError(f"Inventory audit failed for {clip_id}") from error
        counts[study] += 1
        seconds[study] += row["duration_s"]
        groups[study].add(row["split_group"])
        families[row["family"]] += row["duration_s"]/3600
        if "position_semantics" in row:
            representations[row["position_semantics"]] += row["duration_s"]/3600
    print(json.dumps({
        "studies": {study: dict(accepted_hours=seconds[study]/3600, participants=len(groups[study]),
                                pose_bytes=sizes[study], trials=counts[study])
                    for study in sorted(seconds)},
        "hours_by_family": dict(sorted(families.items())),
        "hours_by_representation": dict(sorted(representations.items())),
        "verified_hours": sum(seconds.values())/3600,
        "pose_bytes": sum(sizes.values()),
        "trials": len(seen),
    }, indent=2))


if __name__ == "__main__":
    main()
