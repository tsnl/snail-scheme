"""Run the local walking experiment. Resume complete artifacts only after checking their hashes."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import fcntl
import hashlib
import json
import math
from pathlib import Path
import shutil
import statistics
import struct
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CMU = ROOT/"src/apps/iygtw/walking/corpus.bin"
TRAINER = ROOT/"build/benches/iygtw/train-joystick"
SEEDS = (271, 431, 911)
COMMANDS = (7169, 64513, 38191)
STAGES = ((64, 40), (1024, 256), (8192, 1024), (32768, 2048))


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def save(path, value):
    tmp = path.with_suffix(".part")
    tmp.write_text(json.dumps(value, indent=2, sort_keys=True, allow_nan=False)+"\n")
    tmp.replace(path)


def record(path, spec):
    if path.exists() and json.loads(path.read_text()) != spec:
        raise ValueError(f"experiment inputs changed at {path}; use a fresh directory")
    save(path, spec)


def pin_bundle(source, target):
    with target.with_suffix(".lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not target.is_dir():
            staging = target.with_suffix(".part")
            shutil.copytree(source.resolve(), staging, dirs_exist_ok=True)
            staging.rename(target)
    return target


def trainer(corpus, mode, *args, base=None):
    options = ["--base", str(base)] if base is not None else []
    return ["node", str(TRAINER/"main.mjs"), "--corpus", str(corpus), *options, "proportions", mode, *map(str, args)]


def run_log(command, path):
    with path.open("w") as log:
        subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, check=True, cwd=ROOT)


def fit(directory, corpus, generations, mode, seed, base=None, method="train"):
    prefix = directory / f"{mode}-{seed}"
    weights, checkpoint = prefix.with_suffix(".bin"), prefix.with_suffix(".json")
    if checkpoint.exists():
        previous = json.loads(checkpoint.read_text())
        if weights.is_file() and previous["sha256"] == sha(weights):
            return previous
        raise ValueError(f"damaged checkpoint {weights}")
    tmp = prefix.with_suffix(".part")
    run_log(trainer(corpus, mode, method, generations, seed, tmp, base=base), prefix.with_suffix(".log"))
    if tmp.stat().st_size != 80:
        raise ValueError(f"incomplete training output {tmp}")
    tmp.replace(weights)
    # Every candidate is ranked against the identical 48 pairs on CMU training subjects.
    selected = subprocess.check_output(trainer(CMU, mode, "selection", weights, base=base), text=True, cwd=ROOT)
    result = dict(stage=directory.name, mode=mode, seed=seed, score=float(selected.strip()), sha256=sha(weights))
    save(checkpoint, result)
    return result


def train_stage(study, stage, corpus, generations, workers):
    directory = study/stage
    directory.mkdir(exist_ok=True)
    record(directory/"training-recipe.json", dict(corpus=sha(corpus), generations=generations,
           seeds=list(SEEDS), selection=sha(CMU), selection_seed=68471))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        jobs = [pool.submit(fit, directory, corpus, generations, mode, seed)
                for mode in ("conditioned", "blind") for seed in SEEDS]
        return [j.result() for j in jobs]


class Producer:
    def __init__(self, root, count):
        self.root, self.count, self.process = root, count, None
        self.restarts = 0

    def active(self):
        lock = self.root/"data/writer.lock"
        if not lock.exists():
            return False
        with lock.open("r") as file:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
        return False

    def ensure(self, target):
        final = self.root/"data"/f"{target-1:06}.json"
        while not final.is_file():
            if self.process is not None and self.process.poll() is not None:
                if self.restarts >= 3:
                    raise RuntimeError("Kimodo could not finish; inspect generate-supervised.log and rerun to resume")
                self.process = None
            if self.process is None and not self.active():
                self.restarts += 1
                # Use the same locked environment as this script. A restart verifies completed clips.
                with (self.root/"generate-supervised.log").open("a") as log:
                    self.process = subprocess.Popen([sys.executable, str(HERE/"kimodo/generate.py"),
                        str(self.root/"sources"), str(self.root/"data"), "--count", str(self.count),
                        "--seed", "20261128", "--steps", "50", "--max-bytes", "80000000000"],
                        stdout=log, stderr=subprocess.STDOUT)
            time.sleep(10)


def evaluation(study, name, corpus, weights, mode, seed, base=None):
    path = study/f"{name}-{seed}.tsv"
    tmp = path.with_suffix(".part")
    run_log(trainer(corpus, mode, "eval", weights, seed, base=base), tmp)
    with tmp.open() as f:
        rows = list(csv.DictReader(f, delimiter="\t"))
    with corpus.open("rb") as f:
        magic, _, clips, _, _ = struct.unpack("<4s4H", f.read(12))
    if magic != b"WCR1" or len(rows) != 9*clips*3*3:
        raise ValueError(f"incomplete evaluation {tmp}")
    keys = {(r["shape"], r["subject/take"], r["patch"], r["impulse_Ns"]) for r in rows}
    if len(keys) != len(rows) or any(not 0 <= int(r["upright_ticks/240"]) <= 240 or
            not all(math.isfinite(float(r[k])) for k in ("velocity_error_m/s", "marker_RMS_m", "final_speed_m/s"))
            for r in rows):
        raise ValueError(f"duplicate or invalid trial in {tmp}")
    tmp.replace(path)
    return rows


def worst_percent(values, percent):
    """Mean of the upper percent of the empirical mass, splitting the boundary atom."""
    ordered = sorted(values, reverse=True)
    if not ordered or not 0 < percent <= 100:
        raise ValueError("expected measurements and a tail percentage in (0, 100]")
    mass = len(ordered) * percent
    whole = int(mass // 100)
    remainder = mass - 100 * whole
    boundary = remainder * ordered[whole] if remainder else 0.0
    return (100 * math.fsum(ordered[:whole]) + boundary) / mass


def aggregate(rows):
    totals = {}
    for impulse in ("all", "0", "18", "32"):
        selected = [r for r in rows if impulse == "all" or float(r["impulse_Ns"]) == int(impulse)]
        recovery = [int(r["recovery_ticks"])/30 for r in selected if int(r["recovery_ticks"]) >= 0]
        totals[impulse] = dict(trials=len(selected), completed=sum(int(r["upright_ticks/240"]) == 240 for r in selected),
            mean_velocity_error_m_s=statistics.mean(float(r["velocity_error_m/s"]) for r in selected),
            mean_marker_rms_m=statistics.mean(float(r["marker_RMS_m"]) for r in selected),
            median_recovery_s=statistics.median(recovery) if recovery else None, recovered=len(recovery))
    return totals


def evaluate(study, name, corpus, model, workers, base=None, commands=COMMANDS):
    weights = study/model["stage"]/f'{model["mode"]}-{model["seed"]}.bin'
    return evaluate_files(study, name, corpus, weights, model["mode"], workers, base, commands)


def evaluate_files(study, name, corpus, weights, mode, workers, base=None, commands=COMMANDS):
    with ThreadPoolExecutor(max_workers=workers) as pool:
        jobs = [pool.submit(evaluation, study, name, corpus, weights, mode, seed, base) for seed in commands]
        rows = [r for j in jobs for r in j.result()]
    shapes = list(dict.fromkeys(r["shape"] for r in rows))
    return dict(overall=aggregate(rows), shapes={s: aggregate([r for r in rows if r["shape"] == s])["all"] for s in shapes})


def transfer(args):
    global TRAINER
    root = args.directory.resolve()
    TRAINER = root/"trainer"
    study = root/"study"
    winners = json.loads((study/"selection.json").read_text())["models"]
    metrics = {name: evaluate(study, f"transfer-{name}", args.transfer.resolve(), winners[name], args.workers)
               for name in ("conditioned", "blind", "unadapted")}
    save(study/"transfer.json", dict(corpus=sha(args.transfer), metrics=metrics))


def run(args):
    global TRAINER
    root = args.directory.resolve()
    study = root/"study"
    study.mkdir(parents=True, exist_ok=True)
    # A browser rebuild or a second checkout may publish a new compiler generation.
    # Keep the complete Node/Wasm bundle that actually ran these rollouts.
    TRAINER = pin_bundle(TRAINER, root/"trainer")
    record(study/"experiment.json", dict(sources=args.count, generations=args.generations, commands=list(COMMANDS),
           seeds=list(SEEDS), data_seed=20261128, python=sys.version.split()[0], node=subprocess.check_output(
               ["node", "-v"], text=True).strip(), cmu=sha(CMU), trainer_wasm=sha(TRAINER/"train-joystick.wasm")))
    producer = Producer(root, args.count)
    # A previously started generator can be attached to, including during the real-only training.
    producer.ensure(1)
    candidates = train_stage(study, "cmu", CMU, args.generations, args.workers)
    for count, limit in STAGES:
        if count > args.count:
            break
        print(f"Waiting for {count} archives", flush=True)
        producer.ensure(count)
        stage = f"mixed-{count}"
        directory = study/stage
        directory.mkdir(exist_ok=True)
        run_log([sys.executable, str(HERE/"pack-corpus.py"), "curate", str(root/"data"), str(CMU), str(directory),
                 "--count", str(count), "--train", str(limit), "--test", "16", "--workers", str(args.workers)],
                directory/"curation.log")
        candidates.extend(train_stage(study, stage, directory/"mixed.bin", args.generations, args.workers))
        print(f"Trained {len(candidates)} candidates through {count} sources", flush=True)
    modes = ("conditioned", "blind")
    final = f"mixed-{args.count}"
    def winner(choices, mode):
        return max((c for c in choices if c["mode"] == mode), key=lambda c: (c["score"], -c["seed"]))
    models = {mode: winner(candidates, mode) for mode in modes}
    for group in ("cmu", final):
        for mode in modes:
            models[f"{group}-{mode}"] = winner([c for c in candidates if c["stage"] == group], mode)
    fixed = study/"fixed"
    fixed.mkdir(exist_ok=True)
    (fixed/"conditioned-0.bin").write_bytes(bytes(80))
    models["unadapted"] = dict(stage="fixed", mode="conditioned", seed=0, sha256=sha(fixed/"conditioned-0.bin"))
    save(study/"selection.json", dict(models=models, candidates=candidates))
    metrics, completed = {}, {}
    for name, model in models.items():
        for dataset, corpus in (("cmu", CMU), ("synthetic", study/final/"synthetic-test.bin")):
            key = (model["mode"], model["sha256"], dataset)
            if key not in completed:
                completed[key] = evaluate(study, f"{name}-{dataset}", corpus, model, args.workers)
            metrics[f"{name}/{dataset}"] = completed[key]
    save(study/"metrics.json", metrics)
    chosen = models["conditioned"]
    shutil.copyfile(study/chosen["stage"]/f'conditioned-{chosen["seed"]}.bin', study/"selected-response.bin")
    print("Completed generation, training, train-only selection and paired evaluations.", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--count", type=int, choices=[s for s, _ in STAGES], default=32768)
    parser.add_argument("--generations", type=int, default=160)
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--transfer", type=Path, help="evaluate the already selected models on this additional corpus")
    parsed = parser.parse_args()
    if min(parsed.generations, parsed.workers) <= 0:
        parser.error("positive generations and parallel jobs required")
    if parsed.transfer:
        transfer(parsed)
    else:
        parsed.directory.mkdir(parents=True, exist_ok=True)
        with (parsed.directory/"study.lock").open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            run(parsed)
