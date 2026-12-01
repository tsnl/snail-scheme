"""Materialize pinned finite AMASS references through the projection used by Atlas."""
import argparse
import csv
import hashlib
import json
import struct
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "motion-browser"))
import catalog
import motion
import policy

PANEL = Path(__file__).with_name("references.tsv")
THOUSAND_PANEL = PANEL.with_name("references-1000.tsv")
ROW = struct.Struct("<14f")


def project(points):
    data, ticks, _ = policy.planar_target(points)
    if ticks < 135:
        raise ValueError(f"only {ticks} usable planar ticks")
    return struct.pack("<4sI", b"WPT1", 136) + data[8:8 + ROW.size * 136]


def prepare(store, row):
    entry = catalog.lookup(store / catalog.INDEX, row["uid"])
    source = motion.path_for(store, entry)
    clip = motion.read(source)
    points, stamp, _ = policy.excerpt(clip, float(row["start_s"]))
    data = project(points)
    with source.open("rb") as stream:
        source_hash = hashlib.file_digest(stream, "sha256").hexdigest()
    receipt = dict(row, member=clip.meta["source_record"]["member"], start_s=stamp,
                   source_sha256=source_hash,
                   sha256=hashlib.sha256(data).hexdigest())
    return data, receipt


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("store", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--thousand", action="store_true", help="prepare the 1,000-clip manifest")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    receipts = []
    with TemporaryDirectory(dir=args.out) as staging, (THOUSAND_PANEL if args.thousand else PANEL).open() as file:
        tmp = Path(staging) / "reference.tmp"
        for row in csv.DictReader(file, delimiter="\t"):
            data, receipt = prepare(args.store, row)
            if receipt["sha256"] != row["sha256"]:
                raise ValueError(f"Reference projection changed for {row['uid']}")
            tmp.write_bytes(data)
            tmp.replace(args.out / (row["uid"] + ".wpt"))
            receipts.append(receipt)
        tmp.write_text(json.dumps(receipts, indent=2) + "\n")
        tmp.replace(args.out / "references.json")
