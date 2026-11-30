"""Draw fixed world views of the SOMA-77 clips in a dataset directory."""
import argparse
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw


CHAINS = ((range(8), "#32475a"), ((3, 11, 12, 13, 14), "#23817d"),
          ((3, 39, 40, 41, 42), "#b75135"), (range(67, 72), "#23817d"),
          (range(72, 77), "#b75135"))
WIDTH, HEIGHT = 200, 160


def views(path):
    with np.load(path, allow_pickle=False) as data:
        p = data["posed_joints"]
    if p.ndim != 3 or p.shape[1:] != (77, 3) or not len(p) or not np.isfinite(p).all():
        raise ValueError(f"expected SOMA-77 world positions in {path}")
    for axis in (0, 2):
        x, y = p[:, :, axis], p[:, :, 1]
        scale = min((WIDTH-22)/max(.1, np.ptp(x)), (HEIGHT-23)/max(.1, y.max()-min(0, y.min())))
        center = (x.min()+x.max())/2
        ground = HEIGHT-10 + min(0, y.min())*scale
        xy = np.stack(((x-center)*scale + WIDTH/2, ground-y*scale), axis=-1)
        yield xy, ground, scale, center


def panel(view, tick):
    xy, ground, scale, center = view
    frame = Image.new("RGB", (WIDTH, HEIGHT), "#faf8f2")
    draw = ImageDraw.Draw(frame)
    draw.line((0, ground, WIDTH, ground), fill="#8c968c")
    for mark in range(int(np.floor(2*(center-WIDTH/scale))),
                      int(np.ceil(2*(center+WIDTH/scale)))+1):
        x = WIDTH/2 + (mark/2-center)*scale
        draw.line((x, ground-3, x, ground+3), fill="#8c968c")
    for chain, color in CHAINS:
        nodes = list(chain)
        if nodes[0] >= 67:
            nodes.insert(0, 0)
        draw.line([tuple(xy[tick, i]) for i in nodes], fill=color, width=3)
    return frame


def render(directory, sources=None):
    if sources is None:
        sources = [(p.stem, p) for p in sorted(directory.glob("*.npz"))]
    clips = [(label, list(views(p))) for label, p in sources]
    if not clips:
        raise ValueError(f"no motion archives in {directory}")
    rows = [(name, axis, view) for name, cameras in clips
            for axis, view in zip(("X/Y", "Z/Y"), cameras)]
    sheet = Image.new("RGB", (7*WIDTH, len(rows)*(HEIGHT+25)), "white")
    labels = ImageDraw.Draw(sheet)
    for j, (name, axis, view) in enumerate(rows):
        y = j*(HEIGHT+25)
        for k, tick in enumerate(np.linspace(0, len(view[0])-1, 7).round().astype(int)):
            sheet.paste(panel(view, tick), (k*WIDTH, y+25))
            labels.text((k*WIDTH+5, y+4), f"{name}  {axis}   {tick/30:.2f}s", fill="#32475a")
    sheet.save(directory/"review.png")
    frames = []
    for tick in range(0, max(len(v[0]) for _, _, v in rows), 2):
        canvas = Image.new("RGB", (2*WIDTH, len(clips)*(HEIGHT+25)), "white")
        for j, (name, axis, v) in enumerate(rows):
            x, y = j%2*WIDTH, j//2*(HEIGHT+25)
            t = min(tick, len(v[0])-1)
            canvas.paste(panel(v, t), (x, y+25))
            ImageDraw.Draw(canvas).text((x+5, y+4), f"{name}  {axis}   {t/30:.2f}s", fill="#32475a")
        frames.append(canvas)
    durations = [round((i+1)*1000/15)-round(i*1000/15) for i in range(len(frames))]
    frames[0].save(directory/"review.webp", save_all=True, append_images=frames[1:],
                   duration=durations, loop=0, lossless=True)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("directory", type=Path)
    render(cli.parse_args().directory)
