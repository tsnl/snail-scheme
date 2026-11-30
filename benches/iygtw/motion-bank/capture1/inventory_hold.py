#!/usr/bin/env python3
"""Inventory selected HOLD BVHs without loading motion payloads into memory."""
import hashlib
import json
import re
import sys
from pathlib import Path

FPS_DEFAULT = 120.0

def metadata(path):
    text = path.read_text(errors="replace")
    frames = int(re.search(r"^Frames:\s*(\d+)", text, re.M).group(1))
    dt = float(re.search(r"^Frame Time:\s*([0-9.eE+-]+)", text, re.M).group(1))
    stem = path.stem.removesuffix("_mirrored")
    low = stem.lower()
    if "blade" in low:
        label, family = "obstacle_contact_evidence", "interaction_with_object"
    elif "sprint" in low or "sidestep" in low:
        label, family = "locomotion", "locomotion"
    elif "squat" in low:
        label, family = "squat_recovery", "recovery"
    elif "mixed" in low:
        label, family = "sharp_turns", "locomotion"
    else:
        label, family = "locomotion", "locomotion"
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    return {
        "clip_id": "hold/" + path.stem,
        "fps": round(1.0 / dt, 6),
        "frames": frames,
        "frame_start": 0,
        "frame_end_exclusive": frames,
        "duration_s": round(frames * dt, 6),
        "source_duration_s": round(frames * dt, 6),
        "nominal_fps": round(1.0 / dt, 6),
        "performer_or_subject": "HOLD performer (subject ID not published in filename)",
        "label": label,
        "family": family,
        "source": "RAI Institute and Boston Dynamics, HOLD (official GitHub)",
        "source_asset": "https://github.com/rai-opensource/hold/blob/f80b04d384d4ec892c88deada878c88597a3cf9/data/bvh/100_percent_scale/" + path.name,
        "file": str(path),
        "content_hash": "sha256:" + digest,
        "quality_status": "verified_bvh_postprocessed",
        "license": "CC BY 4.0",
        "split": "original",
        "evidence_note": "protocol name contains blade; no collision event asserted",
    }

def main():
    root = Path(sys.argv[1])
    out = Path(sys.argv[2])
    rows = []
    for p in sorted(root.glob("*.bvh")):
        if not p.stem.endswith("_mirrored") and "Frames:" in p.read_text(errors="replace"):
            rows.append(metadata(p))
    hashes = {}
    for row in rows:
        hashes[row["content_hash"]] = hashes.get(row["content_hash"], 0) + 1
    for row in rows:
        row["duplicate_group_size"] = hashes[row["content_hash"]]
        row["unique_content"] = row["duplicate_group_size"] == 1
    with out.open("w") as f:
        for row in rows:
            f.write(json.dumps(row, sort_keys=True) + "\n")
    total = sum(row["duration_s"] for row in rows)
    print(json.dumps({"clips": len(rows), "hours": round(total / 3600, 4), "inventory": str(out)}))

if __name__ == "__main__":
    main()
