"""Rebuild a frozen release and check asset, time and split integrity."""
import argparse
from collections import defaultdict
import json
import math
from pathlib import Path
import tempfile

import curate


def verify(directory):
    bank = directory.parent.parent
    coverage = json.loads((directory / "coverage.json").read_bytes())
    with tempfile.TemporaryDirectory() as tmp:
        copy = Path(tmp) / "replayed"
        curate.release(bank, copy, coverage["target_hours"], directory / "candidate-pool.jsonl.gz")
        for name in ("manifest.jsonl", "coverage.json", "candidate-pool.jsonl.gz", "CREDITS.md"):
            if curate.digest(directory / name) != curate.digest(copy / name):
                raise ValueError(f"Replay differs in {name}")
    groups, ids, assets, intervals = {}, set(), set(), defaultdict(list)
    for row in curate.read_rows(directory / "manifest.jsonl"):
        if row["id"] in ids or groups.setdefault(row["group"], row["split"]) != row["split"]:
            raise ValueError(f"Duplicate ID or split leakage at {row['id']}")
        ids.add(row["id"])
        assets.add(row["asset"])
        locator = row["locator"]
        native = (row["asset"], locator.get("member"), locator.get("row"), str(locator.get("trial_locator")))
        spans = row["spans"]
        if not math.isclose(sum(b-a for a,b in spans)/row["fps"], row["seconds"]):
            raise ValueError(f"Duration disagrees at {row['id']}")
        for a,b in spans:
            if not 0 <= a < b:
                raise ValueError(f"Invalid native frame span at {row['id']}")
            intervals[native].append((a, b, row["id"]))
    for seq in intervals.values():
        seq.sort()
        for left,right in zip(seq,seq[1:]):
            if left[1] > right[0]:
                raise ValueError(f"Overlapping source frames in {left} and {right}")
    for asset in assets:
        if not (bank.parent / asset).is_file():
            raise FileNotFoundError(asset)
    print(f"Verified {len(ids):,} clips, {len(assets):,} native assets and {len(groups):,} split groups")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    verify(parser.parse_args().release.resolve())
