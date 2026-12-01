"""Summarize fixed-budget trials and compare a rerun with its previous result."""
import argparse
import json
from pathlib import Path


def read(root):
    summary = {}
    for path in sorted(root.glob("*/*/*/round-32/*.json")):
        if path.stem not in ("fit", "held"):
            continue
        case, mode, seed, _, _ = path.relative_to(root).parts
        rows = json.loads(path.read_bytes())["rows"]
        logs = [json.loads(f.read_bytes()) for f in path.parents[1].glob("round-*/training.json")]
        counts = [r["decisions"] for r in logs]
        if len(counts) != 32:
            raise ValueError(f"incomplete training log in {path.parents[1]}")
        summary[case, mode, seed, path.stem] = dict(
            trials=len(rows), completed=sum(not r["fell"] for r in rows), passed=sum(r["pass"] for r in rows),
            shortest_ticks=min(r["ticks"] for r in rows), max_link_m=max(r["max_link_m"] for r in rows),
            max_torso_deg=max(r["torso_deg"] for r in rows), decisions=sum(counts),
            minibatches=2*sum((n+31)//32 for n in counts),
            training_s=round(sum(r["wall_s"] for r in logs),2))
    return summary


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("run", type=Path)
    p.add_argument("--previous", type=Path)
    args = p.parse_args()
    results = read(args.run)
    print("case\tmode\tseed\tsplit\ttrials\tcompleted\tpassed\tshortest_ticks\tmax_link_m\tmax_torso_deg\tdecisions\tminibatches\ttraining_s")
    for key, metrics in results.items():
        print(*key, *metrics.values(), sep="\t")
    if args.previous:
        before = read(args.previous)
        seeds = json.loads((args.run / "recipe.json").read_bytes())["seeds"]
        expected = {(case, mode, str(seed), split)
                    for case in ("standing", "walking", "ten", "hundred")
                    for mode in ("angle", "residual", "torque") for seed in seeds
                    for split in (("fit", "held") if case in ("ten", "hundred") else ("fit",))}
        if set(before) != expected or set(results) != expected:
            raise SystemExit("Incomplete or different set of comparisons")
        for key, old in before.items():
            now = results[key]
            changed = [k for k in old if k != "training_s" and abs(old[k]-now[k]) >
                       {"max_link_m":.01, "max_torso_deg":1, "decisions":0}.get(k,0)]
            if changed:
                print("DRIFT", *key, *[f"{k} {old[k]:.4g} -> {now[k]:.4g}" for k in changed], sep="\t")
