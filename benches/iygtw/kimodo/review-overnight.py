"""Audit a completed overnight bank on CPU and render matched sampler pairs."""
import argparse
import csv
import hashlib
import importlib
import json
from pathlib import Path

import numpy as np


def runs(active):
    ends = np.flatnonzero(np.diff(np.r_[False, active, False]))
    return zip(ends[::2], ends[1::2])


def motion_errors(p, contacts, path, fps):
    root = p[:, 0][:, [0, 2]]
    path_error = np.linalg.norm(root-path, axis=1)
    # SOMA contact bits follow left foot/toe/end, then right foot/toe/end.
    # Measure drift of each toe base from the start of its own contact.
    drift = []
    for joint, bit in ((70, 1), (75, 4)):
        for start, end in runs(contacts[:, bit]):
            if end-start >= 3:
                toe = p[start:end, joint][:, [0, 2]]
                drift.append(float(np.linalg.norm(toe-toe[0], axis=1).max()))
    relative = np.diff(p-p[:, :1], axis=0)
    frozen = np.linalg.norm(relative, axis=2).max(axis=1)*fps < .01
    moving = np.linalg.norm(np.diff(root, axis=0), axis=1)*fps > .25
    support = contacts[:, [1, 4]].any(axis=1)
    slides = [b-a for a, b in runs(frozen & moving & support[:-1] & support[1:])]
    return dict(max_root_error_m=float(path_error.max()),
                max_contact_drift_m=max(drift, default=None), measured_contacts=len(drift),
                max_frozen_slide_s=max(slides, default=0)/fps,
                lowest_toe_m=float(p[:, [70, 71, 75, 76], 1].min()))


def candidate(data, record, plan):
    meta = json.loads(record.read_bytes())
    archive = record.with_suffix(".npz")
    if (meta["plan"] != record.parent.relative_to(data).as_posix()
            or hashlib.sha256(archive.read_bytes()).hexdigest() != meta["sha256"]):
        raise ValueError(f"invalid archive or plan identity at {record}")
    path = np.array(plan["path_m"])
    with np.load(archive, allow_pickle=False) as z:
        p, r, c = (z[k] for k in ("posed_joints", "global_rot_mats", "foot_contacts"))
        n = len(path)
        if (path.shape != (n, 2) or p.shape != (n, 77, 3) or r.shape != (n, 77, 3, 3)
                or c.shape != (n, 6) or c.dtype != np.bool_ or p.dtype != "<f4" or r.dtype != "<f4"
                or not np.isfinite(p).all() or not np.isfinite(r).all() or not np.isfinite(path).all()
                or np.abs(r @ r.swapaxes(-1, -2) - np.eye(3)).max() > 1e-3
                or np.linalg.det(r).min() < .999):
            raise ValueError(f"invalid SOMA-77 trajectory at {archive}")
        errors = motion_errors(p, c, path, plan["fps"])
    return dict(file=archive.relative_to(data).as_posix(), family=plan["family"],
                split=plan["split"], plan=meta["plan"], seed=meta["seed"], steps=meta["steps"],
                frames=n, bytes=archive.stat().st_size, sha256=meta["sha256"], **errors)


def sampler_pairs(rows):
    paired = {}
    for r in rows:
        pair = paired.setdefault((r["plan"], r["seed"]), {})
        if r["steps"] in pair:
            raise ValueError(f"duplicate sampler setting at {r['file']}")
        pair[r["steps"]] = r
    if any(set(pair) != {50, 100} for pair in paired.values()):
        raise ValueError("each seed and path must have matching 50- and 100-step samples")
    return list(paired.values())


def compare(pairs, field):
    valid = [p for p in pairs if all(r[field] is not None for r in p.values())]
    if not valid:
        return dict(pairs=0)
    delta = [p[100][field]-p[50][field] for p in valid]
    return dict(pairs=len(delta), lower_at_100=sum(d < 0 for d in delta),
                median_delta_m=float(np.median(delta)),
                worst_50_m=max(p[50][field] for p in valid),
                worst_100_m=max(p[100][field] for p in valid))


def selections(pairs):
    # Include both samplers on identical inputs. Use the maximum over BOTH
    # settings to pick the tail so a poor 100-step sample is also visible.
    def severity(pair):
        return max((r["max_contact_drift_m"] for r in pair.values()
                    if r["max_contact_drift_m"] is not None), default=-1.)

    usable = sorted((p for p in pairs if severity(p) >= 0), key=severity)
    if not usable:
        return [("unmeasured", pairs[0])]
    return [("median", usable[(len(usable)-1)//2]), ("worst", usable[-1])]


def audit(data):
    complete = json.loads((data/"complete.json").read_bytes())
    recipe = json.loads((data/"recipe.json").read_bytes())
    rows = []
    plans = sorted(data.glob("*/*/plan.json"))
    for f in plans:
        plan = json.loads(f.read_bytes())
        records = sorted(f.parent.glob("seed*.json"))
        if {r.stem for r in records} != {"seed0-050", "seed0-100", "seed1-050", "seed1-100"}:
            raise ValueError(f"incomplete sampler group at {f}")
        rows.extend(candidate(data, r, plan) for r in records)
    if (len(rows) != complete["candidates"] or len(plans) != complete["plans"]
            or len(plans) != recipe["plans"] or len(rows) != len(plans)*recipe["candidates_per_plan"]):
        raise ValueError("bank size differs from the completed recipe")
    pairs = sampler_pairs(rows)
    result = dict(candidates=len(rows), plans=len(plans), matched_pairs=len(pairs),
                  duplicate_archives=len(rows)-len({r["sha256"] for r in rows}),
                  total_bytes=sum(r["bytes"] for r in rows), total_frames=sum(r["frames"] for r in rows),
                  frozen_slides_over_250ms=sum(r["max_frozen_slide_s"] >= .25 for r in rows),
                  root_error=compare(pairs, "max_root_error_m"),
                  toe_drift=compare(pairs, "max_contact_drift_m"))
    out = data/"review"
    out.mkdir(exist_ok=True)
    with (out/"candidates.csv").open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    render = importlib.import_module("review-flow").render
    for family in sorted({r["family"] for r in rows}):
        selected = selections([p for p in pairs if p[50]["family"] == family])
        folder = out/family
        folder.mkdir(exist_ok=True)
        files = {f"{label}-{steps}": r["file"] for label, pair in selected for steps, r in pair.items()}
        (folder/"selection.json").write_text(json.dumps(files, indent=2)+"\n")
        render(folder, [(k, data/v) for k, v in files.items()])
    (out/"summary.json").write_text(json.dumps(result, indent=2)+"\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("dataset", type=Path)
    audit(cli.parse_args().dataset)
