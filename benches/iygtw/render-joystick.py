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
    names = meta.get("names", ("feedback", "neural"))
    cases = []
    for case, trial in meta["cases"].items():
        records = [trace(study / f"pose-{tag}-{case}.tsv") for tag in names]
        v = records[names.index(case)] if case in names else records[1]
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
        title = meta.get("titles", {}).get(case, "Typical completed walk" if case == "ordinary"
                                          else "Highest measured neural velocity error")
        paint.text(draw, (18, y), f"{title}   /   trial {trial}", 19)
        ticks = [max(1, min(peak-18, 240-36))+d for d in (0, 9, 18, 27, 36)]
        ticks[min(range(5), key=lambda i: abs(ticks[i]-peak))] = peak
        for i, (name, track) in enumerate(zip(names, records)):
            top = y+34+i*(h+3)
            paint.text(draw, (12, top+h//2), "Two probes" if name == "lanes" else name.capitalize(), 15)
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
    if "heightmap" in names:
        draw_heightmap(study, out, meta["cases"]["heightmap"])


def tint(cm):
    fraction = min(1, abs(cm)/75)
    end = (142, 65, 27) if cm > 0 else (30, 98, 138)
    return tuple(round(a+(b-a)*fraction) for a, b in zip((248, 246, 237), end))


def draw_heightmap(study, out, trial):
    with (study / "terrain-heightmap.tsv").open() as f:
        samples = list(csv.DictReader(f, delimiter="\t"))
    poses = trace(study / "pose-heightmap-heightmap.tsv")
    peak = max(poses, key=lambda t: math.dist(poses[t][1][:2], poses[t][1][2:]))
    sheet = Image.new("RGB", (998, 440), paint.PAPER)
    d = ImageDraw.Draw(sheet)
    paint.text(d, (20, 12), "Ground seen by the heightmap walker", 24)
    paint.text(d, (20, 46), f"Trial {trial}   /   worst held-out velocity error", 16)
    paint.text(d, (20, 74), "Facing up. Sample centers span 2 m. Numbers are centimetres relative to ground below the pelvis.", 15)
    for col, tick in enumerate((1, max(1, peak//2), peak)):
        row = samples[tick-1]  # Observation before this control step.
        left, top, cell = 25+col*327, 144, 42
        title = ("Start", "Midway to peak", "Peak error")[col]
        paint.text(d, (left, 112), f"{title}  /  {(tick-1)/30:.2f} s", 18)
        for i in range(25):
            x, y = left+(i%5)*cell, top+(4-i//5)*cell
            cm = 25*float(row[f"h{i}"])  # Sensor gain is four per metre.
            d.rectangle((x, y, x+cell-1, y+cell-1), fill=tint(cm), outline=paint.PAPER)
            paint.text(d, (x+4, y+3), f"{cm:+.0f}" if abs(cm) >= .5 else "0", 14,
                       "white" if abs(cm) > 52 else paint.INK)
        side, fore = (0.55*float(row[k]) for k in ("request_side_mps", "request_fore_mps"))
        for lane in (-.12, .12):
            x, y = left+cell*(2.5+2*(side+lane)), top+cell*(2.5-2*fore)
            d.ellipse((x-4, y-4, x+4, y+4), fill="#202725", outline="white", width=2)
        error = math.dist(poses[tick][1][:2], poses[tick][1][2:])
        paint.text(d, (left, 364), f"Two probes  {25*float(row['right']):+.0f} / {25*float(row['left']):+.0f} cm", 15)
        paint.text(d, (left, 386), f"Velocity error after step  {error:.2f} m/s", 15)
    paint.text(d, (20, 416), "Dots mark the original foot-lane probes. Blue is lower and brown is higher. Observations clip at ±75 cm.", 14)
    sheet.save(out.with_name(out.stem+"-heights.png"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("study", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    review(args.study, args.output)
