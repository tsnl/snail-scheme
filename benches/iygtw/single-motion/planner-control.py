"""Check reachability of the same finite reference with the existing offline planner."""
import argparse
import math
from pathlib import Path
import struct
from tempfile import TemporaryDirectory

from references import ROW
from study import HORIZON, archive, run


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("reference", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("--node", default="node")
    p.add_argument("--program", type=Path, default=Path("build/benches/iygtw/closed-loop-walk/main.mjs"))
    args = p.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    data = args.reference.read_bytes()
    magic, count = struct.unpack_from("<4sI", data)
    if magic != b"WPT1" or len(data) != 8 + count * ROW.size or count < HORIZON+24+17:
        raise ValueError("expected a complete finite reference and preview")
    physics = [args.node, args.program]
    results = []
    with TemporaryDirectory(dir=args.out) as tmp:
        initial, window = Path(tmp)/"zero.bin", Path(tmp)/"window.wpt"
        run(physics, "single-init", 307, initial)
        for first in (0,12,24):
            # trace-path starts at row zero. Preserve every remaining measured pose,
            # phase and root coordinate, including all future samples for planning.
            window.write_bytes(struct.pack("<4sI", magic, count-first)+data[8+first*ROW.size:])
            planned = run(physics, "trace-path", "oracle", window, HORIZON)
            zero = run(physics, "single-trace", "residual", initial, args.reference, first, HORIZON)
            frames, score = archive.study.trial(planned, HORIZON)
            score["first"] = first
            score["torso_deg"] = math.degrees(max(abs(math.remainder(float(f[0]["pitch"]) -
                              float(f[0]["goal_pitch"]), 2*math.pi)) for f in frames))
            results.append(score)
            (args.out/f"start-{first}.tsv").write_text(planned)
            archive.fixed_camera(args.out/f"start-{first}.webp",
                                 [("zero residual", archive.study.trial(zero,HORIZON)[0]), ("planner", frames)])
    archive.publish(args.out/"results.json", results)
