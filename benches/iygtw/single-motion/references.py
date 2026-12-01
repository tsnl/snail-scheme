"""Materialize pinned finite AMASS references through the projection used by Atlas."""
import argparse
import csv
import hashlib
import json
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "motion-browser"))
import catalog
import motion
import policy

PANEL = Path(__file__).with_name("references.tsv")
ROW = struct.Struct("<14f")


def prepare(store, row):
    entry = catalog.lookup(store / catalog.INDEX, row["uid"])
    source = motion.path_for(store, entry)
    clip = motion.read(source)
    points, stamp, _ = policy.excerpt(clip, float(row["start_s"]))
    data, ticks, _ = policy.planar_target(points)
    if ticks < 135:
        raise ValueError(f"{entry.uid} has only {ticks} planar ticks")
    data = struct.pack("<4sI", b"WPT1", 136) + data[8:8 + ROW.size * 136]
    receipt = dict(row, member=clip.meta["source_record"]["member"], start_s=stamp,
                   source_sha256=hashlib.sha256(source.read_bytes()).hexdigest(),
                   sha256=hashlib.sha256(data).hexdigest())
    return data, receipt


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("store", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    receipts = []
    with PANEL.open() as file:
        for row in csv.DictReader(file, delimiter="\t"):
            data, receipt = prepare(args.store, row)
            if receipt["sha256"] != row["sha256"]:
                raise ValueError(f"Reference projection changed for {row['uid']}")
            (args.out / (row["uid"] + ".wpt")).write_bytes(data)
            receipts.append(receipt)
    (args.out / "references.json").write_text(json.dumps(receipts, indent=2) + "\n")
