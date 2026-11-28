"""Compare walking losses on matched gain candidates, then replay held-out extremes."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import fcntl
import json
import math
from pathlib import Path
import statistics
import struct
import subprocess

import overnight as study
from overnight import worst_percent


# All fitting and selection use the training split and patches 0–2 plus level ground.
CANDIDATES = 129
FIT_SEED, SELECT_SEED = 48013, 71339
PUBLISHED = (15173, 31883, 57131)
FRESH = (84377, 96167)
CONFIRMATION = (28687, 99721)


def radical_inverse(i, base):
    value, place = 0.0, 1.0
    while i:
        i, digit = divmod(i, base)
        place /= base
        value += digit * place
    return value


def offsets(candidate):
    if candidate == 0:
        return [0.0] * 4
    return [0.55 * (2 * radical_inverse(candidate, base) - 1) for base in (2, 3, 5, 7)]


def gain_file(output, candidate):
    return output / "candidates" / f"{candidate:03}.bin"


def bake(output, base, candidate):
    # The blind response reads column zero of each row. Baking through the game
    # code preserves its gain groups, clamps and the actual 32-bit weight file.
    values = [v for offset in offsets(candidate) for v in (offset, 0, 0, 0, 0)]
    path = gain_file(output, candidate)
    response = path.with_suffix(".response")
    response.write_bytes(struct.pack("<20f", *values))
    subprocess.run(study.trainer(study.CMU, "blind", "bake", response, path, base=base),
                   cwd=study.ROOT, check=True, stdout=subprocess.DEVNULL)
    if path.stat().st_size != 48 or (candidate == 0 and path.read_bytes() != base.read_bytes()):
        raise ValueError(f"invalid starting gains for candidate {candidate}")


def table(command, path, count):
    """Only publish a complete trial table after a successful simulator exit."""
    tmp = path.with_suffix(".part")
    study.run_log(command, tmp)
    with tmp.open() as stream:
        rows = list(csv.DictReader(stream, delimiter="\t"))
    if len(rows) != count:
        raise ValueError(f"expected {count} trials at {tmp}, found {len(rows)}")
    tmp.replace(path)
    return rows


def score_candidate(output, corpus, response, candidate, seed, pairs):
    command = study.trainer(corpus, "conditioned", "risk-training", response, seed, pairs,
                            base=gain_file(output, candidate))
    rows = table(command, output / f"train-{seed}-{candidate:03}.tsv", 2 * pairs)
    rewards = [float(r["reward"]) for r in rows]
    losses = [float(r["loss"]) for r in rows]
    peaks = [float(r["peak_velocity_m/s"]) for r in rows]
    markers = [float(r["marker_RMS_m"]) for r in rows]
    falls = sum(int(r["fell"]) for r in rows)
    if not all(math.isfinite(v) for v in rewards + losses + peaks + markers):
        raise ValueError("non-finite training episode")
    return dict(id=candidate, legacy=0.75 * statistics.mean(rewards) + 0.25 * min(rewards),
                tail_return=-worst_percent([-r for r in rewards], 10),
                mean_loss=statistics.mean(losses), cvar=worst_percent(losses, 10),
                max_peak=max(peaks), tail_peak=worst_percent(peaks, 5),
                falls=falls, fallen_ticks=falls + sum(240 - int(r["upright_ticks/240"]) for r in rows),
                tail_marker=worst_percent(markers, 5))


def ranks(scores):
    baseline = next(r for r in scores if r["id"] == 0)
    # An early fall censors subsequent measured peaks. Constrain both the number
    # of falls and time lost, plus the upper tail of reference-marker errors.
    eligible = [r for r in scores if all(r[k] <= baseline[k] for k in ("falls", "fallen_ticks", "tail_marker"))]
    return {"legacy": sorted(scores, key=lambda r: (-r["legacy"], r["id"])),
            "tail-return": sorted(scores, key=lambda r: (-r["tail_return"], r["id"])),
            "mean-loss": sorted(scores, key=lambda r: (r["mean_loss"], r["id"])),
            "cvar": sorted(scores, key=lambda r: (r["cvar"], r["id"])),
            "minimax": sorted(eligible, key=lambda r: (r["max_peak"], r["tail_peak"], r["id"])),
            "tail-peak": sorted(eligible, key=lambda r: (r["tail_peak"], r["max_peak"], r["id"]))}


def select(pool, output, corpus, base, response):
    (output / "candidates").mkdir(exist_ok=True)
    ids = range(CANDIDATES)
    list(pool.map(lambda i: bake(output, base, i), ids))
    def measure(ids, seed, pairs):
        return list(pool.map(lambda i: score_candidate(output, corpus, response, i, seed, pairs), ids))
    fit = measure(ids, FIT_SEED, 128)
    finalists = {0}
    for order in ranks(fit).values():
        finalists.update(r["id"] for r in order[:8])
    validation = measure(sorted(finalists), SELECT_SEED, 512)
    winners = {name: order[0]["id"] for name, order in ranks(validation).items()}
    study.save(output / "selection.json", dict(fit=fit, selection=validation, winners=winners))
    return {"published": 0, **winners}


def read_trials(path):
    with path.open() as stream:
        return list(csv.DictReader(stream, delimiter="\t"))


def bundle_hashes(directory):
    return {p.relative_to(directory).as_posix(): study.sha(p) for p in sorted(directory.rglob("*")) if p.is_file()}


def evaluate_seed(output, inputs, policy, candidate, corpus_name, corpus, seed, family):
    tag = f"{policy}-{corpus_name}-{family}-{seed}"
    command = study.trainer(corpus, "conditioned", "risk-eval", inputs["response"], seed, family,
                            base=gain_file(output, candidate))
    with corpus.open("rb") as stream:
        magic, _, clips, _, _ = struct.unpack("<4s4H", stream.read(12))
    if magic != b"WCR1":
        raise ValueError(f"invalid reference corpus {corpus}")
    rows = table(command, output / (tag + ".tsv"), 9 * clips * 3 * 3)
    prior = inputs["paired"] / f"conditioned-{corpus_name}-{seed}.tsv"
    if policy == "published" and seed in PUBLISHED and family == "turn" and prior.is_file():
        for old, new in zip(read_trials(prior), rows, strict=True):
            if any(new[key] != value for key, value in old.items()):
                raise ValueError(f"published trial changed in {tag}")
    shapes = list(dict.fromkeys(r["shape"] for r in rows))
    keys = {(r["shape"], r["subject/take"], r["patch"], r["impulse_Ns"]) for r in rows}
    if len(shapes) != 9 or len(keys) != len(rows):
        raise ValueError(f"missing or duplicate scenarios in {tag}")
    for r in rows:
        r.update(corpus=corpus_name, command_seed=seed, shape_index=shapes.index(r["shape"]))
        if not all(math.isfinite(float(r[k])) for k in
                   ("velocity_error_m/s", "marker_RMS_m", "peak_velocity_m/s", "peak_marker_m", "loss")):
            raise ValueError(f"nonfinite measurement in {tag}")
    return rows


def worst_case(rows, column):
    # The scenario identifiers break equal scores independently of task completion order.
    return min(rows, key=lambda r: (-float(r[column]), r["corpus"], r["command_seed"],
                                    r["shape_index"], r["subject/take"], int(r["patch"]), float(r["impulse_Ns"])))


def summarize(rows):
    errors = [float(r["velocity_error_m/s"]) for r in rows]
    return dict(trials=len(rows), falls=sum(int(r["fell"]) for r in rows),
                last_tick_falls=sum(r["fell"] == "1" and int(r["upright_ticks/240"]) == 240 for r in rows),
                shortest_ticks=min(int(r["upright_ticks/240"]) for r in rows),
                worst_episode_m_s=max(errors), worst_5pct_episode_m_s=worst_percent(errors, 5),
                worst_tick_m_s=max(float(r["peak_velocity_m/s"]) for r in rows),
                worst_5pct_peak_m_s=worst_percent([float(r["peak_velocity_m/s"]) for r in rows], 5),
                worst_tick_marker_m=max(float(r["peak_marker_m"]) for r in rows),
                worst_5pct_episode_marker_m=worst_percent([float(r["marker_RMS_m"]) for r in rows], 5),
                worst_10pct_loss=worst_percent([float(r["loss"]) for r in rows], 10))


def verify_trace(trace, row):
    speeds, markers, costs = [], [], []
    for tick, r in enumerate(trace, start=1):
        if int(r["tick"]) != tick:
            raise ValueError("missing control tick")
        dx = float(r["velocity_x"]) - float(r["command_x"])
        dz = float(r["velocity_z"]) - float(r["command_z"])
        speed, marker = math.sqrt(dx * dx + dz * dz), float(r["marker_RMS_m"])
        speeds.append(speed)
        markers.append(marker)
        if r["upright"] == "0" and tick != len(trace):
            raise ValueError("control trace continues after a fall")
        costs.append(2.0 if r["upright"] == "0" else 0.5 * (speed / (speed + .30) + marker / (marker + .10)))
    missing = 240 - len(speeds)
    fell = not trace or trace[-1]["upright"] == "0"
    costs.extend([2.0] * missing)
    checks = {"velocity_error_m/s": (sum(speeds) + 1.6 * missing) / 240,
              "peak_velocity_m/s": max(speeds, default=-1), "peak_marker_m": max(markers, default=-1),
              "marker_RMS_m": math.sqrt(sum(x*x for x in markers) / max(1, len(markers))),
              "loss": 0.5 * (statistics.mean(costs) + max(costs))}
    for field, measured in checks.items():
        if not math.isclose(measured, float(row[field]), rel_tol=2e-12, abs_tol=2e-12):
            raise ValueError(f"replay changed {field}: {measured} versus {row[field]}")
    for values, field in ((speeds, "velocity_tick"), (markers, "marker_tick")):
        if (values.index(max(values)) + 1 if values else 0) != int(row[field]):
            raise ValueError(f"replay changed {field}")
    if (not fell and missing) or fell != bool(int(row["fell"])):
        raise ValueError("replay changed the fall outcome")


def witness(output, inputs, name, candidate, family, row):
    cmd = study.trainer(inputs["corpora"][row["corpus"]], "conditioned", "risk-replay",
                        inputs["response"], family, row["shape_index"], row["subject/take"],
                        row["patch"], row["scenario_seed"], int(float(row["impulse_Ns"])),
                        base=gain_file(output, candidate))
    path = output / (name + ".tsv")
    trace = table(cmd, path, int(row["upright_ticks/240"]))
    verify_trace(trace, row)
    return dict(row, trace=path.name, sha256=study.sha(path))


def evaluate(pool, output, inputs, winners):
    suites = (("published-turn", "turn", PUBLISHED), ("fresh-turn", "turn", FRESH),
              ("fresh-reverse", "reverse", FRESH), ("confirmation-turn", "turn", CONFIRMATION),
              ("confirmation-reverse", "reverse", CONFIRMATION))
    results, evaluated = {}, {}
    for policy, candidate in winners.items():
        if candidate in evaluated:
            for suite, _, _ in suites:
                results[f"{policy}/{suite}"] = results[f"{evaluated[candidate]}/{suite}"]
            continue
        evaluated[candidate] = policy
        for suite, family, seeds in suites:
            jobs = [pool.submit(evaluate_seed, output, inputs, policy, candidate, name, path, seed, family)
                    for name, path in inputs["corpora"].items() for seed in seeds]
            rows = [r for job in jobs for r in job.result()]
            totals = summarize(rows)
            cases = {label: witness(output, inputs, f"{policy}-{suite}-worst-{label}", candidate, family,
                                    worst_case(rows, field))
                     for label, field in (("episode", "velocity_error_m/s"), ("tick", "peak_velocity_m/s"),
                                          ("marker", "peak_marker_m"), ("loss", "loss"))}
            patches = {p: summarize([r for r in rows if r["patch"] == p]) for p in ("3", "4", "5")}
            files = [f"{policy}-{name}-{family}-{seed}.tsv" for name in inputs["corpora"] for seed in seeds]
            results[f"{policy}/{suite}"] = dict(totals, cases=cases, patches=patches, files=files)
            print(f"{policy} {suite}: {totals['trials']} trials, max episode {totals['worst_episode_m_s']:.3f}, "
                  f"max tick {totals['worst_tick_m_s']:.3f} m/s, {totals['falls']} falls", flush=True)
    return results


def run(args):
    data, output = args.overnight.resolve(), args.output.resolve()
    paired, train = data / "paired-32768", data / "study/mixed-32768"
    base, response = paired / "generalist.bin", paired / "conditioned-0.bin"
    corpora = {"cmu": study.CMU, "transfer": data / "transfer.bin", "synthetic": train / "synthetic-test.bin"}
    if args.bandai:
        corpora["bandai-test"] = args.bandai.resolve()
    manifest = json.loads((study.HERE / "kimodo/overnight-manifest.json").read_text())
    for path, key in ((base, "common_sha256"), (response, "response_sha256"), (train / "mixed.bin", "mixed_sha256"),
                      (study.CMU, "cmu_sha256"), (corpora["transfer"], "transfer_sha256"),
                      (corpora["synthetic"], "synthetic_test_sha256")):
        if study.sha(path) != manifest[key]:
            raise ValueError(f"{path} differs from the published walking experiment")
    output.mkdir(parents=True, exist_ok=True)
    with (output / "writer.lock").open("a+") as lock, ThreadPoolExecutor(max_workers=args.workers) as pool:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        recipe = dict(script=study.sha(Path(__file__)), study=study.sha(Path(study.__file__)),
                      bundle=bundle_hashes(study.TRAINER), node=subprocess.check_output(["node", "--version"], text=True).strip(),
                      candidates=CANDIDATES, fit_seed=FIT_SEED, selection_seed=SELECT_SEED,
                      common=study.sha(base), response=study.sha(response), mixed=study.sha(train / "mixed.bin"),
                      test={name: study.sha(path) for name, path in corpora.items()})
        study.record(output / "recipe.json", recipe)
        study.TRAINER = study.pin_bundle(study.TRAINER, output / "trainer")
        if bundle_hashes(study.TRAINER) != recipe["bundle"]:
            raise ValueError("pinned simulator differs from this recipe")
        winners = select(pool, output, train / "mixed.bin", base, response)
        print("Selected on training terrain:", winners, flush=True)
        results = evaluate(pool, output, dict(corpora=corpora, response=response, paired=paired), winners)
        study.save(output / "results.json", dict(candidates=winners, measurements=results))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("overnight", type=Path, help="completed 32,768-source walking experiment")
    parser.add_argument("output", type=Path)
    parser.add_argument("--bandai", type=Path, help="also evaluate the separate Bandai Namco test corpus")
    parser.add_argument("--workers", type=int, default=2)
    args = parser.parse_args()
    if args.workers < 1:
        parser.error("positive worker count required")
    run(args)
