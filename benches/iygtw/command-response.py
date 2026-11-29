"""Measure speed and travel direction independently on every held CMU gait, from the same reset."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import importlib
import io
import json
import math
from pathlib import Path
import struct
import subprocess

ROOT = Path(__file__).resolve().parents[2]
PROGRAM = ROOT / "build/benches/iygtw/train-joystick/main.mjs"
BANK = ROOT / "src/apps/iygtw/walking/corpus.bin"
MODELS = {"shipped": ROOT / "src/apps/iygtw/walking/joystick-mlp.bin",
          "tracking-first": ROOT / "benches/iygtw/tracking-first-actor.bin"}
SPEEDS = (400, 800, 1200, 1600)  # mm/s


def simulate(case):
    name, gait, speed, heading = case
    return subprocess.check_output(["node", PROGRAM, "command", BANK, MODELS[name],
                                    str(gait), str(speed), str(heading)])


def root_samples(raw):
    return [row for row in csv.DictReader(io.StringIO(raw.decode()), delimiter="\t") if row["joint"] == "0"]


def measure(case):
    name, gait, speed, heading = case
    rows = root_samples(simulate(case))
    angle = math.radians(heading)
    target = (speed/1000*math.sin(angle), speed/1000*math.cos(angle))
    velocity = [(float(r["velocity_x"]), float(r["velocity_z"])) for r in rows]
    for tick, (r, v) in enumerate(zip(rows, velocity, strict=True), 1):
        command = (float(r["command_x"]), float(r["command_z"]))
        if int(r["tick"]) != tick or math.dist(command, target) > 1e-10 or not all(map(math.isfinite, v)):
            raise ValueError(f"invalid command or root state in {case} at tick {tick}")
    alive = bool(rows) and rows[-1]["upright"] == "1"
    if len(rows) > 120 or alive and len(rows) != 120 or not rows:
        raise ValueError(f"incomplete rollout without a fall: {case}")
    result = dict(policy=name, gait=gait, speed=speed/1000, heading=heading if speed else None,
                  target=target, ticks=len(rows), fell=not alive, peak=max(math.dist(target, v) for v in velocity))
    return dict(**result, **settled(target, velocity[-30:])) if alive else result


def settled(target, velocities):
    vx, vz = (sum(axis)/len(velocities) for axis in zip(*velocities, strict=True))
    x, z = target
    requested, achieved = math.hypot(x, z), math.hypot(vx, vz)
    angle = None
    if requested and achieved >= 0.05:
        angle = math.degrees(math.atan2(abs(x*vz-z*vx), x*vx+z*vz))
    return dict(actual=[vx, vz], achieved=achieved, speed_error=abs(achieved-requested), angle_error=angle)


def extremes(rows):
    complete = [r for r in rows if not r["fell"]]
    moving = [r for r in complete if r["speed"] and r["angle_error"] is not None]
    def worst(group, key):
        return max(group, key=lambda r: r[key]) if group else None
    return dict(trials=len(rows), falls=len(rows)-len(complete),
                stalled=sum(bool(r["speed"]) and r["angle_error"] is None for r in complete),
                worst_speed=worst(complete, "speed_error"), worst_angle=worst(moving, "angle_error"),
                worst_tick=worst(rows, "peak"), worst_stop=worst([r for r in complete if not r["speed"]], "achieved"))


def replays(folder, summary):
    seen = set()
    for name, metrics in summary.items():
        for metric in ("worst_speed", "worst_angle", "worst_tick"):
            r = metrics[metric]
            if r is None:
                continue
            case = (name, r["gait"], round(r["speed"]*1000), r["heading"] or 0)
            if case not in seen:
                raw = simulate(case)
                frames = root_samples(raw)
                peak = max(math.dist(r["target"], (float(t["velocity_x"]), float(t["velocity_z"]))) for t in frames)
                if len(frames) != r["ticks"] or abs(peak-r["peak"]) > 1e-10:
                    raise ValueError("replay differs from the velocity test")
                (folder / replay_name(r)).write_bytes(raw)
                seen.add(case)


def replay_name(r):
    return f"pose-{r['policy']}-{r['gait']}-{round(1000*r['speed'])}-{r['heading'] or 0}.tsv"


def run(folder):
    held = struct.unpack_from("<4s4H", BANK.read_bytes())[2]
    commands = [(0, 0)] + [(s, h) for s in SPEEDS for h in range(0, 360, 45)]
    cases = [(name, gait, s, h) for name in MODELS for gait in range(held) for s, h in commands]
    with ThreadPoolExecutor(max_workers=6) as pool:
        rows = list(pool.map(measure, cases))
    summary = {name: extremes([r for r in rows if r["policy"] == name]) for name in MODELS}
    replays(folder, summary)
    (folder / "response.json").write_text(json.dumps(dict(summary=summary, trials=rows), indent=2, allow_nan=False)+"\n")


def velocity_panel(draw, paper, name, points, cx, scale):
    cy = 258
    def xy(v):
        return cx+v[0]*scale, cy-v[1]*scale
    paper.text(draw, (cx-50, 84), name.capitalize(), 18)
    for speed in SPEEDS:
        radius = speed/1000*scale
        draw.ellipse((cx-radius, cy-radius, cx+radius, cy+radius), outline=paper.GRID)
    draw.line((cx-150, cy, cx+150, cy), fill=paper.GRID)
    draw.line((cx, cy-145, cx, cy+145), fill=paper.GRID)
    paper.text(draw, (cx+8, cy-149), "+Z", 13, paper.MUTED)
    paper.text(draw, (cx+153, cy-8), "+X", 13, paper.MUTED)
    for r in points:
        x, y = xy(r["target"])
        if "actual" in r:
            a, b = xy(r["actual"])
            draw.line((x, y, a, b), fill=paper.MUTED)
            draw.ellipse((a-2, b-2, a+2, b+2), fill=paper.BODY)
        else:
            draw.line((x-5, y-5, x+5, y+5), fill=paper.INK, width=2)
            draw.line((x-5, y+5, x+5, y-5), fill=paper.INK, width=2)
    for x, y in {xy(r["target"]) for r in points}:
        draw.ellipse((x-3, y-3, x+3, y+3), outline=paper.TARGET, width=2)


def root_path(draw, paper, trace, target, y):
    path = [(0, 0)] + [(pose[0][0], pose[0][2]) for pose, _ in trace.values()]
    goal = tuple(v*len(trace)/30 for v in target)
    scale = 69/max(0.1, *(abs(a) for p in [*path, goal] for a in p))
    def xy(p):
        return 97+p[0]*scale, y+81-p[1]*scale
    draw.line([xy((0, 0)), xy(goal)], fill=paper.TARGET, width=3)
    draw.line([xy(p) for p in path], fill=paper.BODY, width=3)
    cx, cy = xy((0, 0))
    draw.ellipse((cx-3, cy-3, cx+3, cy+3), fill=paper.INK)
    paper.text(draw, (27, y+158), "Root path from above", 13, paper.MUTED)


def pose_strip(canvas, draw, render, folder, worst, y):
    name = worst["policy"].capitalize()
    angle = math.radians(worst["heading"] or 0)
    record = render.trace(folder / replay_name(worst))
    text = f"{name}   /   {worst['speed']:.1f} m/s at {worst['heading']}°   /   {worst['angle_error']:.1f}° travel error"
    render.paint.text(draw, (18, y), text, 18)
    root_path(draw, render.paint, record, worst["target"], y+22)
    for i in range(4):
        tick = 1+round(i*(len(record)-1)/3)
        panel = render.panel((185, 153), record, tick, (math.sin(angle), math.cos(angle)))
        canvas.paste(panel, (198+188*i, y+23))
        render.paint.text(draw, (258+i*188, y+181), f"{tick/30:.2f} s", 13, render.paint.MUTED)


def plot(folder, destination):
    from PIL import Image, ImageDraw
    render = importlib.import_module("render-joystick")
    paper = render.paint
    results = json.loads((folder / "response.json").read_text())
    canvas = Image.new("RGB", (960, 887), paper.PAPER)
    draw = ImageDraw.Draw(canvas)
    paper.text(draw, (18, 12), "Commanded and achieved root velocity", 26)
    paper.text(draw, (18, 50), "Open circles show commands. Filled dots show the final second of physical motion.", 15)
    extent = max(1.6, *(abs(a) for r in results["trials"] if "actual" in r for a in r["actual"]))
    for i, name in enumerate(MODELS):
        points = [r for r in results["trials"] if r["policy"] == name]
        velocity_panel(draw, paper, name, points, 240+480*i, 135/extent)
        worst = results["summary"][name]["worst_angle"]
        if worst is not None:
            pose_strip(canvas, draw, render, folder, worst, 458+i*213)
    paper.text(draw, (18, 418), "Rings mark 0.4, 0.8, 1.2 and 1.6 m/s. Below are the largest final-second heading errors.", 14, paper.MUTED)
    canvas.save(destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--figure", type=Path, help="render existing measurements to a PNG using Pillow")
    args = parser.parse_args()
    if args.figure:
        plot(args.output, args.figure)
    else:
        args.output.mkdir(parents=True, exist_ok=True)
        run(args.output)
