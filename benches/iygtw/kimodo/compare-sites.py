"""Compare spatial and temporal conditioning in the actual Kimodo walking recipe."""
import argparse
import csv
import importlib.util
import json
from pathlib import Path
import random
import statistics
import sys
import tempfile

import generate as gen
import numpy as np
import torch

BENCH = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(BENCH))
spec = importlib.util.spec_from_file_location("walking_corpus", BENCH/"pack-corpus.py")
corpus = importlib.util.module_from_spec(spec)
spec.loader.exec_module(corpus)
SITES = ("Head", "LeftHand", "RightHand", "LeftFoot", "RightFoot")
PROBES = ("Chest", "LeftForeArm", "RightForeArm", "LeftShin", "RightShin")
MODES = ("root", "five-sites", "five-sites-4x", "hands-feet-positions", "oriented-hands-feet", "full")


class PositionMask:
    """Expose named XYZ targets and optionally the original root height and heading."""
    def __init__(self, full, names, root):
        self.full, self.names, self.root = full, names, root

    def crop_move(self, start, end):
        return PositionMask(self.full.crop_move(start, end), self.names, self.root)

    def update_constraints(self, data, index):
        pose = self.full
        frames = pose.frame_indices
        if self.root:
            for key in ("smooth_root_2d", "root_y_pos", "global_root_heading"):
                data[key].append(getattr(pose, key))
                index[key].append(frames)
        if self.names:
            ids = torch.tensor([pose.skeleton.bone_index[n] for n in self.names], device=frames.device)
            index["global_joints_positions"].append(torch.cartesian_prod(frames, ids))
            data["global_joints_positions"].append(pose.global_joints_positions[:, ids].reshape(-1, 3))


def sample(model, constraints, seed):
    random.seed(seed)
    np.random.seed(seed)
    torch.manual_seed(seed)
    with torch.inference_mode():
        out = model("", gen.FRAMES, num_denoising_steps=50, constraint_lst=constraints, cfg_type="regular",
                    cfg_weight=2.0, post_processing=False, return_numpy=True, progress_bar=lambda x, **kwargs: x)
    return gen.motion_bytes(out)


def masks(path, full, dense):
    from kimodo.constraints import EndEffectorConstraintSet
    # Upstream allocates the named joint indices on CPU, including after a crop.
    class DeviceEffectors(EndEffectorConstraintSet):
        def update_constraints(self, data, index):
            self.pos_indices = self.pos_indices.to(self.frame_indices.device)
            self.rot_indices = self.rot_indices.to(self.frame_indices.device)
            super().update_constraints(data, index)
    oriented = DeviceEffectors(full.skeleton, full.frame_indices, full.global_joints_positions,
                    full.global_joints_rots, full.smooth_root_2d, joint_names=list(SITES[1:]))
    _, effector_points = full.skeleton.expand_joint_names(list(SITES[1:]))
    return {"root": [path, PositionMask(full, (), True)],
            "five-sites": [path, PositionMask(full, SITES, True)],
            "five-sites-4x": [path, PositionMask(full, (), True), PositionMask(dense, SITES, False)],
            "hands-feet-positions": [path, PositionMask(full, effector_points, True)],
            "oriented-hands-feet": [path, oriented],
            "full": [path, full]}


def controls(model, guides, plan):
    path, full = gen.constraints(plan, guides, model.skeleton, "cuda")
    _, dense = gen.constraints(dict(plan, spacing=plan["spacing"]//4), guides, model.skeleton, "cuda")
    return masks(path, full, dense)


def continuous_controls(skeleton, src, spacing):
    from kimodo.constraints import Root2DConstraintSet, FullBodyConstraintSet
    from kimodo.motion_rep.smooth_root import get_smooth_root_pos
    from kimodo.skeleton.definitions import SOMASkeleton77
    names = [n for n, _ in SOMASkeleton77.bone_order_names_with_parents]
    joints = [names.index(n) for n in skeleton.bone_order_names]
    with np.load(src, allow_pickle=False) as motion:
        positions = torch.from_numpy(motion["posed_joints"][:,joints]).cuda()
        rotations = torch.from_numpy(motion["global_rot_mats"][:,joints]).cuda()
    smooth = get_smooth_root_pos(positions[None,:,skeleton.root_idx])[0,:, [0,2]]
    frames = torch.arange(len(positions), device="cuda")
    def targets(at):
        return FullBodyConstraintSet(skeleton, at, positions[at], rotations[at], smooth[at])
    return masks(Root2DConstraintSet(skeleton, frames, smooth), targets(frames[::spacing]), targets(frames[::spacing//4]))


def check_orientation_pair(model, conditions):
    # Check the tensors sent to the denoiser, including upstream transformations and masks.
    rep = model.motion_rep
    def encode(mode):
        return rep.create_conditions_from_constraints_batched(conditions[mode], torch.tensor([gen.FRAMES], device="cuda"),
                                                               to_normalize=False, device="cuda")
    points, known = encode("hands-feet-positions")
    oriented, with_rotations = encode("oriented-hands-feet")
    expected = with_rotations.clone()
    expected[..., rep.slice_dict["global_rot_data"]] = False
    if not (torch.equal(known, expected) and torch.equal(points[known], oriented[known]) and (with_rotations ^ known).any()):
        raise ValueError("the paired hand and foot conditions must differ only in observed rotations")


def observe(path, full):
    from kimodo.skeleton.definitions import SOMASkeleton77
    from soma_stride import load_soma
    p, _, contacts, sides = load_soma(path)
    names = [n for n, _ in SOMASkeleton77.bone_order_names_with_parents]
    frames = full.frame_indices.cpu().numpy()
    targets = full.global_joints_positions.cpu().numpy()
    def error(joints):
        actual = p[frames][:, [names.index(n) for n in joints]]
        desired = targets[:, [full.skeleton.bone_index[n] for n in joints]]
        return 100*float(np.linalg.norm(actual-desired, axis=2).mean())
    planted_speed = []
    for hip, _, toe in sides:
        planted = contacts[:, toe] > 0.5
        steps = np.diff(p[:, hip+3][:, [0,2]], axis=0)[planted[1:] & planted[:-1]]
        planted_speed.extend(30*np.linalg.norm(steps, axis=1))
    _, accepted, _ = corpus.inspect_generated(path)
    return dict(stride=int(accepted is not None), site_cm=error(SITES), probe_cm=error(PROBES),
                toe_cm_s=100*float(np.mean(planted_speed)) if planted_speed else None)


def run(root, count, replay, targets, mode):
    model, guides = gen.open_model((root/"sources").resolve())
    modes = MODES if mode == "all" else (mode,)
    name = "anchor-study" if targets == "guides" else "anchor-continuous"
    dest = root/(name if mode == "all" else name+"-"+mode)
    dest.mkdir(exist_ok=True)
    rows = []
    with tempfile.TemporaryDirectory(dir=dest) as scratch:
        for i in range(count):
            plan = gen.specification(20261128, i)
            saved = root/"data"/f"{i:06}.npz"
            source_digest = json.loads(saved.with_suffix(".json").read_bytes())["sha256"]
            if gen.digest(saved.read_bytes()) != source_digest:
                raise ValueError(f"damaged source {i}")
            conditions = (controls(model, guides, plan) if targets == "guides"
                          else continuous_controls(model.skeleton, saved, plan["spacing"]))
            if i == 0:
                check_orientation_pair(model, conditions)
            seed = plan["seed"] if targets == "guides" else int(gen.digest(f"iygtw/anchor-reconstruction/1/{i}".encode())[:8],16)
            for mode in modes:
                hints = conditions[mode]
                if mode == "full" and targets == "guides":
                    if i < replay and sample(model, hints, seed) != saved.read_bytes():
                        raise ValueError(f"the full-pose control failed to replay sample {i}")
                    src = saved
                else:
                    src = Path(scratch)/saved.name
                    payload = sample(model, hints, seed)
                    src.write_bytes(payload)
                    src.with_suffix(".json").write_bytes(gen.dump(dict(plan=plan, bytes=len(payload), sha256=gen.digest(payload))))
                row = observe(src, conditions["full"][1])
                rows.append(dict(index=i, style=plan["style"], mode=mode, noise_seed=seed, source_sha256=source_digest, **row,
                                 sha256=json.loads(src.with_suffix(".json").read_bytes())["sha256"]))
    summarize(dest, rows, modes)


def summarize(dest, rows, modes):
    with (dest/"trials.csv").open("w", newline="") as out:
        writer = csv.DictWriter(out, list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    results = {}
    for mode in modes:
        group = [r for r in rows if r["mode"] == mode]
        results[mode] = dict(clips=len(group), accepted=sum(r["stride"] for r in group),
                             **{k: statistics.mean(r[k] for r in group if r[k] is not None)
                                for k in ("site_cm", "probe_cm", "toe_cm_s")})
    (dest/"summary.json").write_text(json.dumps(results, sort_keys=True, indent=2, allow_nan=False)+"\n")
    print(json.dumps(results, sort_keys=True, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="prepared overnight directory containing full-pose controls")
    parser.add_argument("--count", type=int, default=64)
    parser.add_argument("--replay", type=int, default=4, help="also regenerate this many full-pose controls")
    parser.add_argument("--targets", choices=("guides","continuous"), default="guides",
                        help="use the overnight style guides, or reconstruct continuous generated recordings with fresh noise")
    parser.add_argument("--mode", choices=("all", *MODES), default="all", help="compare all conditions, or replay a single condition separately")
    args = parser.parse_args()
    if not 0 < args.count <= 32768 or not 0 <= args.replay <= args.count:
        parser.error("choose 1 to 32,768 clips and a replay count within that range")
    run(args.directory.resolve(), args.count, args.replay, args.targets, args.mode)
