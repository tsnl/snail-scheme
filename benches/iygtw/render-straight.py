"""Render paired world-space tracking replays as a contact sheet and an animated WebP."""
import argparse
import csv
import json
import math
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

BONES = ((0, 1), (1, 2), (1, 11), (11, 12), (12, 13), (1, 14), (14, 15), (15, 16),
         (0, 3), (3, 4), (4, 5), (5, 6), (0, 7), (7, 8), (8, 9), (9, 10))
PAPER, INK, MUTED = "#faf8f3", "#1f302f", "#586664"
TARGET, BODY = "#be572e", "#087c79"
GRID = "#dfdfd6"


def text(draw, xy, value, size=15, color=INK):
    draw.text(xy, value, fill=color, font=ImageFont.load_default(size=size))


def frames(path):
    result = {}
    with path.open() as stream:
        for row in csv.DictReader(stream, delimiter="\t"):
            frame = result.setdefault(int(row["frame"]), {})
            frame[int(row["joint"])] = tuple(tuple(float(row[f"{key}_{axis}"]) for axis in "xyz")
                                             for key in ("target", "body"))
    return result


def actor(draw, pose, project, source):
    color, width = (TARGET, 3) if source else (BODY, 5)
    xy = [project(p) for p in pose]
    for start, end in BONES:
        draw.line([xy[start], xy[end]], fill=color, width=width)
    for x, y in xy:
        radius = 3 if source else 2
        draw.ellipse((x-radius, y-radius, x+radius, y+radius), fill=PAPER if source else color, outline=color)


def camera(records):
    """One world-to-screen scale for every policy and frame of this take."""
    horizontal, vertical = [-0.76, 0.76], [-0.08, 1.84]
    for record in records:
        for frame in record.values():
            x, _, z = frame[0][0]
            for pair in frame.values():
                for px, py, pz in pair:
                    horizontal.append(0.94*(pz-z) - 0.34*(px-x))
                    vertical.append(py + 0.08*(pz-z) + 0.22*(px-x))
    return min(horizontal)-0.06, max(horizontal)+0.06, min(vertical)-0.04, max(vertical)+0.05


def panel(size, record, tick, bounds, marked=None):
    image = Image.new("RGB", size, PAPER)
    draw = ImageDraw.Draw(image)
    width, height = size
    if tick not in record:
        text(draw, (8, height//2), "Run ended before this frame", 13, MUTED)
        return image
    frame = record[tick]
    low, high, bottom, top = bounds
    middle = (low+high)/2
    scale = min((width-12)/(high-low), (height-8)/(top-bottom))
    lateral, _, centre = frame[0][0]
    def project(p):
        x, y, z = p
        return (width/2 + scale*(0.94*(z-centre) - 0.34*(x-lateral) - middle),
                height-4 - scale*(y + 0.08*(z-centre) + 0.22*(x-lateral) - bottom))
    # Keep a ground plane under the walker even when it drifts several metres sideways.
    for i in range(-8, 9, 2):
        draw.line([project((i/2, 0, centre-5)), project((i/2, 0, centre+5))], fill=GRID)
    for j in range(math.floor(2*centre)-10, math.ceil(2*centre)+11):
        draw.line([project((-4, 0, j/2)), project((4, 0, j/2))], fill=GRID)
    actor(draw, [frame[j][1] for j in range(17)], project, False)
    actor(draw, [frame[j][0] for j in range(17)], project, True)
    if marked is not None:
        a, b = map(project, frame[marked])
        draw.line([a, b], fill=INK, width=2)
        for x, y in (a, b):
            draw.ellipse((x-5, y-5, x+5, y+5), outline=INK, width=2)
    return image


def contact_plot(study, output, take, policies):
    series = []
    for i, name in policies.items():
        with (study / f"replay-{i:03}-{take}.tsv").open() as stream:
            rows = [r for r in csv.DictReader(stream, delimiter="\t") if r["joint"] == "0"]
        series.append((name, "body", rows))
    series.insert(0, ("Reference", "target", max((rows for _, _, rows in series), key=len)))
    image = Image.new("RGB", (969, 92+48*len(series)), PAPER)
    draw = ImageDraw.Draw(image)
    text(draw, (14, 9), f"When each foot is planted  /  take {take}", 23)
    text(draw, (14, 41), "Filled intervals show stance. Each sample lasts 1/30 s.", 14, MUTED)
    for i, (name, prefix, rows) in enumerate(series):
        y = 69 + 48*i
        text(draw, (15, y+7), name, 15)
        for j, side in enumerate(("right", "left")):
            top = y+17*j
            text(draw, (153, top), side.capitalize(), 12, MUTED)
            draw.rectangle((197, top+2, 946, top+14), fill=GRID)
            for row in rows:
                x = 197+5*int(row["frame"])
                fill = (TARGET if prefix == "target" else BODY) if row[prefix+"_"+side] == "1" else PAPER
                draw.rectangle((x, top+2, x+4, top+14), fill=fill)
    for sec in range(6):
        text(draw, (193+150*sec, image.height-21), f"{sec}s", 12, MUTED)
    image.save(output.with_name(output.stem+"-contacts.png"))


def layout(study, output):
    result = json.loads((study / "results.json").read_text())
    if "panels" in result:
        policies, titles = dict(result["panels"]), result["titles"]
    else:
        policies = dict([(0, "Playable"), (result["joystick_refit"]["candidate"], "Joystick fit"),
                         (result["guided"], "Contact-aware")])
        titles = {"typical": "Typical contact-aware walk", "worst": "Largest selected-policy error",
                  "guided": "Largest contact-aware error"}
    if "contact_take" in result:
        contact_plot(study, output, result["contact_take"], policies)
    cases = []
    for key, row in result["review"].items():
        take = int(row["take"])
        records = [frames(study / f"replay-{i:03}-{take}.tsv") for i in policies]
        peak = max(float(row[k]) for k in ("joint_peak_m", "physical_ankle_peak_m", "pelvis_peak_m"))
        cases.append((key, take, int(row["peak_frame"]), int(row["peak_joint"]), peak, records, camera(records)))
    w, h = 208, 148
    section = 72 + len(policies)*(h+6)
    canvas = Image.new("RGB", (1160, 88+section*len(cases)), PAPER)
    draw = ImageDraw.Draw(canvas)
    text(draw, (25, 13), "Straight walking  /  target and simulated body", 27)
    text(draw, (26, 54), "Kimodo target", 16, TARGET)
    text(draw, (150, 54), "Simulated body", 16, BODY)
    text(draw, (305, 54), "Same camera and clock. The line connects the measured marker to its target.", 15, MUTED)
    for i, (key, take, tick, joint, distance, pair, bounds) in enumerate(cases):
        y = 86 + i * section
        text(draw, (25, y), f"{titles[key]}   /   take {take}   ·   peak {distance:.2f} m", 19)
        focus = int(result["review"][key].get("focus_frame", tick))
        first = max(0, min(focus-12, 149-24))
        ticks = [first+offset for offset in (0, 6, 12, 18, 24)]
        if ticks[0] <= tick <= ticks[-1]:
            ticks[min(range(len(ticks)), key=lambda j: abs(ticks[j]-tick))] = tick
        for k, (frame, label) in enumerate(zip(pair, policies.values())):
            top = y + 29 + k*(h+6)
            text(draw, (8, top+65), label, 14)
            for col, t in enumerate(ticks):
                canvas.paste(panel((w, h), frame, t, bounds, joint if t == tick else None), (102 + w*col, top))
        for col, t in enumerate(ticks):
            text(draw, (140 + w*col, y + section - 35), f"{t/30:.2f} s", 13, MUTED)
    canvas.save(output.with_suffix(".png"))
    animation = []
    for t in range(0, 150, 2):
        sheet = Image.new("RGB", (360*len(policies), 39+248*len(cases)), PAPER)
        draw = ImageDraw.Draw(sheet)
        text(draw, (12, 8), "Kimodo target", 15, TARGET)
        text(draw, (122, 8), "Simulated body", 15, BODY)
        text(draw, (610, 8), f"{t/30:.2f} s", 15)
        for i, (key, take, peak, joint, distance, pair, bounds) in enumerate(cases):
            for j, (record, name) in enumerate(zip(pair, policies.values())):
                x, y = j*360, 36+i*248
                text(draw, (x+10, y), f"Take {take}  /  {name}", 15)
                sheet.paste(panel((360, 222), record, t, bounds, joint if t == peak else None), (x, y+23))
        animation.append(sheet)
    if animation:
        animation[0].save(output.with_suffix(".webp"), save_all=True, append_images=animation[1:],
                          duration=[67, 66, 67] * (len(animation)//3) + [67, 66][:len(animation)%3],
                          loop=0, lossless=True, method=4)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("study", type=Path)
    parser.add_argument("output", type=Path, help="output stem for .png and .webp")
    args = parser.parse_args()
    layout(args.study, args.output)
