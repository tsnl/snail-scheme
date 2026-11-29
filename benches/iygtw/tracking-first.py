"""Compare tracking-first and interleaved training of the same playable joystick actor."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import fcntl
import importlib
from pathlib import Path
import subprocess

import numpy as np

game = importlib.import_module("neural-joystick")
terrain = importlib.import_module("terrain-joystick")
walk, study = game.walk, game.walk.study
ARMS = ("interleaved", "tracking-first")
GROUPS = (*ARMS, "reference-only")
HELD_COMMANDS = (193853, 394271)


def schedule(arm):
    # IDs 0–31 are complete-reference batches; 32–63 are independent game commands.
    # Spread the command batches evenly within each sixteen-update block.
    if arm == "reference-only":
        return list(range(32))
    order, ref, cmd = [], 0, 32
    for refs in ((8, 8, 8, 8) if arm == "interleaved" else (16, 8, 5, 3)):
        commands = 16-refs
        for t in range(16):
            if (t+1)*commands//16 == t*commands//16:
                order.append(ref)
                ref += 1
            else:
                order.append(cmd)
                cmd += 1
    assert sorted(order) == list(range(64))
    return order


def right_limb_ratios(record):
    points = np.frombuffer(record, "<i2", offset=8).reshape(32, 17, 3).astype(float)
    def length(start, end):
        return np.linalg.norm(points[:, end]-points[:, start], axis=1).mean()
    thigh = length(3, 4)
    leg = thigh + length(4, 5)
    return thigh/leg, (length(11, 12)+length(12, 13))/leg


def proportions(bank):
    records, _ = game.pack.corpus_splits(bank.read_bytes())
    samples = {"CMU": [], "Kimodo": []}
    size = game.pack.RECORD_BYTES
    for i, (subject, _) in enumerate(game.pack.recording_ids(records)):
        samples["CMU" if subject else "Kimodo"].append(right_limb_ratios(records[i*size:(i+1)*size]))
    results = {}
    for group, rows in samples.items():
        thigh, arm = zip(*rows, strict=True)
        results[group] = dict(takes=len(rows), thigh_over_leg=[min(thigh), max(thigh)],
                              arm_over_leg=[min(arm), max(arm)])
    return results


def check_confirmation(data):
    with (data / "data/clips.csv").open() as stream:
        original = list(csv.DictReader(stream))
    with (data / "confirmation-data/clips.csv").open() as stream:
        held = [r for r in csv.DictReader(stream) if r["split"] == "test"]
    if [int(r["index"])+1 for r in held] != walk.takes(data / "confirmation/test.bin", False):
        raise ValueError("confirmation bank disagrees with source recording IDs")
    for field in ("seed", "sha256"):
        ids = {r[field] for r in held}
        if len(held) != 128 or len(ids) != 128 or not ids.isdisjoint(r[field] for r in original):
            raise ValueError(f"confirmation recordings must have independent {field} values")


def prepare(data, folder):
    check_confirmation(data)
    ids = walk.takes(data / "final/fit.bin", True)
    if len(ids) != len(set(ids)) or len(ids) != 768:
        raise ValueError("expected one full recording per synthetic training reference")
    batches = np.random.default_rng(6907).permutation(ids).reshape(32, game.BATCH).tolist()
    refs = folder / "references"
    refs.mkdir(exist_ok=True)
    walk.batch_banks(data / "final", refs, batches)
    game.references(data, folder)
    game.training_banks(folder)
    walk.write_json(folder / "proportions.json", proportions(folder / "validation.bin"))
    walk.write_json(folder / "schedule.json", dict(batches=batches, orders={a: schedule(a) for a in GROUPS}))


def reference_rollout(bank, labels, model, mode):
    files = [bank.with_name(bank.name + s + ".bin") for s in ("", "-local", "-world")]
    return subprocess.check_output(["node", study.PROGRAM, *files, model, labels, "playable", str(mode), "pose-v1"])


def reference_trials(bank, labels, model, mode, copies=1):
    raw = reference_rollout(bank, labels, model, mode)
    rows = walk.trials(raw, walk.takes(bank.with_suffix(".bin"), mode == "train"), copies)
    if any(not 0 <= int(r["wrong_contacts"]) <= 2*int(r["frames"]) for r in rows):
        raise ValueError("invalid contact disagreement count")
    return rows, raw


def reference_cost(rows):
    costs = sorted(8*int(r["fell"]) + 6*(210-int(r["warmup_ticks"])-int(r["frames"]))/210
                   + float(r["pelvis_peak_m"]) + float(r["physical_ankle_peak_m"])
                   + 0.6*int(r["wrong_contacts"])/(2*max(1, int(r["frames"]))) for r in rows)
    return (np.mean(costs) + np.mean(costs[-(game.BATCH//4):])) / 2


def reference_gradient(bank, labels, population, directions):
    rows, _ = reference_trials(bank, labels, population, "train", 2*len(directions))
    values = np.array([reference_cost(rows[i:i+game.BATCH]) for i in range(0, len(rows), game.BATCH)])
    paired = values.reshape(-1, 2)
    slope = np.clip((paired[:, 0]-paired[:, 1])/(2*game.SIGMA), -12, 12)
    gradient = np.mean(slope[:, None]*directions, axis=0).astype("<f4")
    return gradient, dict(cost=float(values.mean()), trials=len(rows),
                          ticks=sum(int(r["warmup_ticks"])+max(0, int(r["frames"])-1) for r in rows))


def update(folder, run, labels, seed, batch, state):
    # The random search directions belong to the batch, so each arm gets the same probes.
    rng = np.random.default_rng([seed, batch, 100])
    directions = (2*rng.integers(2, size=(game.DIRECTIONS, game.PARAMS))-1).astype("<f4")
    shifts = game.SIGMA*np.stack((directions, -directions), axis=1)
    (state[1:1+game.PARAMS] + shifts).astype("<f4").tofile(run / "population.bin")
    if batch < 32:
        grad, log = reference_gradient(folder / f"references/batch-{batch:02}", labels,
                                       run / "population.bin", directions)
    else:
        i = 2*(batch-32)
        grad, log = game.paired_gradient(folder / f"batch-{i:02}.bin", run, 1 if i < 16 else 2,
                                         1069+17449*i, directions, game.SIGMA)
    return game.adam_step(state, grad, run, 1600), dict(batch=batch, **log)


def reference_summary(rows):
    result = walk.summary(rows)
    for key in ("joint_peak_m", "physical_ankle_peak_m", "pelvis_peak_m", "root_relative_peak_m"):
        result[key] = max(float(r[key]) for r in rows)
    frames = sum(int(r["frames"]) for r in rows)
    result["wrong_contact_fraction"] = sum(int(r["wrong_contacts"]) for r in rows)/(2*frames) if frames else None
    return result


def validate(data, folder, run, model):
    rows, raw = reference_trials(data / "final/validation", data / "final/contacts.bin", model, "held")
    (run / (model.stem+"-straight.tsv")).write_bytes(raw)
    game_rows, raw = game.simulate(folder / "validation.bin", model, "held", 2, 162239, 216)
    (run / (model.stem+"-commands.tsv")).write_bytes(raw)
    return dict(straight=reference_summary(rows), commands=game.metrics(game_rows))


def train(data, folder, arm, seed):
    run = folder / f"{arm}-{seed}"
    run.mkdir(exist_ok=True)
    state, logs, checks = game.initialize(seed), [], {}
    order = schedule(arm)
    for step, batch in enumerate(order, 1):
        state, log = update(folder, run, data / "final/contacts.bin", seed, batch, state)
        if state[0] != step or not np.isfinite(state).all():
            raise ValueError("invalid Adam state")
        logs.append(log)
        if step in (16, len(order)):
            model = run / f"model-{step}.bin"
            state[1:1+game.PARAMS].tofile(model)
            checks[step] = validate(data, folder, run, model)
            print(f"{arm} seed {seed}, update {step}, worst validation error {checks[step]['straight']['worst_m']:.3f} m",
                  flush=True)
    walk.write_json(run / "training.json", dict(updates=logs, validation=checks))
    return dict(arm=arm, seed=seed, validation=checks[len(order)])


def select(runs, arm):
    def rank(r):
        scores = r["validation"]
        return (*walk.selection_key(scores["straight"]), *game.rank(scores["commands"]), r["seed"])
    return min((r for r in runs if r["arm"] == arm), key=rank)


def review(data, folder, models, tables):
    selected = tables["tracking-first"]
    completed = [k for k, r in selected.items() if r["fell"] == "0"]
    ordinary = (completed or list(selected))[0]
    worst = max(selected, key=lambda k: study.error(selected[k]))
    control = tables["interleaved"]
    other = max(control, key=lambda k: study.error(control[k]))
    cases = dict(ordinary=selected[ordinary], worst=selected[worst], control=control[other])
    for take in {r["take"] for r in cases.values()}:
        for i, (name, model) in enumerate(models.items()):
            raw = reference_rollout(data / "final/test", data / "final/contacts.bin", model, take)
            path = folder / f"replay-{i:03}-{take}.tsv"
            path.write_bytes(raw)
            study.verify_replay(path, tables[name][take])
            frames = [r for r in terrain.parsed(raw) if r["joint"] == "0"]
            misses = sum(r["target_"+side] != r["body_"+side] for r in frames for side in ("right", "left"))
            if misses != int(tables[name][take]["wrong_contacts"]):
                raise ValueError("rendered foot contacts disagree with the scored trial")
    return cases


def command_review(folder, models, rows):
    ordinary = next((i for i, r in enumerate(rows["tracking-first"]) if r["fell"] == "0"), 0)
    cases = {"ordinary": ordinary}
    cases.update({a: max(range(len(rows[a])), key=lambda i: float(rows[a][i]["velocity_peak"])) for a in ARMS})
    descriptions = {}
    for key, i in cases.items():
        episode = rows["tracking-first"][i]
        seed, trial = episode["scenario_seed"], int(episode["id"])
        descriptions[key] = f"{trial} (seed {seed})"
        for arm in ARMS:
            raw = terrain.trace(folder / "test.bin", models[arm], "pose-v1", 3, seed, trial)
            frames = terrain.parsed(raw)[::17]
            peak = max(np.hypot(float(f["command_x"])-float(f["velocity_x"]),
                                float(f["command_z"])-float(f["velocity_z"])) for f in frames)
            if len(frames) != int(rows[arm][i]["steps"]) or abs(peak-float(rows[arm][i]["velocity_peak"])) > 1e-8:
                raise ValueError("replay differs from the held game trial")
            (folder / f"pose-{arm}-{key}.tsv").write_bytes(raw)
    titles = {a: f"Worst {a} velocity error" for a in ARMS}
    walk.write_json(folder / "review.json", dict(cases=descriptions, names=ARMS,
                                                 titles=dict(ordinary="First completed tracking-first trial", **titles)))


def test(data, folder, models):
    totals, tables, game_rows = {}, {}, {}
    for name, model in models.items():
        rows, raw = reference_trials(data / "final/test", data / "final/contacts.bin", model, "held")
        (folder / f"{name}-straight.tsv").write_bytes(raw)
        tables[name] = {r["take"]: r for r in rows}
        commands = terrain.evaluate(folder, folder / "test.bin", model, name, 3, HELD_COMMANDS, 768)
        game_rows[name] = commands
        confirm, raw = reference_trials(data / "confirmation/test", data / "confirmation/contacts.bin", model, "held")
        (folder / f"{name}-confirmation.tsv").write_bytes(raw)
        totals[name] = dict(straight=reference_summary(rows), confirmation=reference_summary(confirm),
                            commands=terrain.summary(commands))
    command_review(folder, models, game_rows)
    cases = review(data, folder, models, tables)
    titles = dict(ordinary="First completed tracking-first walk", worst="Worst tracking-first error",
                  control="Worst interleaved error")
    panels = [[i, name.capitalize()] for i, name in enumerate(models)]
    walk.write_json(folder / "results.json", dict(test=totals, panels=panels, titles=titles, review=cases,
                                                  contact_take=cases["worst"]["take"]))


def run(data, folder, workers):
    prepare(data, folder)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        jobs = [pool.submit(train, data, folder, arm, s) for arm in GROUPS for s in game.SEEDS]
        runs = [job.result() for job in jobs]
    winners = {a: select(runs, a)["seed"] for a in GROUPS}
    walk.write_json(folder / "selection.json", dict(winners=winners, runs=runs))
    models = {a: folder / f"{a}-{s}/model-{len(schedule(a))}.bin" for a, s in winners.items()}
    test(data, folder, dict(shipped=terrain.BASE, **models))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("data", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=6)
    args = parser.parse_args()
    data, output = args.data.resolve(), args.output.resolve()
    if output == data or data in output.parents or output in data.parents:
        parser.error("choose an output directory independent of the source dataset")
    output.mkdir(parents=True, exist_ok=True)
    with (output / "writer.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(data, output, args.workers)
