"""Replay one-tick baseline falls and compare stored, grounded and simulated pelvis heights."""
import argparse
import json
from pathlib import Path

from references import ROW
from study import HORIZON, archive, run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("seed_directory", type=Path, help="trial directory containing initial.bin and round-00")
    parser.add_argument("references", type=Path)
    parser.add_argument("--node", default="node")
    parser.add_argument("--program", type=Path, default=Path("build/benches/iygtw/closed-loop-walk/main.mjs"))
    args = parser.parse_args()
    seed = args.seed_directory
    rows = json.loads((seed / "round-00/fit.json").read_bytes())["rows"]
    print("uid\tstart\tstored_height_m\tgrounded_target_m\tsimulated_height_m\tsimulated_pitch_rad")
    for row in rows:
        if row["ticks"] != 1 or not row["fell"]:
            continue
        uid, first = row["uid"], row["first"]
        clip = args.references / (uid + ".wpt")
        raw = run([args.node, args.program], "single-trace", seed.parent.name, seed/"initial.bin",
                  clip, first, HORIZON)
        frames, score = archive.study.trial(raw, HORIZON)
        if any(score[key] != row[key] for key in score):
            raise ValueError(f"one-tick fall did not reproduce for {uid} at {first}")
        stored = ROW.unpack_from(clip.read_bytes(), 8 + ROW.size*(first+1))
        root = frames[0][0]
        print(uid, first, stored[9], root["goal_y"], root["y"], root["pitch"], sep="\t")


if __name__ == "__main__":
    main()
