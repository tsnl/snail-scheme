"""Build a performer-split planar walking panel from the normalized AMASS library."""
import argparse
from collections import Counter, defaultdict
import errno
import hashlib
import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

import numpy as np

import catalog
import motion
import normalize

sys.path.append(str(Path(__file__).resolve().parents[1]/"motion-bank"))
from pose_review import pose_sheet
import training_rows


OFFICIAL_ARCHIVES = {
    "KIT": "2f259ea449392d4e3f7003a0912f80daef1d9f63bcf43878fbc89d9f852c091d",
    "EyesJapanDataset": "4abbeb47e5a7ebbb8dcfb8e89eb42469b5e58970ac1534782a08cbc8e52b0b3c",
}


def stable_order(namespace, value):
    return hashlib.sha256(f"iygtw/overground/{namespace}/v1/{value}".encode()).hexdigest()


def split(subject):
    bucket = int(stable_order("subject", subject)[:8], 16) % 10
    return "train" if bucket < 6 else "validation" if bucket < 8 else "test"


def overground(source):
    if source["fit"] != "smplh/gender_specific/mosh_results":
        return False
    label = source["label"].lower()
    if source["family"] == "KIT":
        exclude = ("back", "side", "turn", "run", "stair", "180", "90", "circle", "curve", "left", "right", "push")
        return "walk" in label and not any(word in label for word in exclude)
    styles = ("normal", "slow", "fast", "look", "shoulder", "handbag", "listless", "thinking", "happy")
    return source["family"] == "EyesJapanDataset" and label.startswith("walk-") and any(word in label for word in styles)


def candidates(library):
    subjects = defaultdict(list)
    with catalog.open_index(library / "clips.rows") as (table, count):
        for i in range(count):
            entry = catalog.index_entry(table, count, i)
            if entry.source == "amass":
                source = json.loads(entry.raw)
                if overground(source):
                    if source["archive_sha256"] != OFFICIAL_ARCHIVES[source["family"]]:
                        raise ValueError(f"changed official source archive for {source['family']}")
                    subject = source["family"] + "/" + Path(source["member"]).parent.name
                    subjects[subject].append(entry)
    if {key.split("/", 1)[0] for key in subjects} != set(OFFICIAL_ARCHIVES):
        raise ValueError("the panel needs both normalized KIT and Eyes Japan walks")
    return subjects


def prepare(library, output):
    rows, accepted = [], {}
    subjects = candidates(library)
    for subject, entries in sorted(subjects.items()):
        kept = 0
        for entry in sorted(entries, key=lambda e: stable_order("take", e.uid)):
            source = json.loads(entry.raw)
            path = motion.prepared_path(library, entry)
            row = dict(collection=source["family"], member=source["member"], subject=subject, split=split(subject),
                       atlas_id=entry.uid, archive_sha256=source["archive_sha256"])
            rows.append(row)
            try:
                blob, clock = normalize.walk_reference(motion.read(path))
            except ValueError as err:
                row.update(status="no_compatible_cycle", reason=str(err))
                continue
            digest = hashlib.sha256(blob).hexdigest()
            if digest in accepted:
                row.update(status="duplicate", reference_sha256=digest)
                continue
            (output/"cycles"/(digest+".bin")).write_bytes(blob)
            row.update(clock, status="accepted", seconds=clock["end_s"] - clock["begin_s"],
                       normalized_file=path.name, reference_sha256=digest)
            accepted[digest] = entry
            kept += 1
            if kept == 3:
                break
    return rows, accepted


def source_view(library, entry, row):
    clip = motion.read(motion.prepared_path(library, entry))
    times = np.linspace(row["begin_s"], row["end_s"], 7)
    frames = np.minimum(np.searchsorted(clip.frames["time"], times), len(clip.frames)-1)
    # MOT1 is Y-up. The sheet uses Z-up and includes the 22 measured body joints.
    xyz = clip.frames[frames]["xyz"][:, :22].copy()
    xyz[:, :, 1] -= xyz[:, [10, 11], 1].min()
    return (entry.title+"   "+row["member"], xyz[:, :, [0, 2, 1]], clip.meta["parents"][:22],
            clip.meta["names"][:22], clip.frames["time"][frames])


def write_panel(library, out):
    (out/"cycles").mkdir(parents=True)
    rows, accepted = prepare(library, out)
    for name in ("train", "validation", "test"):
        subset = sorted((r for r in rows if r["status"] == "accepted" and r["split"] == name),
                        key=lambda r: r["peak_midstance_toe_drift_m"])
        if subset:
            samples = (subset[0], subset[len(subset)//2], subset[-1])
            pose_sheet(out/(name+"-source.png"),
                       [source_view(library, accepted[r["reference_sha256"]], r) for r in samples])
    training_rows.publish(out, training_rows.training_bank(rows))
    recipe = ("up to three walks per overground performer from prepared gender-specific SMPL+H MOT1 files; "
              "performer-hash split fixed before rollouts")
    manifest = dict(format="amass-planar-walk-v1", recipe=recipe, source="official AMASS KIT and EyesJapanDataset",
                    rows=rows)
    (out/"manifest.json").write_text(json.dumps(manifest, indent=2, allow_nan=False)+"\n")
    print(dict(Counter(r["split"] for r in rows if r["status"] == "accepted")))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("normalized", type=Path)
    parser.add_argument("panel", type=Path)
    args = parser.parse_args()
    args.panel.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=args.panel.parent) as staging:
        out = Path(staging)/"panel"
        write_panel(args.normalized, out)
        try:
            os.rename(out, args.panel)
        except OSError as err:
            if err.errno not in (errno.ENOTEMPTY, errno.EEXIST) or not args.panel.is_dir():
                raise
            for item in out.rglob("*"):
                if item.is_file() and (args.panel/item.relative_to(out)).read_bytes() != item.read_bytes():
                    raise ValueError(f"published panel differs at {item.relative_to(out)}")


if __name__ == "__main__":
    main()
