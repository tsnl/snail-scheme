"""Train the playable 22→16→4 joystick network on reference strides and physical rollouts."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import fcntl
import hashlib
import importlib
import io
import json
from pathlib import Path
import subprocess

import numpy as np

walk = importlib.import_module("walk-curriculum")
pack, root = walk.pack, walk.study.ROOT
simulator = root / "build/benches/iygtw/train-joystick/main.mjs"
HIDDEN, INPUTS, ACTIONS, PARAMS = 16, 22, 4, 436
DIRECTIONS, BATCH, SIGMA = 6, 24, 0.012
SEEDS, CHECKS = (23, 53, 89), (0, 16, 32, 48, 64)
VALIDATION_SEED, TEST_SEEDS = 14479, (290183, 609241)


def references(data, output):
    real = (root / "src/apps/iygtw/walking/corpus.bin").read_bytes()
    train, test = pack.corpus_splits(real)
    # Four complete real recordings from training calibrations serve validation only.
    chunks = [train[i:i+pack.RECORD_BYTES] for i in range(0, len(train), pack.RECORD_BYTES)]
    validation = b"".join(chunks[4::5])
    real_fit = b"".join(r for i, r in enumerate(chunks) if i % 5 != 4)
    for split, real_held in (("validation", validation), ("test", test)):
        syn_fit, syn_held = pack.corpus_splits((data / "data" / (split+".bin")).read_bytes())
        payload = pack.packed_corpus(real_fit + syn_fit, real_held + syn_held)
        (output / (split+".bin")).write_bytes(payload)


def training_banks(folder):
    """Pair a permutation of all 768 Kimodo sources with 48 shuffled passes through the 16 human takes."""
    fit, held = pack.corpus_splits((folder / "validation.bin").read_bytes())
    records = [fit[i:i+pack.RECORD_BYTES] for i in range(0, len(fit), pack.RECORD_BYTES)]
    ids = pack.recording_ids(fit)
    real = [r for r, (subject, _) in zip(records, ids, strict=True) if subject]
    synthetic = [r for r, (subject, _) in zip(records, ids, strict=True) if not subject]
    if (len(real), len(synthetic), len(set(ids))) != (16, 768, 784):
        raise ValueError("expected 16 unique human and 768 unique synthetic training references")
    rng = np.random.default_rng(314159)
    motion = rng.permutation(len(synthetic)).reshape(64, BATCH//2)
    human = np.concatenate([rng.permutation(len(real)) for _ in range(48)]).reshape(64, BATCH//2)
    for i, (m, h) in enumerate(zip(motion, human, strict=True)):
        chosen = b"".join(real[j] for j in h) + b"".join(synthetic[j] for j in m)
        (folder / f"batch-{i:02}.bin").write_bytes(pack.packed_corpus(chosen, held[:pack.RECORD_BYTES]))


def initialize(seed):
    """Fit the two velocity-error axes to feedback action labels before on-policy exploration."""
    rng = np.random.default_rng(seed)
    state = np.zeros(1+3*PARAMS, dtype="<f4")
    first = state[1:369].reshape(HIDDEN, INPUTS+1)
    first[:, :INPUTS] = rng.uniform(-np.sqrt(6/(HIDDEN+INPUTS)), np.sqrt(6/(HIDDEN+INPUTS)),
                                    (HIDDEN, INPUTS))
    readout = state[369:1+PARAMS].reshape(ACTIONS, HIDDEN+1)
    first[:4] = 0
    gains = np.fromfile(walk.study.PUBLISHED, dtype="<f4")
    error = np.linspace(-2.7, 2.7, 1025)
    basis = np.tanh(error[:, None] * np.array([0.4, 1.5]) * 0.5)
    for axis in (0, 1):
        units = [axis, axis+2]
        first[units, axis] = [0.4, 1.5]
        for row, scale in ((axis, gains[3]/0.90), (axis+2, -gains[0]/16.0)):
            target = np.arctanh(np.clip(scale*error, -0.98, 0.98))
            readout[row, units] = np.linalg.lstsq(basis, target, rcond=None)[0]
    return state


def simulate(bank, models, mode, stage, seed, count):
    data = subprocess.check_output(["node", simulator, "neural", bank, models, mode,
                                    str(stage), str(seed), str(count)])
    rows = list(csv.DictReader(io.StringIO(data.decode()), delimiter="\t"))
    population = 1
    if models != "feedback":
        size = Path(models).stat().st_size
        population = (size-4)//(4*836) if size % 16 == 4 else size//(4*PARAMS)
    if [int(r["id"]) for r in rows] != list(range(count)) * population:
        raise ValueError("missing or reordered joystick trials")
    for r in rows:
        if (not 1 <= int(r["steps"]) <= 240 or int(r["fell"]) not in (0, 1)
                or int(r["steps"]) < 240 and not int(r["fell"])
                or not all(np.isfinite(float(r[k])) and float(r[k]) >= 0 for k in
                           ("velocity_peak", "marker_peak", "velocity_mean", "marker_rms"))):
            raise ValueError(f"invalid physics measurement: {r}")
    return rows, data


def metrics(rows):
    result = dict(trials=len(rows), falls=sum(int(r["fell"]) for r in rows),
                  lost=sum(240-int(r["steps"]) for r in rows))
    for col in ("velocity_peak", "marker_peak"):
        r = max(rows, key=lambda r: float(r[col]))
        result[col], result[col+"_trial"] = float(r[col]), int(r["id"])
    result["velocity_tail"] = walk.study.worst_percent(sorted((float(r["velocity_peak"]) for r in rows),
                                                               reverse=True), 10)
    result["style_median"] = float(np.median([float(r["marker_rms"]) for r in rows]))
    return result


def rank(result):
    return tuple(result[k] for k in ("falls", "velocity_peak", "marker_peak", "lost", "velocity_tail"))


def cost(batch):
    values = sorted(8*int(r["fell"]) + 6*(240-int(r["steps"]))/240 + 0.6*float(r["velocity_peak"])
                    + 2*float(r["marker_peak"]) + float(r["velocity_mean"]) + 2*float(r["marker_rms"])
                    for r in batch)
    return (np.mean(values) + walk.study.worst_percent(list(reversed(values)), 25)) / 2


def stage_at(i):
    return min(i//16, 2) if i < 48 else (0, 1, 2, 2)[i % 4]


def paired_gradient(bank, output, stage, scenarios, direction, sigma):
    rows, _ = simulate(bank, output / "population.bin", "train", stage, scenarios, BATCH)
    ids = pack.recording_ids(pack.corpus_splits(bank.read_bytes())[0])
    order = [f"{s}/{t}" for pair in zip(ids[:BATCH//2], ids[BATCH//2:], strict=True) for s, t in pair]
    if [r["clip"] for r in rows] != order * (2*len(direction)):
        raise ValueError("joystick perturbations used different references from the scheduled batch")
    values = np.array([cost(rows[j:j+BATCH]) for j in range(0, len(rows), BATCH)]).reshape(-1, 2)
    slope = np.clip((values[:, 0]-values[:, 1])/(2*sigma), -12, 12)
    gradient = np.mean(slope[:, None]*direction, axis=0).astype("<f4")
    return gradient, dict(stage=stage, scenario_seed=scenarios, trials=len(rows),
                          ticks=sum(int(r["steps"]) for r in rows), cost=float(values.mean()), references=order)


def adam_step(state, gradient, output, rate):
    gradient.tofile(output / "gradient.bin")
    state.tofile(output / "state.bin")
    subprocess.run(["node", walk.OPTIMIZER, output / "state.bin", output / "gradient.bin",
                    output / "next.bin", str(rate)], check=True)
    return np.fromfile(output / "next.bin", dtype="<f4")


def check_coverage(folder, records):
    expected, _ = pack.corpus_splits((folder / "validation.bin").read_bytes())
    visited = [r for update in records for r in update["references"]]
    if (set(visited) != {f"{subject}/{take}" for subject, take in pack.recording_ids(expected)}
            or sum(r.startswith("0/") for r in visited) != 768):
        raise ValueError("the simulator did not visit every synthetic training source exactly once")


def train(seed, folder):
    output = folder / f"seed-{seed}"
    output.mkdir(exist_ok=True)
    rng, state = np.random.default_rng(seed+100), initialize(seed)
    records, checkpoints = [], {}
    for i in range(65):
        if state.size != 1+3*PARAMS or state[0] != i or not np.isfinite(state).all():
            raise ValueError("invalid joystick optimizer state")
        w = state[1:1+PARAMS]
        if i in CHECKS:
            path = output / f"model-{i:02}.bin"
            w.tofile(path)
            rows, data = simulate(folder / "validation.bin", path, "held", 2, VALIDATION_SEED, 216)
            (output / f"validation-{i:02}.tsv").write_bytes(data)
            checkpoints[i] = metrics(rows)
            print(seed, i, checkpoints[i], flush=True)
        if i == 64:
            break
        stage = stage_at(i)
        scenarios = 1069 + 17449*i
        direction = (2*rng.integers(2, size=(DIRECTIONS, PARAMS))-1).astype("<f4")
        (w + SIGMA*np.stack((direction, -direction), axis=1)).astype("<f4").tofile(output / "population.bin")
        bank = folder / f"batch-{i:02}.bin"
        gradient, record = paired_gradient(bank, output, stage, scenarios, direction, SIGMA)
        state = adam_step(state, gradient, output, 1600)
        records.append(dict(step=i+1, **record))
    check_coverage(folder, records)
    # Only the final iterate has visited every reference. Validation selects among full passes.
    step = CHECKS[-1]
    result = dict(seed=seed, step=step, validation=checkpoints[step])
    walk.write_json(output / "training.json", dict(**result, checkpoints=checkpoints, updates=records))
    return result


def ablation(folder, model, bank):
    zero = folder / "zero.bin"
    zero.write_bytes(bytes(4*PARAMS))
    results = {}
    for name, network in (("trained", model), ("zero", zero)):
        rows, _ = simulate(bank, network, "held", 0, 32117, 24)
        results[name] = dict(falls=sum(int(r["fell"]) for r in rows),
                             median_velocity_error=float(np.median([float(r["velocity_mean"]) for r in rows])))
    walk.write_json(folder / "ablation.json", results)


def run(data, folder, workers):
    references(data, folder)
    training_banks(folder)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        runs = list(pool.map(lambda s: train(s, folder), SEEDS))
    selected = min(runs, key=lambda r: (rank(r["validation"]), r["seed"]))
    model = folder / f"seed-{selected['seed']}" / f"model-{selected['step']:02}.bin"
    weights = model.read_bytes()
    (folder / "joystick-mlp.bin").write_bytes(weights)
    walk.write_json(folder / "selection.json", dict(selected=selected, runs=runs,
                    sha256=hashlib.sha256(weights).hexdigest()))
    ablation(folder, model, folder / "validation.bin")
    results = {}
    for tag, policy in (("feedback", "feedback"), ("neural", model)):
        results[tag] = {}
        for seed in TEST_SEEDS:
            rows, raw = simulate(folder / "test.bin", policy, "held", 3, seed, 768)
            (folder / f"test-{tag}-{seed}.tsv").write_bytes(raw)
            results[tag][seed] = metrics(rows)
    walk.write_json(folder / "results.json", results)
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("straight_data", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=3)
    args = parser.parse_args()
    if args.output.resolve() in (args.straight_data.resolve()/s for s in ("", "data", "final", "confirmation")):
        parser.error("joystick fits need a separate directory")
    args.output.mkdir(parents=True, exist_ok=True)
    with (args.output / "writer.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(args.straight_data.resolve(), args.output.resolve(), args.workers)
