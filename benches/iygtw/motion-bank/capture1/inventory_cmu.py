#!/usr/bin/env python3
import hashlib, json, re, sys
from pathlib import Path

FPS = {"01": 120.0, "16": 120.0, "82": 120.0, "107": 120.0}
LABELS = {"01": "playground_contact_evidence", "16": "jump", "82": "jump_fall_contact", "107": "obstacle_locomotion"}

def frames(path):
    return sum(1 for line in path.read_text(errors="replace").splitlines() if line and line[0].isdigit() and line.split()[0].isdigit())

def main(root, out):
    rows=[]
    for amc in sorted(Path(root).glob("*.amc")):
        s, trial = amc.stem.split("_")
        n=frames(amc); fps=FPS[s]
        rows.append({
            "clip_id": "cmu/" + amc.stem, "fps": fps, "nominal_fps": fps,
            "frames": n, "frame_start": 0, "frame_end_exclusive": n,
            "duration_s": round(n/fps,6), "source_duration_s": round(n/fps,6),
            "label": LABELS[s], "family": "gameplay_capture",
            "source": "CMU Graphics Lab Motion Capture Database",
            "source_asset": "http://mocap.cs.cmu.edu/allasfamc.zip#all_asfamc/subjects/%s/%s.amc" % (s, amc.stem),
            "file": str(amc), "skeleton_file": str(Path(root)/(s+'.asf')),
            "performer_or_subject": "CMU subject " + s,
            "content_hash": "sha256:" + hashlib.sha256(amc.read_bytes()).hexdigest(),
            "quality_status": "verified_native_asf_amc",
            "license": "CMU custom: free use; commercial products allowed; no direct data resale",
            "split": "original",
            "evidence_note": "label follows official CMU search/category description; native marker motion, no collision assertion",
        })
    with open(out,"w") as f:
        for row in rows: f.write(json.dumps(row, sort_keys=True)+"\n")
    print(json.dumps({"clips":len(rows),"hours":round(sum(r['duration_s'] for r in rows)/3600,4)}))
if __name__ == '__main__': main(sys.argv[1],sys.argv[2])
