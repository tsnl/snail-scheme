"""Select and transform distinct SprongMotion takes into sparse SOMA30 constraints."""

import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import re

import numpy as np
import pyarrow.parquet as pq

SOMA30 = ('Hips','Spine1','Spine2','Chest','Neck1','Neck2','Head','Jaw','LeftEye','RightEye',
          'LeftShoulder','LeftArm','LeftForeArm','LeftHand','LeftHandThumbEnd','LeftHandMiddleEnd',
          'RightShoulder','RightArm','RightForeArm','RightHand','RightHandThumbEnd','RightHandMiddleEnd',
          'LeftLeg','LeftShin','LeftFoot','LeftToeBase','RightLeg','RightShin','RightFoot','RightToeBase')
DESCRIBE = np.array([0, 3, 6, 13, 19, 22, 23, 25, 26, 27, 29])
TARGET_FAMILIES = ('turn', 'stop_restart', 'sidestep', 'leap', 'stumble', 'floor_recovery', 'floor_transition')
SPRONG_PIN = 'dbcb825a6a0a80fa9b6bcd7fe14d04a0ef6bb05f'
CAPTION_PROP = re.compile(
    r'\b(?:props?|furniture|walls?|stairs?|tables?|chairs?|couch|bench|ladder|fence|ledge|rails?|'
    r'box|crate|pole|platform|barrier|obstacle|partner|pushed|objects?|water|rope|cliff|bed|grounding|slam|weapons?|'
    r'crutch(?:es)?|walk(?:ing)? (?:stick|aid)|cane|valves?|levers?|banners?|blankets?|'
    r'cigarettes?|cigar|smoking|suitcase|luggage|shopping bag|basket|'
    r'phone|umbrella|camera|microphone|swords?|pistols?|guns?|rifles?|ball|balloon|'
    r'bicycle|vehicle|motorcycle|car doors?|doors?|cup|bottle|pets?|cat|dog|'
    r'pick(?:s|ing)? (?:something up|up something)|'
    r'reach(?:es|ing)? (?:for|to grab) (?:something|an? item)|'
    r'grabs? something|grabbing something|unexpected blow|arrows?|'
    r'draw(?:s|ing)? (?:a|the) bow|trip(?:s|ping)? over (?:something|an? item))\b', re.I)
RESTART = re.compile(r'\b(?:stop|pause|halt)\w*\b.*\b(?:resum\w+|restart\w*|again|continu\w+|start\w*)\b', re.I)
STOP = re.compile(r'\b(?:stop|pause|halt)\w*\b', re.I)
SIDE = re.compile(r'\b(?:laterally|sideway\w*|side[- ]?step\w*|shuffl\w*)\b', re.I)
FLOOR = re.compile(r'\b(?:kneel\w*|crouch\w*|squat\w*|sit\w* down|li(?:e|es|ying) down|fall\w*|floor|roll\w*)\b', re.I)


def sha(blob):
    return hashlib.sha256(blob).hexdigest()


def token(text):
    return int(sha(text.encode())[:16], 16)


def rows(path):
    with path.open() as data:
        yield from map(json.loads, data)


def screen_prepared_bulk(root):
    if (root/'bulk-recipe.json').exists():
        raise ValueError('Bulk plan is already pinned to a sampling recipe')
    manifest=root/'bulk-plans.jsonl'
    kept,excluded=[],[]
    for line in manifest.read_bytes().splitlines(keepends=True):
        row=json.loads(line)
        match=CAPTION_PROP.search(row['caption'])
        if match:
            excluded.append(dict(row,excluded_phrase=match[0]))
        else:
            kept.append(line)
    if excluded:
        evidence=root/'bulk-plans-missing-contact.jsonl'
        recorded=''.join(json.dumps(row,sort_keys=True)+'\n' for row in excluded)
        if evidence.exists() and evidence.read_text()!=recorded:
            raise ValueError('A prior caption screen is already recorded for this plan')
        temporary_evidence=evidence.with_suffix('.jsonl.part')
        temporary_evidence.write_text(recorded)
        temporary_evidence.replace(evidence)
        temp=manifest.with_suffix('.jsonl.part')
        temp.write_bytes(b''.join(kept))
        temp.replace(manifest)
    print('Caption contact screen',len(kept),'kept',len(excluded),'excluded this pass',flush=True)


def semantic_family(row, caption):
    labels, observed = set(row['labels']), set(row['observed_labels'])
    if 'low_to_upright' in observed and 'recovery' in labels:
        return 'floor_recovery'
    if 'upright_to_low' in observed and FLOOR.search(caption):
        return 'floor_transition'
    if 'trip' in labels and 'travelling' in observed:
        return 'stumble'
    if 'jump' in labels and 'bounded_airborne' in observed:
        return 'leap'
    if STOP.search(caption) and 'travelling' in observed:
        return 'stop_restart'
    if observed & {'travel_left','travel_right'} and SIDE.search(caption):
        return 'sidestep'
    if 'turn' in labels and 'heading_change' in observed:
        return 'turn'
    return None


def source_candidates(root, reserve):
    texts = {row['clip_id']: row['caption'] or '' for row in rows(root/'captions.jsonl')}
    groups, caption_groups, eligible = defaultdict(set), defaultdict(set), []
    for row in rows(root/'inventory.jsonl'):
        text = texts[row['clip_id']]
        group = row['prompt_id']
        caption_id = sha(' '.join(re.findall(r'\w+',text.lower())).encode())
        groups[group].add(row['split'])
        caption_groups[caption_id].add(row['split'])
        if (row['quality_status'] != 'accepted' or row['source_scene'] or row['object_mentioned']
                or row['frames'] < 90 or CAPTION_PROP.search(text)):
            continue
        family = semantic_family(row,text)
        if family:
            row.update(family=family,caption=text,caption_group=caption_id)
            eligible.append(row)
    return [row for row in eligible if len(groups[row['prompt_id']])==1
            and len(caption_groups[row['caption_group']])==1 and row['prompt_id'] not in reserve]


def unique_take_rows(candidates, cap):
    selected, counts, seen, captions = [], Counter(), set(), set()
    def sort_key(row):
        explicit_restart = row['family']=='stop_restart' and bool(RESTART.search(row['caption']))
        return not explicit_restart, token(row['clip_id'])
    for row in sorted(candidates,key=sort_key):
        prompt, caption, family = row['prompt_id'],row['caption_group'],row['family']
        if prompt in seen or caption in captions or counts[family]>=cap:
            continue
        counts[family]+=1
        seen.add(prompt)
        captions.add(caption)
        selected.append(row)
    return sorted(selected,key=lambda row:(row['asset'],row['row']))


def rotations(q):
    w,x,y,z=np.moveaxis(q, -1, 0)
    return np.stack((1-2*(y*y+z*z),2*(x*y-w*z),2*(x*z+w*y),
                     2*(x*y+w*z),1-2*(x*x+z*z),2*(y*z-w*x),
                     2*(x*z-w*y),2*(y*z+w*x),1-2*(x*x+y*y)),axis=-1).reshape((*w.shape,3,3))


def yaw_matrix(angle):
    c,s=np.cos(angle),np.sin(angle)
    zero,one=np.zeros_like(c),np.ones_like(c)
    return np.stack((c,zero,s,zero,one,zero,-s,zero,c),axis=-1).reshape((*c.shape,3,3))


def world(root, local, parents, offsets):
    global_rot=rotations(local)
    pos=np.empty((*local.shape[:2],3),dtype=np.float32)
    pos[:,0]=root
    for j,parent in enumerate(parents[1:],1):
        pos[:,j]=pos[:,parent]+global_rot[:,parent]@offsets[j]
        global_rot[:,j]=global_rot[:,parent]@global_rot[:,j]
    return pos,global_rot


def skeleton(path):
    data=json.loads(path.read_text())
    names,parents=data['names'],data['parents']
    rest=np.asarray(data['rest_joints'],dtype=np.float32)
    rest[1:]-=rest[parents[1:]]
    return np.array([names.index(joint) for joint in SOMA30]),parents,rest


def motion_arrays(batch):
    root,q=batch.column('root_pos'),batch.column('local_quats')
    re,qe=root.offsets.to_numpy(),q.offsets.to_numpy()
    a=root.flatten().flatten().to_numpy().reshape(-1,3)
    b=q.flatten().flatten().flatten().to_numpy().reshape(-1,77,4)
    return [(a[re[i]-re[0]:re[i+1]-re[0]],b[qe[i]-qe[0]:qe[i+1]-qe[0]]) for i in range(len(batch))]


def stream_takes(root,selected):
    by_file=defaultdict(dict)
    for row in selected:
        by_file[row['asset']][row['row']]=row
    for asset,wanted in by_file.items():
        parquet=pq.ParquetFile(root/asset)
        n=0
        for batch in parquet.iter_batches(columns=['id','root_pos','local_quats'],batch_size=128,use_threads=False):
            selected_rows=[(offset,wanted[n+offset]) for offset in range(len(batch)) if n+offset in wanted]
            if selected_rows:
                motion=motion_arrays(batch)
                for offset,row in selected_rows:
                    if batch.column('id')[offset].as_py()!=row['clip_id']:
                        raise ValueError(f"Row locator mismatch for {row['clip_id']}")
                    yield row,*motion[offset]
            n+=len(batch)


def smooth_path(root):
    # Reduce root jitter without replacing stops or sideways weight shifts.
    path=root[:,[0,2]].copy()
    p=np.pad(path,((4,4),(0,0)),mode='edge')
    weights=np.hanning(9)
    return np.stack([np.convolve(p[:,i],weights/weights.sum(),mode='valid') for i in range(2)],axis=1).astype(np.float32)


def stopped_then_restarted(path):
    speed=np.linalg.norm(np.diff(path,axis=0),axis=1)*30
    peaks=np.flatnonzero(speed>.45)
    if len(peaks)<10:
        return []
    quiet=(speed<.18)
    quiet[:peaks[3]+1]=False
    quiet[peaks[-4]:]=False
    edges=np.flatnonzero(np.diff(np.r_[False,quiet,False]))
    intervals=[(int(start),int(end)) for start,end in zip(edges[::2],edges[1::2]) if end-start>=6]
    return list(max(intervals,key=lambda span:span[1]-span[0],default=[]))


def anchors(row,n,stop):
    family=row['family']
    base={0,n-1,n//3,2*n//3}
    event=[]
    if family=='stop_restart':
        if not stop:
            return None
        event=[stop[0]-4,sum(stop)//2,stop[1]+6]
    if family=='leap':
        start,end=max(row['metrics']['flight_intervals'],key=lambda span:span[1]-span[0])
        event=[start-4,(start+end)//2,end+4]
    if family in ('floor_recovery','floor_transition'):
        low=row['metrics']['lowest_head_frame']
        event=[low-8,low,low+8]
    if family=='stumble':
        low=row['metrics']['lowest_head_frame']
        event=[low-7,low,low+7]
    for frame in event:
        if 5<=frame<n-5:
            base={key for key in base if abs(frame-key)>4}
            base.add(frame)
    return np.asarray(sorted(base),dtype=np.int16)


def directed_motion(row,root,qs,skel):
    index,parents,offsets=skel
    n=len(root)
    if n!=row['frames'] or not np.isfinite(root).all() or not np.isfinite(qs).all():
        raise ValueError(f"Pose shape or finite mismatch for {row['clip_id']}")
    smooth=smooth_path(root)
    keys=anchors(row,n,stopped_then_restarted(smooth) if row['family']=='stop_restart' else [])
    if keys is None:
        return None
    descriptors=np.linspace(0,n-1,10).round().astype(np.int16)
    all_frames=np.unique(np.r_[keys,descriptors])
    root_angle=np.arctan2(rotations(qs[:1,0])[0,0,2],rotations(qs[:1,0])[0,2,2])
    face=yaw_matrix(-root_angle)
    source_path=(smooth-smooth[0])@face[np.ix_([0,2],[0,2])].T
    travel=np.cumsum(np.r_[0,np.linalg.norm(np.diff(source_path,axis=0),axis=1)])
    u=travel/max(float(travel[-1]),.001)
    seed=token('iygtw/directed/v1/'+row['clip_id'])
    rng=np.random.default_rng(seed)
    sign=rng.choice([-1,1])
    amp=np.deg2rad(rng.uniform(10,22) if row['family']=='leap' else rng.uniform(18,38))
    yaw=(sign*amp*u).astype(np.float32)
    # Do not re-direct a planted floor transition or add root travel to it.
    if row['family'] in ('floor_recovery','floor_transition'):
        yaw*=.35
    midpoint=(yaw[1:]+yaw[:-1])/2
    steer=yaw_matrix(midpoint)[:,[0,2]][:,:,[0,2]]
    factor=1.+float(rng.uniform(.05,.14))*sign
    delta=np.einsum('nij,nj->ni',steer,np.diff(source_path,axis=0))*factor
    target_path=np.vstack((np.zeros(2,np.float32),np.cumsum(delta,axis=0))).astype(np.float32)
    p,r=world(root[all_frames],qs[all_frames],parents,offsets)
    p,r=p[:,index],r[:,index]
    p=p-p[:,[0],:]*[1,0,1]
    p=p@face.T
    r=face@r
    k=np.searchsorted(all_frames,keys)
    d=np.searchsorted(all_frames,descriptors)
    transform=yaw_matrix(yaw[keys])
    target=p[k]@transform.transpose(0,2,1)
    target[:,:,[0,2]]+=target_path[keys,None]
    signature=(p[d][:,DESCRIBE]+np.pad(source_path[descriptors],((0,0),(0,1)))[:,None,[0,2,1]]*.3).astype(np.float32)
    return keys,target.astype(np.float32),(transform[:,None]@r[k]).astype(np.float32),target_path,source_path,descriptors,p[d].astype(np.float32),signature,seed


def select_spread(items, limit):
    accepted,signatures=[],defaultdict(list)
    for row,payload in sorted(items,key=lambda item: token('spread:'+item[0]['clip_id'])):
        family=row['family']
        signature=payload[-2]
        known=signatures[family]
        if len(known)>=limit:
            continue
        if known and np.any(np.mean(np.sum((np.asarray(known)-signature)**2,axis=-1),axis=(1,2))<.082**2):
            continue
        known.append(signature)
        accepted.append((row,payload))
    return accepted


def write(root,items, pilot):
    mode='pilot' if pilot else 'bulk'
    folder=root/(mode+'-plans')
    folder.mkdir(parents=True,exist_ok=True)
    groups=defaultdict(list)
    for row,payload in items:
        groups[row['family']].append((row,payload))
    counts=Counter()
    manifest=root/(mode+'-plans.jsonl.part')
    with manifest.open('w') as out:
        for turn in range(max(map(len,groups.values()),default=0)):
            for family in TARGET_FAMILIES:
                if turn>=len(groups[family]):
                    continue
                row,(keys,pos,rot,path,original_path,frames,original_body,_,seed)=groups[family][turn]
                name=row['clip_id']
                asset=folder/(name+'.npz')
                np.savez_compressed(asset,keys=keys,positions=pos,rotations=rot,path=path,original_path=original_path,
                                    source_frames=frames,source_body=original_body)
                spec={key:row[key] for key in ('clip_id','split','family','prompt_id','caption_group','frames','fps','caption')}
                spec.update(parent_asset=row['asset'],parent_row=row['row'],parent_pose_sha256=row['pose_sha256'],
                            parent_revision=SPRONG_PIN,seed=seed&0xFFFFFFFF,plan_asset=asset.relative_to(root).as_posix(),
                            plan_sha256=sha(asset.read_bytes()))
                out.write(json.dumps(spec,sort_keys=True,separators=(',',':'))+'\n')
                counts[family]+=1
    manifest.replace(manifest.with_suffix(''))
    print(mode,dict(counts),sum(counts.values()),flush=True)


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('sprong',type=Path)
    cli.add_argument('root',type=Path)
    cli.add_argument('--pilot',action='store_true')
    cli.add_argument('--screen-prepared-bulk',action='store_true')
    cli.add_argument('--per-family',type=int,default=1450)
    args=cli.parse_args()
    pinned=json.loads((args.sprong/'source.json').read_text())
    if pinned['revision']!=SPRONG_PIN:
        raise ValueError('Unexpected source revision')
    if args.screen_prepared_bulk:
        screen_prepared_bulk(args.root)
        return
    reserve={row['prompt_id'] for row in rows(args.root/'pilot-plans.jsonl')} if not args.pilot else set()
    candidates=source_candidates(args.sprong,reserve)
    print('eligible captions',dict(Counter(row['family'] for row in candidates)),flush=True)
    selected=unique_take_rows(candidates,45 if args.pilot else args.per_family*3)
    skel=skeleton(args.sprong/'skeleton/soma77.json')
    products=[]
    for row,root,qs in stream_takes(args.sprong,selected):
        payload=directed_motion(row,root,qs,skel)
        if payload:
            products.append((row,payload))
    write(args.root,select_spread(products,3 if args.pilot else args.per_family),args.pilot)


if __name__=='__main__':
    main()
