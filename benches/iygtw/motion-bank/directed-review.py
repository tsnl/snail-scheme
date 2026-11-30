"""Audit directed reference receipts and render representative and worst trajectories."""

import argparse
from collections import Counter, defaultdict
import hashlib
import importlib
import json
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

sprong=importlib.import_module('sprong-review')
plan=importlib.import_module('directed-plan')


def digest(path):
    with path.open('rb') as contents:
        return hashlib.file_digest(contents,'sha256').hexdigest()


def atomic(path,data):
    temp=path.with_suffix(path.suffix+'.part')
    temp.write_text(data)
    temp.replace(path)


def records(root,mode):
    rows=[]
    plans={item['clip_id']:item for item in plan.rows(root/(mode+'-plans.jsonl'))}
    checked,receipts=set(),set()
    for file in sorted((root/mode).glob('*/*.json')):
        row=json.loads(file.read_text())
        spec=plans[row['clip_id']]
        key=(row['clip_id'],row['denoising_steps'])
        if key in receipts or any(row[field]!=value for field,value in spec.items()):
            raise ValueError(f'Duplicate or mismatched receipt {file}')
        receipts.add(key)
        if row['clip_id'] not in checked:
            if digest(root/row['plan_asset'])!=row['plan_sha256']:
                raise ValueError(f'Bad source anchor archive {row["plan_asset"]}')
            checked.add(row['clip_id'])
        asset=row['asset']
        if asset and digest(root/asset)!=row['sha256']:
            raise ValueError(f'Bad output archive {asset}')
        rows.append(row)
    return rows


def caps(rows,mode):
    statistics={}
    for steps in sorted({row['denoising_steps'] for row in rows}):
        group=[row for row in rows if row['denoising_steps']==steps]
        accepted=[row for row in group if row['quality_status']=='accepted']
        reports=defaultdict(lambda:Counter())
        for row in group:
            reports[row['family']][row['quality_status']]+=1
        characteristics={}
        for key in ('path_p95_m','key_pos_rms_m','contact_drift_peak_m','parent_pose_delta_rms_m'):
            pool=[row['metrics'][key] for row in accepted if key in row['metrics']]
            characteristics[key]={'median':float(np.median(pool)),'maximum':max(pool)} if pool else None
        statistics[str(steps)]=dict(samples=len(group),accepted=len(accepted),
                                  accepted_seconds=sum(row['frames'] for row in accepted)/30,
                                  by_family=reports,measured=characteristics,
                                  rejected_flags=Counter(flag for row in group for flag in row['quality_flags']))
    groups=[row['source_group'] for row in rows if row['quality_status']=='accepted']
    if mode=='bulk' and len(groups)!=len(set(groups)):
        raise ValueError('Bulk contains more than one accepted candidate per source prompt')
    if mode=='pilot':
        paired=defaultdict(dict)
        for row in rows:
            if 'contact_drift_peak_m' in row['metrics']:
                paired[row['source_group']][row['denoising_steps']]=row
        matched=[pair for pair in paired.values() if set(pair)=={50,100}]
        comparisons=[pair[100]['metrics']['contact_drift_peak_m']-pair[50]['metrics']['contact_drift_peak_m']
                     for pair in matched]
        statistics['paired_drift_m']={
            'source_groups':len(matched),
            'median_change_at_100':float(np.median(comparisons)) if comparisons else None,
            'lower_at_100':sum(delta<0 for delta in comparisons),
            'peak_by_steps':{
                steps:max((pair[steps]['metrics']['contact_drift_peak_m'] for pair in matched),default=None)
                for steps in (50,100)},
        }
    statistics['accepted_unique_seconds']=sum({row['source_group']:row['frames'] for row in rows
                                                if row['quality_status']=='accepted'}.values())/30
    return statistics


def score(row):
    data=row['metrics']
    if not data:
        return 20
    return max(data['contact_drift_peak_m']/.30,data['path_p95_m']/.16,data['key_pos_rms_m']/.19)


TRACKING_REVIEW = 'directed-tracking-v1'
SLIDE_LIMITS_M = {'flat_toe_base': .060, 'rolling_toe_tip': .090}


def intervals(mask):
    ends=np.flatnonzero(np.diff(np.r_[False,mask,False]))
    return zip(ends[::2],ends[1::2])


def sliding_event(point, near_floor):
    peak,start_frame,end_frame=0.,None,None
    for start,end in intervals(near_floor):
        for lag in range(5,min(11,end-start)):
            drift=np.linalg.norm(point[start+lag:end]-point[start:end-lag],axis=1)
            index=int(drift.argmax())
            if drift[index]>peak:
                peak,start_frame,end_frame=float(drift[index]),int(start+index),int(start+index+lag)
    return dict(displacement_m=peak,start_frame=start_frame,end_frame_inclusive=end_frame)


def stable_footholds(point, near_floor):
    width=6
    stable=np.convolve(near_floor.astype(np.int8),np.ones(width,dtype=np.int8),mode='valid')==width
    for lag in range(1,width):
        moved=np.linalg.norm(point[lag:lag+len(stable)]-point[:len(stable)],axis=1)
        stable &= moved<=.035
    return [int(frame) for frame in np.flatnonzero(stable)]


def toe_support(poses, contacts, side, toe, bit):
    base,tip=poses[:,toe],poses[:,toe+1]
    predicted=contacts[:,bit].astype(bool)
    tip_near=predicted & (tip[:,1]>=-.045) & (tip[:,1]<=.055)
    flat=tip_near & (np.abs(base[:,1]-tip[:,1])<=.035) & (base[:,1]<=.075)
    rolling=tip_near & ~flat
    floating=predicted & (np.minimum(base[:,1],tip[:,1])>.085)
    floating_span=max(intervals(floating),key=lambda ab:ab[1]-ab[0],default=(0,0))
    flat_point,tip_point=base[:,[0,2]],tip[:,[0,2]]
    footholds=sorted(set(stable_footholds(flat_point,flat)+stable_footholds(tip_point,rolling)))
    return dict(side=side,predicted_frames=int(predicted.sum()),flat_frames=int(flat.sum()),
                rolling_frames=int(rolling.sum()),floating_frames=int(floating.sum()),
                longest_floating_span=[int(x) for x in floating_span],
                stable_foothold_spans=[[int(a),int(b+5)] for a,b in intervals(np.isin(np.arange(len(base)),footholds))],
                flat_toe_base=sliding_event(flat_point,flat),rolling_toe_tip=sliding_event(tip_point,rolling))


def stop_evidence(poses, support):
    path=np.pad(poses[:,0][:,[0,2]],((4,4),(0,0)),mode='edge')
    weights=np.hanning(9)
    smoothed=np.stack([np.convolve(axis,weights/weights.sum(),mode='valid') for axis in path.T],axis=1)
    speed=np.linalg.norm(np.diff(smoothed,axis=0),axis=1)*30
    motion=[(a,b) for a,b in intervals(speed>.40) if b-a>=3]
    holds=[span for foot in support for span in foot['stable_foothold_spans']]
    pauses=[]
    for a,b in intervals(speed<.23):
        if b-a<6 or not any(min(b,q)-max(a,p)>=4 for p,q in holds):
            continue
        before=any(y<=a for x,y in motion)
        after=any(x>=b for x,y in motion)
        if before or after:
            pauses.append(dict(start_frame=int(a),end_frame_exclusive=int(b),moving_before=before,moving_after=after))
    return pauses


def semantic_evidence(row,poses,support):
    names={'turn':'end_heading_change_deg','leap':'longest_bounded_flight_frames',
           'floor_transition':'tallest_to_low_head_m','floor_recovery':'low_to_tall_head_m',
           'stop_restart':'quiet_middle_frames'}
    cue=names.get(row['family'])
    metric={cue:row['metrics'][cue]} if cue else {}
    evidence=dict(caption=row['caption'],family=row['family'],measured_cue=metric)
    if row['family']=='stumble':
        evidence['verifies_step_to_catch']=False
    if row['family']=='stop_restart':
        evidence['grounded_pauses']=stop_evidence(poses,support)
    return evidence


def screen_for_tracking(root, row):
    with np.load(root/row['asset'],allow_pickle=False) as archive:
        poses, contacts=archive['posed_joints'],archive['foot_contacts']
    support=[toe_support(poses,contacts,'left',70,1),toe_support(poses,contacts,'right',75,4)]
    evidence=semantic_evidence(row,poses,support)
    reasons=[]
    missing=plan.CAPTION_PROP.search(row['caption'])
    if missing:
        reasons.append(dict(code='missing_scene_contact',caption_phrase=missing[0]))
    if not any(foot['stable_foothold_spans'] for foot in support):
        reasons.append(dict(code='no_stable_grounded_foothold'))
    if row['family']=='stop_restart' and not evidence['grounded_pauses']:
        reasons.append(dict(code='no_grounded_start_stop_or_restart'))
    for foot in support:
        for phase,limit in SLIDE_LIMITS_M.items():
            event=foot[phase]
            if event['displacement_m']>limit:
                reasons.append(dict(code='sustained_support_slide',side=foot['side'],phase=phase,limit_m=limit,**event))
        a,b=foot['longest_floating_span']
        if (row['family'] in ('turn','stop_restart','sidestep','stumble') and b-a>=8
                and foot['floating_frames']>.25*foot['predicted_frames']):
            reasons.append(dict(code='predicted_toe_support_off_ground',side=foot['side'],start_frame=a,end_frame_exclusive=b))
    return dict(row,tracking_status='review' if reasons else 'accepted',tracking_flags=reasons,
                tracking_review=TRACKING_REVIEW,contact_evidence='model-inferred',
                toe_support=support,semantic_evidence=evidence)


def choices(rows):
    selected=defaultdict(list)
    families=sorted({row['family'] for row in rows})
    for family in families:
        shown=[r for r in rows if r['family']==family and r['asset']]
        passed=sorted((r for r in shown if r['quality_status']=='accepted'),key=score)
        if passed:
            selected['representative'].append(passed[len(passed)//2])
            selected['worst-contact'].append(max(passed,key=lambda r:r['metrics']['contact_drift_peak_m']))
        if shown:
            selected['worst'].append(max(shown,key=score))
    paired=defaultdict(list)
    for row in rows:
        if row['asset'] and row['metrics']:
            paired[row['source_group']].append(row)
    matched=[draws for draws in paired.values() if len(draws)==2]
    for steps in (50,100):
        ordered=[(draw,draws) for draws in matched for draw in draws if draw['denoising_steps']==steps]
        if ordered:
            _, draws=max(ordered,key=lambda item:item[0]['metrics']['contact_drift_peak_m'])
            for draw in sorted(draws,key=lambda row:row['denoising_steps']):
                if draw not in selected['worst-drift-pairs']:
                    selected['worst-drift-pairs'].append(draw)
    return selected


def drift_span(full, contact):
    worst=(0.,0,0)
    for toe,bit in ((70,1),(75,4)):
        limits=np.flatnonzero(np.diff(np.r_[False,contact[:,bit],False]))
        for start,end in zip(limits[::2],limits[1::2]):
            if end-start<4:
                continue
            feet=full[start:end,toe][:,[0,2]]
            dist=np.linalg.norm(feet-feet[0],axis=1)
            maximum=int(dist.argmax())
            worst=max(worst,(float(dist[maximum]),int(start),int(start)+maximum))
    return worst


def sample_frames(row, full):
    n=len(full)
    indices=np.linspace(0,n-1,7).round().astype(int)
    event=None
    if row['family']=='leap':
        event=int(np.argmax(np.min(full[:,[70,71,75,76],1],axis=-1)))
    if row['family'] in ('floor_transition','floor_recovery'):
        event=int(np.argmin(full[:,6,1]))
    if event is not None and 0<event<n-1:
        nearest=np.argmin(np.abs(indices[1:-1]-event))
        indices[nearest+1]=event
    return indices


def paired_frames(motions):
    n=len(motions[0][0])
    intervals=[drift_span(full,contact) for full,contact,*_ in motions]
    frames={0,n-1}
    for _,start,end in intervals:
        frames.update((start,end))
    for _,start,end in sorted(intervals,reverse=True):
        if len(frames)<7:
            frames.add((start+end)//2)
    while len(frames)<7:
        span=max(zip(sorted(frames),sorted(frames)[1:]),key=lambda ab:ab[1]-ab[0])
        frames.add(sum(span)//2)
    return sorted(frames)


def support_frames(row, full):
    events=[foot[phase] for foot in row['toe_support'] for phase in SLIDE_LIMITS_M]
    worst=max(events,key=lambda event:event['displacement_m'])
    start,end=worst['start_frame'],worst['end_frame_inclusive']
    if start is None:
        return sample_frames(row,full)
    n=len(full)
    return sorted({0,max(0,start-5),start,(start+end)//2,end,min(n-1,end+5),n-1})


def read_clip(root,row,bones):
    with np.load(root/row['asset'],allow_pickle=False) as archive:
        full=archive['posed_joints']
        contact=archive['foot_contacts']
    with np.load(root/row['plan_asset'],allow_pickle=False) as plan:
        path=plan['path']
    floor=np.column_stack((path[:,0],np.full(len(path),.015),path[:,1]))
    return full,contact,full[:,bones],floor


def fixed_camera(motions,size):
    guides=np.concatenate([item[3] for item in motions])
    delta=guides[-1]-guides[0]
    angle=(float(np.arctan2(delta[0],delta[2])) if np.linalg.norm(delta)>.15 else 0.)+1.12
    direction=np.array([[np.cos(angle),-.32*np.sin(angle)],
                        [0.,-1.],[-np.sin(angle),-.32*np.cos(angle)]])
    all_points=np.concatenate([item[2].reshape(-1,3) for item in motions]+[guides])
    xy=all_points@direction
    low,high=xy.min(axis=0),xy.max(axis=0)
    center=(high+low)/2
    scale=float(np.min((np.array(size)-[28,38])/np.maximum(high-low,.6)))
    return direction,center,scale


def fixed_tile(motion,parents,frame,size,camera):
    _,contact,joints,floor=motion
    matrix,center,scale=camera
    image=Image.new('RGB',size,'#f1f6f4')
    draw=ImageDraw.Draw(image)

    def view(points):
        return (points@matrix-center)*scale+np.asarray(size)/2+[0,5]

    lower,upper=floor.min(axis=0)-.6,floor.max(axis=0)+.6
    for dim in (0,2):
        other=2-dim
        for value in np.arange(np.floor(lower[dim]*2)/2,upper[dim],.5):
            ends=np.zeros((2,3))
            ends[:,dim]=value
            ends[:,other]=[lower[other],upper[other]]
            draw.line(list(map(tuple,view(ends))),fill='#dce8e3')
    draw.line(list(map(tuple,view(floor))),fill='#6e9fb6',width=1)
    root=joints[:,0].copy()
    root[:,1]=0.
    draw.line(list(map(tuple,view(root[:frame+1]))),fill='#344d52',width=2)
    xy=view(joints[frame])
    for j,parent in enumerate(parents):
        name=sprong.labels.JOINTS[j]
        if parent>=0:
            color='#009a9a' if name.startswith('Left') else '#d96b37' if name.startswith('Right') else '#263743'
            draw.line((tuple(xy[j]),tuple(xy[parent])),fill=color,width=2)
        if (name=='LeftToeBase' and contact[frame,1]) or (name=='RightToeBase' and contact[frame,4]):
            x,y=xy[j]
            draw.ellipse((x-3,y-3,x+3,y+3),fill='#8d2db2')
    draw.text((5,5),f'{frame/30:.2f}s',fill='#263743')
    return image


def filmstrip(root, destination, chosen, bones, parents):
    if not chosen:
        return
    width,height=1190,185
    canvas=Image.new('RGB',(width,height*len(chosen)),'#f4f7f6')
    draw=ImageDraw.Draw(canvas)
    motion_cache=[read_clip(root,row,bones) for row in chosen]
    groups=defaultdict(list)
    for row,motion in zip(chosen,motion_cache,strict=True):
        groups[row['source_group']].append(motion)
    for i,(row,motion) in enumerate(zip(chosen,motion_cache,strict=True)):
        full,contact,*_=motion
        t=i*height
        data=row['metrics']
        status=f"pose {row['quality_status']}"
        if 'tracking_status' in row:
            status+=f" / tracking {row['tracking_status']}"
        header=f"{row['family']}   {row['clip_id']}   {row['denoising_steps']} steps   {status}"
        stats=f"Drift {data['contact_drift_peak_m']:.2f} m   Path P95 {data['path_p95_m']:.2f} m   Pose delta {data['parent_pose_delta_rms_m']:.2f} m"
        draw.text((8,t+5),header,fill='#263743')
        draw.text((8,t+20),stats,fill='#263743')
        cameras=groups[row['source_group']]
        cam=fixed_camera(cameras,(170,144))
        drift_view=destination.stem in ('worst-contact','worst-drift-pairs')
        support_view=destination.stem in ('tracking-worst-contact','tracking-excluded-support')
        indices=(support_frames(row,full) if support_view else paired_frames(cameras) if drift_view
                 else sample_frames(row,full))
        for j,frame in enumerate(indices):
            canvas.paste(fixed_tile(motion,parents,frame,(170,144),cam),(j*170,t+37))
        if row['family'] in ('stop_restart','stumble','leap','floor_recovery','floor_transition') or drift_view or support_view:
            clip_camera=fixed_camera(cameras,(380,250))
            gif=[fixed_tile(motion,parents,idx,(380,250),clip_camera) for idx in range(0,len(full),2)]
            tag=destination.stem+'-'+row['clip_id']+'-'+str(row['denoising_steps'])
            gif[0].save(destination.parent/(tag+'.gif'),save_all=True,append_images=gif[1:],loop=0,duration=67)
    canvas.save(destination)


def audit(root,mode,render):
    all_rows=records(root,mode)
    totals=caps(all_rows,mode)
    missing=[row for row in all_rows if plan.CAPTION_PROP.search(row['caption'])]
    missing_groups={row['source_group'] for row in missing}
    neutral=[row for row in all_rows if row['source_group'] not in missing_groups]
    if mode=='pilot':
        totals['without_missing_contact']=caps(neutral,mode)
        totals['missing_contact_controls']={row['source_group']:row['caption'] for row in missing}
    else:
        candidates=[screen_for_tracking(root,row) for row in all_rows if row['quality_status']=='accepted']
        accepted=[row for row in candidates if row['tracking_status']=='accepted']
        totals['tracking']={
            'review':TRACKING_REVIEW,'clips':len(accepted),'unique_seconds':sum(row['frames'] for row in accepted)/30,
            'by_family':Counter(row['family'] for row in accepted),
            'exclusion_reasons':Counter(flag['code'] for row in candidates for flag in row['tracking_flags']),
            'code_sha256':digest(Path(__file__)),
        }
    dest=root/(mode+'-review')
    dest.mkdir(exist_ok=True)
    atomic(dest/'summary.json',json.dumps(totals,indent=2)+'\n')
    if render:
        bones,parents,_=sprong.labels.load_skeleton(root.parent/'sprong/skeleton/soma77.json')
        selected=choices(neutral if mode=='pilot' else candidates)
        if mode=='bulk':
            selected['tracking-worst-contact']=choices(accepted)['worst-contact']
            rejects=[row for row in candidates if any(flag['code']=='sustained_support_slide' for flag in row['tracking_flags'])]
            selected['tracking-excluded-support']=sorted(
                rejects,key=lambda row:max(flag.get('displacement_m',0.) for flag in row['tracking_flags']),reverse=True)[:6]
        if missing:
            selected['missing-contact-controls']=list({row['source_group']:row for row in missing if row['asset']}.values())
        for label,selection in selected.items():
            filmstrip(root,dest/(label+'.png'),selection,bones,parents)
        atomic(dest/'selection.json',json.dumps(selected,indent=2)+'\n')
    if mode=='bulk':
        atomic(root/'candidate-inventory.jsonl',''.join(json.dumps(row,separators=(',',':'))+'\n' for row in candidates))
        atomic(root/'inventory.jsonl',''.join(json.dumps(row,separators=(',',':'))+'\n' for row in accepted))
    print(json.dumps(totals,indent=2))


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('root',type=Path)
    cli.add_argument('mode',choices=('pilot','bulk'))
    cli.add_argument('--render',action='store_true')
    args=cli.parse_args()
    audit(args.root,args.mode,args.render)
