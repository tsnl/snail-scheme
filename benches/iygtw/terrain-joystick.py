"""Paired retraining of the playable walker with and without a local ground heightmap."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import fcntl
import hashlib
import importlib
import io
from pathlib import Path
import subprocess

import numpy as np

game = importlib.import_module("neural-joystick")
BASE = game.root / "src/apps/iygtw/walking/joystick-mlp.bin"
BASE_SHA = "d873fd4782014718d529f8741dd8df2b5d513d7da969ef9f62b79796c315758c"
CELLS, WIDTH, COUNT = 25, 47, 836
ARMS = ("lanes", "heightmap")
VALIDATION, HELD = (172039, 331999), (1734199, 2840993)
SIGMA, RATE = 0.006, 800  # Matched, smaller steps for refining a trained policy.


def starting_weights():
    raw = BASE.read_bytes()
    if hashlib.sha256(raw).hexdigest() != BASE_SHA:
        raise ValueError("expected the published two-probe starting policy")
    old = np.frombuffer(raw, "<f4")
    rows = old[:368].reshape(16, 23)
    hidden = np.column_stack((rows[:, :-1], np.zeros((16, CELLS), "<f4"), rows[:, -1]))
    return np.concatenate((hidden.ravel(), old[368:]))


def checkpoint(weights, arm):
    models = weights.reshape(-1, COUNT)
    if arm == "heightmap":
        return b"HMP1" + models.astype("<f4").tobytes()
    # A zero in every new input makes these 25 columns exactly dead. Strip them
    # for the existing fast inference path, including when replaying a map ablation.
    hidden = models[:, :768].reshape(-1, 16, WIDTH+1)
    lanes = np.concatenate((hidden[:, :, :22], hidden[:, :, -1:]), axis=2)
    return np.column_stack((lanes.reshape(-1, 368), models[:, 768:])).astype("<f4").tobytes()


def trace(bank, model, mode, stage, seed, trial):
    return subprocess.check_output(["node", game.simulator, "neural", bank, model, mode,
                                    str(stage), str(seed), str(trial)])


def parsed(data):
    return list(csv.DictReader(io.StringIO(data.decode()), delimiter="\t"))


def verify_start(folder, weights):
    initial = folder / "initial.bin"
    initial.write_bytes(checkpoint(weights, "heightmap"))
    if checkpoint(weights, "lanes") != BASE.read_bytes():
        raise ValueError("widening changed the existing network")
    bank = folder / "validation.bin"
    for stage in (0, 2):
        _, base = game.simulate(bank, BASE, "held", stage, 27109, 24)
        _, widened = game.simulate(bank, initial, "held", stage, 27109, 24)
        if widened != base:
            raise ValueError("zero-initialized terrain weights changed a physical rollout")
        sample = parsed(trace(bank, initial, "terrain", stage, 27109, 2))
        patch = np.array([[float(r[f"h{i}"]) for i in range(CELLS)] for r in sample])
        if (not np.isfinite(patch).all() or np.any(patch[:, 12] != 0)
                or np.abs(patch).max() > 3 or bool(patch.any()) != bool(stage)):
            raise ValueError("expected a bounded, pelvis-relative grid, zero throughout a level walk")


def evaluate(folder, bank, model, name, stage, seeds, count):
    complete = []
    for seed in seeds:
        rows, data = game.simulate(bank, model, "held", stage, seed, count)
        (folder / f"{name}-{seed}.tsv").write_bytes(data)
        complete.extend(dict(r, scenario_seed=seed) for r in rows)
    return complete


def summary(rows):
    result = game.metrics(rows)
    peak = max(rows, key=lambda r: float(r["velocity_peak"]))
    result["worst_case"] = {k: peak[k] for k in ("scenario_seed", "id", "patch", "clip", "fell", "steps")}
    result["by_patch"] = {p: game.metrics([r for r in rows if r["patch"] == p])
                          for p in sorted({r["patch"] for r in rows})}
    return result


def fit(folder, arm, seed, weights):
    out = folder / f"{arm}-{seed}"
    out.mkdir(exist_ok=True)
    rng = np.random.default_rng(seed+100)
    state = np.zeros(1+3*COUNT, "<f4")
    state[1:1+COUNT] = weights
    updates = []
    for i in range(64):
        direction = (2*rng.integers(2, size=(game.DIRECTIONS, COUNT))-1).astype("<f4")
        perturbed = state[1:1+COUNT] + SIGMA*np.stack((direction, -direction), axis=1)
        (out / "population.bin").write_bytes(checkpoint(perturbed, arm))
        gradient, record = game.paired_gradient(folder / f"batch-{i:02}.bin", out, game.stage_at(i),
                                                228011+17449*i, direction, SIGMA)
        state = game.adam_step(state, gradient, out, RATE)
        if state.size != 1+3*COUNT or state[0] != i+1 or not np.isfinite(state).all():
            raise ValueError("invalid terrain optimizer checkpoint")
        updates.append(dict(step=i+1, **record))
        if (i+1) % 16 == 0:
            print(arm, seed, "update", i+1, flush=True)
    game.check_coverage(folder, updates)
    model = out / "policy.bin"
    model.write_bytes(checkpoint(state[1:1+COUNT], arm))
    rows = evaluate(out, folder / "validation.bin", model, "validation", 2, VALIDATION, 216)
    result = dict(arm=arm, seed=seed, validation=summary(rows),
                  sha256=hashlib.sha256(model.read_bytes()).hexdigest())
    game.walk.write_json(out / "training.json", dict(**result, updates=updates))
    return result


def same_cases(a, b):
    fields = ("scenario_seed", "id", "clip", "patch", "kick_Ns", "reverse")
    return all(all(x[k] == y[k] for k in fields) for x, y in zip(a, b, strict=True))


def confirm(folder, runs, winners):
    bank = folder / "test.bin"
    models = {f"{r['arm']}-{r['seed']}": folder / f"{r['arm']}-{r['seed']}/policy.bin" for r in runs}
    dense = models[winners["heightmap"]].read_bytes()
    lesion = folder / "heightmap-masked.bin"
    lesion.write_bytes(checkpoint(np.frombuffer(dense, "<f4", offset=4), "lanes"))
    models.update(published=BASE, masked=lesion)
    tables = {name: evaluate(folder, bank, model, "test-"+name, 3, HELD, 768)
              for name, model in models.items()}
    if not all(same_cases(rows, tables["published"]) for rows in tables.values()):
        raise ValueError("held comparisons changed their physical scenarios")
    lanes, grid = (tables[winners[a]] for a in ARMS)
    paired = {f"{lf}-{gf}": sum((int(l["fell"]), int(g["fell"])) == (lf, gf)
                                 for l, g in zip(lanes, grid, strict=True))
              for lf in (0, 1) for gf in (0, 1)}
    game.walk.write_json(folder / "results.json", dict(winners=winners, paired_falls=paired,
                         runs={name: summary(rows) for name, rows in tables.items()}))
    return {a: models[winners[a]] for a in ARMS}, {a: tables[winners[a]] for a in ARMS}


def replays(folder, models, tables):
    grid, lanes = tables["heightmap"], tables["lanes"]
    completed = sorted((i for i, (g, l) in enumerate(zip(grid, lanes, strict=True))
                        if g["fell"] == l["fell"] == "0"), key=lambda i: float(grid[i]["marker_rms"]))
    cases = {"ordinary": completed[len(completed)//2]}
    for arm, rows in tables.items():
        cases[arm] = max(range(len(rows)), key=lambda i: float(rows[i]["velocity_peak"]))
    labels = {"ordinary": "Typical completed walk", "lanes": "Worst two-probe velocity error",
              "heightmap": "Worst heightmap velocity error"}
    review = {}
    for case, i in cases.items():
        seed, trial = grid[i]["scenario_seed"], int(grid[i]["id"])
        place = {"3": "Mill Bridge", "4": "Foxglove Farm", "5": "High Meadow"}[grid[i]["patch"]]
        review[case] = f"{trial} ({place}, seed {seed})"
        for arm, model in models.items():
            raw = trace(folder / "test.bin", model, "pose-v1", 3, seed, trial)
            joints = parsed(raw)
            frames = joints[::17]
            peak = max(np.hypot(float(f["command_x"])-float(f["velocity_x"]),
                                float(f["command_z"])-float(f["velocity_z"])) for f in frames)
            r = tables[arm][i]
            if len(joints) != 17*int(r["steps"]) or abs(peak-float(r["velocity_peak"])) > 1e-8:
                raise ValueError("rendered motion differs from evaluation")
            (folder / f"pose-{arm}-{case}.tsv").write_bytes(raw)
        samples = trace(folder / "test.bin", models["heightmap"], "terrain", 3, seed, trial)
        if len(parsed(samples)) != int(grid[i]["steps"]):
            raise ValueError("heightmap observations and physical ticks differ")
        (folder / f"terrain-{case}.tsv").write_bytes(samples)
    game.walk.write_json(folder / "review.json", dict(cases=review, names=ARMS, titles=labels))


def run(data, folder, workers):
    game.references(data, folder)
    game.training_banks(folder)
    weights = starting_weights()
    verify_start(folder, weights)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futures = [pool.submit(fit, folder, arm, seed, weights) for seed in game.SEEDS for arm in ARMS]
        runs = [f.result() for f in futures]
    winners = {}
    for arm in ARMS:
        best = min((r for r in runs if r["arm"] == arm), key=lambda r: (game.rank(r["validation"]), r["seed"]))
        winners[arm] = f"{arm}-{best['seed']}"
    game.walk.write_json(folder / "selection.json", dict(base=BASE_SHA, runs=runs, winners=winners))
    print("Validation selection", winners, flush=True)
    models, tables = confirm(folder, runs, winners)
    replays(folder, models, tables)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("straight_data", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=6)
    args = parser.parse_args()
    folder = args.output.resolve()
    if folder in (args.straight_data.resolve()/s for s in ("", "data", "final", "confirmation")):
        parser.error("use a separate terrain experiment directory")
    folder.mkdir(parents=True, exist_ok=True)
    with (folder / "writer.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(args.straight_data.resolve(), folder, args.workers)
