"""Train and evaluate the three actuators with one shared reference-tracking protocol."""
import argparse
import csv
import fcntl
import importlib
import itertools
import json
import math
import os
from pathlib import Path
import random
import subprocess
import sys
import time
from tempfile import TemporaryDirectory

BENCH = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH / "motion-bank"))
archive = importlib.import_module("amass-closed-loop")
from references import PANEL, THOUSAND_PANEL

MODES = ("torque", "angle", "residual")
HORIZON = 90


def run(program, *args):
    return subprocess.check_output([*program, *map(str, args)], text=True)


def receipt(path, spec):
    if path.exists() and json.loads(path.read_bytes()) != spec:
        raise ValueError(f"Recipe changed in {path.parent}; select a new output directory")
    archive.publish(path, spec)


def evaluate(program, mode, weights, clips, out, name, refs):
    # One process loads the weights once. Each block is one independent reset.
    command = [*program, "single-panel", mode, str(weights), str(HORIZON), *map(str, clips)]
    result, losers = [], {}
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as proc:
        blocks = itertools.groupby(proc.stdout, key=lambda line: line.startswith("TRIAL "))
        for clip, first in itertools.product(clips, (0, 12, 24)):
            marker, lines = next(blocks)
            if not marker or list(lines) != [f"TRIAL {first}\n"]:
                raise ValueError("unexpected trace boundary")
            marker, lines = next(blocks)
            if marker:
                raise ValueError("empty trial")
            trace = "".join(lines)
            frames, row = archive.study.trial(trace, HORIZON)
            torso = max(abs(math.remainder(float(f[0]["pitch"]) - float(f[0]["goal_pitch"]), 2*math.pi))
                        for f in frames)
            standing = refs[clip.stem]["split"] == "standing"
            row.update(uid=clip.stem, first=first, torso_deg=math.degrees(torso))
            row["pass"] = (not row["fell"] and row["max_link_m"] <= (.05 if standing else .15)
                           and row["torso_deg"] <= (15 if standing else 25))
            result.append(row)
            for reason, rank in (("earliest", (row["lost_ticks"], row["max_link_m"])),
                                 ("largest", (row["max_link_m"], row["lost_ticks"]))):
                if reason not in losers or rank > losers[reason][0]:
                    losers[reason] = rank, row, trace
        if next(blocks, None) is not None or proc.wait() != 0:
            raise ValueError("incomplete or extra panel output")
    for reason, (_, row, trace) in losers.items():
        (out / f"{name}-{reason}.tsv").write_text(trace)
    archive.publish(out / (name + ".json"), dict(rows=result,
                    worst={k:v[1] for k,v in losers.items()}))


def replay(program, mode, initial, clipdir, directory, name):
    scores = json.loads((directory / (name + ".json")).read_bytes())
    for reason, row in scores["worst"].items():
        trace = (directory / f"{name}-{reason}.tsv").read_text()
        zero = run(program, "single-trace", mode, initial, clipdir / (row["uid"] + ".wpt"),
                   row["first"], HORIZON)
        pair = [(label, archive.study.trial(data, HORIZON)[0])
                for label, data in (("zero action", zero), ("checkpoint", trace))]
        archive.fixed_camera(directory / f"{name}-{reason}.webp", pair)


def train(args, case, seed, mode, clips, held, refs, programs):
    physics, optimizer = programs
    dest = args.out / case / mode / str(seed)
    dest.mkdir(parents=True, exist_ok=True)
    initial = dest / "initial.bin"
    if not initial.exists():
        run(physics, "single-init", seed, dest / "initial.tmp")
        os.replace(dest / "initial.tmp", initial)
    schedule = []
    shuffler = random.Random(seed)
    milestones = {0, 1, args.rounds, *args.fit_rounds} | {1 << k for k in range(2, args.rounds.bit_length())}
    while len(schedule) < 4 * args.rounds:
        schedule.extend(shuffler.sample(clips, len(clips)))
    for r in range(args.rounds+1):
        folder = dest / f"round-{r:02}"
        before = dest / f"round-{r-1:02}"
        model = initial if r <= 1 else before / "flow-1.bin"
        if folder.exists():
            continue
        with TemporaryDirectory(dir=dest) as tmp:
            tmp = Path(tmp)
            if r:
                start = time.monotonic()
                pick = schedule[4*(r-1):4*r]
                batch_seed = seed + 100003*r
                count = run(physics, "single-sample", mode, model, pick[0], HORIZON, 4, 6,
                            batch_seed, tmp / "batch.bin", *(pick[1:] if len(set(pick)) > 1 else []))
                updates = run(optimizer, "ppo", tmp / "batch.bin",
                              "fresh" if r == 1 else before / "moments.bin", tmp, batch_seed)
                (tmp / "batch.bin").unlink()
                model = tmp / "flow-1.bin"
                archive.publish(tmp / "training.json", dict(decisions=int(count), wall_s=time.monotonic()-start,
                                resets=[p.stem for p in pick], optimizer=updates.splitlines()))
            if r in milestones:
                full = r in (0,args.rounds)
                score_all_fit = full or r in args.fit_rounds
                evaluate(physics, mode, model, clips if score_all_fit else clips[:2], tmp, "fit", refs)
                if full and held:
                    evaluate(physics, mode, model, held, tmp, "held", refs)
                if r == args.rounds:
                    for name in (("fit","held") if held else ("fit",)):
                        replay(physics, mode, initial, args.clips, tmp, name)
            os.rename(tmp, folder)
        if r in milestones:
            print(case, mode, seed, r, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("clips", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--node", default="node")
    parser.add_argument("--build", type=Path, default=Path("build/benches/iygtw"))
    parser.add_argument("--seeds", type=int, nargs="+", default=[307, 811, 1709])
    parser.add_argument("--cases", nargs="+", choices=("standing","walking","ten","hundred","thousand"),
                        default=["standing","walking","ten","hundred"])
    parser.add_argument("--rounds", type=int, default=32)
    parser.add_argument("--fit-rounds", type=int, nargs="+", default=[], metavar="ROUND",
                        help="evaluate the full training panel at these additional rounds")
    parser.add_argument("--modes", nargs="+", choices=MODES, default=list(MODES))
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("--rounds must be positive")
    if any(r < 1 or r >= args.rounds for r in args.fit_rounds):
        parser.error("--fit-rounds must be between 1 and the final round (exclusive)")
    args.out.mkdir(parents=True, exist_ok=True)
    with (args.out / "study.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        programs = [[args.node, args.build / name / "main.mjs"]
                    for name in ("closed-loop-walk","train-motor-gpu")]
        rows = json.loads((args.clips / "references.json").read_bytes())
        panel = THOUSAND_PANEL if "thousand" in args.cases else PANEL
        with panel.open() as f:
            pinned = list(csv.DictReader(f, delimiter="\t"))
        if [(r["uid"],r["sha256"],r["split"]) for r in rows] != [(r["uid"],r["sha256"],r["split"]) for r in pinned]:
            raise ValueError("prepared references differ from the experiment manifest")
        refs = {r["uid"]: r for r in rows}
        def paths(part):
            return [args.clips / (r["uid"] + ".wpt") for r in part]
        fit, held = (paths(r for r in rows if (r["split"] == "holdout") == test) for test in (False, True))
        if any(archive.digest(p) != refs[p.stem]["sha256"] for p in fit + held):
            raise ValueError("reference file changed")
        receipt(args.out / "recipe.json", dict(protocol=1, manifest=archive.digest(panel),
                binaries=[archive.digest(main.with_name(main.parent.name + ".wasm")) for _, main in programs],
                study=archive.digest(Path(__file__)), seeds=args.seeds, rounds=args.rounds,
                cases=args.cases, modes=args.modes, horizon=HORIZON,
                fit_rounds=sorted(set(args.fit_rounds))))
        cases = dict(standing=fit[:1], walking=fit[1:2], ten=fit[:10], hundred=fit[:100], thousand=fit[:1000])
        for seed in args.seeds:
            for case in args.cases:
                for mode in args.modes:
                    train(args, case, seed, mode, cases[case],
                          held if case in ("ten","hundred","thousand") else [], refs, programs)


if __name__ == "__main__":
    main()
