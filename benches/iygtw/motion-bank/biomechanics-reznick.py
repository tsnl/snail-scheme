"""Compact Reznick's original optical-marker and Vicon-angle trial recordings."""

import argparse
import json
from pathlib import Path

import h5py
import numpy as np

from biomechanics_index import write_rows
from biomechanics_pose import spans, verify_md5, write_pose


SOURCE = "Reznick et al. 2021 continuous locomotion"
REVISION = "https://doi.org/10.6084/m9.figshare.14558181.v1"
MD5 = "4a32dc419f6bac1a8a9b39537430f734"
FPS = 100.0
CORE = ("LASI", "RASI", "LPSI", "RPSI", "LKNE", "RKNE", "LANK", "RANK",
        "LTOE", "RTOE", "LHEE", "RHEE")
FAMILIES = dict(Run="running", Stair="stairs", Sts="squat-and-sit-to-stand",
                Tread="gait-transition", Wtr="gait-transition")


def trials(participant, mode):
    group = participant.get(mode)
    if group is None:
        return
    if "markers" in group:
        yield mode, group
    else:
        for name in sorted(group):
            trial = group[name]
            if isinstance(trial, h5py.Group) and "markers" in trial:
                yield name, trial


def measured_markers(trial, count):
    group = trial["markers"]
    names = sorted(name for name in group if isinstance(group[name], h5py.Dataset)
                   and group[name].shape == (4, count))
    positions = np.stack([group[name][:3, :].T for name in names], axis=1).astype("<f4")
    visible = np.stack([group[name][3, :] == 1 for name in names], axis=1)
    visible &= np.isfinite(positions).all(axis=2)
    positions[~visible] = np.nan
    return names, positions, visible


def incline_activity(trial, count):
    if "events/cutPoints" not in trial:
        return np.ones(count, bool)
    points = trial["events/cutPoints"]
    if points.dtype.kind not in "iuf" or points.shape[0] != 2:
        raise ValueError(f"Unexpected numeric incline cut-point format for {trial.name}")
    active = np.zeros(count, bool)
    for start, end in points[...].T:
        if np.isfinite(start) and np.isfinite(end) and 1 <= start <= end <= count:
            active[int(start)-1:int(end)] = True
    return active


def force_available(trial, count):
    # Only availability is retained. Do not infer a foot contact from
    # availability, or trust treadmill-force units to be uniform across modes.
    masks = []
    for key in ("forceplates/LForce", "forceplates/RForce"):
        force = trial.get(key)
        if force is not None and force.shape == (3, 10*count):
            masks.append(np.isfinite(force[...]).all(axis=0).reshape(count, 10).all(axis=1))
    return np.logical_and.reduce(masks) if len(masks) == 2 else np.zeros(count, bool)


def clip(root, participant, mode, name, trial, source_digest):
    angles = trial["jointAngles"]
    angle_names = sorted(angles)
    first_shape = angles[angle_names[0]].shape
    if len(first_shape) != 2 or first_shape[0] != 3:
        raise ValueError(f"No 3-D native joint-angle array for {trial.name}")
    count = first_shape[1]
    angle_names = [name for name in angle_names if angles[name].shape == (3, count)]
    angle_deg = np.stack([angles[name][...].T for name in angle_names], axis=1).astype("<f4")
    names, positions, observed = measured_markers(trial, count)
    if not set(CORE) <= set(names):
        raise ValueError(f"Missing gait marker definitions in {trial.name}")
    core = observed[:, [names.index(key) for key in CORE]]
    valid = (core.sum(axis=1) >= len(CORE)-2) & np.isfinite(angle_deg).all(axis=(1,2))
    if mode in ("Tread", "Wtr"):
        valid &= incline_activity(trial, count)
    kept = spans(valid, min_frames=10)
    if not kept:
        return None
    grf = force_available(trial, count)
    asset = Path("poses") / "Reznick2021" / participant / f"{mode}-{name}.npz"
    digest = write_pose(root / asset, positions=positions, names=np.array(names),
                        markers_observed=observed, joint_angle_names=np.array(angle_names),
                        joint_angles_deg=angle_deg, native_frame=np.arange(count),
                        fps=FPS, axis_up="Z", pose_valid=valid, reported_grf_available=grf,
                        recording_stage="native-optical-markers-and-vicon-angles")
    locator = dict(name=f"{mode}-{name}", original_name=f"{mode}-{name}", split_index=0,
                   hdf5_path=trial.name)
    return dict(clip_id=f"reznick2021:{trial.name}", source_dataset=SOURCE, source_revision=REVISION,
                study="Reznick2021", asset=asset.as_posix(), accepted=True, license="CC0 1.0",
                trial_locator=locator, fps=FPS, start_frame=0, end_frame_exclusive=count,
                valid_spans=kept, physics_valid_spans=spans(valid & grf), family=FAMILIES[mode],
                split_group=f"reznick2021:{participant}", source_member=trial.name,
                source_sha256=source_digest, pose_sha256=digest, native_format="MATLAB HDF5",
                native_pose_stage="native-optical-markers-and-vicon-angles",
                quality_status="accepted", source_duration_s=count/FPS,
                duration_s=sum(b-a for a,b in kept)/FPS,
                valid_duration_s=sum(b-a for a,b in kept)/FPS)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("mat", type=Path)
    args = parser.parse_args()
    source_digest = verify_md5(args.mat, MD5)
    with h5py.File(args.mat, "r") as data:
        for owner, participant in sorted(data["Streaming"].items()):
            journal = args.root / "members" / f"reznick2021-{owner}.jsonl"
            if journal.exists():
                rows = [json.loads(line) for line in journal.read_text().splitlines()]
            else:
                rows = []
                for mode in FAMILIES:
                    for name, trial in trials(participant, mode):
                        try:
                            row = clip(args.root, owner, mode, name, trial, source_digest)
                        except (KeyError, TypeError, ValueError) as error:
                            print(f"Skipped {trial.name}: {error}", flush=True)
                            continue
                        if row:
                            rows.append(row)
                write_rows(journal, rows)
            print(f"{owner}: {len(rows)} trials {sum(r['valid_duration_s'] for r in rows)/3600:.5f} h",
                  flush=True)


if __name__ == "__main__":
    main()
