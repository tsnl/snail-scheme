"""Publish existing biomechanics journal entries without opening pose assets."""

import argparse
import json
from pathlib import Path
import re
import tempfile


SOURCE = "Stanford AddBiomechanics 1.0"


def write_rows(path, rows):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, suffix=".part", delete=False) as stream:
        temporary = Path(stream.name)
        try:
            for row in rows:
                stream.write((json.dumps(row, sort_keys=True) + "\n").encode())
            stream.flush()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def family(study, name):
    name = name.lower()
    if study == "Santos2017":
        return "quiet-standing-balance"
    if study == "Uhlrich2023" and name.startswith("dj"):
        return "drop-jump"
    if "jump" in name or "hop" in name:
        return "jump"
    if "stair" in name or "step_up" in name or "step_down" in name:
        return "stairs"
    if "ramp" in name:
        return "ramp-terrain"
    if "transition" in name or "accel" in name or "decel" in name:
        return "gait-transition"
    if "squat" in name or "sit" in name or name.startswith("sts"):
        return "squat-and-sit-to-stand"
    if "balance" in name or "sway" in name:
        return "balance"
    if re.search(r"run|^r[0-9]|jog", name) or study == "Hammer2013":
        return "running"
    if "perturb" in name or study == "Moore2015":
        return "perturbed-gait"
    if "ballet" in name or "dance" in name or "whirl" in name:
        return "dance"
    if "soccer" in name:
        return "sport-kick"
    if any(motion in name for motion in ("worrier", "warrior", "_dog")):
        return "posture"
    if "tread" in name or "walk" in name or "gait" in name or "levelground" in name:
        return "gait"
    if study in {"Tiziana2019", "Han2023"}:
        return "biomechanics-motion"
    return "gait"


def publish_inventory(root):
    rows = [json.loads(line) for journal in sorted((root / "members").glob("*.jsonl"))
            for line in journal.read_text().splitlines()]
    unique = []
    seen = set()
    complete = {(row["split_group"], row["trial_locator"]["original_name"].removesuffix("_full"))
                for row in rows if row["study"] == "Han2023"
                and row["trial_locator"]["original_name"].endswith("_full")}
    for row in sorted(rows, key=lambda item: item["clip_id"]):
        name = row["trial_locator"]["original_name"]
        key = (row["split_group"], name, row["trial_locator"]["split_index"])
        if key in seen or (row["split_group"], name) in complete:
            continue
        seen.add(key)
        if row["source_dataset"] == SOURCE:
            if name.lower().startswith("static"):
                continue
            row["family"] = family(row["study"], name)
            row["split"] = row["source_member"].split("/", 1)[0]
        row.setdefault("license", "CC BY 4.0")
        row["position_semantics"] = ("calibrated-joint-centres" if row["source_dataset"] == SOURCE
                                     else "measured-optical-surface-markers")
        row["axis_up"] = "Z" if row["study"] == "Reznick2021" else "Y"
        row.setdefault("source_duration_s", row["end_frame_exclusive"]/row["fps"])
        row["duration_s"] = row["valid_duration_s"]
        unique.append(row)
    write_rows(root / "inventory.jsonl", unique)
    return sum(row["valid_duration_s"] for row in unique)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    print(f"Inventory {publish_inventory(args.root)/3600:.4f} verified hours")


if __name__ == "__main__":
    main()
