"""Fit and replay the first left step of ACCAD Female1Walking B1 on a level floor."""
import argparse
import fcntl
import hashlib
import json
import math
from pathlib import Path
from tempfile import TemporaryDirectory

from study import archive, receipt, run

DIGEST = "3632c88ac3f58a6e9499b454e81ae92765ef353ef2d78f95da12e1bab4a2078f"
HORIZON = 90
# In this projected 30 Hz capture the left sole clears 12 mm at frame 40.
# Frame 51 is the first of three frames within 8 mm of the floor after swing.
LIFT, STRIKE = 40, 51


def sole(row, prefix=""):
    pitch = float(row[prefix + "pitch"])
    return (float(row[prefix + "y"]) + 0.047 * math.sin(pitch) - 0.104 * abs(math.sin(pitch))
            - 0.043 * math.cos(pitch) - 0.012)


def read_trace(text):
    poses, impulses = [], []
    for line in text.splitlines():
        if line.startswith("contact\t"):
            _, tick, right, left = line.split("\t")
            if int(tick) != len(impulses) + 1:
                raise ValueError("out-of-order ground impulse")
            impulses.append((float(right), float(left)))
        else:
            poses.append(line)
    frames, stats = archive.study.trial("\n".join(poses), HORIZON)
    if len(frames) != len(impulses) or any(not math.isfinite(v) or v < 0 for pair in impulses for v in pair):
        raise ValueError("missing or invalid foot impulse")
    return frames, impulses, stats


def horizontal(row, local, y):
    a = float(row["pitch"])
    return float(row["x"]) + local * math.cos(a) - y * math.sin(a)


def stance_slip(frames, impulses):
    # At each loaded interval follow the same material point on the lower rounded
    # corner in both poses. Changing from heel to toe must not count as sliding.
    slip = 0.0
    for a, b, (right, _) in zip(frames, frames[1:], impulses[1:]):
        if right > 0.5:
            pitch = float(b[3]["pitch"])
            x = 0.047 - math.copysign(0.104, math.sin(pitch)) - 0.012 * math.sin(pitch)
            y = -0.043 - 0.012 * math.cos(pitch)
            slip += abs(horizontal(b[3], x, y) - horizontal(a[3], x, y))
    return slip


def sustained(values, start=0):
    return next((i for i in range(start, len(values) - 2) if all(values[i:i+3])), None)


def reference_events(frames, first):
    if first + len(frames) < STRIKE + 2:
        return
    height = [sole(frame[6], "goal_") for frame in frames]
    lift = sustained([y >= .012 for y in height])
    strike = sustained([y <= .008 for y in height], lift + 3) if lift is not None else None
    if (lift, strike) != (LIFT - first - 1, STRIKE - first - 1):
        raise ValueError("the projected B1 first swing or touchdown has changed")


def loaded_transfer(impulses):
    # Three ticks must deliver at least half this 45 kg rig's static weight
    # to the left foot, and more than the right foot receives.
    for i in range(len(impulses) - 2):
        right, left = map(sum, zip(*impulses[i:i+3]))
        if left >= .5 * 45 * 9.81 * .1 and left > right:
            return True
    return False


def landing(frames, impulses, left, swing, strike, first):
    hit = frames[strike]
    stance = [float(f[3]["x"]) for f in frames[:strike + 1]]
    right, unloaded = map(sum, zip(*impulses[swing:strike]))
    peak = max(math.hypot(float(r["x"]) - float(r["goal_x"]), float(r["y"]) - float(r["goal_y"]))
               for frame in frames[:strike + 3] for r in frame)
    return dict(lift_tick=swing + 1, strike_tick=strike + 1, peak_clearance_m=max(left[swing:strike]),
                landing_m=float(hit[6]["x"]), reference_landing_m=float(frames[STRIKE - first - 1][6]["goal_x"]),
                root_at_strike_m=float(hit[0]["x"]), reference_root_at_strike_m=float(hit[0]["goal_x"]),
                stance_impulse_per_tick_ns=right / (strike - swing), swing_impulse_per_tick_ns=unloaded / (strike - swing),
                worst_link_through_landing_m=peak, stance_excursion_m=max(stance) - min(stance),
                loaded_stance_slip_m=stance_slip(frames[:strike + 1], impulses[:strike + 1]),
                accepted_weight=loaded_transfer(impulses[strike:strike + 10]))


def step_passes(m, first):
    return (m["accepted_weight"] and abs(m["strike_tick"] + first - STRIKE) <= 4
            and abs(m["landing_m"] - m["reference_landing_m"]) <= .10 and m["root_at_strike_m"] >= .10
            and abs(m["root_at_strike_m"] - m["reference_root_at_strike_m"]) <= .12
            and m["stance_impulse_per_tick_ns"] >= 7.35 and m["swing_impulse_per_tick_ns"] <= .5
            and m["worst_link_through_landing_m"] <= .15 and m["loaded_stance_slip_m"] <= .08
            and m["stance_excursion_m"] <= .08)


def score(frames, impulses, stats, first=0):
    reference_events(frames, first)
    torso = max(abs(math.degrees(float(f[0]["pitch"]) - float(f[0]["goal_pitch"]))) for f in frames)
    result = dict(stats, worst_torso_deg=torso, first_step=False,
                  three_seconds=len(frames) == HORIZON and not stats["fell"] and stats["max_link_m"] <= .15 and torso <= 25)
    left = [sole(f[6]) for f in frames]
    airborne = [c >= .012 and lf < .5 for c, (_, lf) in zip(left, impulses)]
    swing = sustained(airborne, max(0, LIFT - first - 7))
    loaded = [c <= .012 and lf >= .5 for c, (_, lf) in zip(left, impulses)]
    strike = sustained(loaded, swing + 3) if swing is not None else None
    if strike is not None and len(frames) >= STRIKE - first:
        result.update(landing(frames, impulses, left, swing, strike, first))
        upright = len(frames) >= 60 - first and frames[59 - first][0]["fallen"] == "0"
        result["first_step"] = upright and step_passes(result, first)
    return result


def train(program, ref, directory, seed, mode):
    model = "fresh"
    for start in range(0, 240, 60):
        end = start + 60
        checkpoint = directory / f"round-{end}.bin"
        if not checkpoint.exists():
            with TemporaryDirectory(dir=directory) as tmp:
                output = Path(tmp) / "weights.bin"
                log = run(program, "first-step-fit", ref, model, HORIZON, seed, start, 60,
                          mode, output)
                (directory / f"round-{end}.tsv").write_text(log)
                output.replace(checkpoint)
        model = checkpoint
    return model


def evaluate(program, ref, model, directory, name, first=0):
    text = run(program, "first-step-trace", ref, model, first, HORIZON)
    frames, impulses, stats = read_trace(text)
    (directory / f"{name}.tsv").write_text(text)
    return frames, score(frames, impulses, stats, first)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--node", default="node")
    parser.add_argument("--seed", type=int, default=307)
    parser.add_argument("--model", choices=("network", "readout"), default="network")
    args = parser.parse_args()
    if hashlib.sha256(args.reference.read_bytes()).hexdigest() != DIGEST:
        parser.error("expected the pinned ACCAD B1 stand-to-walk projection")
    program = [args.node, "build/benches/iygtw/closed-loop-walk/main.mjs"]
    args.out.mkdir(parents=True, exist_ok=True)
    with (args.out / "run.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        experiment(args, program)


def experiment(args, program):
    receipt(args.out / "recipe.json", dict(reference=DIGEST, seed=args.seed, model=args.model, ticks=HORIZON, generations=240,
            executable=hashlib.sha256(Path(program[1]).with_name("closed-loop-walk.wasm").read_bytes()).hexdigest()))
    model = train(program, args.reference, args.out, args.seed, args.model)
    zero, control = evaluate(program, args.reference, "zero", args.out, "zero")
    trained, result = evaluate(program, args.reference, model, args.out, "trained")
    archive.fixed_camera(args.out / "first-step.webp", [("Zero residual", zero), ("Learned feedback", trained)])
    starts = {}
    for first in (3, 6, 12, 24):
        alternate, stats = evaluate(program, args.reference, model, args.out, f"reset-{first}", first)
        starts[first] = stats
        if first == 3:
            archive.fixed_camera(args.out / "reset-3.webp", [("Training reset", trained), ("Frame 3 reset", alternate)])
    summary = json.dumps(dict(zero=control, trained=result, alternate_starts=starts), indent=2) + "\n"
    (args.out / "result.json").write_text(summary)
    print(summary, end="")


if __name__ == "__main__":
    main()
