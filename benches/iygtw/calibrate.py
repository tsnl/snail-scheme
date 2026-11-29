"""Fit body-specific responses around the same learned joystick controller as the blind control."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import fcntl
import json
from pathlib import Path
import shutil
import statistics
import struct
import subprocess
import time

import overnight as study

# Checkpoint selection uses exclusively the training reference pools and maps.
VALIDATION = (68471, 20639, 58763, 99173)
TRAINING = (2297, 4903, 7717)
CONFIRMATION = (15173, 31883, 57131)
FRACTIONS = (0.25, 0.5, 1.0)


def utility(weights, mode, mixed, base=None):
    returns = [float(subprocess.check_output(study.trainer(corpus, mode, "selection", weights, seed, base=base),
                                             text=True, cwd=study.ROOT))
               for corpus in (study.CMU, mixed) for seed in VALIDATION]
    return statistics.mean(returns)


def ranked(items, workers, mode, corpus, base=None):
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futures = [(path, pool.submit(utility, path, mode, corpus, base)) for path in items]
        return sorted(((f.result(), path) for path, f in futures), key=lambda v: (-v[0], v[1].name))


def attenuate(work, mode, seed):
    values = struct.unpack("<20f", (work/f"{mode}-{seed}.bin").read_bytes())
    result = []
    for fraction in FRACTIONS:
        path = work/f"{mode}-{seed}-{fraction:g}.bin"
        path.write_bytes(struct.pack("<20f", *(fraction*v for v in values)))
        result.append(path)
    return result


def describe(ranking):
    return [dict(file=path.name, sha256=study.sha(path), training_return=score) for score, path in ranking]


def calibrate(root, count, work, generations, workers, optimizer):
    first = root/"study"/f"mixed-{count}"
    mixed = first/"mixed.bin"
    # The featureless policy can improve the common gains even at the nominal
    # body. Both second-stage policies begin with exactly those gains.
    zero = work/"zero.bin"
    zero.write_bytes(bytes(80))
    first_round = ranked([zero, *(first/f"blind-{seed}.bin" for seed in study.SEEDS)], workers, "blind", mixed)
    shared = work/"generalist.bin"
    candidate = shared.with_suffix(".part")
    subprocess.run(study.trainer(mixed, "blind", "bake", first_round[0][1], candidate), check=True, cwd=study.ROOT)
    study.record(work/"recipe.json", dict(corpus=study.sha(mixed), generalist=study.sha(candidate),
                 validation=list(VALIDATION), training=list(TRAINING), confirmation=list(CONFIRMATION),
                 fractions=list(FRACTIONS), generations=generations, optimizer=optimizer, trainer=study.sha(study.TRAINER/"train-joystick.wasm")))
    candidate.replace(shared)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        method = "paired" if optimizer == "paired" else "train"
        jobs = [pool.submit(study.fit, work, mixed, generations, mode, seed, shared, method)
                for mode in ("conditioned", "blind") for seed in TRAINING]
        for job in jobs:
            job.result()
    rankings, winners = {"common": describe(first_round)}, {}
    for mode in ("conditioned", "blind"):
        choices = [zero] + [p for seed in TRAINING for p in attenuate(work, mode, seed)]
        ranking = ranked(choices, workers, mode, mixed, shared)
        rankings[mode] = describe(ranking)
        destination = work/f"{mode}-0.bin"
        # Record the frozen common policy as its own baseline. Both fitted
        # policies enter confirmation with the best learned nonzero response.
        trained = next(path for _, path in ranking if path != zero and any(struct.unpack("<20f", path.read_bytes())))
        temporary = destination.with_suffix(".part")
        shutil.copyfile(trained, temporary)
        temporary.replace(destination)
        winners[mode] = dict(stage=work.name, mode=mode, seed=0, sha256=study.sha(destination), source=trained.name)
    study.save(work/"selection.json", dict(candidates=rankings, winners=winners))
    return shared, winners


def audit(root, count, work, winner, generations):
    corpus = root/"study"/f"mixed-{count}"/"mixed.bin"
    folder = root/"study"/f"mixed-{count}"
    def trace(label, seed, iterations):
        path = work/(label+"-trace.tsv")
        study.run_log(study.trainer(corpus, "conditioned", "trace", iterations, seed), path)
        with path.open() as f:
            rows = list(csv.DictReader(f, delimiter="\t"))
        return dict(draws=len(rows), distinct_bodies=len({tuple(r[k] for k in ("thigh","shin","torso","breadth","arms")) for r in rows}),
                    distinct_synthetic=len({r["take"] for r in rows if int(r["subject"]) == 0}),
                    distinct_cmu=len({(r["subject"],r["take"]) for r in rows if int(r["subject"]) != 0}),
                    trace_sha256=study.sha(path))
    selection = json.loads((work/"selection.json").read_text())["candidates"]["common"][0]["file"]
    history = {}
    if selection != "zero.bin":
        seed = int(Path(selection).stem.split("-")[1])
        history["common"] = trace("common", seed, json.loads((folder/"training-recipe.json").read_text())["generations"])
    if winner["source"] != "zero.bin":
        history["response"] = trace("response", int(winner["source"].split("-")[1]), generations)
    study.save(work/"exposure.json", history)


def compare(work, name, corpus, workers):
    shared = work/"generalist.bin"
    models = {mode: (work/f"{mode}-0.bin", mode, shared) for mode in ("conditioned", "blind")}
    models.update(shared=(work/"zero.bin", "conditioned", shared), original=(work/"zero.bin", "conditioned", None))
    return {label: study.evaluate_files(work, f"{label}-{name}", corpus, weights, mode, workers, base, CONFIRMATION)
            for label, (weights, mode, base) in models.items()}


def run(args):
    root = args.directory.resolve()
    work = root/f"{args.optimizer}-{args.count}"
    work.mkdir(parents=True, exist_ok=True)
    with (work/"writer.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX if args.external else fcntl.LOCK_EX | fcntl.LOCK_NB)
        first = root/"study"/f"mixed-{args.count}"
        required = [first/f"blind-{seed}.json" for seed in study.SEEDS]
        # Pin before waiting so later builds cannot change this study.
        study.TRAINER = study.pin_bundle(study.TRAINER, root/(args.optimizer+"-trainer"))
        if args.external:
            corpus = args.external.resolve()
            if not (work/"selection.json").is_file():
                raise ValueError("fit and select the body responses before external evaluation")
            measured = compare(work, corpus.stem, corpus, args.workers)
            study.save(work/(corpus.stem+"-metrics.json"), dict(corpus=study.sha(corpus), metrics=measured))
            return
        if args.wait:
            while not all(p.is_file() for p in required):
                time.sleep(30)
        if not all(p.is_file() for p in required):
            raise ValueError("finish the requested size in overnight.py first")
        generations = args.generations or (1024 if args.count == 32768 else 160)
        _, winners = calibrate(root, args.count, work, generations, args.workers, args.optimizer)
        audit(root, args.count, work, winners["conditioned"], generations)
        metrics = {}
        for source, corpus in (("cmu", study.CMU), ("transfer", root/"transfer.bin"),
                               ("synthetic", first/"synthetic-test.bin")):
            for name, values in compare(work, source, corpus, args.workers).items():
                metrics[f"{name}/{source}"] = values
        study.save(work/"metrics.json", metrics)
        print(f"Finished {work}. The playable weights are generalist.bin and conditioned-0.bin.", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--count", type=int, choices=[n for n,_ in study.STAGES], default=32768)
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--generations", type=int)
    parser.add_argument("--optimizer", choices=("paired","population"), default="paired")
    parser.add_argument("--external", type=Path, help="evaluate the selected policies on this additional WCR1 corpus")
    parser.add_argument("--wait", action="store_true", help="wait for this source count in the active generator study")
    args = parser.parse_args()
    if args.workers < 1 or (args.generations is not None and args.generations < 1):
        parser.error("positive worker and generation counts required")
    run(args)
