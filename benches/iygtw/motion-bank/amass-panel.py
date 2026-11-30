"""Prepare a local research-only walking benchmark from three pinned AMASS collections."""
import argparse
from collections import Counter
import hashlib
import importlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import tarfile
from tempfile import TemporaryDirectory

import numpy as np

from pose_review import pose_sheet
import training_rows

gait = importlib.import_module("gait-panel")
rig = importlib.import_module("supplement-mosaic")
# SHA-256 calculated from the official gendered SMPL+H downloads for this benchmark.
COLLECTIONS = {
    "ACCAD": ("train", "f92f4f9cb015e51b14f20440b1d26adc5ef14bb844567287390dd41128fc3be0"),
    "TotalCapture": ("test", "52a573342fc4c5217d71997aa16fd7a00f32811a60b856aca25cc66ccf535ac8"),
    "HumanEva": ("coverage", "9e1d6fb2bda95360d0b3f8175bbfe7ca69620db6ba637505e903c4e44667121a"),
}
NAMES = tuple({"Chest": "Chest4", "LeftToes": "LeftToe", "RightToes": "RightToe"}.get(n, n)
              for n in rig.BONES)


def performer(collection, folder):
    # ACCAD repeats the actor number across separate task folders.
    match = re.match(r"^(male|female)[ _-]?(\d+)", folder, re.I)
    key = "".join(match.groups()) if collection == "ACCAD" and match else folder
    return collection + "/" + key.casefold()


def joints_at_30hz(data):
    trans, poses = data["trans"], data["poses"]
    fps = float(np.asarray(data["mocap_framerate"]).item())
    if (poses.ndim != 2 or poses.shape[1] != 156 or trans.shape != (len(poses), 3)
            or not 30 <= fps <= 250 or not len(poses) or not np.isfinite(trans).all()
            or not np.isfinite(poses[:, :66]).all()):
        raise ValueError("unexpected SMPL+H geometry or frame rate")
    # Resample joint sites after FK so interpolation never crosses an axis-angle wrap.
    times = np.arange(int(np.floor((len(poses)-1)*30/fps))+1) * (fps/30)
    lo, hi = np.floor(times).astype(int), np.minimum(np.ceil(times).astype(int), len(poses)-1)
    needed, inverse = np.unique(np.concatenate([lo, hi]), return_inverse=True)
    q = rig.rotvec_to_quat(poses[needed, :66].reshape(-1, 22, 3))
    p, q = rig.y_up(trans[needed], q)
    joint = rig.world_positions(p, q, np.arange(22), rig.PARENTS, rig.OFFSETS)
    left, right = np.split(inverse, 2)
    return joint[left] + (joint[right]-joint[left])*(times-lo)[:, None, None], fps, len(poses)


def inspect(row, data, out):
    with np.load(io.BytesIO(data), allow_pickle=False) as native:
        points, fps, frames = joints_at_30hz(native)
    row.update(native_frames=frames, fps=fps, source_sha256=hashlib.sha256(data).hexdigest())
    best = gait.pick(points, NAMES, rig.OFFSETS)
    if best is None:
        row["status"] = "no_compatible_cycle"
        return
    _, a, b, rows, stride, seam, slip, alignment = best
    cycle = points[a:b+1]
    # The raw translation has no anatomical floor. Ground this cycle's canonical toe sites.
    floor = float(np.quantile(cycle[:, [10, 11], 1].min(axis=1), .05))
    thigh = np.linalg.norm(cycle[:, 5]-cycle[:, 2], axis=-1).mean()
    shin = np.linalg.norm(cycle[:, 8]-cycle[:, 5], axis=-1).mean()
    rows[:, 7] -= floor * (.831416/(thigh+shin))
    direction = cycle[-1, 0]-cycle[0, 0]
    lateral = cycle[:, 1]-cycle[:, 2]
    heading = np.cross(lateral, [0., 1., 0.]) @ direction
    if np.min(heading) <= 0:
        row["status"] = "backward_or_ambiguous_heading"
        return
    duration = (b-a)/30
    blob = gait.pack.encode(rows, duration, stride)
    digest = hashlib.sha256(blob).hexdigest()
    (out/"cycles"/(digest+".bin")).write_bytes(blob)
    row.update(status="accepted", reference_sha256=digest, start_30hz=a, end_30hz=b,
               seconds=duration, stride_m=stride, seam_rms_rad=seam,
               peak_midstance_toe_drift_m=slip, max_lateral_heading_component=alignment,
               canonical_floor_m=floor)
    ix = np.rint(np.linspace(0, b-a, 7)).astype(int)
    sites = cycle[ix].copy()
    sites[:, :, 1] -= floor
    return (row["member"], sites[..., [0, 2, 1]], rig.PARENTS, NAMES, (a+ix)/30)


def screen_archive(root, collection, out):
    directory = root/collection
    relative = f"smplh/gender_specific/mosh_results/{collection}.tar.bz2"
    path = directory/relative
    split, expected = COLLECTIONS[collection]
    with path.open("rb") as archive:
        digest = hashlib.file_digest(archive, "sha256").hexdigest()
    if digest != expected:
        raise ValueError(f"official archive differs from the benchmark snapshot: {collection}")
    rows, panels = [], {}
    with tarfile.open(path, "r|bz2") as stream:
        for entry in stream:
            member = PurePosixPath(entry.name)
            if not entry.isfile() or not member.name.endswith("_poses.npz"):
                continue
            if len(member.parts) != 3 or member.parts[0] != collection:
                raise ValueError(f"unexpected member {member}")
            row = dict(collection=collection, member=entry.name, split=split,
                       subject=performer(collection, member.parts[1]), status="outside_walking_scope")
            if collection == "TotalCapture" and member.parts[1] in {"s1", "s2"}:
                row["split"] = "validation"
            rows.append(row)
            if "walk" not in member.name.lower() or re.search(r"back|side|jump|run|stair", member.name, re.I):
                continue
            panel = inspect(row, stream.extractfile(entry).read(), out)
            if panel:
                panels[row["member"]] = panel
    return rows, panels, digest


def publish(datasets, output):
    output.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=output.parent) as staging:
        out = Path(staging)/"panel"
        (out/"cycles").mkdir(parents=True)
        rows, panels, archives = [], {}, {}
        for collection in COLLECTIONS:
            screened, examples, archives[collection] = screen_archive(datasets, collection, out)
            rows.extend(screened)
            panels.update(examples)
        rows.sort(key=lambda r: r["member"])
        seen = {}
        for row in rows:
            if row["status"] == "accepted":
                first = seen.setdefault(row["reference_sha256"], row["member"])
                if first != row["member"]:
                    row.update(status="duplicate", duplicate_of=first)
        # Show typical and highest drift on a fixed grid from each collection.
        examples = []
        for collection in COLLECTIONS:
            accepted = sorted((r for r in rows if r["collection"] == collection and r["status"] == "accepted"),
                              key=lambda r: (r["peak_midstance_toe_drift_m"], r["member"]))
            if not accepted:
                continue
            for i in sorted({len(accepted)//2, len(accepted)-1}):
                examples.append(panels[accepted[i]["member"]])
        if not examples:
            raise ValueError("no eligible cycles in the pinned archives")
        pose_sheet(out/"source-cycles.png", examples)
        held = [panels[r["member"]] for r in rows if r["split"] == "test" and r["status"] == "accepted"]
        if held:
            pose_sheet(out/"test-cycles.png", held)
        manifest = dict(format="amass-planar-walk-v1", source="https://amass.is.tue.mpg.de/download.php",
                        archives=archives, rows=rows)
        training_rows.publish(out, training_rows.training_bank(rows))
        (out/"manifest.json").write_text(json.dumps(manifest, indent=2, allow_nan=False)+"\n")
        if output.exists():
            if (output/"manifest.json").read_bytes() != (out/"manifest.json").read_bytes():
                raise ValueError(f"prepared inputs changed; select a new directory beside {output}")
            for f in out.rglob("*"):
                if f.is_file():
                    existing = output/f.relative_to(out)
                    try:
                        os.link(f, existing)
                    except FileExistsError:
                        if f.read_bytes() != existing.read_bytes():
                            raise ValueError(f"existing artifact differs: {f.name}")
        else:
            out.rename(output)
        return Counter((r["collection"], r["status"]) for r in rows)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("datasets", type=Path)
    cli.add_argument("output", type=Path)
    args = cli.parse_args()
    for key, count in sorted(publish(args.datasets, args.output).items()):
        print(*key, count)
