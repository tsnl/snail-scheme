"""Build a deterministic game-motion manifest from locally verified source inventories.

Source files stay in their native representation. All frame bounds are zero-based
and end-exclusive. Clock time is counted once for synchronized actors and views.
"""
import argparse
import collections
import csv
import functools
import hashlib
import heapq
import gzip
import shutil
import json
import math
from pathlib import Path
import random
import tempfile


# These relative shares decide which examples to leave out when the pool is
# oversubscribed. A small category contributes all its eligible motion.
WEIGHTS = dict(travel=24, transitions=10, aerial=10, recovery=12, obstacle=8,
               carrying=11, manipulation=8, performance=10, posture=5, misc=2)
SOURCES = {
    "sprong":("sprong/inventory.jsonl","SprongMotion-100K","CC BY 4.0"),
    "robo":("robomocap/inventory.jsonl","RoboMoCap","CC BY 4.0"),
    "robo_active":("robomocap/unlabelled/inventory.jsonl","RoboMoCap active unannotated intervals","CC BY 4.0"),
    "accad":("supplement/accad/inventory.jsonl","ACCAD Open Motion Project","CC BY 3.0 Unported"),
    "mpi":("supplement/mpi-embm/inventory.jsonl","MPI EMBM","CC BY 4.0"),
    "impact":("perturbations/inventory.jsonl","DeCIMo shoulder perturbations","CC BY 4.0"),
    "style":("100style/inventory.jsonl","100STYLE","CC BY 4.0"),
    "mosaic":("supplement/mosaic/inventory.jsonl","MOSAIC original human captures","CDLA-Permissive-2.0"),
    "hold":("gameplay-capture/hold_inventory_all_original.jsonl","HOLD","CC BY 4.0"),
    "cmu":("gameplay-capture/cmu_bulk_inventory.jsonl","CMU Graphics Lab","CMU use terms"),
    "bio":("biomechanics/inventory.jsonl","AddBiomechanics","CC BY 4.0"),
    "deepdance":("supplement/deepdance/inventory.jsonl","DeepDance","CC BY 4.0"),
    "aist":("supplement/aistplusplus/inventory.jsonl","AIST++ annotations","CC BY 4.0"),
    "directed":("directed/inventory.jsonl","Kimodo directed source-conditioned motion","NVIDIA Open Model and parent attribution"),
    "kimodo":("../kimodo/fullbody-paths-v1/review/candidates.csv","Kimodo SOMA v1.2 directed samples","NVIDIA Open Model"),
}


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f,"sha256").hexdigest()


def ticket(text):
    return int.from_bytes(hashlib.sha256(text.encode()).digest()[:8],"big")


def read_rows(path, hasher=None):
    # Read and hash the very same open file even while an importer publishes a replacement.
    with path.open("rb") as f:
        for line in f:
            if hasher is not None:hasher.update(line)
            yield json.loads(line)

def cmu_metadata(base):
    cases=base/"gameplay_challenge.jsonl"
    labels={r["clip_id"]:r for r in read_rows(cases)} if cases.is_file() else {}
    pairs=base/"cmu_paired_subjects.jsonl"
    actors={}
    if pairs.is_file():
        for group in read_rows(pairs):
            for take in group["takes"]:
                if not take["matching_frame_count"]:continue
                primary=f"cmu/{group['subject_a']:02}_{take['take']:02}"
                secondary=f"cmu/{group['subject_b']:02}_{take['take']:02}"
                actors[primary]=("primary",secondary,group["pair_id"])
                actors[secondary]=("secondary",primary,group["pair_id"])
    return labels,actors


def category(family, primitive):
    s=family.lower().replace("-","_")
    if primitive in ("DR08","DR09","P26","P27","P28","P29","P41","P42","P43","P44"):
        return "obstacle"
    if primitive.startswith("D") and primitive[1:].isdigit():
        n=int(primitive[1:])
        if n in (18,21,31,32,33,34,38,47,49,50,51,52): return "aerial"
        if n in (9,10,11): return "recovery"
        if n in (2,7,8,53,54): return "transitions"
        if n in (4,5): return "manipulation"
        if 13<=n<=30 or n in (39,40): return "performance"
        if n>=35 or n==12: return "travel"
    if primitive.startswith("P") and primitive[1:].isdigit() and int(primitive[1:]) in (
            4,5,6,7,8,9,10,11,12,13,17,18,19,20,21,22,23,24,25,30,31,32,33,34,39): return "transitions"
    if any(word in s for word in ("recover","fall","trip","stagger","balance","slip","roll")): return "recovery"
    if any(word in s for word in ("jump","leap","hop","land","aerial")): return "aerial"
    if any(word in s for word in ("obstacle","climb","vault","collis","parkour","stairs","terrain")): return "obstacle"
    if any(word in s for word in ("transfer","carry","carrying","locomanipulation","composite")): return "carrying"
    if any(word in s for word in ("turn","transition","pivot","start_stop")): return "transitions"
    if any(word in s for word in ("walk","run","locomotion_primitives","locomotion","crawl","sprint","gait")):
        return "posture" if s=="locomotion_posture_dynamics" else "travel"
    if any(word in s for word in ("dance","sport","gesture","perform","martial","shuffle")): return "performance"
    if any(word in s for word in ("manipulation","object","reach","interaction","environment_coupled")): return "manipulation"
    if any(word in s for word in ("idle","pose","posture","sit","stand","kneel","squat")): return "posture"
    return "misc"


@functools.lru_cache(maxsize=100_000)
def local_asset(root, base, value):
    p=(base/value).resolve()
    # Kimodo lives next to the bank, under the same dedicated dataset root.
    if not p.is_relative_to(root.parent) or not p.is_file():
        raise ValueError(f"missing source asset or path outside the dataset: {p}")
    return str(p.relative_to(root.parent))


def normalize(root, key, raw, base, cohorts):
    status=raw.get("quality_status")
    if key=="cmu" and (not raw.get("finite") or not raw.get("physically_plausible")):
        return
    if status not in ("accepted","verified_bvh_postprocessed","screened_finite_plausible"):
        return
    clip=raw["clip_id"]
    if "mirror" in clip.lower() or (key=="robo" and raw["performer_slot"]!="skeleton"):
        return
    family=raw["family"]
    fps=float(raw["fps"])
    primitive=raw.get("primitive","")
    group=raw.get("split_group",raw.get("source_group",raw.get("subject",clip)))
    source_split=raw.get("split")
    split_hint=source_split
    variant=raw.get("style",primitive or family)
    evidence="source capture protocol"
    asset=raw.get("asset",raw.get("file"))
    locator={k:raw[k] for k in ("row","member","trial_locator","object_track","annotation") if raw.get(k) is not None}
    if key=="sprong":
        group=str(raw["prompt_id"])
        variant=",".join([family,*raw["observed_labels"]])
        evidence="generator caption and measured pose cues"
    elif key in ("robo","robo_active"):
        session=asset.split("/motions/")[0]
        if session not in cohorts: return
        group,split_hint,source_split=cohorts[session]
        secondary=base/session/"motions/skeleton_body1.npz"
        if secondary.exists():
            locator["paired_actor_asset"]=str(secondary.relative_to(root.parent))
        for name in ("object_track","annotation"):
            if name in locator: locator[name]=local_asset(root,base,locator[name])
        evidence=("source-valid optical intervals and capture protocol" if key=="robo" else
                  "measured optical movement in a session without performance annotations")
    elif key=="cmu":
        asset="allasfamc.zip"
        locator.update(member=raw["file_member"],skeleton_member=raw["skeleton_member"])
        variant=raw["label"]
        family=raw.get("verified_family","unspecified_capture")
        group=raw.get("pair_group",clip.split("/")[1].split("_")[0])
        evidence=raw["evidence_note"]
        if raw.get("paired_clip_id"):locator["paired_clip_id"]=raw["paired_clip_id"]
    elif key=="directed":
        group=raw["source_group"].removeprefix("sprong-prompt:")
        variant=raw["family"]
        evidence="synthetic re-sampling of sparse Sprong targets, measured route and foot drift"
    elif key=="bio":
        variant=raw["study"]+"/"+family
        evidence=raw["native_pose_stage"]
        locator["physics_valid_spans"]=raw.get("physics_valid_spans",[])
    elif key=="mpi":
        evidence="source-labelled seated performance"
    elif key=="accad":
        group=raw["asset"].split("_")[0]
    elif key=="deepdance":
        group=clip.split("_")[0]
        evidence="observed 42-marker intervals"
    elif key=="impact":
        evidence="optical body and pole markers, synchronized contact-force measurement"
        locator.update(force_file=local_asset(root,base,raw["force_file"]),force_peak_frame=raw["force_peak_frame"])
    elif key=="mosaic":
        group=asset
        variant=raw["take_label"]
    elif key=="aist":
        source_split=split_hint=raw["source_split"]
        group="/".join((str(raw.get("performer_id")),str(raw.get("choreography_code"))))
        variant=raw["dance_kind"]
    elif key=="style":
        group=raw["style"]
    elif key=="kimodo":
        group=raw["guide"]
        variant=raw["plan"]
        evidence="keyframed trajectory and measured toe drift"
    elif key=="hold":
        group="undisclosed-performer-cohort"
        evidence=raw.get("evidence_note",evidence)
        variant=raw.get("label",family)
    if not math.isfinite(fps) or fps<=0:
        raise ValueError(f"invalid sampling rate for {clip}")
    spans=raw.get("valid_spans") or [[raw.get("start_frame",0),raw.get("end_frame_exclusive",raw.get("end_frame",raw.get("frames")))]]
    last=0
    for a,b in spans:
        if not isinstance(a,int) or not isinstance(b,int) or not 0<=last<=a<b:
            raise ValueError(f"invalid frame addresses for {clip}: {spans}")
        last=b
    duration=sum(b-a for a,b in spans)/fps
    if abs(duration-raw["duration_s"])>max(.02,1/fps):
        raise ValueError(f"source duration disagreement for {clip}")
    comparison=raw.get("pose_sha256",raw.get("content_hash",raw.get("sha256")))
    if not comparison:
        raise ValueError(f"missing source hash for {clip}")
    return dict(id=f"{key}/{clip}",source=key,asset=local_asset(root,base,asset),locator=locator,
                fps=fps,spans=spans,seconds=duration,family=family,stratum=(("travel" if family=="measured_travel" else "misc") if key=="robo_active" else category(family,primitive)),
                group=f"{'robo' if key=='robo_active' else 'sprong' if key=='directed' else key}/{group}",variant=str(variant),source_split=source_split,split_hint=split_hint,
                evidence=evidence,license=raw.get("license") or SOURCES[key][2],dataset=raw.get("source_dataset") or SOURCES[key][1],hash=comparison,primitive=primitive or None,observed=raw.get("observed_labels",[]))


def kimodo(path):
    groups=collections.defaultdict(list)
    with path.open() as stream:
        for row in csv.DictReader(stream): groups[row["plan"]].append(row)
    for plan,rows in sorted(groups.items()):
        options=[r for r in rows if r["max_contact_drift_m"] and float(r["max_contact_drift_m"])<=.06
                 and float(r["max_root_error_m"])<=.25 and float(r["max_frozen_slide_s"])<.25]
        if options:
            r=min(options,key=lambda r:(float(r["max_contact_drift_m"]),float(r["max_root_error_m"]),r["file"]))
            base=path.parent.parent
            guide=json.loads((base/plan/"plan.json").read_bytes())["guide"]
            yield dict(r,clip_id=plan,asset=r["file"],guide=guide,fps=30,frames=int(r["frames"]),
                       duration_s=int(r["frames"])/30,quality_status="accepted")


def load(root):
    from optical_cohorts import participant_cohorts
    cohorts=participant_cohorts(root/"robomocap") if (root/"robomocap/metadata/sessions.parquet").is_file() else {}
    candidates=[]
    inventories={}
    cmu_labels,cmu_pairs=cmu_metadata(root/"gameplay-capture")
    for key,(relative,name,license_) in SOURCES.items():
        path=root/relative
        if key=="robo" and not path.is_file():
            path=root/"robomocap"/"inventory.partial.jsonl"
        if key=="robo_active" and not path.is_file():
            path=root/"robomocap"/"unlabelled-preview"/"inventory.jsonl"
        if not path.is_file(): continue
        source_hasher=hashlib.sha256()
        pool=kimodo(path) if key=="kimodo" else read_rows(path,source_hasher)
        base=path.parent.parent if key in ("kimodo","robo_active") else path.parent
        seen=set()
        count=0
        for raw in pool:
            if key=="cmu":
                pair=cmu_pairs.get(raw["clip_id"])
                if pair and pair[0]=="secondary":continue
                if pair:raw=dict(raw,paired_clip_id=pair[1],pair_group=pair[2])
                case=cmu_labels.get(raw["clip_id"])
                if case:raw=dict(raw,verified_family=case["label"],evidence_note=case["description"])
            r=normalize(root,key,raw,base,cohorts)
            if r is None: continue
            # A source hash may identify a window (Sprong, MOSAIC) or an
            # entire capture file (CMU). Spans disambiguate the latter.
            signature=(r["hash"],tuple(map(tuple,r["spans"])))
            if signature in seen: continue
            seen.add(signature)
            candidates.append(r);count+=1
        inventories[key]=dict(name=name,license=license_,inventory=str(path.relative_to(root)),sha256=digest(path) if key=="kimodo" else source_hasher.hexdigest(),eligible=count)
    return candidates,inventories


def splits(rows):
    official=collections.defaultdict(set)
    for r in rows:
        s={"validation":"val","held":"val","development":"val"}.get(r["split_hint"],r["split_hint"])
        if s in ("train","val","test"):
            official[r["group"]].add(s)
    for r in rows:
        available=official[r["group"]]
        bucket=ticket(r["group"])%100
        r["split"]=next((s for s in ("test","val","train") if s in available),
                        "test" if bucket<5 else "val" if bucket<10 else "train")
    return sum(len(options)>1 for options in official.values())


def interleave(groups,weights):
    queues=[(0.,name,iter(seq)) for name,seq in sorted(groups.items())]
    heapq.heapify(queues)
    while queues:
        used,name,it=heapq.heappop(queues)
        row=next(it,None)
        if row is not None:
            yield row
            heapq.heappush(queues,(used+row["seconds"]/weights.get(name,1),name,it))


def balanced(rows):
    variants=collections.defaultdict(lambda:collections.defaultdict(list))
    for r in rows:
        key=r["source"]+"/"+r["variant"]
        variants[r["stratum"]][key].append(r)
    for groups in variants.values():
        for key,values in groups.items():
            values.sort(key=lambda r:r["id"])
            random.Random(ticket(key)).shuffle(values)
    return interleave({cat:interleave(groups,{}) for cat,groups in variants.items()},WEIGHTS)


def cut(row,remaining):
    if remaining>=row["seconds"]:return row
    frames=math.floor(remaining*row["fps"]+1e-7)
    if frames<max(2,math.ceil(.5*row["fps"])):return None
    spans=[]
    for a,b in row["spans"]:
        length=min(b-a,frames)
        if length:spans.append([a,a+length])
        frames-=length
        if not frames:break
    return dict(row,spans=spans,seconds=sum(b-a for a,b in spans)/row["fps"])


def hours(rows,field):
    result=collections.defaultdict(list)
    for r in rows: result[r[field]].append(r["seconds"])
    return {k:math.fsum(v)/3600 for k,v in sorted(result.items())}


def save_pool(path, rows, sources):
    with gzip.GzipFile(filename=str(path), mode="wb", compresslevel=1, mtime=0) as f:
        def emit(value):
            f.write((json.dumps(value,separators=(",",":"),sort_keys=True)+"\n").encode())
        emit(sources)
        for row in rows:emit(row)

def load_pool(path):
    with gzip.open(path,"rb") as f:
        sources=json.loads(next(f))
        return [json.loads(line) for line in f],sources

def release(root,dest,target,from_pool=None):
    rows,sources=load_pool(from_pool) if from_pool else load(root)
    conflict=splits(rows)
    selected=[]
    used=0.
    quiet=0.
    for r in balanced(rows):
        room=target*3600-used
        if r["family"]=="quiet-standing-balance":
            # Retain postural baselines across trials without hours of stationary calibration.
            room=min(room,15.,max(0.,1800.-quiet))
        item=cut(r,room)
        if item and r["family"]=="quiet-standing-balance":quiet+=item["seconds"]
        if item:
            selected.append(item);used+=item["seconds"]
        if target*3600-used<.5:break
    if dest.name=="game-v1" and target*3600-used>.5:
        raise ValueError(f"The snapshot has only {used/3600:.4f} selected hours for the requested {target:g}")
    selected.sort(key=lambda r:r["id"])
    seconds=math.fsum(r["seconds"] for r in selected)
    summary=dict(target_hours=target,selected_hours=seconds/3600,shortfall_hours=max(0,target-seconds/3600),
                 selected_clips=len(selected),eligible_hours=math.fsum(r["seconds"] for r in rows)/3600,
                 eligible_by_source=hours(rows,"source"),selected_by_source=hours(selected,"source"),
                 selected_by_family=hours(selected,"family"),selected_by_stratum=hours(selected,"stratum"),
                 selected_by_split=hours(selected,"split"),groups_with_mixed_upstream_splits=conflict,
                 candidate_files=sources)
    # Publish one complete directory. A repeated release must match byte-for-byte.
    dest.parent.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage=Path(tmp)/"release"
        stage.mkdir()
        pool=stage/"candidate-pool.jsonl.gz"
        # The frozen pool preserves this selection even as the live catalog grows.
        if from_pool:shutil.copyfile(from_pool,pool)
        else:save_pool(pool,rows,sources)
        summary["pool_sha256"]=digest(pool)
        credits=Path(__file__).with_name("credits.md")
        shutil.copyfile(credits,stage/"CREDITS.md")
        manifest=stage/"manifest.jsonl"
        with manifest.open("w") as out:
            for row in selected:out.write(json.dumps(row,separators=(",",":"),sort_keys=True)+"\n")
        summary["manifest_sha256"]=digest(manifest)
        (stage/"coverage.json").write_text(json.dumps(summary,sort_keys=True,indent=2)+"\n")
        if dest.exists():
            for f in stage.iterdir():
                if digest(f)!=digest(dest/f.name):raise ValueError("existing release differs; choose a new release directory")
        else:
            stage.rename(dest)
    print(json.dumps({k:summary[k] for k in ("selected_clips","selected_hours","shortfall_hours","manifest_sha256")},indent=2))


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("bank",type=Path)
    cli.add_argument("release_name")
    cli.add_argument("--hours",type=float,default=300)
    cli.add_argument("--from-pool",type=Path,help="Replay a frozen normalized candidate pool")
    a=cli.parse_args()
    if not math.isfinite(a.hours) or a.hours<=0 or Path(a.release_name).name!=a.release_name or a.release_name in (".",".."):
        cli.error("expected a positive hour target and simple release name")
    root=a.bank.resolve()
    release(root,root/"releases"/a.release_name,a.hours,a.from_pool)
