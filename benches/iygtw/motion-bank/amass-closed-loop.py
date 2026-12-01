"""Train a reference-conditioned motor flow on the official AMASS walking panel."""
import argparse
import csv
import fcntl
import hashlib
import importlib
import io
import json
import math
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

import training_rows

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
study = importlib.import_module("day-flow-study")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def publish(path, data):
    with TemporaryDirectory(dir=path.parent) as staging:
        tmp = Path(staging) / path.name
        tmp.write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")
        os.replace(tmp, path)


def artifact(path, cli, before, after):
    if path.exists():
        return
    with TemporaryDirectory(dir=path.parent) as staging:
        tmp = Path(staging) / path.name
        subprocess.run([*cli, *before, tmp, *after], check=True)
        os.replace(tmp, path)


def evaluate(cli, model, paths, horizon):
    log = subprocess.check_output([*cli, "eval", model, str(horizon), *paths], text=True)
    rows = list(csv.DictReader(io.StringIO(log), delimiter="\t"))
    if len(rows) != 2 * len(paths):
        raise ValueError("missing rollout")
    return evaluation_summary(rows, horizon)


def evaluation_summary(rows, horizon):
    return dict(starts=len(rows), falls=sum(int(r["fall"]) for r in rows),
                lost_ticks=sum(horizon - int(r["ticks"]) for r in rows),
                worst_m=max(float(r["peak_m"]) for r in rows),
                worst_distance_error_m=max(abs(float(r["distance_m"]) - float(r["expected_m"]))
                                           for r in rows), rows=rows)


def rank(result):
    return result["falls"], result["lost_ticks"], result["worst_m"]


def panel_rows(panel):
    accepted = [r for r in json.loads((panel / "manifest.json").read_bytes())["rows"]
                if r["status"] == "accepted"]
    bank = training_rows.training_bank(accepted)
    if (panel / "training.rows").read_bytes() != training_rows.index_bytes(bank):
        raise ValueError("training index differs from the curated bank")
    for row in accepted:
        path = panel / "cycles" / (row["reference_sha256"] + ".bin")
        if digest(path) != row["reference_sha256"]:
            raise ValueError(f"changed cycle {path}")
        row["path"] = path
    splits = [{r["subject"] for r in accepted if r["split"] == s}
              for s in ("train", "validation", "test")]
    if any(a & b for i, a in enumerate(splits) for b in splits[i + 1:]):
        raise ValueError("performer leakage")
    return bank, [r["path"] for r in accepted if r["split"] == "validation"], [
        r for r in accepted if r["split"] == "test"]


def train(cli, output, bank, valid, recipe, stages):
    labels, scores, models = [], [], []
    for stage, expert_percent in enumerate(recipe["mix"][:stages]):
        behavior = "oracle" if stage == 0 else models[min(range(stage), key=lambda i: rank(scores[i]))]
        for j in range(0, len(bank), 3):
            path = output / f"labels-{stage}-{j:03d}.bin"
            seed = recipe["seed"] + stage * 10007 + j * 173
            artifact(path, cli, ["collect", behavior, str(recipe["ticks"]), str(seed), str(expert_percent)],
                     [r["path"] for r in bank[j:j + 3]])
            labels.append(path)
        model = output / f"flow-{stage}.bin"
        artifact(model, cli, ["fit", str(recipe["width"]), str(recipe["seed"])], labels)
        models.append(model)
        result = output / f"validation-{stage}.json"
        if not result.exists():
            publish(result, evaluate(cli, model, valid, recipe["ticks"]))
        scores.append(json.loads(result.read_bytes()))
        print("stage", stage, "validation falls/lost ticks/worst metres", rank(scores[-1]), flush=True)
    best = min(range(stages), key=lambda i: rank(scores[i]))
    return best, models[best]


def executable_digest(program):
    wasm, = program.resolve().parent.glob("*.wasm")
    return digest(wasm)


def improve_returns(node, program, panel, output, valid, base, seed, rounds):
    if not rounds:
        return base, 0
    key = digest(base)[:16] + "-" + executable_digest(program)[:16] + "-" + str(seed)
    output = output / f"returns-{key}"
    output.mkdir(exist_ok=True)
    cli = [node, program.resolve()]
    previous, first = base, 0
    winner, best_round = base, 0
    best_score = rank(evaluate(cli, base, valid, 90))
    for end in rounds:
        model = output / f"flow-{end}.bin"
        artifact(model, cli, ["improve", panel, previous], [str(first), str(end), str(seed)])
        report = output / f"validation-{end}.json"
        if not report.exists():
            publish(report, evaluate(cli, model, valid, 90))
        score = rank(json.loads(report.read_bytes()))
        if score < best_score:
            best_score, winner, best_round = score, model, end
        print("return updates", end, "validation falls/lost ticks/worst metres", score, flush=True)
        previous, first = model, end
    return winner, best_round


def fixed_camera(path, pair):
    # Both rows share the world origin, floor and clock. A sliding support foot
    # moves relative to the vertical metre marks even if the torso tracks well.
    from PIL import Image, ImageDraw

    points = [float(r[k]) for _, frames in pair for frame in frames for r in frame for k in ("x", "goal_x")]
    left, right = math.floor(min(points) - 0.3), math.ceil(max(points) + 0.3)
    scale = min(120, 900 / (right - left))
    width = math.ceil((right - left) * scale) + 32
    duration = max(len(frames) for _, frames in pair)
    # Include each terminal pose even when the 15 Hz preview would skip its tick.
    indices = sorted(set(range(0, duration, 2)) | {len(frames) - 1 for _, frames in pair})
    images = []
    for index in indices:
        image = Image.new("RGB", (width, 326), "#faf8f2")
        pen = ImageDraw.Draw(image)
        for row, (label, frames) in enumerate(pair):
            ground = row * 160 + 147
            pen.text((9, row * 160 + 2), f"{label}   {((index+1)/30):.2f} s   |   teal reference, rust simulation",
                     fill="#283940")
            pen.line((0, ground, width, ground), fill="#839087")
            for metre in range(left, right + 1):
                x = 16 + (metre - left) * scale
                pen.line((x, ground - 6, x, ground + 3), fill="#839087")
                pen.text((x + 2, ground), str(metre), fill="#58645c")
            if index >= len(frames):
                pen.text((10, ground - 65), "fallen", fill="#a0472e")
                continue
            links = frames[index]
            for prefix, color in (("goal_", "#52968c"), ("", "#b24e31")):
                def xy(x, y):
                    return 16 + (x - left) * scale, ground - y * scale
                sites = [[float(r[prefix + k]) for k in ("x", "y", "pitch")] for r in links]
                for chain, thick in (((0, 4, 5, 6), 2), ((0, 1, 2, 3), 4)):
                    x, y, angle = sites[chain[-1]]
                    foot = xy(x + .13 * math.cos(angle), y + .13 * math.sin(angle))
                    pen.line([xy(*sites[i][:2]) for i in chain] + [foot], fill=color, width=thick)
                x, y, angle = sites[0]
                pen.line([xy(x, y), xy(x - .22 * math.sin(angle), y + .22 * math.cos(angle))],
                         fill=color, width=3)
        images.append(image)
    durations = [round(1000 * b / 30) - round(1000 * a / 30)
                 for a, b in zip(indices, indices[1:] + [duration])]
    images[0].save(path, save_all=True, append_images=images[1:], duration=durations, loop=0, lossless=True)


def traced_trial(cli, policy, output, name, clip, start, horizon):
    path = output / f"{name}-{clip.stem}-{start}.tsv"
    if not path.exists():
        text = study.run(*cli, "trace", policy, clip, start, horizon)
        frames, _ = study.trial(text, horizon)
        with TemporaryDirectory(dir=output) as staging:
            tmp = Path(staging) / path.name
            tmp.write_text(text)
            os.replace(tmp, path)
        return frames
    return study.trial(path.read_text(), horizon)[0]


def trial_prefix(frames, horizon, clip, start, metres_per_tick):
    prefix = frames[:horizon]
    worst = max(math.hypot(float(r["x"]) - float(r["goal_x"]), float(r["y"]) - float(r["goal_y"]))
                for frame in prefix for r in frame)
    pitch = max(abs(math.remainder(float(r["pitch"]) - float(r["goal_pitch"]), 2 * math.pi))
                for frame in prefix for r in frame)
    return dict(clip=clip.stem, start=int(start), ticks=len(prefix), fell=prefix[-1][0]["fallen"] == "1",
                worst_pitch_deg=math.degrees(pitch),
                worst_m=worst, distance_m=float(prefix[-1][0]["x"]), expected_m=metres_per_tick * horizon)


def summarize(horizon, rows):
    return dict(starts=len(rows), falls=sum(r["fell"] for r in rows),
                shortest_ticks=min(r["ticks"] for r in rows),
                lost_ticks=sum(horizon - r["ticks"] for r in rows), worst_m=max(r["worst_m"] for r in rows),
                worst_pitch_deg=max(r["worst_pitch_deg"] for r in rows),
                worst_distance_error_m=max(abs(r["distance_m"] - r["expected_m"]) for r in rows), rows=rows)


def test_mode(cli, output, name, policy, held):
    path = output / f"{name}.json"
    if not path.exists() or "worst_pitch_deg" not in json.loads(path.read_bytes())["240"]:
        # Read the native phase indices and packed reference speeds with a single-tick probe.
        starts = evaluate(cli, policy, [r["path"] for r in held], 1)["rows"]
        trials = {h: [] for h in (30, 90, 240)}
        for row in starts:
            clip, start = Path(row["clip"]), row["start"]
            frames = traced_trial(cli, policy, output, name, clip, start, 240)
            for horizon, rows in trials.items():
                rows.append(trial_prefix(frames, horizon, clip, start, float(row["expected_m"])))
        publish(path, {h: summarize(h, rows) for h, rows in trials.items()})
    return json.loads(path.read_bytes())


def choose_preview(node, program, previews, model, valid, output):
    key = digest(model)[:16] + "-" + executable_digest(program)[:16]
    scores = {}
    for h in sorted(set(previews)):
        path = output / f"assisted-validation-{key}-{h}.json"
        if not path.exists():
            cli = [node, program.resolve(), "--preview", str(h)]
            # A long preview can outlive a thermal window. Keep each completed clip.
            partial = path.with_suffix("")
            partial.mkdir(exist_ok=True)
            rows = []
            for clip in valid:
                trial = partial / (clip.stem + ".json")
                if not trial.exists():
                    publish(trial, evaluate(cli, "assisted=" + str(model), [clip], 240))
                rows.extend(json.loads(trial.read_bytes())["rows"])
            publish(path, evaluation_summary(rows, 240))
        scores[h] = rank(json.loads(path.read_bytes()))
        print("assisted validation", h, scores[h], flush=True)
    return min(scores, key=scores.get)


def save_test(node, program, preview, output, model, held, stage, updates):
    cli = [node, program.resolve(), "--preview", str(preview)]
    checkpoint = digest(model)
    engine = executable_digest(program)
    output = output / f"test-{checkpoint[:16]}-{engine[:16]}-{preview}"
    output.mkdir(exist_ok=True)
    comparison = {name: test_mode(cli, output, name, policy, held) for name, policy in
                  (("flow", model), ("oracle", "oracle"), ("assisted", "assisted=" + str(model)))}
    for name in ("flow", "assisted"):
        rows = comparison[name]["240"]["rows"]
        cases = {"worst": max(rows, key=lambda r: (r["fell"], -r["ticks"], r["worst_m"])),
                 "largest-error": max(rows, key=lambda r: r["worst_m"])}
        if any(not r["fell"] for r in rows):
            cases["completed"] = max((r for r in rows if not r["fell"]), key=lambda r: r["worst_m"])
        for label, row in cases.items():
            pair = [(mode, study.trial((output / f"{mode}-{row['clip']}-{row['start']}.tsv").read_text(), 240)[0])
                    for mode in ("oracle", name)]
            view = output / f"{label}-{name}"
            view.mkdir(exist_ok=True)
            publish(view / "trial.json", row)
            study.filmstrip(view, pair, row["start"], 0)
            fixed_camera(view / "fixed-camera.webp", pair)
    summary = {name: {h: {k: v for k, v in row.items() if k != "rows"} for h, row in trials.items()}
               for name, trials in comparison.items()}
    publish(output / "summary.json", dict(selected_stage=stage, return_updates=updates, checkpoint=checkpoint,
                                          program=engine, preview_ticks=preview, trials=summary))
    print(output / "summary.json", flush=True)


def main(a):
    bank, valid, held = panel_rows(a.panel)
    cli = [a.node, a.program.resolve()]
    recipe = dict(seed=a.seed, width=a.width, manifest=digest(a.panel / "manifest.json"),
                  index=digest(a.panel / "training.rows"), program=executable_digest(a.program),
                  mix=[100, 50, 20, 5, 0], ticks=90)
    recipe_path = a.output / "recipe.json"
    if recipe_path.exists() and json.loads(recipe_path.read_bytes()) != recipe:
        raise ValueError("run inputs changed")
    publish(recipe_path, recipe)
    best, model = train(cli, a.output, bank, valid, recipe, a.stages)
    model, updates = improve_returns(a.node, a.return_program or a.program, a.panel, a.output,
                                     valid, model, a.seed, a.return_rounds)
    if a.test:
        program = a.test_program or a.program
        preview = choose_preview(a.node, program, a.test_previews, model, valid, a.output)
        save_test(a.node, program, preview, a.output, model, held, best, updates)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("panel", "program", "node", "output"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--seed", type=int, default=1941)
    parser.add_argument("--width", type=int, default=96)
    parser.add_argument("--stages", type=int, choices=range(1, 6), default=5)
    parser.add_argument("--test", action="store_true", help="evaluate the frozen validation selection")
    parser.add_argument("--return-rounds", type=int, nargs="+", default=[],
                        help="optional cumulative checkpoints for direct physical-return optimization")
    parser.add_argument("--return-program", type=Path, help="separately built program with the improve command")
    parser.add_argument("--test-program", type=Path, help="separately built evaluation executable, e.g. after a training run")
    parser.add_argument("--test-previews", type=int, nargs="+", default=[12, 16, 19],
                        help="candidate physics preview lengths selected on validation before testing")
    args = parser.parse_args()
    if args.return_rounds != sorted(set(args.return_rounds)) or any(n <= 0 for n in args.return_rounds):
        parser.error("return rounds must be increasing positive integers")
    if min(args.test_previews) < 3:
        parser.error("preview must be at least three ticks")
    if args.width <= 0:
        parser.error("width must be positive")
    if args.test:
        try:
            from PIL import features
        except ImportError:
            parser.error("held-out replay rendering requires Pillow with WebP support")
        if not features.check("webp"):
            parser.error("held-out replay rendering requires Pillow with WebP support")
    args.output = args.output.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    with (args.output / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        main(args)
