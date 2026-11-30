"""Run matched from-scratch Snail flow pilots on increasingly many AMASS walks."""
import argparse
import fcntl
from collections import defaultdict
import hashlib
import importlib
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
study = importlib.import_module("day-flow-study")


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def ranked(rows):
    # Round-robin performers before taking nested prefixes of the training set.
    by_subject = defaultdict(list)
    for row in sorted(rows, key=lambda r: r["reference_sha256"]):
        by_subject[row["subject"]].append(row)
    return [group[i] for i in range(max(map(len, by_subject.values())))
            for _, group in sorted(by_subject.items()) if i < len(group)]


def publish(path, text):
    tmp = path.with_name(path.name+".tmp")
    tmp.write_text(text)
    tmp.replace(path)


def write(out, obj):
    publish(out, json.dumps(obj, indent=2, allow_nan=False)+"\n")


def pilot(a):
    root, out = a.panel, a.output
    manifest = root/"manifest.json"
    data = [r for r in json.loads(manifest.read_bytes())["rows"] if r["status"] == "accepted"]
    def ref(r):
        return root/"cycles"/(r["reference_sha256"]+".bin")
    for r in data:
        if sha(ref(r)) != r["reference_sha256"]:
            raise ValueError("cycle failed integrity check")
    bank = ranked(r for r in data if r["split"] == "train")
    held = ranked(r for r in data if r["split"] == "test")
    if {r["subject"] for r in bank} & {r["subject"] for r in held}:
        raise ValueError("performer appears in both splits")
    if (not all(0 < n <= len(bank) for n in a.sizes) or a.sizes != sorted(set(a.sizes))
            or min(a.rounds, a.ticks) < 1):
        raise ValueError("invalid pilot dimensions")
    identity = dict(source=sha(manifest), wasm=sha(a.program.with_name("flow-walk.wasm")),
                    training=[r["member"] for r in bank], held=[r["member"] for r in held],
                    sizes=a.sizes, ticks=a.ticks, rounds=a.rounds, seed=a.seed)
    if (out/"recipe.json").exists() and json.loads((out/"recipe.json").read_bytes()) != identity:
        raise ValueError("output belongs to another pilot")
    write(out/"recipe.json", identity)
    def run(*cmd):
        return study.run(a.node, a.program, *cmd)
    initial = out/"initial.bin"
    if not initial.exists():
        publish(out/"initial.tsv", run(0, a.seed, initial))
    models = [("initial", initial)]
    for n in a.sizes:
        weights = out/f"trained-{n}.bin"
        if not weights.exists():
            publish(out/f"train-{n}.tsv", run("resume-bank", a.rounds, initial, weights,
                                              *(ref(r) for r in bank[:n])))
        models.append((f"train-{n}", weights))
    results = []
    for row in held:
        path = ref(row)
        for phase in (0, int.from_bytes(path.read_bytes()[4:6], "little")//2):
            for label, weights in [("direct-motors", None), *models]:
                trace = out/f"{label}-{path.stem}-{phase}.tsv"
                if not trace.exists():
                    raw = (run("rollout-ref", weights, path, phase, 0, a.ticks) if weights else
                           run("motor-reference", path, phase, a.ticks))
                    study.trial(raw, a.ticks)
                    publish(trace, raw)
                _, metrics = study.trial(trace.read_text(), a.ticks)
                results.append(dict(model=label, subject=row["subject"], member=row["member"],
                                    phase=phase, trace=trace.name, **metrics))
    write(out/"trials.json", results)
    summary = {}
    for label in dict.fromkeys(t["model"] for t in results):
        cases = [t for t in results if t["model"] == label]
        summary[label] = dict(trials=len(cases), falls=sum(t["fell"] for t in cases),
                              lost_ticks=sum(t["lost_ticks"] for t in cases),
                              max_link_m=max(t["max_link_m"] for t in cases),
                              max_pitch_deg=max(t["max_pitch_deg"] for t in cases))
    worst = max((r for r in results if r["model"] == models[-1][0]),
                key=lambda r: (r["fell"], r["lost_ticks"], r["max_link_m"]))
    pair = [(r["model"], study.trial((out/r["trace"]).read_text(), a.ticks)[0]) for r in results
            if (r["member"], r["phase"]) == (worst["member"], worst["phase"])
            and r["model"] in ("direct-motors", models[-1][0])]
    study.filmstrip(out, pair, worst["phase"], 0)
    write(out/"summary.json", summary)
    print(json.dumps(summary, indent=2), flush=True)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    for name in ("node", "program", "panel", "output"):
        cli.add_argument(name, type=lambda p: Path(p).resolve())
    cli.add_argument("--sizes", type=int, nargs="+", default=[1, 8, 32])
    cli.add_argument("--seed", type=int, default=1941)
    cli.add_argument("--ticks", type=int, default=30)
    cli.add_argument("--rounds", type=int, default=8)
    args = cli.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    with (args.output/"pilot.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        pilot(args)
