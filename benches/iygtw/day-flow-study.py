"""Compare two saved sagittal flow policies on the same uninterrupted trials."""
import argparse
import csv
import hashlib
import io
import json
import math
from pathlib import Path
import subprocess


def run(node, program, *args):
    return subprocess.run([node, program, *map(str, args)], check=True,
                          capture_output=True, text=True).stdout


def trial(tsv, horizon):
    rows = list(csv.DictReader(io.StringIO(tsv), delimiter="\t"))
    if not rows or len(rows) % 7:
        raise ValueError("incomplete seven-link rollout")
    frames, fell = [], False
    distances, angles = [], []
    for i in range(0, len(rows), 7):
        frame = rows[i:i+7]
        tick = len(frames)+1
        if (fell or tick > horizon or [int(r["link"]) for r in frame] != list(range(7))
                or any(int(r["tick"]) != tick or r["fallen"] != frame[0]["fallen"] for r in frame)):
            raise ValueError("inconsistent rollout frames")
        fell = frame[0]["fallen"] == "1"
        for r in frame:
            values = [float(r[k]) for k in ("x", "y", "pitch", "goal_x", "goal_y", "goal_pitch")]
            if not all(map(math.isfinite, values)):
                raise ValueError("nonfinite rollout")
            x, y, a, gx, gy, ga = values
            distances.append(math.hypot(x-gx, y-gy))
            angles.append(abs(math.remainder(a-ga, 2*math.pi)))
        frames.append(frame)
    if len(frames) != horizon and not fell:
        raise ValueError("rollout ended without a fall or reaching the horizon")
    return frames, dict(fell=fell, ticks=len(frames), lost_ticks=horizon-len(frames),
                        max_link_m=max(distances), max_pitch_deg=math.degrees(max(angles)))


def filmstrip(out, pair, frame, draw):
    from PIL import Image, ImageDraw

    # Shared scale in panels centered on the target pelvis. Empty columns show time lost
    # after a fall. Each tick includes the target and the resulting body.
    height, width = 205, 200
    last = max(len(f) for _, f in pair)
    ticks = sorted({round(i*(last-1)/5) for i in range(6)})
    canvas = Image.new("RGB", (width*len(ticks), 38+2*height), "#faf8f2")
    pen = ImageDraw.Draw(canvas)
    pen.text((8, 8), f"Frame {frame}   draw {draw}   |   teal reference, rust simulation",
             fill="#283940", font_size=16)
    for row, (label, frames) in enumerate(pair):
        for col, tick in enumerate(ticks):
            left, top = width*col, 38+height*row
            pen.text((left+5, top+3), f"{label}  {1+tick}/30 s", fill="#283940")
            if tick >= len(frames):
                pen.text((left+5, top+85), "terminated", fill="#903c2a")
                continue
            links = frames[tick]
            ground = top+height-15
            scale = 126
            # Center both bodies on the reference pelvis for this timestamp.
            origin_x = float(links[0]["goal_x"])
            def xy(x, y):
                return left+width*.53+(x-origin_x)*scale, ground-y*scale
            pen.line((left, ground, left+width-1, ground), fill="#949f94")
            for prefix, color in (("goal_", "#52968c"), ("", "#b24e31")):
                sites = [[float(r[prefix+k]) for k in ("x", "y", "pitch")] for r in links]
                for chain, thick in (((0,4,5,6), 2), ((0,1,2,3), 4)):
                    x, y, a = sites[chain[-1]]
                    pts = [xy(*sites[i][:2]) for i in chain]
                    pen.line(pts+[xy(x+.13*math.cos(a), y+.13*math.sin(a))], fill=color, width=thick)
                x, y, a = sites[0]
                pen.line([xy(x, y), xy(x-.22*math.sin(a), y+.22*math.cos(a))], fill=color, width=3)
    canvas.save(out/"worst-rollout.png")


def study(node, program, initial, out):
    out.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256(initial.read_bytes()).hexdigest()
    identity = dict(initial_sha256=digest, wasm_sha256=hashlib.sha256(
        program.with_name("flow-walk.wasm").read_bytes()).hexdigest(), final_round=128, horizon_ticks=60)
    recipe = out/"recipe.json"
    if recipe.exists() and identity != json.loads(recipe.read_bytes()):
        raise ValueError("study inputs changed; use another output directory")
    recipe.write_text(json.dumps(identity, indent=2)+"\n")
    final = out/"flow-128.bin"
    if not final.exists():
        (out/"resume.tsv").write_text(run(node, program, "resume", 128, initial, final))
    results, worst = {}, None
    for label, model in (("round-32", initial), ("round-128", final)):
        scores = run(node, program, "eval", model)
        (out/f"{label}-one-tick.tsv").write_text(scores)
        held = list(csv.DictReader(io.StringIO(scores), delimiter="\t"))
        if len(held) != 10 or any(r["round"] != label.split("-")[1] for r in held):
            raise ValueError(f"unexpected held-out evaluation for {label}")
        trials = []
        for row in held:
            frame = int(row["held_frame"])
            for draw in range(4):
                trace = run(node, program, "rollout", model, frame, draw, 60)
                _, measured = trial(trace, 60)
                (out/f"{label}-frame{frame}-draw{draw}.tsv").write_text(trace)
                trials.append(dict(frame=frame, draw=draw, **measured))
        results[label] = dict(trials=len(trials), falls=sum(t["fell"] for t in trials),
                              lost_ticks=sum(t["lost_ticks"] for t in trials),
                              worst_link_m=max(t["max_link_m"] for t in trials),
                              worst_pitch_deg=max(t["max_pitch_deg"] for t in trials))
        (out/f"{label}-trials.json").write_text(json.dumps(trials, indent=2)+"\n")
        if model == final:
            worst = max(trials, key=lambda t: (int(t["fell"]), t["lost_ticks"], t["max_link_m"]))
    frame, draw = worst["frame"], worst["draw"]
    pair = [(label, trial((out/f"{label}-frame{frame}-draw{draw}.tsv").read_text(), 60)[0])
            for label in results]
    filmstrip(out, pair, frame, draw)
    (out/"summary.json").write_text(json.dumps(results, indent=2)+"\n")
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("node", type=Path)
    cli.add_argument("program", type=Path)
    cli.add_argument("round32", type=Path)
    cli.add_argument("output", type=Path)
    a = cli.parse_args()
    study(a.node.resolve(), a.program.resolve(), a.round32.resolve(), a.output.resolve())
