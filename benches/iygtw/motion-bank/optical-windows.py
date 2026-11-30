"""Find active intervals in original optical captures without performance annotations.

The published split and frame-validity mask still apply. Each selected
interval has measured movement, with its intended task retained only as context.
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path

import numpy as np
import pyarrow.parquet as pq
from pose_review import pose_sheet, sample_window
from optical_cohorts import participant_cohorts


def spans(mask):
    return np.flatnonzero(np.diff(np.r_[False,mask,False])).reshape(-1,2).tolist()


def screen(root, entry):
    session=entry["release_path"]
    path=root/session/"motions/skeleton.npz"
    with np.load(path,allow_pickle=False) as z:
        p=z["positions_m"]; q=z["quaternions_xyzw"]; t=z["t"]
        valid=z["valid"].copy(); names=z["joint_names"].tolist()
        parents=z["parents"]
        if (p.shape!=(len(t),len(names),3) or q.shape!=(*p.shape[:2],4) or valid.shape!=t.shape or
            not names or names[0]!="Hips" or len(names)!=len(set(names)) or parents.shape!=(len(names),) or
            parents[0]!=-1 or np.any(parents[1:]<0) or np.any(parents[1:]>=np.arange(1,len(names))) or
            float(z["mocap_rate_hz"])!=120 or not np.isfinite(t).all() or not (np.diff(t)>0).all()):
            raise ValueError(f"unexpected pose schema {path}")
        par=z["parents"][1:]; leg=names.index("LeftLeg")
        bones=np.linalg.norm(p[:,1:]-p[:,par],axis=2)
        baseline=np.nanmedian(bones[valid],axis=0) if valid.any() else np.zeros(len(names)-1)
        if not .15<baseline[leg-1]<.75:return None
        valid &= np.isfinite(p).all(axis=(1,2)) & np.isfinite(q).all(axis=(1,2))
        valid &= (np.abs(np.linalg.norm(q,axis=2)-1)<.02).all(axis=1)
        valid &= (np.abs(bones-baseline)<.045).all(axis=1)
        valid[1:] &= (np.diff(t)<1.6/120) & (np.linalg.norm(np.diff(p,axis=0),axis=2).max(axis=1)<.24)
        selected=np.zeros(len(t),dtype=bool)
        observed=set()
        for a in range(240,len(t)-240-239,240):
            b=a+240
            if not valid[a:b].all():continue
            body=p[a:b:6]
            root_speed=np.linalg.norm(np.diff(body[:,0,:2],axis=0),axis=1)*20
            rel=body-body[:,:1]
            limbs=np.linalg.norm(np.diff(rel,axis=0),axis=2)*20
            # Require movement through at least half of each two-second window;
            # brief tracking spikes and the lab's calibration stance fail.
            active=(root_speed>.12) | ((limbs>.22).sum(axis=1)>=3)
            if active.mean()<.55:continue
            selected[a:b]=True
            if np.median(root_speed)>.16:observed.add("root_travel")
            if np.median(limbs[:,[names.index("LeftHand"),names.index("RightHand")]].max(axis=1))>.3:
                observed.add("moving_hands")
        intervals=spans(selected)
        if not intervals:return None
        seconds=sum(b-a for a,b in intervals)/120
        h=hashlib.sha256(p.tobytes());h.update(q.tobytes())
    return dict(clip_id=session+"/motions/skeleton",asset=path.relative_to(root).as_posix(),
                fps=120,frames=len(t),valid_spans=intervals,duration_s=seconds,
                family="measured_travel" if "root_travel" in observed else "measured_body_motion",
                protocol_family=entry["family"],primitive=entry["primitive"],split_group=session,
                split=entry["split"],quality_status="accepted",observed_labels=sorted(observed),
                pose_sha256=h.hexdigest())


def render(root,directory,rows):
    # One central example and the largest retained fraction per protocol family.
    # This makes long, largely stationary captures accidentally accepted visible.
    selected=[]
    for family in sorted({r["protocol_family"] for r in rows}):
        group=sorted((r for r in rows if r["protocol_family"]==family),
                     key=lambda r:(r["duration_s"]*r["fps"]/r["frames"],r["clip_id"]))
        for r in [group[len(group)//2],group[-1]]:
            if not selected or r!=selected[-1]:selected.append(r)
    panels=[]
    for r in selected:
        with np.load(root/r["asset"],allow_pickle=False) as z:
            a,b=max(r["valid_spans"],key=lambda pair:pair[1]-pair[0])
            idx=sample_window(a,b,(a+b)//2,120)
            label=f"{r['primitive']}  {r['family']}  {r['clip_id'].split('/')[3]}"
            panels.append((label,z["positions_m"][idx],z["parents"],z["joint_names"].tolist(),z["t"][idx]))
    for i in range(0,len(panels),4):pose_sheet(directory/f"review-{i//4}.png",panels[i:i+4])
    (directory/"review-selection.json").write_text(json.dumps([r["clip_id"] for r in selected],indent=2)+"\n")


def run(root,available):
    entries=pq.read_table(root/"metadata/sessions.parquet").to_pylist()
    cohorts=participant_cohorts(root)
    eligible=[r for r in entries if not r["has_annotation"] and r["release_path"] in cohorts
              and r["skeleton_valid"] is not None and r["skeleton_valid"]>=.97]
    rows=[]
    for r in eligible:
        checkpoint=root/r["release_path"]/"screen.json"
        if not checkpoint.exists() and available:continue
        if not checkpoint.is_file():raise FileNotFoundError(checkpoint)
        row=screen(root,r)
        if row:rows.append(row)
    if not rows:raise ValueError("no active complete optical windows")
    directory=root/("unlabelled-preview" if available else "unlabelled")
    directory.mkdir(exist_ok=True)
    outfile=directory/"inventory.jsonl"
    with outfile.with_suffix(".part").open("w") as out:
        for row in rows:out.write(json.dumps(row,separators=(",",":"))+"\n")
    outfile.with_suffix(".part").replace(outfile)
    render(root,directory,rows)
    print(len(rows),"sessions",sum(r["duration_s"] for r in rows)/3600,"hours",Counter(r["family"] for r in rows))


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("root",type=Path);cli.add_argument("--available",action="store_true")
    args=cli.parse_args();run(args.root,args.available)
