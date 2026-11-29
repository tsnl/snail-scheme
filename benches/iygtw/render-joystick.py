"""Render matched ordinary and worst physical joystick walks from the game simulator."""
import argparse
import csv
import importlib
import json
import math
from pathlib import Path

from PIL import Image, ImageDraw

paint = importlib.import_module("render-straight")


def trace(path):
    ticks = {}
    with path.open() as f:
        for r in csv.DictReader(f, delimiter="\t"):
            i = int(r["tick"])
            sample = ticks.setdefault(i, ([], tuple(float(r[k]) for k in
                ("command_x", "command_z", "velocity_x", "velocity_z"))))
            sample[0].append(tuple(float(r[k]) for k in ("x", "y", "z", "ground")))
    return ticks


def arrow(draw, origin, velocity, color):
    a, b = (8*velocity[0], -8*velocity[1])
    x, y = origin
    d = math.hypot(a, b)
    if d < 1:
        draw.ellipse((x-2, y-2, x+2, y+2), fill=color)
        return
    draw.line((x, y, x+a, y+b), fill=color, width=3)
    dx, dy = a/d, b/d
    draw.polygon(((x+a, y+b), (x+a-6*dx+3*dy, y+b-6*dy-3*dx),
                  (x+a-6*dx-3*dy, y+b-6*dy+3*dx)), fill=color)


def panel(size, record, tick, direction):
    w, h = size
    im = Image.new("RGB", size, paint.PAPER)
    draw = ImageDraw.Draw(im)
    if tick not in record:
        paint.text(draw, (12, h//2), "Run ended", 14, paint.MUTED)
        return im
    pose, velocity = record[tick]
    rx, _, rz, ground = pose[0]
    dx, dz = direction
    scale = min(w*.38, h*.44)
    def project(p):
        x, y, z, *_ = p
        return (w*.46 + scale*((x-rx)*dx+(z-rz)*dz),
                h-20 - scale*((y-ground)+.13*((x-rx)*dz-(z-rz)*dx)))
    surface = sorted(project((x, floor, z)) for x, _, z, floor in pose)
    draw.line([(0, surface[0][1]), *surface, (w, surface[-1][1])], fill="#98a19a", width=2)
    paint.actor(draw, pose, project, False)
    arrow(draw, (w-55, 62), velocity[:2], paint.TARGET)
    arrow(draw, (w-55, 62), velocity[2:], paint.BODY)
    error = math.dist(velocity[:2], velocity[2:])
    draw.rectangle((w-89, h-20, w-27, h-3), fill=paint.PAPER)
    paint.text(draw, (w-86, h-19), f"{error:.2f} m/s", 12)
    return im


def review(study, out):
    meta = json.loads((study / "review.json").read_text())
    names = ("feedback", "neural")
    cases = []
    for case, trial in meta["cases"].items():
        records = [trace(study / f"pose-{tag}-{case}.tsv") for tag in names]
        v = records[1]
        peak = max(v, key=lambda t: math.dist(v[t][1][:2], v[t][1][2:]))
        vx, vz = v[peak][1][2:]
        length = math.hypot(vx, vz)
        direction = (vx/length, vz/length) if length else (1, 0)
        cases.append((case, trial, records, peak, direction))
    w, h = 202, 152
    canvas = Image.new("RGB", (1150, 100+len(cases)*376), paint.PAPER)
    draw = ImageDraw.Draw(canvas)
    paint.text(draw, (18, 9), "Joystick walking on the game maps", 26)
    paint.text(draw, (19, 47), "Commanded velocity", 15, paint.TARGET)
    paint.text(draw, (174, 47), "Measured velocity", 15, paint.BODY)
    paint.text(draw, (319, 47), "Arrows show ground velocity from above. The side view follows the pelvis.", 15)
    for j, (case, trial, records, peak, direction) in enumerate(cases):
        y = 85+j*376
        title = "Typical completed walk" if case == "ordinary" else "Highest measured neural velocity error"
        paint.text(draw, (18, y), f"{title}   /   trial {trial}", 19)
        ticks = [max(1, min(peak-18, 240-36))+d for d in (0, 9, 18, 27, 36)]
        ticks[min(range(5), key=lambda i: abs(ticks[i]-peak))] = peak
        for i, (name, track) in enumerate(zip(names, records)):
            top = y+34+i*(h+3)
            paint.text(draw, (12, top+h//2), name.capitalize(), 15)
            for k, t in enumerate(ticks):
                canvas.paste(panel((w, h), track, t, direction), (106+k*w, top))
        for i, t in enumerate(ticks):
            paint.text(draw, (145+i*w, y+348), f"{t/30:.2f} s", 14, paint.MUTED)
    canvas.save(out.with_suffix(".png"))
    frames = []
    for tick in range(1, 241, 3):
        sheet = Image.new("RGB", (840, 35+len(cases)*230), paint.PAPER)
        d = ImageDraw.Draw(sheet)
        paint.text(d, (12, 7), "Command", 14, paint.TARGET)
        paint.text(d, (94, 7), "Measured", 14, paint.BODY)
        paint.text(d, (311, 7), f"{tick/30:.2f} s", 14)
        for j, (_, trial, records, _, direction) in enumerate(cases):
            top = 34+230*j
            for i, (name, record) in enumerate(zip(names, records)):
                paint.text(d, (18+i*420, top), f"Trial {trial}  /  {name}", 14)
                sheet.paste(panel((418, 205), record, tick, direction), (i*420, top+20))
        frames.append(sheet)
    frames[0].save(out.with_suffix(".webp"), save_all=True, append_images=frames[1:],
                   duration=100, loop=0, lossless=True, method=4)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("study", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    review(args.study, args.output)
