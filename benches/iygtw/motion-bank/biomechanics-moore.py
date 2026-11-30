"""Screen native Moore treadmill perturbations and retain measured optical markers."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import tarfile

import numpy as np
import yaml

from biomechanics_index import write_rows
from biomechanics_pose import spans, verify_md5, write_pose


ARCHIVES = {
    "01": "9654e9677df6f80927c3f84baa49ff3b",
    "02": "113984cf5b8564fe6cc7fe25f4935c0a",
}
SOURCE = "Moore, Hnat and van den Bogert 2015"
REVISION = "https://doi.org/10.5281/zenodo.13030"
FPS = 100.0
CORE = ("LASIS", "RASIS", "LGTRO", "RGTRO", "LLEK", "RLEK",
        "LLM", "RLM", "LHEE", "RHEE", "LTOE", "RTOE")


def read_tables(source):
    # Once one trial's three members have arrived, release its decoded arrays.
    pending = {}
    with tarfile.open(source, "r|gz") as archive:
        for member in archive:
            match = re.fullmatch(r"(T[0-9]{3})/(meta|mocap|record)-[0-9]{3}\.(?:yml|txt)",
                                 member.name)
            if not match:
                continue
            trial, kind = match.groups()
            with archive.extractfile(member) as capture:
                pending.setdefault(trial, {})[kind] = capture.read()
            if len(pending[trial]) == 3:
                yield trial, pending.pop(trial)
    if pending:
        print(f"{source.name} incomplete trial entries {', '.join(sorted(pending))}", flush=True)


def belt_signals(record):
    lines = record.splitlines()
    fields = lines[0].decode().split("\t")
    left, right = fields.index("LeftBeltSpeed"), fields.index("RightBeltSpeed")
    profile = np.loadtxt((line for line in lines[1:] if line and not line.startswith(b"#")),
                         delimiter="\t", usecols=(fields.index("Time"), left, right))
    # Deliver motion in the optical frame. Clock timestamps only synchronize
    # the two streams. Cortex frame numbers establish native sample spacing.
    if np.any(np.diff(profile[:, 0]) <= 0):
        raise ValueError("D-Flow record time is not monotonic")
    return profile


def marker_columns(header, labels):
    components = {}
    for i, field in enumerate(header):
        match = re.fullmatch(r"(.+)\.Pos([XYZ])", field)
        if match and not match[1].startswith("ROT"):
            name, axis = match.groups()
            components.setdefault(labels.get(name, name).strip(), {})[axis] = i
    names = sorted(name for name, axes in components.items() if set(axes) == set("XYZ"))
    columns = [components[name][axis] for name in names for axis in "XYZ"]
    return names, columns


def native_samples(mocap, labels):
    lines = mocap.splitlines()
    header = lines[0].decode().split("\t")
    names, columns = marker_columns(header, labels)
    tab = np.loadtxt(lines[1:], delimiter="\t", usecols=(header.index("TimeStamp"),
                     header.index("FrameNumber"), *columns))
    time, frames = tab[:, 0], tab[:, 1].astype(np.int64)
    if np.any(np.diff(frames) <= 0):
        raise ValueError("Cortex frame numbers are not ascending")
    # Insert masked rows for missing camera frame numbers. This keeps the
    # inventory's sample-domain durations exact instead of closing gaps.
    count = int(frames[-1]-frames[0]+1)
    if count > 2*len(frames):
        raise ValueError("More than half the declared optical frames are gaps")
    shifted = frames-frames[0]
    xyz = np.full((count, len(names), 3), np.nan, dtype="<f4")
    xyz[shifted] = tab[:, 2:].reshape(len(frames), len(names), 3)
    time_full = np.full(count, np.nan, dtype="<f8")
    time_full[shifted] = time
    return names, xyz, time_full, np.arange(frames[0], frames[-1]+1)


def observed_markers(xyz):
    visible = np.isfinite(xyz).all(axis=-1) & np.any(xyz != 0, axis=-1)
    # Older D-Flow versions repeated the last three-coordinate reading during
    # occlusion. A true stationary marker still has submillimetre camera noise.
    repeat = np.all(np.diff(xyz, axis=0) == 0, axis=-1)
    visible[1:] &= ~repeat
    return visible


def clip(root, trial, raw, archive_digest):
    metadata = yaml.safe_load(raw["meta"])
    info = metadata["trial"]
    subject = info.get("subject-id")
    if subject is None or int(subject) == 0:
        return None
    names, xyz, times, frames = native_samples(raw["mocap"], info.get("marker-map", {}))
    if not set(CORE) <= set(names):
        raise ValueError(f"{trial}: source marker map omits required gait markers")
    observed = observed_markers(xyz)
    core = observed[:, [names.index(name) for name in CORE]]
    belt = belt_signals(raw["record"])
    left = np.interp(times, belt[:, 0], belt[:, 1], left=np.nan, right=np.nan)
    right = np.interp(times, belt[:, 0], belt[:, 2], left=np.nan, right=np.nan)
    walking = np.maximum(np.abs(left), np.abs(right)) >= 0.3
    valid = (core.sum(axis=1) >= len(CORE)-2) & walking
    kept = spans(valid, min_frames=10)
    if not kept:
        return None
    asset = Path("poses") / "Moore2015" / str(subject) / f"{trial}.npz"
    source_hash = hashlib.sha256(raw["mocap"]).hexdigest()
    xyz[~observed] = np.nan
    digest = write_pose(root / asset, positions=xyz, names=np.array(names),
                        fps=FPS, native_frame=frames, native_clock_s=times,
                        markers_observed=observed, pose_valid=valid, axis_up="Y",
                        left_belt_speed_m_s=left.astype("<f4"), right_belt_speed_m_s=right.astype("<f4"),
                        recording_stage="native-optical-markers")
    return dict(clip_id=f"moore2015:{trial}", source_dataset=SOURCE, source_revision=REVISION,
                study="Moore2015", asset=asset.as_posix(), accepted=True, license="CC0 1.0",
                trial_locator=dict(name=trial, original_name=trial, split_index=0),
                fps=FPS, start_frame=0, end_frame_exclusive=len(frames), valid_spans=kept,
                physics_valid_spans=[], family="perturbed-gait", split_group=f"moore2015:{subject}",
                source_member=f"{trial}/mocap-{trial[1:]}.txt",
                source_sha256=source_hash, source_archive_sha256=archive_digest,
                pose_sha256=digest, native_format="D-Flow optical marker TSV",
                native_pose_stage="native-optical-markers", quality_status="accepted",
                source_duration_s=len(frames)/FPS, duration_s=sum(b-a for a,b in kept)/FPS,
                valid_duration_s=sum(b-a for a,b in kept)/FPS)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("archive", type=Path)
    parser.add_argument("part", choices=ARCHIVES)
    args = parser.parse_args()
    source_digest = verify_md5(args.archive, ARCHIVES[args.part])
    total = 0.
    for trial, raw in read_tables(args.archive):
        journal = args.root / "members" / f"moore2015-{trial}.jsonl"
        if journal.exists():
            rows = [json.loads(line) for line in journal.read_text().splitlines()]
        else:
            try:
                row = clip(args.root, trial, raw, source_digest)
            except (TypeError, ValueError, KeyError) as error:
                print(f"Skipped {trial}: {error}", flush=True)
                continue
            rows = [row] if row else []
            write_rows(journal, rows)
        total += sum(row["valid_duration_s"] for row in rows)
        print(f"{trial} part {args.part} cumulative {total/3600:.4f} h", flush=True)


if __name__ == "__main__":
    main()
