"""Calibrate stance-leg balance feedback on physical training rollouts."""
import argparse
import csv
import importlib
import io
import json
import subprocess
from pathlib import Path

study = importlib.import_module("amass-closed-loop")
ZERO = (0, 0, 0, 0)
HORIZON = 240


def metrics(rows):
    ticks = sorted(int(r["ticks"]) for r in rows)
    return dict(starts=len(rows), completed=sum(r["fall"] == "0" for r in rows),
                shortest=ticks[0], bottom_decile=sum(ticks[:max(1, len(rows) // 10)]),
                peak=max(float(r["peak_m"]) for r in rows), total_ticks=sum(ticks))


def rank(m):
    return -m["bottom_decile"], -m["completed"], m["peak"], -m["total_ticks"]


def passes(m, baseline):
    return (m["shortest"] >= baseline["shortest"] and m["peak"] <= baseline["peak"]
            and m["completed"] >= baseline["completed"] and rank(m) < rank(baseline))


def neighbors(center, radii):
    for radius in radii:
        for i in range(4):
            for sign in (-1, 1):
                gains = list(center)
                gains[i] += sign * radius
                yield tuple(gains)


def shortlist(score):
    training = {ZERO: score(ZERO)}
    for radii in [(50, 120), (35,), (20,)]:
        center = min(training, key=lambda k: rank(training[k]))
        for gains in neighbors(center, radii):
            training[gains] = score(gains)
    alternatives = [k for k in training if k != ZERO]
    return sorted(alternatives, key=lambda k: rank(training[k]))[:6]


def select(finalists, validation):
    eligible = [k for k in finalists if passes(validation[k], validation[ZERO])]
    return min(eligible, key=lambda k: rank(validation[k])) if eligible else ZERO


def checkpoint(cli, source, out, gains):
    dest = out / ("balance-" + "_".join(map(str, gains)) + ".bin")
    study.artifact(dest, cli, ["balance-readout", source], list(map(str, gains)))
    return dest


def evaluate(cli, model, paths, split):
    cached = model.with_name(model.stem + "-" + split + ".json")
    if not cached.exists():
        tsv = subprocess.check_output([*cli, "eval-tail", model, str(HORIZON), *paths], text=True)
        rows = list(csv.DictReader(io.StringIO(tsv), delimiter="\t"))
        if len(rows) != 2 * len(paths):
            raise ValueError("incomplete evaluation")
        study.publish(cached, dict(metrics=metrics(rows), rows=rows))
    return json.loads(cached.read_bytes())


def audit_earliest(cli, source, rows, out):
    earliest = min(rows, key=lambda r: int(r["ticks"]))
    audit = subprocess.check_output([*cli, "audit-actions", source, earliest["clip"],
                                     earliest["start"], earliest["ticks"]], text=True)
    (out / "earliest-training-actions.tsv").write_text(audit)


def pin_inputs(args, train):
    recipe = dict(source=study.digest(args.checkpoint), engine=study.executable_digest(args.program),
                  panel=study.digest(args.panel / "manifest.json"), driver=study.digest(Path(__file__)),
                  train=[p.stem for p in train])
    dest = args.output / "recipe.json"
    if dest.exists() and json.loads(dest.read_bytes()) != recipe:
        raise ValueError("output belongs to a different experiment")
    study.publish(dest, recipe)


def run(args):
    cli = [args.node, args.program, "--preview", "16"]
    out = args.output
    out.mkdir(exist_ok=True, parents=True)
    bank, valid, held = study.panel_rows(args.panel)
    train = [r["path"] for r in bank[:24]]
    if len(train) != 24:
        raise ValueError("need 24 performer-interleaved training references")
    pin_inputs(args, train)

    def model(gains):
        return checkpoint(cli, args.checkpoint, out, gains)

    if model(ZERO).read_bytes() != args.checkpoint.read_bytes():
        raise ValueError("zero calibration changed the original checkpoint")
    baseline = evaluate(cli, model(ZERO), train, "train")
    audit_earliest(cli, args.checkpoint, baseline["rows"], out)
    finalists = shortlist(lambda k: evaluate(cli, model(k), train, "train")["metrics"])
    validation = {k: evaluate(cli, model(k), valid, "validation")["metrics"] for k in [ZERO, *finalists]}
    winner = select(finalists, validation)
    study.publish(out / "selection.json", dict(gains=winner, path=str(model(winner)),
                  validation=validation[winner], baseline=validation[ZERO],
                  finalists=[dict(gains=k, metrics=validation[k]) for k in finalists]))
    print("selected", winner, validation[winner], flush=True)
    if winner != ZERO:
        for name, gains in [("original", ZERO), ("selected", winner)]:
            study.test_mode(cli, out, name, model(gains), held)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("node", "program", "panel", "checkpoint", "output"):
        parser.add_argument(arg, type=Path)
    run(parser.parse_args())
