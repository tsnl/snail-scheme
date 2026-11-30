"""Generate a small, repeatable full-body Kimodo audition from distinct official motion guides.

Run with the pinned kimodo/requirements.txt environment and sources from prepare.py:
    python curated.py SOURCES OUTPUT
Each clip targets a different movement. Its manifest records the exact anchors,
source digest and model revision. A clip's inclusion here is a request for visual review.
"""
import argparse
import fcntl
from pathlib import Path

import generate
import numpy as np
import torch

# Guide frames are at 30 Hz. Include the takeoff and landing, the change in
# posture, or the hand gesture rather than selecting only by root speed.
TAKES = (
    ("run-leap", "01_single_text_prompt", 0, 149, 42031),
    ("walk-to-sneak", "02_multi_text_prompt", 65, 214, 42032),
    ("two-hand-transfer", "04_ee_constraint", 0, 149, 42034),
    ("traveling-dance", "06_root_waypoints", 15, 164, 42036),
    ("backward-point", "07_mixed_constraints", 1, 150, 42037),
)

# Two guide families absent from the first audition. Names describe the
# requested motion; neither a prop nor a grasp label is present in these files.
ADDITIONAL_TAKES = (
    ("low-reach", "03_full_body_keyframes", 0, 149, 46103),
    ("uneven-walk", "08_stylized_text", 0, 119, 46108),
)


def sample(model, positions, rotations, seed):
    from kimodo.constraints import FullBodyConstraintSet, Root2DConstraintSet
    frames = len(positions)
    keys = np.linspace(0, frames-1, 7).round().astype(int)
    path = positions[:, 0, [0, 2]].copy()
    path -= path[0].copy()
    pos = positions[keys].copy()
    pos[:, :, [0, 2]] -= positions[0, 0, [0, 2]]
    def tensor(a):
        return torch.as_tensor(a, device='cuda', dtype=torch.float32)
    constraints = [
        Root2DConstraintSet(model.skeleton, torch.arange(frames, device='cuda'), tensor(path)),
        FullBodyConstraintSet(model.skeleton, torch.as_tensor(keys,device='cuda'),
                              tensor(pos), tensor(rotations[keys]), tensor(path[keys])),
    ]
    torch.manual_seed(seed)
    with torch.inference_mode():
        result = model('', frames, num_denoising_steps=50, constraint_lst=constraints,
                       cfg_type='regular', cfg_weight=2., post_processing=False,
                       return_numpy=True, progress_bar=lambda it, **kwargs: it)
    return generate.motion_bytes(result), keys.tolist()


def main(sources, output, takes):
    output.mkdir(parents=True, exist_ok=True)
    with (output/'writer.lock').open('a+') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        model, _ = generate.open_model(sources.resolve())
        examples = sources/f'kimodo-{generate.SOURCE}'/'kimodo/assets/demo/examples/kimodo-soma-rp'
        for label, guide, first, last, seed in takes:
            source = examples/guide/'motion.npz'
            with np.load(source, allow_pickle=False) as f:
                p = f['posed_joints'][first:last+1]
                r = f['global_rot_mats'][first:last+1]
            assert len(p)==last-first+1
            data, keys = sample(model, p, r, seed)
            meta = dict(guide=guide, source_sha256=generate.digest(source.read_bytes()),
                        first=first, last=last, keys=keys, seed=seed, model=generate.MODEL,
                        code=generate.SOURCE, script_sha256=generate.digest(Path(__file__).read_bytes()),
                        torch=torch.__version__, cuda=torch.version.cuda,
                        device=torch.cuda.get_device_name(), sha256=generate.digest(data))
            target, manifest = output/(label+'.npz'), output/(label+'.json')
            if manifest.exists():
                if generate.dump(meta)!=manifest.read_bytes() or target.read_bytes()!=data:
                    raise ValueError(f'Existing {label} differs from this recipe')
            else:
                generate.atomic(target,data)
                generate.atomic(manifest,generate.dump(meta))
            print(label,meta['sha256'],flush=True)


if __name__ == '__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('sources',type=Path)
    cli.add_argument('output',type=Path)
    cli.add_argument('--additional', action='store_true', help='generate the low reach and uneven gait')
    args=cli.parse_args()
    main(args.sources,args.output,ADDITIONAL_TAKES if args.additional else TAKES)
