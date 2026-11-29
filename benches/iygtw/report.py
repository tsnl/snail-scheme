"""Summarize a completed walking experiment and identify the exact data and weights to replay."""
import argparse
import csv
import hashlib
import json
from pathlib import Path

from calibrate import CONFIRMATION
from overnight import worst_percent


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def episode_extremes(run, policy, corpus, expected):
    name = "bandai-test" if corpus == "bandai" else corpus
    paths = [run / f"{policy}-{name}-{seed}.tsv" for seed in CONFIRMATION]
    if not all(path.is_file() for path in paths):
        return "—", "—"
    errors = []
    for path in paths:
        with path.open() as stream:
            errors.extend(float(r["velocity_error_m/s"]) for r in csv.DictReader(stream, delimiter="\t"))
    if len(errors) != expected:
        raise ValueError(f"incomplete {policy}/{corpus} trial tables")
    return f"{max(errors):.3f} m/s", f"{worst_percent(errors, 5):.3f} m/s"


def report(root, count):
    train = root/"study"/f"mixed-{count}"
    run = root/f"paired-{count}"
    source = json.loads((train/"corpus.json").read_text())
    recipe = json.loads((root/"data/recipe.json").read_text())
    models = json.loads((run/"selection.json").read_text())
    metrics = json.loads((run/"metrics.json").read_text())
    exposures = {}
    for phase in ("common", "response"):
        path = run/(phase+"-trace.tsv")
        if path.is_file():
            with path.open() as f:
                exposures[phase] = list(csv.DictReader(f, delimiter="\t"))
    draws = [r for rows in exposures.values() for r in rows]
    clips = {(r["subject"], r["take"]) for r in draws}
    bodies = {tuple(r[k] for k in ("thigh","shin","torso","breadth","arms")) for r in draws}
    total = sum((root/"data"/f"{i:06}.npz").stat().st_size for i in range(count))
    sources = {"cmu": "Four reserved CMU takes", "transfer": "Twelve additional CMU takes",
               "synthetic": "Reserved Kimodo takes"}
    bandai = run/"bandai-test-metrics.json"
    if bandai.is_file():
        sources["bandai"] = "Thirty Bandai Namco takes"
        metrics.update({f"{policy}/bandai": result for policy, result in json.loads(bandai.read_text())["metrics"].items()})
    policies = {"conditioned": "Five ratios", "blind": "Constant inputs", "shared": "Frozen common gains",
                "original": "Original standard-body gains"}
    manifest = dict(sources=count, frames_per_source=recipe["frames"], seed=recipe["master"], raw_npz_bytes=total,
                    retained_sources=source["accepted"], synthetic_training_bank=source["train"],
                    synthetic_test_bank=source["test"], distinct_cmu_used=len([1 for s,_ in clips if s != "0"]),
                    distinct_synthetic_used=len([1 for s,_ in clips if s == "0"]), distinct_body_draws=len(bodies),
                    generator_sha256=recipe["pipeline_sha256"], population_sha256=source["population_sha256"],
                    cmu_sha256=source["cmu_sha256"], transfer_sha256=digest(root/"transfer.bin"),
                    mixed_sha256=source["mixed_sha256"], synthetic_test_sha256=source["synthetic_test_sha256"],
                    selected_clips_sha256=digest(train/"clips.csv"), common_sha256=digest(run/"generalist.bin"),
                    response_sha256=digest(run/"conditioned-0.bin"), response=models["winners"]["conditioned"]["source"],
                    common=models["candidates"]["common"][0]["file"], trace_sha256={
                        phase:digest(run/(phase+"-trace.tsv")) for phase in exposures})
    (run/"manifest.json").write_text(json.dumps(manifest, sort_keys=True, indent=2)+"\n")
    hours = count*recipe["frames"]/30/3600
    lines = ["# Joystick walking with randomized proportions", "",
             f"The local GPU generated {count:,} five-second clips ({hours:.2f} hours, {total/1e9:.2f} GB of NPZ files). "
             f"{source['accepted']:,} contained an accepted walking cycle. The mixed training bank contains "
             f"20 real and {source['train']:,} synthetic references. The selected training traces used "
             f"{manifest['distinct_cmu_used']} real takes, {manifest['distinct_synthetic_used']:,} different "
             f"synthetic sources and {len(bodies):,} distinct sets of proportions.", "",
             "| Reference set | Policy | Worst episode velocity error | Worst 5% of episodes | Finished / trials | Marker RMS |",
             "| --- | --- | ---: | ---: | ---: | ---: |"]
    for source_id, name in sources.items():
        for policy, label in policies.items():
            r = metrics[f"{policy}/{source_id}"]["overall"]["all"]
            largest, tail = episode_extremes(run, policy, source_id, r["trials"])
            lines.append(f"| {name} | {label} | {largest} | {tail} | {r['completed']:,} / {r['trials']:,} | "
                         f"{100*r['mean_marker_rms_m']:.1f} cm |")
    lines += ["", "Every eight-second trial includes a turn and stop. The three joystick seeds, terrain, body, "
              "reference and shoulder impulse match across policies. Velocity error includes the remaining horizon "
              "after a fall. The worst episode is the largest eight-second average. The worst 5% column averages "
              "the upper tail of those episode values. A dash marks unavailable per-trial logs. "
              "The tail-risk benchmark also measures and replays the worst individual control tick. "
              "Marker RMS measures the simulated pelvis and ankles while upright.", "",
              "## Shoulder pushes on the twelve additional real captures", "",
              "| Impulse | Finished / trials | Velocity error |",
              "| --- | ---: | ---: |"]
    for kick in ("0", "18", "32"):
        r = metrics["conditioned/transfer"]["overall"][kick]
        lines.append(f"| {kick} N·s | {r['completed']:,} / {r['trials']:,} | {r['mean_velocity_error_m_s']:.3f} m/s |")
    lines += ["", "The simulation uses a free rigid body, massless legs, constrained contact forces and retargeted upper-body motion. "
              "Nine body configurations and three terrain patches define the tested range.", "",
              "The exact data and checkpoint identities are in [manifest.json](manifest.json). "
              "Per-shape results are in [metrics.json](metrics.json). Individual trial TSVs are alongside this report.", ""]
    (run/"report.md").write_text("\n".join(lines))
    print(run/"report.md")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--count", type=int, default=32768)
    args = parser.parse_args()
    report(args.directory.resolve(), args.count)
