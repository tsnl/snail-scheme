"""Compare easy-to-hard and shuffled contact-gap batches in the game's walking simulator."""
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

study = importlib.import_module("straight-study")
pack = study.pack
OPTIMIZER = study.ROOT / "build/benches/iygtw/residual-adam/main.mjs"
SEEDS = (19, 43, 97)
BATCH, DIRECTIONS, SIGMA, WEIGHTS = 16, 6, 0.06, 122
CHECKPOINTS = (0, 16, 32, 48, 56)


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")


def takes(bank, training):
    records = pack.corpus_splits(bank.read_bytes())[0 if training else 1]
    return [i for _, i in pack.recording_ids(records)]


def contact_gap(labels, take):
    """Longest consecutive and total frames with neither sole labelled as planted."""
    start = study.CONTACT_BYTES * take + 2
    ages = np.frombuffer(labels, np.uint8, 2 * study.FRAMES, start).reshape(-1, 2)
    longest = length = count = 0
    for airborne in np.all(ages > 0, axis=1):
        length = length + 1 if airborne else 0
        longest = max(longest, length)
        count += int(airborne)
    return longest, count


def schedules(source, output):
    ids = takes(source / "fit.bin", True)
    if len(ids) != 768 or len(set(ids)) != 768:
        raise ValueError("expected 768 distinct fit walks")
    labels = (source / "contacts.bin").read_bytes()
    gaps = {i: contact_gap(labels, i) for i in ids}
    plan = batch_plan(ids, gaps)
    write_json(output / "schedules.json", plan)
    return plan["batches"], {tag: plan[tag] for tag in ("staged", "shuffled")}


def batch_plan(ids, gaps):
    rng = np.random.default_rng(2603)
    ordered = sorted(rng.permutation(ids).tolist(), key=gaps.__getitem__)
    batches, tier_ranges = [], []
    for tier in range(3):
        group = ordered[tier*256:(tier+1)*256]
        tier_ranges.append([list(gaps[group[0]]), list(gaps[group[-1]])])
        batches.extend(rng.permutation(group).reshape(-1, BATCH).tolist())
    batches.extend(rng.permutation(ids)[:8*BATCH].reshape(-1, BATCH).tolist())
    staged = list(range(56))
    shuffled = rng.permutation(48).tolist() + staged[48:]
    return dict(batches=batches, staged=staged, shuffled=shuffled, tier_gap_ranges=tier_ranges)


def batch_banks(source, output, batches):
    """Preserve all five full-clip windows and the format's required held-out placeholder."""
    ids = takes(source / "fit.bin", True)
    slots = {take: i for i, take in enumerate(ids)}
    for suffix, windows in (("", 1), ("-local", 5), ("-world", 5)):
        train, dummy = pack.corpus_splits((source / f"fit{suffix}.bin").read_bytes())
        stride = windows * pack.RECORD_BYTES
        if len(train) != len(ids)*stride or len(dummy) != stride:
            raise ValueError("unexpected size for full-clip training windows")
        for i, batch in enumerate(batches):
            content = b"".join(train[slots[t]*stride:(slots[t]+1)*stride] for t in batch)
            (output / f"batch-{i:02}{suffix}.bin").write_bytes(pack.packed_corpus(content, dummy))


def rollout(bank, contacts, model, mode):
    paths = [bank.with_name(bank.name + suffix + ".bin") for suffix in ("", "-local", "-world")]
    return subprocess.check_output(["node", study.PROGRAM, *paths, model, contacts, "residual", str(mode), "pose-v1"])


def trials(data, ids, count=1):
    rows = list(csv.DictReader(io.StringIO(data.decode()), delimiter="\t"))
    if [int(r["take"]) for r in rows] != ids * count:
        raise ValueError("the simulator did not evaluate the exact requested batch in order")
    for r in rows:
        study.check_trial(r)
    return rows


def summary(rows):
    peaks = sorted((study.error(r) for r in rows), reverse=True)
    return dict(falls=sum(int(r["fell"]) for r in rows),
                lost=sum(210 - int(r["warmup_ticks"]) - int(r["frames"]) for r in rows),
                worst_m=peaks[0], worst_decile_m=study.worst_percent(peaks, 10),
                median_rms_m=float(np.median([float(r["joint_rms_m"]) for r in rows])))


def objective(rows):
    """Mean and worst-quarter cost. A fall incurs both a fixed and a duration penalty."""
    costs = sorted(4*int(r["fell"]) + 4*(210-int(r["frames"])-int(r["warmup_ticks"]))/150
                   + study.error(r) + 0.2*float(r["joint_rms_m"]) for r in rows)
    return 0.5*(np.mean(costs) + np.mean(costs[-(BATCH//4):]))


def initial_state(rng):
    state = np.zeros(1 + 3*WEIGHTS, dtype="<f4")
    hidden = state[1:105].reshape(8, 13)
    hidden[:, :12] = rng.uniform(-np.sqrt(6/20), np.sqrt(6/20), (8, 12))
    return state


def evaluate(source, split, model, dest):
    data = rollout(source / split, source / "contacts.bin", model, "held")
    rows = trials(data, takes(source / (split + ".bin"), False))
    dest.write_bytes(data)
    return summary(rows), rows


def gradient_step(folder, weights, directions, bank, contacts, batch):
    shifts = SIGMA * np.stack((directions, -directions), axis=1)
    population = (weights + shifts).astype("<f4")
    population.tofile(folder / "population.bin")
    rows = trials(rollout(bank, contacts, folder / "population.bin", "train"), batch, 2*DIRECTIONS)
    costs = np.array([objective(rows[i:i+BATCH]) for i in range(0, len(rows), BATCH)]).reshape(-1, 2)
    slope = np.clip((costs[:, 0] - costs[:, 1]) / (2*SIGMA), -10.0, 10.0)
    gradient = np.mean(slope[:, None] * directions, axis=0)
    gradient.astype("<f4").tofile(folder / "gradient.bin")
    subprocess.run(["node", OPTIMIZER, folder / "state.bin", folder / "gradient.bin",
                    folder / "next.bin"], check=True)
    return dict(attempts=len(rows), frames=sum(int(r["frames"]) for r in rows),
                warmup_ticks=sum(int(r["warmup_ticks"]) for r in rows),
                falls=sum(int(r["fell"]) for r in rows), mean_search_cost=float(costs.mean()))


def selection_key(summary):
    return tuple(summary[k] for k in ("falls", "lost", "worst_m", "worst_decile_m"))


def train(seed, schedule, order, batches, source, output):
    folder = output / f"{schedule}-{seed}"
    folder.mkdir(exist_ok=True)
    rng = np.random.default_rng(seed)
    state = initial_state(rng)
    checks, updates = {}, []
    for step in range(len(order)+1):
        if state.size != 1+3*WEIGHTS or state[0] != step or not np.isfinite(state).all():
            raise ValueError("invalid tensor Adam state")
        weights = state[1:1+WEIGHTS]
        if step in CHECKPOINTS:
            model = folder / f"model-{step:02}.bin"
            weights.tofile(model)
            table = folder / f"validation-{step:02}.tsv"
            checks[step], _ = evaluate(source, "validation", model, table)
            if step == 0 and table.read_bytes() != (source / "validation-held-258.tsv").read_bytes():
                raise ValueError("the untrained network must reproduce continuous-support tracking exactly")
            print(schedule, seed, step, checks[step], flush=True)
        if step == len(order):
            break
        directions = (2*rng.integers(2, size=(DIRECTIONS, WEIGHTS))-1).astype("<f4")
        state.tofile(folder / "state.bin")
        i = order[step]
        update = gradient_step(folder, weights, directions, output / f"batch-{i:02}",
                               source / "contacts.bin", batches[i])
        updates.append(dict(step=step+1, batch=i, **update))
        state = np.fromfile(folder / "next.bin", dtype="<f4")
    selected = min(checks, key=lambda i: (selection_key(checks[i]), i))
    result = dict(seed=seed, schedule=schedule, selected_step=selected, validation=checks[selected],
                  checkpoints=checks)
    write_json(folder / "training.json", dict(**result, updates=updates))
    return result


def check_splits(source, confirmation):
    groups = [set(takes(source / (s + ".bin"), s == "fit")) for s in ("fit", "validation", "test")]
    groups.append(set(takes(confirmation / "test.bin", False)))
    if [len(g) for g in groups] != [768, 128, 128, 128] or len(set.union(*groups)) != sum(map(len, groups)):
        raise ValueError("fit, validation and both evaluation cohorts must be distinct")
    with (source / "clips.csv").open() as a, (confirmation / "clips.csv").open() as b:
        rows = list(csv.DictReader(a)) + list(csv.DictReader(b))
    for field in ("seed", "sha256"):
        if len({r[field] for r in rows}) != len(rows):
            raise ValueError(f"the source cohorts overlap on {field}")


def seed_evaluations(fitted, source, confirmation, output):
    """Score the frozen choice and the equal-budget final iterate for each training seed."""
    rows = []
    for run in fitted:
        tag, seed = run["schedule"], run["seed"]
        folder = output / f"{tag}-{seed}"
        for step in sorted({run["selected_step"], CHECKPOINTS[-1]}):
            model = folder / f"model-{step:02}.bin"
            row = dict(seed=seed, schedule=tag, step=step, selected=step == run["selected_step"])
            for key, cohort in (("test", source), ("confirmation", confirmation)):
                row[key], _ = evaluate(cohort, "test", model, folder / f"{key}-{step:02}.tsv")
            rows.append(row)
    return rows


def compare(data, output, workers):
    source, confirmation = data / "final", data / "confirmation"
    check_splits(source, confirmation)
    batches, orders = schedules(source, output)
    batch_banks(source, output, batches)
    with ThreadPoolExecutor(max_workers=workers) as pool:
        runs = [pool.submit(train, seed, tag, order, batches, source, output)
                for seed in SEEDS for tag, order in orders.items()]
        fitted = [r.result() for r in runs]
    winners = {tag: min((r for r in fitted if r["schedule"] == tag),
                        key=lambda r: (selection_key(r["validation"]), r["seed"])) for tag in orders}
    write_json(output / "selection.json", dict(runs=fitted, winners=winners))
    models = {"base": output / "staged-19/model-00.bin"}
    models.update({tag: output / f"{tag}-{r['seed']}" / f"model-{r['selected_step']:02}.bin"
                   for tag, r in winners.items()})
    results, tables = {}, {}
    for tag, model in models.items():
        results[tag] = {"weights_sha256": hashlib.sha256(model.read_bytes()).hexdigest()}
        for label, cohort in (("test", source), ("confirmation", confirmation)):
            table = output / f"{label}-{tag}.tsv"
            measure, rows = evaluate(cohort, "test", model, table)
            if tag == "base" and table.read_bytes() != (cohort / "test-held-258.tsv").read_bytes():
                raise ValueError("the evaluation baseline changed")
            results[tag][label] = measure
            if label == "confirmation":
                tables[tag] = {r["take"]: r for r in rows}
    per_seed = seed_evaluations(fitted, source, confirmation, output)
    write_review(confirmation, output, models, tables, dict(results=results, per_seed=per_seed))
    print(json.dumps(results, indent=2), flush=True)


def write_review(cohort, output, models, tables, result):
    failed = any(int(r["fell"]) for r in tables["staged"].values())
    titles = dict(typical="Median staged walk", worst="Largest staged error", shuffled="Largest shuffled error",
                  fall="Earliest staged termination" if failed else "Largest shuffled error")
    write_json(output / "results.json", dict(**result, review=replays(cohort, output, models, tables),
               panels=list(enumerate(("Contact-aware", "Staged", "Shuffled"))), titles=titles))


def replays(cohort, output, models, tables):
    staged = list(tables["staged"].values())
    typical = sorted(staged, key=lambda r: (float(r["joint_rms_m"]), int(r["take"])))
    failed = [r for r in staged if int(r["fell"])]
    def peak(rows):
        return max(rows, key=lambda r: (study.error(r), -int(r["take"])))
    cases = dict(typical=typical[(len(typical)-1)//2], worst=peak(staged),
                 fall=min(failed, key=lambda r: (int(r["frames"]), int(r["take"])))
                 if failed else peak(tables["shuffled"].values()))
    if failed:
        cases["fall"] = dict(cases["fall"], focus_frame=max(0, int(cases["fall"]["frames"])-1))
        cases["shuffled"] = peak(tables["shuffled"].values())
    for take in {r["take"] for r in cases.values()}:
        for i, tag in enumerate(("base", "staged", "shuffled")):
            path = output / f"replay-{i:03}-{take}.tsv"
            path.write_bytes(rollout(cohort / "test", cohort / "contacts.bin", models[tag], take))
            study.verify_replay(path, tables[tag][take])
    return cases


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("straight_data", type=Path, help="output of kimodo/reproduce-straight.sh")
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=6)
    args = parser.parse_args()
    if args.output.resolve() in (args.straight_data.resolve()/s for s in ("", "data", "final", "confirmation")):
        parser.error("training outputs need a separate directory")
    args.output.mkdir(parents=True, exist_ok=True)
    with (args.output / "writer.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        compare(args.straight_data.resolve(), args.output.resolve(), args.workers)
