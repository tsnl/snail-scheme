#!/usr/bin/env python3
"""Screen every original CMU AMC member in the official bulk archive."""
import hashlib, importlib.util, json, math, re, sys, zipfile
from collections import Counter
from pathlib import Path

PACK = Path(__file__).parents[2] / "pack-corpus.py"
spec = importlib.util.spec_from_file_location("pack_corpus", PACK)
pack = importlib.util.module_from_spec(spec); spec.loader.exec_module(pack)
LABELS = {"01":"playground_contact", "03":"uneven_terrain", "16":"locomotion_jump", "74":"slope_locomotion", "75":"jump_hopscotch", "76":"avoidance", "77":"careful_actions", "81":"box_jump_ledge", "82":"jump_push_fall", "83":"steps", "85":"jumps_flips", "86":"sports_jump", "87":"acrobatics", "88":"acrobatics", "89":"acrobatics", "90":"acrobatics", "107":"walking_obstacles", "118":"jumping", "127":"action_obstacles", "128":"action_locomotion", "139":"action_walks", "140":"getting_up"}

def count_frames(text):
    return sum(1 for line in text.splitlines() if line and line[0].isdigit() and line.split()[0].isdigit())

def screen(z, member, cache):
    m = re.search(r"subjects/(\d+)/(\d+)_(\d+)\.amc$", member); subject, take = m.group(1), int(m.group(3))
    raw = z.read(member); amc = raw.decode("ascii", "replace"); asf_member = f"all_asfamc/subjects/{subject}/{subject}.asf"
    if subject not in cache: cache[subject] = pack.skeleton(z.read(asf_member).decode("ascii", "replace"))
    n = count_frames(amc); finite = plausible = True; max_step = 0.0
    try:
        points = pack.positions(cache[subject], amc); finite = bool(points.size and all(map(math.isfinite, points.ravel())))
        if len(points) > 1:
            step = points[1:,0] - points[:-1,0]; max_step = float((step**2).sum(axis=1).max() ** .5 * 0.056444); plausible = max_step < 2.0
    except Exception: finite = plausible = False
    label = LABELS.get(subject, "unknown")
    if subject == "82" and take == 15: label = "protocol_fall_hard_negative"
    if subject == "107": label = "locomotion_obstacle_context"
    return {"clip_id":f"cmu/{subject}_{take:02d}", "source":"CMU Graphics Lab Motion Capture Database", "source_asset":f"http://mocap.cs.cmu.edu/allasfamc.zip#{member}", "file_member":member, "skeleton_member":asf_member, "performer_or_subject":f"CMU subject {subject}", "subject_group_split":f"subject-{int(subject)%5}", "split":"test" if int(subject)%5==0 else ("validation" if int(subject)%5==1 else "train"), "fps":120.0, "nominal_fps":120.0, "fps_provenance":"nominal; ASF/AMC has no rate field; CMU metadata says 120 Hz", "frames":n, "frame_start":0, "frame_end_exclusive":n, "duration_s":round(n/120.0,6), "source_duration_s":round(n/120.0,6), "label":label, "family":"gameplay_capture", "content_hash":"sha256:"+hashlib.sha256(raw).hexdigest(), "quality_status":"screened_finite_plausible" if finite and plausible else "screen_reject", "finite":finite, "physically_plausible":plausible, "max_root_step_m":round(max_step,6), "license":"CMU custom: free use; commercial products allowed; no direct data resale", "evidence_note":"official subject-group label" if label != "unknown" else "official bulk archive; label unknown"}

def main(archive, output):
    rows=[]; cache={}
    with zipfile.ZipFile(archive) as z:
        members=sorted(n for n in z.namelist() if re.search(r"subjects/\d+/\d+_\d+\.amc$", n))
        for i,m in enumerate(members):
            rows.append(screen(z,m,cache))
            if i and i%250==0: print(i, file=sys.stderr)
    counts = Counter(r['content_hash'] for r in rows)
    for row in rows:
        row['unique_content'] = counts[row['content_hash']] == 1
        row['duplicate_group_size'] = counts[row['content_hash']]
    with open(output,'w') as f:
        for row in rows: f.write(json.dumps(row,sort_keys=True)+'\n')
    good=sum(r['quality_status']=='screened_finite_plausible' for r in rows); print(json.dumps({"clips":len(rows),"accepted":good,"hours":round(sum(r['duration_s'] for r in rows if r['quality_status']=='screened_finite_plausible')/3600,4)}))
if __name__=='__main__': main(sys.argv[1],sys.argv[2])
