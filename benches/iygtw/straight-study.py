"""Fit shared walking gains on level ground against all 150 frames of independent Kimodo walks."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import fcntl
import hashlib
import importlib
import io
import json
import math
from pathlib import Path
import shutil
import statistics
import struct
import subprocess

import numpy as np
import soma_stride
from overnight import worst_percent

pack = importlib.import_module("pack-corpus")
radical_inverse = importlib.import_module("tail-risk").radical_inverse
ROOT = Path(__file__).resolve().parents[2]
PROGRAM = ROOT / "build/benches/iygtw/straight-track/main.mjs"
PUBLISHED = ROOT / "src/apps/iygtw/walking/generalist.bin"
PER_FAMILY = 129
FAMILIES = ("joystick", "reference", "keep-support")


FRAMES, WINDOW, WINDOWS = 150, 32, 5
# Each take stores its initial phase and the two contact ages for every source frame.
CONTACT_BYTES = 2 + 2 * FRAMES


def swing_age(labels, sides):
    """Elapsed swing samples on either side. A planted heel or toe fixes the sole."""
    result = np.zeros((len(labels), 2), dtype=np.uint8)
    for i, (_, _, toe) in enumerate(sides):
        planted = labels[:, toe-1] | labels[:, toe]
        age = 0
        for j, touch in enumerate(planted):
            age = 0 if touch else min(255, age + 1)
            result[j, i] = age
    return result.tobytes()


def fixed_markers(local, root, forward):
    """Restore pelvis travel and instantaneous body yaw in a single ground-aligned frame."""
    right = np.column_stack((-forward[:, 2], np.zeros(len(root)), forward[:, 0]))
    travel = root - root[0]
    travel[:, 1] = 0
    metres = np.linalg.norm(travel[-1])
    if metres <= 0:
        raise ValueError("no horizontal travel in the source")
    along = travel[-1] / metres
    across = np.array([-along[2], 0, along[0]])
    horizontal = travel[:, None] + local[:, :, :1] * right[:, None] + local[:, :, 2:] * forward[:, None]
    return np.stack((horizontal @ across, local[:, :, 1], horizontal @ along), axis=-1), metres


def windows(points, take, distance):
    """Five 32-frame records preserve every original sample; only the last record needs padding."""
    header = struct.pack("<4H", 0, take, round(1000*(FRAMES-1)/30), round(1000*distance))
    if len(points) != FRAMES or np.max(np.abs(points)) >= 32.767:
        raise ValueError("expected 150 frames representable in signed millimetres")
    padded = np.concatenate((points, np.repeat(points[-1:], WINDOW*WINDOWS-FRAMES, axis=0)))
    return b"".join(header + np.rint(1000*part).astype("<i2").tobytes() for part in np.split(padded, WINDOWS))


def source_tracks(raw, row):
    take = int(row["index"]) + 1
    path = raw / f"{take-1:06}.npz"
    payload = path.read_bytes()
    if hashlib.sha256(payload).hexdigest() != row["sha256"]:
        raise ValueError(f"wrong source for take {take}")
    p, rotation, labels, sides = soma_stride.load_soma(io.BytesIO(payload))
    local, root, forward = pack.soma_markers(p, rotation, *sides)
    fixed, distance = fixed_markers(local, root, forward)
    a, b = int(row["first_frame"]), int(row["end_frame"])
    samples = np.floor(a + np.arange(WINDOW)*(b-a)/WINDOW + 0.5).astype(int)
    duration = round(1000*(b-a)/30)/1000
    # Match the actual first pose before advancing the shared warm start. Extrapolating
    # a later heel strike backwards assumes the cadence never changed in this recording.
    legs = local[:, [4, 5, 8, 9]] - local[:, :1]
    initial = int(np.argmin(np.sum((legs[samples]-legs[0])**2, axis=(1, 2)))) / WINDOW
    start_phase = (initial - 2/duration) % 1
    contact = (struct.pack("<H", round(start_phase * 65536) % 65536)
               + swing_age(labels, sides))
    return windows(local, take, distance), windows(fixed, take, distance), contact


def paired_banks(data, output):
    with (data / "clips.csv").open() as stream:
        rows = list(csv.DictReader(stream))
    if len({r["seed"] for r in rows}) != len(rows) or len({r["sha256"] for r in rows}) != len(rows):
        raise ValueError("source seeds and recordings must be unique across splits")
    tracks = {int(r["index"]) + 1: source_tracks(data / "raw", r) for r in rows}
    contacts = bytearray(CONTACT_BYTES * (max(tracks) + 1))
    for take, (_, _, phases) in tracks.items():
        contacts[CONTACT_BYTES*take:CONTACT_BYTES*(take+1)] = phases
    (output / "contacts.bin").write_bytes(contacts)
    records = {}
    for name in ("validation", "test"):
        train, held = pack.corpus_splits((data / f"{name}.bin").read_bytes())
        for split, chunk in (("train", train), (name, held)):
            ids = pack.recording_ids(chunk)
            expected = [(0, int(r["index"]) + 1) for r in rows if r["split"] == split]
            if ids != expected:
                raise ValueError(f"manifest disagrees with {split} stride order")
            for i, (_, take) in enumerate(ids):
                records[take] = chunk[i*pack.RECORD_BYTES:(i+1)*pack.RECORD_BYTES]
    grouped = {s: [int(r["index"])+1 for r in rows if r["split"] == s] for s in ("train", "validation", "test")}
    train = grouped["train"]
    size = min(64, len(train))
    screen = [train[i * len(train) // size] for i in range(size)]
    banks = {"screen": (screen, grouped["validation"][:1]), "fit": (train, grouped["validation"][:1]),
             "validation": (train[:1], grouped["validation"]), "test": (train[:1], grouped["test"])}
    for name, (fit, held) in banks.items():
        for suffix, items in [("", records), ("-local", {i: v[0] for i, v in tracks.items()}),
                              ("-world", {i: v[1] for i, v in tracks.items()})]:
            payload = pack.packed_corpus(b"".join(items[i] for i in fit), b"".join(items[i] for i in held))
            (output / f"{name}{suffix}.bin").write_bytes(payload)


def gains(output, index):
    return output / f"gains-{index:03}.bin"


def write_gains(output, index):
    values = list(struct.unpack("<12f", PUBLISHED.read_bytes()))
    sample = index % PER_FAMILY
    if sample:
        # Velocity feedback, pelvis spring/damping, step correction/lead, width and swing clearance.
        for joint, prime, radius in [(0, 2, 1.1), (1, 3, 1.0), (2, 5, 0.7), (3, 7, 0.8),
                                     (4, 11, 0.7), (5, 13, 1.1), (6, 17, 0.7), (10, 19, 1.0)]:
            values[joint] *= math.exp(radius * (2 * radical_inverse(sample, prime) - 1))
    gains(output, index).write_bytes(struct.pack("<12f", *values))


def simulate(output, index, split, mode, path):
    args = ["node", str(PROGRAM), str(output / f"{split}.bin"), str(output / f"{split}-local.bin"), str(output / f"{split}-world.bin"),
            str(gains(output, index)), str(output / "contacts.bin"),
            FAMILIES[index // PER_FAMILY], mode, "pose-v1"]
    temporary = path.with_suffix(".part")
    with temporary.open("w") as stream:
        subprocess.run(args, check=True, cwd=ROOT, stdout=stream)
    temporary.replace(path)


def error(row):
    return max(float(row["joint_peak_m"]), float(row["physical_ankle_peak_m"]), float(row["pelvis_peak_m"]))


def check_trial(row):
    warm, frames, fell = (int(row[k]) for k in ("warmup_ticks", "frames", "fell"))
    if not (0 <= warm <= 60 and 0 <= frames <= FRAMES and fell in (0, 1)):
        raise ValueError(f"invalid trial duration for take {row['take']}")
    if (not fell and (warm, frames) != (60, FRAMES)) or (frames and warm != 60):
        raise ValueError(f"unaccounted missing frames for take {row['take']}")
    if any(not math.isfinite(float(v)) or float(v) < 0 for k, v in row.items() if k.endswith("_m")):
        raise ValueError(f"invalid tracking error for take {row['take']}")


def evaluate(output, index, split, mode):
    path = output / f"{split}-{mode}-{index:03}.tsv"
    simulate(output, index, split, mode, path)
    with path.open() as stream:
        rows = list(csv.DictReader(stream, delimiter="\t"))
    train, held = pack.corpus_splits((output / f"{split}.bin").read_bytes())
    if [(0, int(r["take"])) for r in rows] != pack.recording_ids(train if mode == "train" else held):
        raise ValueError(f"missing or reordered trials: {path}")
    for row in rows:
        check_trial(row)
    peaks = sorted((error(r) for r in rows), reverse=True)
    return dict(candidate=index, clips=len(rows), falls=sum(int(r["fell"]) for r in rows),
                lost=sum(210 - int(r["warmup_ticks"]) - int(r["frames"]) for r in rows), worst_m=peaks[0],
                worst_decile_m=worst_percent(peaks, 10),
                worst_after_half_second_m=max(float(r["later_peak_m"]) for r in rows),
                worst_visible_m=max(float(r["joint_peak_m"]) for r in rows),
                worst_physical_ankle_m=max(float(r["physical_ankle_peak_m"]) for r in rows),
                worst_pelvis_m=max(float(r["pelvis_peak_m"]) for r in rows),
                worst_root_relative_m=max(float(r["root_relative_peak_m"]) for r in rows),
                median_visible_rms_m=statistics.median(float(r["joint_rms_m"]) for r in rows))


def rank(result):
    return tuple(result[k] for k in ("falls", "lost", "worst_m", "worst_decile_m", "candidate"))


def fit(output, workers):
    candidates = list(range(len(FAMILIES) * PER_FAMILY))
    for index in candidates:
        write_gains(output, index)
    stages = {}
    with ThreadPoolExecutor(max_workers=workers) as pool:
        for key, split, mode, keep in [("screen", "screen", "train", 12), ("fit", "fit", "train", 4),
                                       ("validation", "validation", "held", 1)]:
            results = list(pool.map(lambda i: evaluate(output, i, split, mode), candidates))
            stages[key] = sorted(results, key=rank)
            candidates = [i * PER_FAMILY for i in range(len(FAMILIES))]
            for family in range(len(FAMILIES)):
                family_ids = [r["candidate"] for r in stages[key] if r["candidate"] // PER_FAMILY == family]
                candidates.extend(family_ids[:keep])
            candidates = list(dict.fromkeys(candidates))
    return stages


def verify_replay(path, row):
    # Decode the actual world positions independently of the simulator's accumulator.
    with path.open() as stream:
        samples = list(csv.DictReader(stream, delimiter="\t"))
    if len(samples) != 20 * int(row["frames"]):
        raise ValueError(f"wrong number of recorded marker positions: {path}")
    if samples:
        def distance(s):
            return math.dist([float(s["target_"+k]) for k in "xyz"], [float(s["body_"+k]) for k in "xyz"])
        peak = max(samples, key=distance)
        if (not math.isclose(distance(peak), error(row), abs_tol=1e-9)
                or (peak["frame"], peak["joint"]) != (row["peak_frame"], row["peak_joint"])):
            raise ValueError(f"replay disagrees with measured worst marker: {path}")


def review(output, winner, guided, joystick):
    def rows(index):
        with (output / f"test-held-{index:03}.tsv").open() as stream:
            return {r["take"]: r for r in csv.DictReader(stream, delimiter="\t")}
    trials = {i: rows(i) for i in {0, winner, guided, joystick}}
    ordered = sorted(trials[guided].values(), key=lambda r: (float(r["joint_rms_m"]), int(r["take"])))
    def worst(index):
        return max(trials[index].values(), key=lambda r: (error(r), -int(r["take"])))
    cases = dict(typical=dict(policy=guided, **ordered[(len(ordered)-1)//2]),
                 worst=dict(policy=winner, **worst(winner)), guided=dict(policy=guided, **worst(guided)))
    for take in {r["take"] for r in cases.values()}:
        for i, results in trials.items():
            path = output / f"replay-{i:03}-{take}.tsv"
            simulate(output, i, "test", take, path)
            verify_replay(path, results[take])
    return cases


def run(data, output, workers, frozen):
    shutil.copyfile(data / "clips.csv", output / "clips.csv")
    if frozen:
        def sources(study):
            with (study / "clips.csv").open() as stream:
                rows = list(csv.DictReader(stream))
            return {r["seed"] for r in rows}, {r["sha256"] for r in rows}
        if any(a & b for a, b in zip(sources(output), sources(frozen), strict=True)):
            raise ValueError("confirmation and fitting corpora share a source")
    paired_banks(data, output)
    if frozen:
        stages = json.loads((frozen / "selection.json").read_text())
    else:
        stages = fit(output, workers)
    selected = [next(r["candidate"] for r in stages["validation"] if r["candidate"] // PER_FAMILY == f)
                for f in range(len(FAMILIES))]
    winner = stages["validation"][0]["candidate"]
    policies = dict(published=0, joystick_refit=selected[0], reference=PER_FAMILY,
                    reference_refit=selected[1], retained_support=2*PER_FAMILY,
                    retained_support_refit=selected[2])
    if frozen:
        for i in set(policies.values()):
            shutil.copyfile(gains(frozen, i), gains(output, i))
    shutil.copyfile(gains(output, winner), output / "straight-gains.bin")
    (output / "selection.json").write_text(json.dumps(stages, indent=2) + "\n")
    tested = {i: evaluate(output, i, "test", "held") for i in dict.fromkeys(policies.values())}
    result = {name: tested[i] for name, i in policies.items()}
    guided = next(r["candidate"] for r in stages["validation"] if r["candidate"] >= PER_FAMILY)
    result.update(winner=winner, guided=guided, fitted=tested[winner],
                  review=review(output, winner, guided, selected[0]))
    (output / "results.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("data", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--frozen", type=Path, help="evaluate gains selected in this earlier study directory")
    args = parser.parse_args()
    output = args.output.resolve()
    if output == args.data.resolve() or (args.frozen and output == args.frozen.resolve()):
        parser.error("input data, frozen weights and new results need separate directories")
    output.mkdir(parents=True, exist_ok=True)
    with (output / "writer.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(args.data.resolve(), output, args.workers, args.frozen)
