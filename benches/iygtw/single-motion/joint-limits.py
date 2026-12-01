"""Separate physical stand feasibility from learning on the unchanged human reference."""
import argparse
from pathlib import Path
import struct
from tempfile import TemporaryDirectory

from study import HORIZON, archive, run

ROW = struct.Struct("<14f")


def controls(path):
    data = path.read_bytes()
    magic, count = struct.unpack_from("<4sI", data)
    if magic != b"WPT1" or len(data) != 8 + count * ROW.size:
        raise ValueError("expected finite projected reference")
    rows = list(ROW.iter_unpack(data[8:]))
    # WPT1 gives root X, phase, right and left joint angles, trunk pitch and height.
    clamp = [list(row) for row in rows]
    for row in clamp:
        for j in (3, 6):
            row[j] = min(.04, max(-2.45, row[j]))
    neutral = [[0.] * 9 + [rows[0][9]] + [0.] * 4 for _ in rows]
    for label, cells in (("measured", rows), ("knees-within-limits", clamp), ("upright", neutral)):
        yield label, data[:8] + b"".join(ROW.pack(*row) for row in cells)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("reference", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("--node", default="node")
    p.add_argument("--program", type=Path, default=Path("build/benches/iygtw/closed-loop-walk/main.mjs"))
    args = p.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    program = [args.node, args.program]
    with TemporaryDirectory(dir=args.out) as tmp:
        initial = Path(tmp) / "zero.bin"
        run(program, "single-init", 307, initial)
        for label, data in controls(args.reference):
            path = Path(tmp) / (label + ".wpt")
            path.write_bytes(data)
            results = {}
            for mode in ("torque", "angle", "residual", "reference"):
                traces = [run(program, "single-trace", mode, initial, path, first, HORIZON) for first in (0,12,24)]
                trials = [archive.study.trial(trace, HORIZON) for trace in traces]
                results[mode] = [dict(score, first=first) for first, (_,score) in zip((0,12,24), trials)]
                if mode == "torque":
                    passive = trials
                if mode == "residual":
                    at = min(range(len(trials)), key=lambda i: (trials[i][1]["ticks"], -trials[i][1]["max_link_m"]))
                    archive.fixed_camera(args.out / (label+".webp"),
                                         [("zero torque", passive[at][0]), ("reference angles", trials[at][0])])
            archive.publish(args.out / (label + ".json"), results)
