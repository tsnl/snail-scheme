"""Run the frozen walking policies against a new stream of 128 Kimodo references."""
import argparse
from collections import Counter
import csv
import fcntl
import hashlib
import importlib
import json
from pathlib import Path
import shutil

import straight
import generate as kimodo

experiment = importlib.import_module("walk-curriculum")
study = experiment.study


def frozen_models(run):
    winners = json.loads((run / "selection.json").read_text())["winners"]
    results = json.loads((run / "results.json").read_text())["results"]
    models = {"base": run / "staged-19/model-00.bin"}
    for tag, r in winners.items():
        models[tag] = run / f"{tag}-{r['seed']}" / f"model-{r['selected_step']:02}.bin"
    for tag, model in models.items():
        if hashlib.sha256(model.read_bytes()).hexdigest() != results[tag]["weights_sha256"]:
            raise ValueError(f"frozen checkpoint changed: {model}")
    return models


def generate(sources, folder):
    raw = folder / "raw"
    raw.mkdir(exist_ok=True)
    model, guides = kimodo.open_model(sources)
    groups = {"train": [], "validation": [], "test": []}
    rows, rejected = [], Counter()
    # Two distinct unscored placeholders satisfy the existing WCR1 split format.
    for i in range(8192, 8192 + straight.MAX_ATTEMPTS):
        spec = straight.plan(i)
        motion = straight.source_motion(raw, spec, model, guides)
        reason, record = straight.straight_stride(motion, spec)
        if reason:
            rejected[reason] += 1
            continue
        split = ("train", "validation", "test")[min(len(rows), 2)]
        row, packed = record
        groups[split].append(packed)
        rows.append(dict(split=split, **row))
        if len(groups["test"]) == 128:
            straight.write_corpus(folder, groups, rows, rejected)
            return
    raise ValueError("insufficient qualifying prospective walks")


def check_new_sources(data, folder):
    with (folder / "clips.csv").open() as stream:
        fresh = list(csv.DictReader(stream))
    for original in (data / "final", data / "confirmation"):
        with (original / "clips.csv").open() as stream:
            previous = list(csv.DictReader(stream))
        for key in ("index", "seed", "sha256"):
            values = {r[key] for r in fresh}
            if len(values) != len(fresh) or values.intersection(r[key] for r in previous):
                raise ValueError(f"prospective recordings overlap on {key}")


def confirm(sources, data, run, folder):
    models = frozen_models(run)
    # Pin the inference implementation and accelerator even when resuming raw generation.
    recipe = dict(model=kimodo.MODEL, source=kimodo.SOURCE, first=8192,
                  torch=straight.torch.__version__, cuda=straight.torch.version.cuda,
                  gpu=straight.torch.cuda.get_device_name(),
                  scripts={p.name: kimodo.digest(p.read_bytes()) for p in
                           map(Path, (kimodo.__file__, straight.__file__, straight.pack.__file__,
                                      straight.soma_stride.__file__, __file__))})
    recipe_path = folder / "recipe.json"
    if recipe_path.exists() and recipe_path.read_bytes() != kimodo.dump(recipe):
        raise ValueError("generation recipe changed; use a fresh output directory")
    kimodo.atomic(recipe_path, kimodo.dump(recipe))
    generate(sources, folder)
    check_new_sources(data, folder)
    study.paired_banks(folder, folder)
    measures, tables = {}, {}
    for tag, model in models.items():
        measures[tag], rows = experiment.evaluate(folder, "test", model, folder / f"{tag}.tsv")
        tables[tag] = {r["take"]: r for r in rows}
    prior = data / "final"
    i = json.loads((prior / "results.json").read_text())["joystick_refit"]["candidate"]
    shutil.copyfile(study.gains(prior, i), study.gains(folder, i))
    measures["joystick"] = study.evaluate(folder, i, "test", "held")
    experiment.write_review(folder, folder, models, tables, dict(results=measures))
    print(json.dumps(measures, indent=2), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("sources", "straight_data", "experiment", "output"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    if args.output.resolve() in (args.sources.resolve(), args.experiment.resolve(),
                                   *(args.straight_data.resolve()/s for s in ("", "data", "final", "confirmation"))):
        parser.error("prospective outputs need a separate directory")
    args.output.mkdir(parents=True, exist_ok=True)
    with (args.output / "writer.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        confirm(args.sources.resolve(), args.straight_data.resolve(),
                args.experiment.resolve(), args.output.resolve())
