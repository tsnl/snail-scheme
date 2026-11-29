"""Generate one ordinary, straight-ahead Kimodo walk per source and pack one stride per walk."""
import argparse
from collections import Counter
import csv
import fcntl
import importlib
import io
import json
from pathlib import Path
import random
import struct
import sys

import generate as kimodo
import numpy as np
import torch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
pack = importlib.import_module("pack-corpus")
import soma_stride

SPLITS = ("train",) * 6 + ("validation", "test")
# The stored SOMA tensor sizes bound every raw file below 1 MB, even uncompressed.
MAX_ATTEMPTS = 8192


def plan(index):
    seed = int(kimodo.digest(f"iygtw/straight/v1/{index}".encode())[:8], 16)
    rng = random.Random(seed)
    style, guide, lo, hi = kimodo.GUIDES[0]
    return dict(index=index, seed=seed, style=style, guide=guide, range=[lo, hi],
                curvature=0.0, speed=rng.uniform(1.05, 1.20), rate=rng.uniform(0.95, 1.05),
                spacing=40, start=rng.randrange(lo, hi))


def source_motion(raw, spec, model, guides):
    path = raw / f"{spec['index']:06}.npz"
    check = path.with_suffix(".sha256")
    if check.exists():
        if kimodo.digest(path.read_bytes()) != check.read_text().strip():
            raise ValueError(f"source checksum mismatch: {path}")
        return path
    random.seed(spec["seed"])
    np.random.seed(spec["seed"])
    torch.manual_seed(spec["seed"])
    with torch.inference_mode():
        motion = model("", kimodo.FRAMES, num_denoising_steps=50, cfg_type="regular", cfg_weight=2.0,
                       constraint_lst=kimodo.constraints(spec, guides, model.skeleton, "cuda"),
                       post_processing=False, return_numpy=True, progress_bar=lambda x, **kw: x)
    data = kimodo.motion_bytes(motion)
    kimodo.atomic(path, data)
    kimodo.atomic(check, (kimodo.digest(data) + "\n").encode())
    return path


def straight_stride(path, spec):
    p, rotation, contacts, sides = soma_stride.load_soma(path)
    delta = p[:, 0] - p[0, 0]
    lateral = float(np.max(np.abs(delta[:, 0])))
    speed = float(delta[-1, 2] * 30 / (len(p) - 1))
    if lateral > 0.15 or abs(speed - spec["speed"]) > 0.12:
        return "root path", None
    strikes = pack.rising(contacts[:, sides[0][2] - 1])
    choices = []
    for a, b in zip(strikes, strikes[1:]):
        reason, stride = pack.measured_cycle(p, rotation, contacts, sides, a, b)
        if not reason and 0.90 <= stride[4] * 30 / (b - a) <= 1.35:
            choices.append(stride)
    if not choices:
        return "no clean stride at walking speed", None
    seam, slip, start, end, distance, markers = min(choices, key=lambda s: (s[0] + 0.2 * s[1], s[2]))
    seconds = (end - start) / 30
    payload = struct.pack("<4H", 0, spec["index"] + 1, round(seconds * 1000), round(distance * 1000))
    row = dict(index=spec["index"], seed=spec["seed"], sha256=path.with_suffix(".sha256").read_text().strip(),
               first_frame=start, end_frame=end, command_m_s=spec["speed"], source_m_s=speed,
               max_lateral_m=lateral, stride_m_s=distance / seconds, seam_m=seam, planted_toe_m_s=slip)
    return None, (row, payload + markers.tobytes())


def write_corpus(output, groups, rows, rejected):
    training = b"".join(groups["train"])
    checksums = {}
    for split in ("validation", "test"):
        data = pack.packed_corpus(training, b"".join(groups[split]))
        kimodo.atomic(output / f"{split}.bin", data)
        checksums[split] = kimodo.digest(data)
    table = io.StringIO()
    writer = csv.DictWriter(table, rows[0], lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    kimodo.atomic(output / "clips.csv", table.getvalue().encode())
    summary = dict(counts={k: len(v) for k, v in groups.items()}, rejected=dict(rejected),
                   packed_sha256=checksums, manifest_sha256=kimodo.digest(table.getvalue().encode()))
    kimodo.atomic(output / "corpus.json", kimodo.dump(summary))
    print(json.dumps(summary, sort_keys=True), flush=True)


def build(sources, output, count, confirmation):
    raw = output / "raw"
    raw.mkdir(exist_ok=True)
    model, guides = kimodo.open_model(sources.resolve())
    # The two extra records make valid WCR1 train/validation banks for the frozen evaluator.
    # Every scored confirmation take comes from the separate range starting at 4096.
    first = 4096 if confirmation else 0
    quota = ({"train": 1, "validation": 1, "test": 128} if confirmation else
             {k: n * count // 8 for k, n in Counter(SPLITS).items()})
    total = sum(quota.values())
    header = dict(source=kimodo.SOURCE, model=kimodo.MODEL, counts=quota, first=first,
                  torch=torch.__version__, cuda=torch.version.cuda, gpu=torch.cuda.get_device_name(),
                  generator=kimodo.digest(Path(kimodo.__file__).read_bytes()),
                  retarget=kimodo.digest(Path(pack.__file__).read_bytes()),
                  skeleton=kimodo.digest(Path(soma_stride.__file__).read_bytes()),
                  straight=kimodo.digest(Path(__file__).read_bytes()))
    recipe = output / "recipe.json"
    if recipe.exists() and recipe.read_bytes() != kimodo.dump(header):
        raise ValueError("straight-walk recipe changed; use a fresh directory")
    kimodo.atomic(recipe, kimodo.dump(header))
    groups = {k: [] for k in quota}
    rows, rejected = [], Counter()
    for index in range(first, first + MAX_ATTEMPTS):
        split = SPLITS[index % 8]
        if len(groups[split]) >= quota[split]:
            continue
        spec = plan(index)
        reason, result = straight_stride(source_motion(raw, spec, model, guides), spec)
        if reason:
            rejected[reason] += 1
            continue
        row, packed = result
        rows.append(dict(split=split, **row))
        groups[split].append(packed)
        if len(rows) % 64 == 0:
            print(f"{len(rows)}/{total} accepted at source {index}", flush=True)
        if len(rows) == total:
            write_corpus(output, groups, rows, rejected)
            return
    raise ValueError(f"only {len(rows)} qualifying walks after {MAX_ATTEMPTS} source indices")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sources", type=Path)
    parser.add_argument("output", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--count", type=int, default=1024, help="multiple of eight up to 1024")
    mode.add_argument("--confirmation", action="store_true", help="generate 128 independent test walks and two bank records")
    args = parser.parse_args()
    if not 8 <= args.count <= 1024 or args.count % 8:
        parser.error("count must be a multiple of eight from 8 to 1024")
    args.output.mkdir(parents=True, exist_ok=True)
    with (args.output / "writer.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        build(args.sources, args.output, args.count, args.confirmation)
