"""Render representative calibrated joint centres and measured optical markers."""

import argparse
import json
from pathlib import Path
import re

import numpy as np

from biomechanics_pose import spans
from pose_review import pose_sheet, sample_window


def landmark_edges(source):
    if source == "Moore2015":
        return [("SACR",None), ("XYPH","SACR"),
                ("LGTRO","SACR"), ("LLEK","LGTRO"), ("LLM","LLEK"),
                ("LHEE","LLM"), ("LTOE","LHEE"), ("RGTRO","SACR"),
                ("RLEK","RGTRO"), ("RLM","RLEK"), ("RHEE","RLM"), ("RTOE","RHEE"),
                ("LSHO","XYPH"), ("LLEE","LSHO"), ("LLW","LLEE"),
                ("RSHO","XYPH"), ("RLEE","RSHO"), ("RLW","RLEE"), ("FHEAD","XYPH")]
    return [("LASI",None), ("RASI","LASI"), ("LPSI","LASI"), ("RPSI","RASI"),
            ("LKNE","LASI"), ("LANK","LKNE"), ("LHEE","LANK"), ("LTOE","LHEE"),
            ("RKNE","RASI"), ("RANK","RKNE"), ("RHEE","RANK"), ("RTOE","RHEE")]


def display_geometry(pose, study):
    source_names = pose["names"].tolist()
    if "parents" in pose:
        names, parents = source_names, pose["parents"]
        xyz = pose["positions"]
    else:
        topology = [(name, parent) for name, parent in landmark_edges(study)
                    if name in source_names and (parent is None or parent in source_names)]
        names = [name for name, _ in topology]
        parents = [names.index(parent) if parent in names else -1 for _, parent in topology]
        xyz = pose["positions"][:, [source_names.index(name) for name in names]]
    if study != "Reznick2021":
        # OpenSim and Moore's Cortex export are Y-up.
        xyz = xyz[:, :, [0, 2, 1]]
        xyz[:, :, 1] *= -1
    named = [("left " + name) if name.endswith("_l") or name.startswith("L") else
             ("right " + name) if name.endswith("_r") or name.startswith("R") else name
             for name in names]
    return xyz, parents, named


def example(root, row):
    with np.load(root / row["asset"], allow_pickle=False) as pose:
        xyz, parents, names = display_geometry(pose, row["study"])
    finite = np.isfinite(xyz).all(axis=(1, 2))
    valid = np.zeros(len(xyz), bool)
    for start, stop in row["valid_spans"]:
        valid[start:stop] = finite[start:stop]
    complete = spans(valid)
    if not complete:
        return None
    start, stop = max(complete, key=lambda span: span[1]-span[0])
    center = (start+stop)//2
    if row["study"] == "Falisse2017":
        z = xyz[start:stop, 0, 2]
        center = start + np.argmax(np.abs(np.diff(z, prepend=z[0])))
    frames = sample_window(start, stop, center, row["fps"], seconds=1.3)
    title = f'{row["study"]}  {row["trial_locator"]["name"]}  {row["native_pose_stage"]}'
    return title, xyz[frames], parents, names, frames/row["fps"]


def review_examples(root):
    rows = [json.loads(line) for line in (root / "inventory.jsonl").read_text().splitlines()]
    for pattern in ("Hammer2013.*run500", "Falisse2017.*STS", "Uhlrich2023.*DJ",
                    "Han2023.*ballet", "Camargo2021.*stair", "Camargo2021.*ramp",
                    "Carter2023.*run", "Santos2017.*PDS", "Moore2015.*T078", "Reznick2021.*Stair",
                    "Reznick2021.*Tread"):
        matches = [row for row in rows if re.search(
            pattern, row["study"] + " " + row["trial_locator"]["name"], flags=re.I)]
        for row in sorted(matches, key=lambda item: -max(b-a for a,b in item["valid_spans"]))[:8]:
            sample = example(root, row)
            if sample is not None:
                yield sample
                break


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    pose_sheet(args.output, list(review_examples(args.root)))
