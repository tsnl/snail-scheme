"""Plot the physical velocity-error tail and one replay from tail-risk.py."""
import argparse
import csv
import json
import math
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt


def rows(path):
    with path.open() as stream:
        return list(csv.DictReader(stream, delimiter="\t"))


def plot(directory, destination):
    report = json.loads((directory / "results.json").read_text())
    measurements = report["measurements"]
    baseline = measurements["published/published-turn"]
    fig, (tail, replay) = plt.subplots(1, 2, figsize=(11.5, 4.2), layout="constrained")
    seen = set()
    for policy, label, color in (("published", "Published", "#255a86"), ("cvar", "Bounded loss, worst 10%", "#c05a24"),
                                 ("minimax", "Constrained maximum", "#008477"), ("tail-peak", "Constrained worst 5%", "#704ca2")):
        candidate = report["candidates"][policy]
        if candidate in seen:
            continue
        seen.add(candidate)
        data = measurements[f"{policy}/published-turn"]
        peaks = sorted((float(r["peak_velocity_m/s"]) for f in data["files"] for r in rows(directory / f)),
                       reverse=True)[:math.ceil(.05 * data["trials"])]
        tail.plot(range(1, len(peaks) + 1), peaks, color=color, linewidth=2, label=label)
    tail.set(xscale="log", xlabel="Trial rank by peak error (1 = worst)", ylabel="Peak velocity error (m/s)",
             title=f"Worst 5% of {baseline['trials']:,} turn-and-stop trials")
    tail.legend(frameon=False, fontsize=9)

    case = baseline["cases"]["episode"]
    trace = rows(directory / case["trace"])
    time = [int(r["tick"]) / 30 for r in trace]
    error = [math.hypot(float(r["velocity_x"]) - float(r["command_x"]),
                        float(r["velocity_z"]) - float(r["command_z"])) for r in trace]
    replay.plot(time, error, linewidth=2.3, color="#255a86", label="Measured")
    if int(case["fell"]):
        replay.axvspan(time[-1], 8, color="#d9dee2", alpha=.5)
        replay.plot([time[-1], 8], [1.6, 1.6], linestyle="--", color="#565b60", label="Post-fall scoring value")
    for x, name in ((1.6, "Push"), (4, "Turn")):
        replay.axvline(x, linewidth=.8, color="#69747a", linestyle=":")
        replay.text(x + .06, .96, name, transform=replay.get_xaxis_transform(), va="top", fontsize=9)
    replay.set(xlim=(0, 8), ylim=(0, max(error) * 1.15), xlabel="Time (s)", ylabel="Velocity error (m/s)",
               title="Published walker’s worst eight-second trial")
    replay.legend(frameon=False, loc="upper right", fontsize=9)
    for axis in (tail, replay):
        axis.grid(axis="y", alpha=.22)
        axis.spines[["top", "right"]].set_visible(False)
    fig.savefig(destination, dpi=145, facecolor="white")
    plt.close(fig)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    plot(args.directory, args.destination)
