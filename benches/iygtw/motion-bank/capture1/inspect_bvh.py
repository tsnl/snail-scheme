#!/usr/bin/env python3
"""Make a small PPM root-trajectory contact sheet for deterministic screening."""
import re, sys
from pathlib import Path

def sample(path):
    lines = path.read_text(errors="replace").splitlines()
    i = next(i for i, line in enumerate(lines) if line.startswith("Frame Time:")) + 1
    frames = int(re.search(r"Frames:\s*(\d+)", "\n".join(lines)).group(1))
    values = []
    for line in lines[i:i + frames]:
        nums = [float(x) for x in line.split()]
        # ROOT has 3 rotation channels; Hips has X,Y,Z positions.
        values.append((nums[3], nums[4], nums[5]))
    return values

def draw(paths, out):
    w, h = 900, 240 * len(paths)
    pix = bytearray([245] * (w * h * 3))
    for row, path in enumerate(paths):
        vals = sample(path)
        xs = [v[0] for v in vals]; ys = [v[1] for v in vals]
        lo_x, hi_x = min(xs), max(xs); lo_y, hi_y = min(ys), max(ys)
        sx = 800 / max(hi_x - lo_x, 1e-9); sy = 190 / max(hi_y - lo_y, 1e-9)
        for x, y in zip(xs, ys):
            px = int(50 + (x - lo_x) * sx); py = int(row * 240 + 220 - (y - lo_y) * sy)
            if 0 <= px < w and 0 <= py < h:
                j = (py * w + px) * 3; pix[j:j+3] = bytes((20, 85, 180))
    with open(out, "wb") as f:
        f.write(f"P6\n{w} {h}\n255\n".encode()); f.write(pix)

if __name__ == "__main__":
    draw([Path(x) for x in sys.argv[1:-1]], sys.argv[-1])
