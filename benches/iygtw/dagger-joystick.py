"""Label neural-policy states with feedback actions, then score frozen policies on new commands."""
import argparse
import csv
import fcntl
import hashlib
import importlib
import io
import json
from pathlib import Path
import subprocess

import numpy as np

game = importlib.import_module("neural-joystick")
walk = game.walk
FRESH_SEEDS = (901303, 1152787)


def examples(model, bank, seed, folder, round_id):
    raw = subprocess.check_output(["node", game.simulator, "neural", bank, model,
                                   "labels", "2", str(seed), "72"])
    data = np.loadtxt(io.BytesIO(raw), dtype="<f4")
    if data.ndim != 2 or data.shape[1] != game.INPUTS + 5 or not np.isfinite(data).all():
        raise ValueError("expected inputs, activity and four labelled actions at every live tick")
    np.save(folder / f"examples-{round_id}.npy", data, allow_pickle=False)
    return data


def imitation_gradient(weights, samples):
    x, gate, target = samples[:, :22], samples[:, 22:23], np.clip(samples[:, 23:], -1, 1)
    first, last = weights[:368].reshape(16, 23), weights[368:].reshape(4, 17)
    hidden = np.tanh(x @ first[:, :-1].T + first[:, -1])
    action = np.tanh(hidden @ last[:, :-1].T + last[:, -1])
    residual = gate*action-target
    output_grad = 2*residual*gate*(1-action**2)/residual.size
    hidden_grad = (output_grad @ last[:, :-1])*(1-hidden**2)
    dw = np.column_stack((hidden_grad.T @ x, hidden_grad.sum(axis=0)))
    dv = np.column_stack((output_grad.T @ hidden, output_grad.sum(axis=0)))
    return np.concatenate((dw.ravel(), dv.ravel())).astype("<f4")


def refit(state, data, rng, folder):
    for _ in range(96):
        batch = data[rng.integers(len(data), size=512)]
        gradient = imitation_gradient(state[1:1+game.PARAMS], batch)
        gradient.tofile(folder / "gradient.bin")
        state.tofile(folder / "state.bin")
        subprocess.run(["node", walk.OPTIMIZER, folder / "state.bin", folder / "gradient.bin",
                        folder / "next.bin", "1000"], check=True)
        state = np.fromfile(folder / "next.bin", "<f4")
        if not np.isfinite(state).all():
            raise ValueError("nonfinite imitation update")
    return state


def aggregate(rl, folder):
    model = rl / "joystick-mlp.bin"
    initial = model.read_bytes()
    if hashlib.sha256(initial).hexdigest() != json.loads((rl / "selection.json").read_text())["sha256"]:
        raise ValueError("reward-trained seed checkpoint changed")
    state = np.zeros(1+3*game.PARAMS, dtype="<f4")
    state[1:1+game.PARAMS] = np.frombuffer(initial, "<f4")
    bank = rl / "validation.bin"
    rng, data, scores = np.random.default_rng(14213), [], {}
    for i in range(4):
        model = folder / f"round-{i}.bin"
        state[1:1+game.PARAMS].tofile(model)
        rows, raw = game.simulate(bank, model, "held", 2, game.VALIDATION_SEED, 216)
        (folder / f"validation-{i}.tsv").write_bytes(raw)
        scores[i] = game.metrics(rows)
        print(i, scores[i], flush=True)
        if i < 3:
            data.append(examples(model, bank, 18013+i*9137, folder, i))
            state = refit(state, np.concatenate(data), rng, folder)
    chosen = min(scores, key=lambda i: (game.rank(scores[i]), i))
    model = folder / "joystick-mlp.bin"
    model.write_bytes((folder / f"round-{chosen}.bin").read_bytes())
    walk.write_json(folder / "selection.json", dict(chosen=chosen, validation=scores,
                    labelled_ticks=list(map(len, data)), sha256=hashlib.sha256(model.read_bytes()).hexdigest()))
    return model


def confirm(rl, prospective, folder, model):
    real = (game.root / "src/apps/iygtw/walking/corpus.bin").read_bytes()
    _, real_held = game.pack.corpus_splits(real)
    prior_fit, prior_test = game.pack.corpus_splits((rl / "test.bin").read_bytes())
    _, new = game.pack.corpus_splits((prospective / "test.bin").read_bytes())
    if set(game.pack.recording_ids(new)) & set(game.pack.recording_ids(prior_fit + prior_test)):
        raise ValueError("new synthetic references overlap with the joystick study")
    bank = folder / "test.bin"
    bank.write_bytes(game.pack.packed_corpus(prior_fit, real_held+new))
    results = {}
    for tag, weights in (("feedback", "feedback"), ("reward", rl / "joystick-mlp.bin"),
                         ("dagger3", folder / "round-3.bin"), ("neural", model)):
        results[tag] = {}
        for seed in FRESH_SEEDS:
            rows, raw = game.simulate(bank, weights, "held", 3, seed, 768)
            (folder / f"test-{tag}-{seed}.tsv").write_bytes(raw)
            results[tag][seed] = game.metrics(rows)
    walk.write_json(folder / "results.json", results)
    return results


def replays(folder, results, model):
    bank = folder / "test.bin"
    peak = max(FRESH_SEEDS, key=lambda s: results["neural"][s]["velocity_peak"])
    with (folder / f"test-neural-{peak}.tsv").open() as f:
        rows = list(csv.DictReader(f, delimiter="\t"))
    ordinary = sorted((r for r in rows if not int(r["fell"])),
                      key=lambda r: (float(r["marker_rms"]), int(r["id"])))
    cases = dict(ordinary=int(ordinary[len(ordinary)//2]["id"]), worst=results["neural"][peak]["velocity_peak_trial"])
    for tag, weights in (("feedback", "feedback"), ("neural", model)):
        with (folder / f"test-{tag}-{peak}.tsv").open() as f:
            metrics = list(csv.DictReader(f, delimiter="\t"))
        for case, i in cases.items():
            raw = subprocess.check_output(["node", game.simulator, "neural", bank, weights,
                                           "pose-v1", "3", str(peak), str(i)])
            trace = list(csv.DictReader(io.StringIO(raw.decode()), delimiter="\t"))
            error = max(np.hypot(float(r["velocity_x"])-float(r["command_x"]),
                                 float(r["velocity_z"])-float(r["command_z"])) for r in trace[::17])
            if len(trace) != 17*int(metrics[i]["steps"]) or abs(error-float(metrics[i]["velocity_peak"])) > 1e-8:
                raise ValueError("pose replay disagrees with the measured trajectory")
            (folder / f"pose-{tag}-{case}.tsv").write_bytes(raw)
    walk.write_json(folder / "review.json", dict(seed=peak, cases=cases))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("rl_run", "prospective", "output"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    folder = args.output.resolve()
    if folder in (args.rl_run.resolve(), args.prospective.resolve()):
        parser.error("dataset aggregation needs a separate output directory")
    folder.mkdir(parents=True, exist_ok=True)
    with (folder / "writer.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        model = aggregate(args.rl_run.resolve(), folder)
        game.ablation(folder, model, args.rl_run.resolve() / "validation.bin")
        results = confirm(args.rl_run.resolve(), args.prospective.resolve(), folder, model)
        replays(folder, results, model)
        print(json.dumps(results, indent=2))
