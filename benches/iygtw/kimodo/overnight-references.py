"""Generate paired SOMA-77 references from directed edits of pinned motion guides."""
import argparse
import fcntl
import json
from pathlib import Path

import generate
import numpy as np
import torch
from prepare import fingerprint


# Guide families stay together across paths, tempos, sampler settings and seeds.
# Crops include the movement of interest. Turning in mid-air or while reaching
# is limited to gentle arcs; an in-place gesture keeps its original path.
GUIDES = (
    ("turning-walk", "02_multi_text_prompt", 55, 216, "train", 7),
    ("run-leap", "01_single_text_prompt", 0, 149, "train", 3),
    ("low-reach", "03_full_body_keyframes", 0, 149, "train", 3),
    ("standing-gesture", "04_ee_constraint", 0, 149, "train", 1),
    ("slow-walk", "05_root_path", 45, 207, "validation", 7),
    ("traveling-shuffle", "06_root_waypoints", 15, 164, "train", 7),
    ("backward-point", "07_mixed_constraints", 1, 150, "train", 7),
    ("uneven-gait", "08_stylized_text", 0, 119, "test", 7),
)
ROUTES = ("original", "left-arc", "right-arc", "left-right", "right-left", "left-corner", "right-corner")
TEMPOS = ("even", "accelerating", "decelerating")
STEPS = (50, 100)
REPEATS = 2
PILOT = {"turning-walk": ("left-corner", "decelerating"), "run-leap": ("left-arc", "even"),
         "low-reach": ("right-arc", "even"), "standing-gesture": ("original", "decelerating"),
         "slow-walk": ("left-right", "accelerating"), "traveling-shuffle": ("right-left", "even"),
         "backward-point": ("right-corner", "even"), "uneven-gait": ("original", "accelerating")}


def plans():
    for tempo in TEMPOS:
        for route_index, route in enumerate(ROUTES):
            for family, guide, first, last, split, count in GUIDES:
                if route_index < count:
                    yield family, guide, first, last, split, route, tempo


def steering(route, u):
    if route == "original":
        return np.zeros_like(u)
    sign = 1 if route.startswith("left") else -1
    if route.endswith("arc"):
        return sign * np.deg2rad(45) * u
    if route.endswith("corner"):
        v = np.clip((u - .30) / .40, 0, 1)
        return sign * np.deg2rad(70) * v*v*(3-2*v)
    return sign * np.deg2rad(40) * np.sin(2*np.pi*u)


def trajectory(positions, rotations, route, tempo):
    frames = len(positions)
    u = np.linspace(0, 1, frames)
    # The guide never runs backwards or wraps. Time warping preserves events at
    # both ends. The lowest/highest endpoint speeds are 0.55x and 1.45x.
    bend = {"even": 0, "accelerating": -.45, "decelerating": .45}[tempo]
    progress = (frames-1) * (u + bend*u*(1-u))
    ref = positions[:, 0, [0, 2]]
    source_path = np.column_stack([np.interp(progress, np.arange(frames), axis) for axis in ref.T])
    angles = steering(route, u)
    yaw = np.stack([generate.yaw_matrix(a) for a in angles])
    middle = (angles[1:] + angles[:-1]) / 2
    delta = np.diff(source_path, axis=0)
    x, z = delta.T
    rotated = np.column_stack((np.cos(middle)*x + np.sin(middle)*z,
                               -np.sin(middle)*x + np.cos(middle)*z))
    path = np.vstack((np.zeros(2), np.cumsum(rotated, axis=0))).astype("<f4")
    keys = np.linspace(0, frames-1, 7).round().astype(int)
    source_frames = np.rint(progress[keys]).astype(int)
    p = positions[source_frames].copy()
    p -= p[:, :1] * np.array([1, 0, 1], dtype=p.dtype)
    p = p @ yaw[keys].transpose(0, 2, 1)
    p[:, :, 0] += path[keys, 0, None]
    p[:, :, 2] += path[keys, 1, None]
    return path, keys, source_frames, p, yaw[keys, None] @ rotations[source_frames]


def sample(model, path, keys, positions, rotations, seed, steps):
    from kimodo.constraints import FullBodyConstraintSet, Root2DConstraintSet

    def tensor(a):
        return torch.as_tensor(a, device="cuda", dtype=torch.float32)

    constraints = [
        Root2DConstraintSet(model.skeleton, torch.arange(len(path), device="cuda"), tensor(path)),
        FullBodyConstraintSet(model.skeleton, torch.as_tensor(keys, device="cuda"),
                              tensor(positions), tensor(rotations), tensor(path[keys])),
    ]
    torch.manual_seed(seed)
    with torch.inference_mode():
        result = model("", len(path), num_denoising_steps=steps, constraint_lst=constraints,
                       cfg_type="regular", cfg_weight=2., post_processing=False,
                       return_numpy=True, progress_bar=lambda it, **kwargs: it)
    return generate.motion_bytes(result)


def immutable(path, data):
    if path.exists():
        if path.read_bytes() != data:
            raise ValueError(f"recipe or data mismatch at {path}")
    else:
        generate.atomic(path, data)


def candidates(plan_id):
    for repeat in range(REPEATS):
        seed = int(generate.digest(f"iygtw/fullbody/v1/{plan_id}/{repeat}".encode())[:8], 16)
        for steps in STEPS:
            yield f"seed{repeat}-{steps:03}", seed, steps


def run(sources, out, pilot):
    examples = sources/f"kimodo-{generate.SOURCE}"/"kimodo/assets/demo/examples/kimodo-soma-rp"
    guides, hashes = {}, {}
    for _, name, first, last, *_ in GUIDES:
        f = examples/name/"motion.npz"
        hashes[name] = generate.digest(f.read_bytes())
        with np.load(f, allow_pickle=False) as motion:
            p, r = (motion[k][first:last+1].copy() for k in ("posed_joints", "global_rot_mats"))
            if p.shape != (last-first+1, 30, 3) or r.shape != (*p.shape, 3):
                raise ValueError(f"invalid guide {name}")
            guides[name] = p, r
    model_file = sources/generate.MODEL_NAME/"model.safetensors"
    expected = json.loads(Path(__file__).with_name("model-files.json").read_bytes())
    model_hash = fingerprint(model_file, "sha256")
    if model_hash != expected["model.safetensors"]["digest"]:
        raise ValueError("model weight checksum differs from pin")
    model, _ = generate.open_model(sources.resolve())
    settings = dict(fps=30, joints=77, generator=generate.SOURCE, model=generate.MODEL,
                    weights_sha256=model_hash, guides=hashes, torch=str(torch.__version__),
                    cuda=torch.version.cuda, gpu=torch.cuda.get_device_name(), numpy=np.__version__,
                    scripts={p.name: generate.digest(p.read_bytes())
                             for p in [Path(__file__), Path(generate.__file__)]},
                    plans=len(list(plans())), candidates_per_plan=len(STEPS)*REPEATS)
    immutable(out/"recipe.json", generate.dump(settings))
    done = 0
    for family, guide, first, last, split, route, tempo in plans():
        if pilot and (route, tempo) != PILOT[family]:
            continue
        folder = out/family/f"{route}_{tempo}"
        folder.mkdir(parents=True, exist_ok=True)
        plan_id = folder.relative_to(out).as_posix()
        path, keys, frames, pos, rot = trajectory(*guides[guide], route, tempo)
        plan = dict(family=family, guide=guide, split=split, route=route, tempo=tempo,
                    first=first, last=last, keys=keys.tolist(), guide_frames=(first+frames).tolist(),
                    path_m=path.tolist(), fps=30, review_status="candidate")
        immutable(folder/"plan.json", generate.dump(plan))
        for name, seed, steps in candidates(plan_id):
            if pilot and name != "seed0-050":
                continue
            archive, record = folder/(name+".npz"), folder/(name+".json")
            identity = dict(seed=seed, steps=steps, plan=plan_id)
            if record.exists():
                payload = archive.read_bytes()
                immutable(record, generate.dump(dict(**identity, sha256=generate.digest(payload))))
            else:
                payload = sample(model, path, keys, pos, rot, seed, steps)
                immutable(archive, payload)
                immutable(record, generate.dump(dict(**identity, sha256=generate.digest(payload))))
            done += 1
        print(f"{done} candidates verified through {plan_id}", flush=True)
    if not pilot:
        immutable(out/"complete.json", generate.dump(dict(candidates=done, plans=settings["plans"])))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("sources", type=Path)
    cli.add_argument("output", type=Path)
    cli.add_argument("--pilot", action="store_true", help="one path and timing example per guide")
    args = cli.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    with (args.output/"writer.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(args.sources, args.output, args.pilot)
