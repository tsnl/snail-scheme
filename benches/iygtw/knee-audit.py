"""Replay the same walking checkpoint with both knee solvers and draw its worst reversal."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import importlib
import io
import json
from pathlib import Path
import subprocess

import numpy as np
from PIL import Image, ImageDraw

pack = importlib.import_module("pack-corpus")
drawing = importlib.import_module("render-straight")
ROOT = Path(__file__).resolve().parents[2]
PROGRAM = ROOT / "build/benches/iygtw/straight-track/main.mjs"
ACTOR = ROOT / "benches/iygtw/tracking-first-actor.bin"
LEGS = (3, 7)
POSES = ("reference", "original", "corrected")


def unit(v):
    return v / np.maximum(np.linalg.norm(v, axis=-1, keepdims=True), 1e-12)


def forward(p):
    return unit(np.cross(p[..., 3, :] - p[..., 7, :], p[..., 1, :] - p[..., 0, :]))


def flexion(p, hip):
    """Zero is straight. Sign names the side of the hip-to-ankle line in the body frame."""
    h, k, a = np.moveaxis(p[:, hip:hip+3], 1, 0)
    upper, shin, axis = k-h, a-k, unit(a-h)
    pole = upper - axis * np.sum(upper*axis, axis=-1, keepdims=True)
    angle = np.arccos(np.clip(np.sum(unit(upper)*unit(shin), axis=-1), -1, 1))
    return np.degrees(angle) * np.sign(np.sum(pole*forward(p), axis=-1))


def replay(bank, take, *options):
    paths = [bank / name for name in ("test.bin", "test-local.bin", "test-world.bin")]
    args = ["node", PROGRAM, *paths, ACTOR, bank / "contacts.bin", "playable", str(take), *options]
    rows = np.loadtxt(io.BytesIO(subprocess.check_output(args)), skiprows=1).reshape(-1, 20, 12)
    if (len(rows) != 150 or not np.isfinite(rows).all()
            or not np.array_equal(rows[:, 0, 0], np.arange(150))
            or not np.all(rows[:, :, 1] == np.arange(20))):
        raise ValueError(f"incomplete replay of take {take}")
    return rows


def audit(trial):
    bank, take = trial
    old, new = replay(bank, take, "pose-v1"), replay(bank, take)
    # Preserve references, non-knee markers including the three physical proxies, and contacts.
    other = [j for j in range(20) if j not in (4, 8)]
    if not (np.array_equal(old[:, other], new[:, other])
            and np.array_equal(old[:, :, :5], new[:, :, :5])
            and np.array_equal(old[:, :, 8:], new[:, :, 8:])):
        raise ValueError(f"inputs, physics or non-knee markers changed in take {take}")
    poses = (new[:, :, 2:5], old[:, :, 5:8], new[:, :, 5:8])
    for hip in LEGS:
        lengths = [np.linalg.norm(np.diff(p[:, hip:hip+3], axis=1), axis=-1) for p in poses[1:]]
        np.testing.assert_allclose(*lengths, atol=1e-9, rtol=0)
    angles = [np.stack([flexion(p, hip) for hip in LEGS], axis=1) for p in poses]
    frame, side = map(int, np.unravel_index(np.argmin(angles[1]), angles[1].shape))
    gap = np.linalg.norm(poses[2][:, [5, 9]] - poses[2][:, 18:20], axis=-1)
    planted_gap = np.max(gap, where=new[:, 0, 10:12] > 0, initial=0.0)
    return dict(take=take, bank=bank.name, angles=angles, gap=float(gap.max()), planted_gap=float(planted_gap),
                worst=float(angles[1][frame, side]), frame=frame, side=side)


def summarize(rows):
    result = dict(takes=len(rows), peak_ankle_gap_m=max(row["gap"] for row in rows),
                  peak_planted_ankle_gap_m=max(row["planted_gap"] for row in rows))
    for i, name in enumerate(POSES):
        angles = np.concatenate([row["angles"][i].ravel() for row in rows])
        result[name] = dict(knee_samples=int(angles.size), minimum_deg=float(angles.min()),
                            posterior_over_10deg=int((angles < -10).sum()),
                            within_2deg_of_straight=int((np.abs(angles) < 2).sum()))
    return result


def draw_leg(draw, pose, hip, x, y, color, angle):
    facing = forward(pose).copy()
    facing[1] = 0
    direction = unit(facing)
    xy = [(x+float(delta @ direction)*156, y-float(delta[1])*156) for delta in pose-pose[hip]]
    draw.line((x-66, y, x+65, y), fill=drawing.GRID, width=1)
    draw.line([xy[hip], xy[hip+2]], fill="#a9b3ac", width=1)
    draw.line(xy[hip:hip+4], fill=color, width=4, joint="curve")
    for px, py in xy[hip:hip+3]:
        draw.ellipse((px-4, py-4, px+4, py+4), fill=drawing.PAPER, outline=color, width=2)
    drawing.text(draw, (x-25, y+142), f"{angle:+.1f}°", 15, color)


def draw_case(data, worst, path):
    bank, take, frame, side = worst["bank"], worst["take"], worst["frame"], worst["side"]
    before = replay(data / bank, take, "pose-v1")
    after = replay(data / bank, take)
    poses = (after[:, :, 2:5], before[:, :, 5:8], after[:, :, 5:8])
    ticks = np.clip(frame + np.array([-8, -4, 0, 4, 8]), 0, len(after)-1)
    hip = LEGS[side]
    image = Image.new("RGB", (1000, 708), drawing.PAPER)
    draw = ImageDraw.Draw(image)
    drawing.text(draw, (24, 14), "Knee bend through one step", 29)
    leg = ("right", "left")[side]
    drawing.text(draw, (25, 54), f"Take {take}, {bank} set, {leg} leg. Side view aligned at the hip. Forward is to the right.", 15)
    labels = ("Kimodo reference", "Original solver", "Corrected solver")
    colors = (drawing.TARGET, "#96515e", drawing.BODY)
    for col, tick in enumerate(ticks):
        x = 238 + col*157
        drawing.text(draw, (x-27, 94), f"{tick/30:.2f} s", 16)
        for row, (pose, label, color) in enumerate(zip(poses, labels, colors)):
            p, y = pose[tick], 145 + row*181
            if col == 0:
                drawing.text(draw, (25, y+26), label, 17, color)
            draw_leg(draw, p, hip, x, y, color, worst["angles"][row][tick, side])
    drawing.text(draw, (25, 678), "Angles are signed 3D flexion. Negative values indicate a backward bend. All panels use the same scale.", 15)
    image.save(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("data", type=Path, help="straight-walk reproduction directory")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    rows = []
    args.output.mkdir(parents=True, exist_ok=True)
    for group in ("final", "confirmation"):
        bank = args.data / group
        ids = pack.recording_ids(pack.corpus_splits((bank / "test.bin").read_bytes())[1])
        with ThreadPoolExecutor(6) as pool:
            rows.extend(pool.map(audit, ((bank, take) for _, take in ids)))
    worst = min(rows, key=lambda r: r["worst"])
    summary = {g: summarize([r for r in rows if r["bank"] == g]) for g in ("final", "confirmation")}
    summary["worst_original"] = {k: worst[k] for k in ("bank", "take", "frame", "side", "worst")}
    (args.output / "knees.json").write_text(json.dumps(summary, indent=2, allow_nan=False) + "\n")
    draw_case(args.data, worst, args.output / "walking-knees.png")


if __name__ == "__main__":
    main()
