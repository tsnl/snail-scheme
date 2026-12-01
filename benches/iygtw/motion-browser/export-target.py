"""Export the same finite WPT1 reference that Atlas would give the physics controller."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
from tempfile import TemporaryDirectory

import motion
import policy


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("motion", type=Path, help="prepared MOT1 clip")
    parser.add_argument("start", type=float, help="seconds from the start of the clip")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if not math.isfinite(args.start) or args.start < 0:
        parser.error("start time must be finite and nonnegative")
    if args.motion.resolve() == args.output.resolve():
        parser.error("choose a separate file for the training target")
    clip = motion.read(args.motion)
    points, start, reason = policy.excerpt(clip, args.start)
    target, ticks, turn = policy.planar_target(points)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=args.output.parent) as folder:
        temp = Path(folder)/"target"
        temp.write_bytes(target)
        os.replace(temp, args.output)
    print(json.dumps(dict(clip=clip.meta["id"], start_s=start, ticks=ticks, fps=policy.FPS,
                          boundary="turn out of the sagittal plane" if turn else reason,
                          sha256=hashlib.sha256(target).hexdigest())))


if __name__ == "__main__":
    main()
