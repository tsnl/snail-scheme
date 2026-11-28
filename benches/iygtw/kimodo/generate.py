"""Generate repeatable SOMA walks from sparse pose anchors and joystick-like paths."""
import argparse
import fcntl
import hashlib
import io
import json
import math
import os
from pathlib import Path
import random
import sys
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

os.environ["CUBLAS_WORKSPACE_CONFIG"] = ":4096:8"
import numpy as np
import torch
from prepare import MODEL, MODEL_NAME, SOURCE

FRAMES = 150
BUDGET = 100_000_000_000
# Only the indicated walking portions of the official examples supply pose anchors.
GUIDES = (("everyday", "02_multi_text_prompt", 8, 91),
          ("sneak", "02_multi_text_prompt", 127, 217),
          ("slow", "05_root_path", 35, 178),
          ("uneven", "08_stylized_text", 8, 110))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def dump(obj):
    return (json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False)+"\n").encode()


def specification(master, index):
    seed = int(digest(f"iygtw/walk/v1/{master}/{index}".encode())[:8], 16)
    rng = random.Random(seed)
    style, source, lo, hi = GUIDES[index % len(GUIDES)]
    bounds = {"everyday": (0.75, 1.65), "sneak": (0.45, 1.1),
              "slow": (0.4, 1.15), "uneven": (0.45, 1.05)}[style]
    return dict(index=index, seed=seed, style=style, guide=source, speed=rng.uniform(*bounds),
                curvature=rng.uniform(-0.14, 0.14), rate=rng.uniform(0.78, 1.22),
                start=rng.randrange(lo, hi), range=[lo, hi], spacing=rng.choice([32, 40, 48]))


def yaw_matrix(angle):
    c, s = np.cos(angle), np.sin(angle)
    return np.array([[c, 0, s], [0, 1, 0], [-s, 0, c]], dtype=np.float32)


def constraints(spec, guides, skeleton, device):
    from kimodo.constraints import FullBodyConstraintSet, Root2DConstraintSet
    p, r = guides[spec["guide"]]
    yaw = np.arange(FRAMES, dtype=np.float32) * (spec["curvature"]/30)
    velocity = np.column_stack((np.sin(yaw), np.cos(yaw))) * (spec["speed"]/30)
    path = np.cumsum(velocity, axis=0) - velocity[0]
    keys = np.arange(0, FRAMES, spec["spacing"])
    lo, hi = spec["range"]
    positions, rotations = [], []
    for k in keys:
        j = lo + (spec["start"]-lo + round(k*spec["rate"])) % (hi-lo)
        angle = np.arctan2(r[j, 0, 0, 2], r[j, 0, 2, 2])
        turn = yaw_matrix(yaw[k]-angle)
        origin = p[j, 0] * np.array([1,0,1], dtype=np.float32)
        positions.append((p[j]-origin) @ turn.T + [path[k, 0],0,path[k, 1]])
        rotations.append(turn @ r[j])
    def tensor(x):
        return torch.as_tensor(np.asarray(x), device=device, dtype=torch.float32)
    return [Root2DConstraintSet(skeleton, torch.arange(FRAMES, device=device), tensor(path)),
            FullBodyConstraintSet(skeleton, torch.as_tensor(keys, device=device), tensor(positions),
                                  tensor(rotations), tensor(path[keys]))]


class EmptyText(torch.nn.Module):
    """Kimodo sets both the embedding and mask to zero for an empty prompt."""
    def forward(self, texts):
        if any(text.strip() for text in texts):
            raise ValueError("this recipe conditions on motion constraints and only accepts empty text")
        return torch.zeros((len(texts), 1, 4096)), [0]*len(texts)


def open_model(sources):
    path = sources/f"kimodo-{SOURCE}"
    if not (sources/MODEL_NAME/"model.safetensors").is_file():
        raise ValueError("run prepare.py before generation")
    sys.path.insert(0, str(path))
    os.environ["CHECKPOINT_DIR"] = str(sources)
    os.environ["HF_HUB_OFFLINE"] = "1"
    from kimodo import load_model
    torch.use_deterministic_algorithms(True)
    torch.set_num_threads(1)
    torch.backends.cudnn.benchmark = False
    torch.backends.cuda.matmul.allow_tf32 = False
    torch.backends.cudnn.allow_tf32 = False
    torch.backends.cuda.enable_flash_sdp(False)
    torch.backends.cuda.enable_mem_efficient_sdp(False)
    torch.backends.cuda.enable_math_sdp(True)
    model = load_model(MODEL_NAME, device="cuda", text_encoder=EmptyText())
    root = path/"kimodo/assets/demo/examples/kimodo-soma-rp"
    guides = {}
    for _, name, _, _ in GUIDES:
        with np.load(root/name/"motion.npz", allow_pickle=False) as f:
            guides[name] = (f["posed_joints"].astype("<f4"), f["global_rot_mats"].astype("<f4"))
    return model, guides


def motion_bytes(output):
    stream = io.BytesIO()
    with ZipFile(stream, "w") as archive:
        for name in ("foot_contacts", "global_rot_mats", "posed_joints"):
            a = np.asarray(output[name])
            if a.ndim > (2 if name == "foot_contacts" else 4 if name == "global_rot_mats" else 3):
                a = a[0]
            if not np.isfinite(a).all():
                raise ValueError(f"nonfinite {name}")
            data = io.BytesIO()
            np.save(data, a.astype("|b1" if name == "foot_contacts" else "<f4"), allow_pickle=False)
            info = ZipInfo(name+".npy", (1980,1,1,0,0,0))
            archive.writestr(info, data.getvalue(), compress_type=ZIP_DEFLATED, compresslevel=4)
    return stream.getvalue()


def atomic(path, data):
    tmp = path.with_suffix(path.suffix+".part")
    tmp.write_bytes(data)
    tmp.replace(path)


def generate(args):
    data_dir = args.directory
    data_dir.mkdir(parents=True, exist_ok=True)
    with (data_dir/"writer.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        model, guides = open_model(args.sources.resolve())
        recipe = dict(version=1, source=SOURCE, model=MODEL, master=args.seed, steps=args.steps,
                      frames=FRAMES, torch=torch.__version__, cuda=torch.version.cuda,
                      device=torch.cuda.get_device_name(), pipeline_sha256=digest(Path(__file__).read_bytes()))
        header = data_dir/"recipe.json"
        if header.exists() and header.read_bytes() != dump(recipe):
            raise ValueError("recipe changed; select a fresh output directory")
        atomic(header, dump(recipe))
        used = sum(p.stat().st_size for p in data_dir.rglob("*") if p.is_file())
        for index in range(args.first, args.first+args.count):
            dst = data_dir/f"{index:06}.npz"
            meta = dst.with_suffix(".json")
            spec = specification(args.seed, index)
            if meta.exists():
                record = json.loads(meta.read_text())
                if record["plan"] != spec or not dst.exists() or digest(dst.read_bytes()) != record["sha256"]:
                    raise ValueError(f"inconsistent completed sample {index}")
                continue
            random.seed(spec["seed"])
            np.random.seed(spec["seed"])
            torch.manual_seed(spec["seed"])
            with torch.inference_mode():
                out = model("", FRAMES, num_denoising_steps=args.steps,
                            constraint_lst=constraints(spec, guides, model.skeleton, "cuda"),
                            cfg_type="regular", cfg_weight=2.0, post_processing=False,
                            return_numpy=True, progress_bar=lambda x, **kwargs: x)
            payload = motion_bytes(out)
            record = dump(dict(plan=spec, bytes=len(payload), sha256=digest(payload)))
            prior = dst.stat().st_size if dst.exists() else 0
            if used+len(payload)+len(record) > args.max_bytes:
                raise ValueError(f"data budget reached before sample {index}")
            atomic(dst, payload)
            atomic(meta, record)
            used += len(payload)+len(record)-prior
            if index % 16 == 0:
                print(f"sample {index}  {used:,} bytes", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sources", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--first", type=int, default=0)
    parser.add_argument("--count", type=int, required=True)
    parser.add_argument("--seed", type=int, default=20261128)
    parser.add_argument("--steps", type=int, default=50)
    parser.add_argument("--max-bytes", type=int, default=BUDGET)
    args = parser.parse_args()
    if not (0 <= args.first and 0 < args.count and 1 <= args.steps <= 1000 and 0 < args.max_bytes <= BUDGET):
        parser.error("invalid sample range, denoising step count or data budget")
    generate(args)
