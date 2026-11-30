"""Index Ian Mason's original 100STYLE BVHs inside a single archive."""
import argparse
import csv
import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import zipfile

import numpy as np
from pose_review import pose_sheet, sample_window


FAMILIES = {"BR":"backward_run", "BW":"backward_walk", "FR":"run", "FW":"walk", "ID":"idle",
            "SR":"sideways_run","SW":"sideways_walk","TR1":"transition","TR2":"transition","TR3":"transition"}
DIRECTORY_DIGEST = "34cfb116a7683fb28bd8440e3ac0a6c7ab6a4a461f896de0e00483092cb327a3"
CUTS_DIGEST = "e3c1d2beab6486e083622cef6a5402fe9b20edc75a9963ea30675c67ec29ee82"


def native_members(z):
    files = [i for i in z.infolist() if i.filename.lower().endswith(".bvh")
             and not any(p.startswith((".", "__")) for p in PurePosixPath(i.filename).parts)]
    by_name = {PurePosixPath(i.filename).name:i for i in files}
    if len(files) != len(by_name) or not files:
        raise ValueError("missing or ambiguous BVH members")
    return by_name


def channels(data):
    hierarchy, motion = data.split(b"MOTION", 1)
    stack, names, parents, offsets, active = [], [], [], [], None
    for line in hierarchy.decode().splitlines():
        words = line.split()
        if not words:
            continue
        kind = words[0]
        if kind in ("ROOT","JOINT"):
            active = len(names)
            names.append(words[1]); parents.append(stack[-1] if stack else -1)
            offsets.append(None)
        elif kind == "End":
            active = None
        elif kind == "{":
            stack.append(active)
        elif kind == "}":
            stack.pop()
        elif kind == "OFFSET" and stack[-1] is not None:
            offsets[stack[-1]] = list(map(float, words[1:]))
        elif kind == "CHANNELS":
            expected = (["Xposition","Yposition","Zposition"] if stack[-1] == 0 else [])
            if words[2:] != expected + ["Yrotation","Xrotation","Zrotation"]:
                raise ValueError("unexpected BVH channel schema")
    count, timestep, body = motion.lstrip().split(b"\n",2)
    count = int(count.split(b":")[1])
    if not np.isclose(float(timestep.split(b":")[1]),1/60,atol=.000001):
        raise ValueError("unexpected frame interval")
    frames = np.fromstring(body.decode("ascii"), sep=" ", dtype=np.float32).reshape(count,3+3*len(names))
    if not np.isfinite(frames).all():
        raise ValueError("nonfinite motion")
    return names, parents, np.array(offsets)/100, frames


def joint_transforms(rig, indices):
    names, parents, offsets, frames = rig
    values = frames[indices]
    angles = np.deg2rad(values[:,3:].reshape(len(indices),len(names),3))
    y,x,z = angles.transpose(2,0,1)
    cy,cx,cz = np.cos(y),np.cos(x),np.cos(z)
    sy,sx,sz = np.sin(y),np.sin(x),np.sin(z)
    # Intrinsic BVH channels Y, X, Z; rotate each local rest offset by its parent.
    rot = np.stack((cy*cz+sy*sx*sz, -cy*sz+sy*sx*cz, sy*cx,
                    cx*sz,cx*cz,-sx, -sy*cz+cy*sx*sz, sy*sz+cy*sx*cz,cy*cx),axis=-1)
    rot = rot.reshape(len(indices), len(names),3,3)
    pos = np.empty((len(indices),len(names),3))
    pos[:,0] = values[:,:3]/100 + offsets[0]
    for j,parent in enumerate(parents[1:],1):
        pos[:,j] = pos[:,parent]+rot[:,parent]@offsets[j]
        rot[:,j] = rot[:,parent]@rot[:,j]
    return pos, rot


def joint_positions(rig, indices):
    pos, _ = joint_transforms(rig, indices)
    return pos[:,:,[0,2,1]]


def inspect(z, info, cuts):
    path = PurePosixPath(info.filename)
    style, movement = path.stem.rsplit("_",1)
    start,stop = (int(cuts[style][movement+suffix]) for suffix in ("_START","_STOP"))
    payload = z.read(info)  # zipfile verifies the member CRC before indexing it.
    rig = channels(payload)
    frames = rig[-1]
    if not (0 <= start < stop <= len(frames)):
        raise ValueError(f"invalid published bounds for {path}")
    speed = np.linalg.norm(np.diff(frames[start:stop,:3],axis=0),axis=1)*.6
    peak = int(np.argmax(speed))+start
    poses = joint_positions(rig,np.arange(start,stop,6))
    height = poses[:,0,2]
    flags = []
    if max(speed)>12: flags.append("root_discontinuity")
    if height.max()>2.4 or height.min()<.18: flags.append("unexpected_root_height")
    return dict(clip_id=path.stem,asset="original.zip",member=info.filename,
                frames=len(frames),fps=60,valid_spans=[[start,stop]],duration_s=(stop-start)/60,
                family=FAMILIES[movement],style=style,source_group=style,subject="one source performer",
                quality_status="review" if flags else "accepted",quality_flags=flags,
                max_root_speed_m_s=float(max(speed)),peak_motion_frame=peak,
                pose_sha256=hashlib.sha256(frames[start:stop].tobytes()).hexdigest())


def scan(root):
    catalog = (root/"zenodo-directory.zip").read_bytes()
    cuts = (root/"Frame_Cuts.csv").read_bytes()
    if hashlib.sha256(catalog).hexdigest()!=DIRECTORY_DIGEST or hashlib.sha256(cuts).hexdigest()!=CUTS_DIGEST:
        raise ValueError("published directory or cuts changed")
    cuts = {r["STYLE_NAME"]:r for r in csv.DictReader(io.StringIO(cuts.decode("utf-8-sig")))}
    with zipfile.ZipFile(io.BytesIO(catalog)) as central, zipfile.ZipFile(root/"original.zip") as z:
        official,actual=native_members(central),native_members(z)
        if set(official)!=set(actual) or any((r.CRC,r.file_size)!=(actual[n].CRC,actual[n].file_size)
                                               for n,r in official.items()):
            raise ValueError("the alternative archive differs from the pinned Zenodo BVH collection")
        rows=[inspect(z,actual[k],cuts) for k in sorted(actual)]
        seen=set()
        for r in rows:
            if r["pose_sha256"] in seen: r["quality_status"]="duplicate"
            seen.add(r["pose_sha256"])
        with (root/"inventory.jsonl.part").open("w") as out:
            for r in rows: out.write(json.dumps(r,separators=(",",":"))+"\n")
        (root/"inventory.jsonl.part").replace(root/"inventory.jsonl")
        panel=[("fastest root",max(rows,key=lambda r:r["max_root_speed_m_s"]))]
        for target in ("backward_walk","sideways_run","transition"):
            group=sorted((r for r in rows if r["family"]==target and r["quality_status"]=="accepted"),
                         key=lambda r:r["max_root_speed_m_s"])
            panel.append((target,group[len(group)//2]))
        examples=[]
        for label,r in panel:
            rig=channels(z.read(r["member"]))
            a,b=r["valid_spans"][0]
            idx=sample_window(a,b,r["peak_motion_frame"],60)
            examples.append((label+" | "+r["clip_id"],joint_positions(rig,idx),rig[1],rig[0],idx/60))
        pose_sheet(root/"review.png",examples)
    print(len(rows),"takes;",sum(r["duration_s"] for r in rows if r["quality_status"]=="accepted")/3600,
          "screened hours")


if __name__ == "__main__":
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("dataset",type=Path)
    scan(p.parse_args().dataset)
