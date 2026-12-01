"""Compare the 100- and 1,000-clip policies on matched trials at the same budget."""
import argparse
import csv
import json
from pathlib import Path

import study
from references import PANEL, THOUSAND_PANEL


def read_panel(path):
    with path.open() as stream:
        return list(csv.DictReader(stream, delimiter="\t"))


def results(case, run, panel, ids):
    recipe = json.loads((run/"recipe.json").read_bytes())
    if (recipe["cases"] != [case] or recipe["modes"] != ["angle"] or recipe["seeds"] != [307]
            or recipe["rounds"] != 256 or recipe["manifest"] != study.archive.digest(panel)):
        raise ValueError(f"unexpected comparison recipe in {run}")
    folder = run/case/"angle"/"307"/"round-256"
    output = {}
    for split, expected in ids.items():
        rows = json.loads((folder/(split+".json")).read_bytes())["rows"]
        keyed = {(r["uid"], r["first"]):r for r in rows}
        if len(keyed) != len(rows) or set(keyed) != {(u, i) for u in expected for i in (0,12,24)}:
            raise ValueError(f"incomplete or duplicate {split} trials in {run}")
        output[split] = keyed
    return recipe, output


def summarize(label, rows):
    rows = list(rows)
    print(label, len(rows), sum(not r["fell"] for r in rows), sum(r["pass"] for r in rows),
          min(r["ticks"] for r in rows), max(r["ticks"] for r in rows),
          f'{max(r["max_link_m"] for r in rows):.4f}', sep="\t")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("hundred", type=Path)
    parser.add_argument("thousand", type=Path)
    args = parser.parse_args()
    core, expanded = read_panel(PANEL), read_panel(THOUSAND_PANEL)
    if len(core) != 106 or len(expanded) != 1006 or expanded[:100]+expanded[-6:] != core:
        raise ValueError("the large manifest must preserve every original time, split and hash")
    models = []
    for case, run, panel, pinned in (("hundred",args.hundred,PANEL,core),
                                      ("thousand",args.thousand,THOUSAND_PANEL,expanded)):
        ids = {split:{r["uid"] for r in pinned if (r["split"]=="holdout")==held}
               for split,held in (("fit",False),("held",True))}
        models.append(results(case,run,panel,ids))
    (small, a), (large, b) = models
    if any(small[k]!=large[k] for k in ("binaries","horizon","rounds","seeds")):
        raise ValueError("simulator, optimizer, or evaluation budget differs")
    if not a["fit"].keys() <= b["fit"].keys() or a["held"].keys() != b["held"].keys():
        raise ValueError("panels do not share the declared clips and held-out starts")
    print("training / evaluation\ttrials\tcompleted\tpassed\tmin_ticks\tmax_ticks\tmax_link_m")
    summarize("100 / original 100",a["fit"].values())
    summarize("1000 / original 100",(b["fit"][k] for k in a["fit"]))
    summarize("1000 / additional 900",(v for k,v in b["fit"].items() if k not in a["fit"]))
    summarize("1000 / all 1000",b["fit"].values())
    for label, data in (("100",a),("1000",b)):
        summarize(label+" / held-out 6",data["held"].values())


if __name__ == "__main__":
    main()
