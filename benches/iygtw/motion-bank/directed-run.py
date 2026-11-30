"""Generate guarded SOMA-77 candidates and preserve geometry-screened receipts."""

import argparse
from collections import Counter, defaultdict
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).parents[1]/'kimodo'))
import generate
import numpy as np
from prepare import fingerprint
import torch


LIMIT = 5_000_000_000
# Source SOMA77 ordering is confirmed against both source and model pins.
NAMES30 = ('Hips','Spine1','Spine2','Chest','Neck1','Neck2','Head','Jaw','LeftEye','RightEye',
           'LeftShoulder','LeftArm','LeftForeArm','LeftHand','LeftHandThumbEnd','LeftHandMiddleEnd',
           'RightShoulder','RightArm','RightForeArm','RightHand','RightHandThumbEnd','RightHandMiddleEnd',
           'LeftLeg','LeftShin','LeftFoot','LeftToeBase','RightLeg','RightShin','RightFoot','RightToeBase')
BODY30 = np.array([0,3,6,11,13,17,19,22,23,24,25,26,27,28,29])


def spans(mask):
    ends=np.flatnonzero(np.diff(np.r_[False,mask,False]))
    return [(int(a),int(b)) for a,b in zip(ends[::2],ends[1::2])]


def max_drift(p, contacts):
    values=[]
    for joint,bit in ((70,1),(75,4)):
        toe=p[:,joint][:,[0,2]]
        for a,b in spans(contacts[:,bit]):
            if b-a>=4:
                values.append(float(np.linalg.norm(toe[a:b]-toe[a],axis=-1).max()))
    return len(values), max(values,default=0.)


def smooth(value):
    weights=np.hanning(9)
    f=np.pad(value,((4,4),(0,0)),mode='edge')
    return np.stack([np.convolve(x,weights/weights.sum(),mode='valid') for x in f.T],axis=1)


def quiet_middle(path):
    speed=np.linalg.norm(np.diff(smooth(path),axis=0),axis=-1)*30
    motion=np.flatnonzero(speed>.40)
    if len(motion)<8:
        return 0
    quiet=speed<.23
    quiet[:motion[2]+1]=False
    quiet[motion[-3]:]=False
    return max((b-a for a,b in spans(quiet)),default=0)


def geometry(spec, inputs, poses, rotations, contacts, subset):
    n=len(poses)
    if n!=spec['frames'] or poses.shape!=(n,77,3) or rotations.shape!=(n,77,3,3) or contacts.shape!=(n,6):
        raise ValueError('Unexpected 77-joint output shape')
    ok=np.isfinite(poses).all() and np.isfinite(rotations).all()
    if not ok:
        return {},['nonfinite_body']
    p=poses[:,subset]
    root=p[:,0][:,[0,2]]
    keys=inputs['keys']
    distance=np.linalg.norm(root-inputs['path'],axis=-1)
    constrained=np.linalg.norm((p[keys]-inputs['positions'])[:,BODY30],axis=-1)
    fp=inputs['source_frames']
    relative=p[fp]-p[fp,:1]*np.array([1,0,1])
    novelty=np.sqrt(np.mean(np.sum((relative[:,BODY30]-inputs['source_body'][:,BODY30])**2,axis=-1)))
    support_count,drift=max_drift(poses,contacts)
    toe=np.min(poses[:,[70,71,75,76],1],axis=-1)
    body_near=np.min(p[:,[0,6,13,19,23,27],1],axis=-1)<.14
    air=spans((toe>.075)&~body_near)
    flight=max((b-a for a,b in air if a>=2 and b<n-1),default=0)
    speed=float(np.max(np.linalg.norm(np.diff(smooth(root),axis=0),axis=1))*30)
    head=p[:,6,1]
    turn=np.rad2deg(np.unwrap(np.arctan2(rotations[:,0,0,2],rotations[:,0,2,2])))
    data=dict(path_p95_m=float(np.percentile(distance,95)),path_peak_m=float(distance.max()),
              key_pos_rms_m=float(np.sqrt(np.mean(constrained**2))),forward_speed_peak_m_s=speed,
              contact_run_count=support_count,contact_drift_peak_m=drift,lowest_toe_m=float(toe.min()),
              deep_penetration_frames=max((b-a for a,b in spans(toe<-.14)),default=0),
              parent_pose_delta_rms_m=float(novelty),
              parent_route_delta_peak_m=float(np.linalg.norm(root-inputs['original_path'],axis=-1).max()),
              tallest_to_low_head_m=float(np.median(head[:8])-head.min()),
              low_to_tall_head_m=float(np.median(head[-8:])-head.min()),
              longest_bounded_flight_frames=flight, quiet_middle_frames=quiet_middle(root),
              end_heading_change_deg=float(turn[-1]-turn[0]))
    family=spec['family']
    limits={'path_p95_m':.16,'path_peak_m':.32,'key_pos_rms_m':.19,'contact_drift_peak_m':.30,
            'deep_penetration_frames':7,'forward_speed_peak_m_s':11.}
    flags=[f'{key}_over_limit' for key,value in limits.items() if data[key]>value]
    if np.max(np.abs(rotations @ rotations.swapaxes(-1,-2)-np.eye(3,dtype=np.float32)))>.001:
        flags.append('nonrigid_rotation')
    if data['parent_pose_delta_rms_m']<.045 and data['parent_route_delta_peak_m']<.10:
        flags.append('near_parent_pose_and_path')
    if toe.min()<-.37:
        flags.append('severe_floor_penetration')
    if family=='leap' and flight<2:
        flags.append('flight_not_retained')
    if family=='floor_transition' and data['tallest_to_low_head_m']<.35:
        flags.append('descent_not_retained')
    if family=='floor_recovery' and data['low_to_tall_head_m']<.35:
        flags.append('rise_not_retained')
    if family=='stop_restart' and data['quiet_middle_frames']<4:
        flags.append('stop_restart_not_retained')
    if family=='turn' and abs(data['end_heading_change_deg'])<45:
        flags.append('turn_not_retained')
    return data,flags


def signature(arrays,subset):
    poses,rotations,_=arrays
    frames=np.linspace(0,len(poses)-1,10).round().astype(int)
    p=poses[frames][:,subset[BODY30]].copy()
    root=p[:,0,[0,2]].copy()
    p[:,:,[0,2]]-=p[:,[0]][:,:,[0,2]]
    p[:,0,[0,2]]=(root-root[0])*.65
    angle=float(np.arctan2(rotations[0,0,0,2],rotations[0,0,2,2]))
    normalized=p@generate.yaw_matrix(-angle).T
    return normalized.reshape(-1).astype(np.float32)/np.sqrt(p.shape[0]*p.shape[1])


def foreign_compute():
    result=subprocess.run(['/run/current-system/sw/bin/nvidia-smi','--query-compute-apps=pid',
                           '--format=csv,noheader,nounits'],capture_output=True,text=True,check=True,timeout=3)
    return any(int(pid)!=os.getpid() for pid in result.stdout.split())


def request(model, inputs, seed, steps):
    from kimodo.constraints import FullBodyConstraintSet, Root2DConstraintSet
    def cuda(item):
        return torch.as_tensor(item,device='cuda',dtype=torch.float32)
    path=inputs['path']
    keys=inputs['keys'].astype(np.int64)
    constraints=[Root2DConstraintSet(model.skeleton,torch.arange(len(path),device='cuda'),cuda(path)),
                 FullBodyConstraintSet(model.skeleton,torch.as_tensor(keys,device='cuda'),cuda(inputs['positions']),
                                       cuda(inputs['rotations']),cuda(path[keys]))]
    torch.manual_seed(seed)
    with torch.inference_mode():
        return model('',len(path),num_denoising_steps=steps,constraint_lst=constraints,cfg_type='regular',
                     cfg_weight=2.,post_processing=False,return_numpy=True,progress_bar=lambda items,**_:items)


def output_arrays(model_out):
    a=[]
    for name,ndim in [('posed_joints',3),('global_rot_mats',4),('foot_contacts',2)]:
        out=np.asarray(model_out[name])
        a.append(out[0] if out.ndim==ndim+1 else out)
    return a[0],a[1],a[2].astype(bool)


def read_plans(root, mode):
    return list(map(json.loads,(root/(mode+'-plans.jsonl')).open()))


def path_for(root,candidate,mode,steps):
    return root/mode/candidate['family']/(f"{candidate['clip_id']}-{steps:03d}")


def replay(root, stem, spec):
    receipt=stem.with_suffix('.json')
    if not receipt.exists():
        return None
    row=json.loads(receipt.read_text())
    if row['plan_sha256']!=spec['plan_sha256']:
        raise ValueError(f'Plan changed for {receipt}')
    if row['asset']:
        motion=root/row['asset']
        if generate.digest(motion.read_bytes())!=row['sha256']:
            raise ValueError(f'Motion hash mismatch in {motion}')
    return row


def emit(root,stem,spec,steps,arrays,data,flags,mode,used):
    stem.parent.mkdir(parents=True,exist_ok=True)
    archive=stem.with_suffix('.npz')
    payload=None
    if not flags or mode=='pilot':
        p,r,c=arrays
        payload=generate.motion_bytes(dict(posed_joints=p,global_rot_mats=r,foot_contacts=c))
    row=dict(spec,dataset='Kimodo directed Sprong reference',quality_status='review' if flags else 'accepted',
             quality_flags=flags,metrics=data,denoising_steps=steps,duration_s=spec['frames']/30,
             start_frame=0,end_frame=spec['frames'],
             source_group=f"sprong-prompt:{spec['prompt_id']}",
             asset=archive.relative_to(root).as_posix() if payload else None,
             sha256=generate.digest(payload) if payload else None)
    record=generate.dump(row)
    # Reserve 20 MB for review images, inventory publication, and other small metadata.
    headroom=LIMIT-20_000_000
    if used+len(record)+(len(payload) if payload else 0)>headroom:
        return row,used,False
    if payload:
        used+=len(payload)
        generate.atomic(archive,payload)
    generate.atomic(stem.with_suffix('.json'),record)
    return row,used+len(record),True


def make_model(sources):
    file=sources/generate.MODEL_NAME/'model.safetensors'
    files=json.loads((Path(generate.__file__).parent/'model-files.json').read_text())
    if fingerprint(file,'sha256')!=files['model.safetensors']['digest']:
        raise ValueError('Pinned weight digest does not match')
    model,_=generate.open_model(sources)
    if tuple(model.skeleton.bone_order_names)!=NAMES30:
        raise ValueError('Unexpected model joint order')
    subset=np.array([model.skeleton.somaskel77.bone_order_names.index(joint) for joint in NAMES30])
    return model,subset


def run(args):
    root=args.root
    specs=read_plans(root,args.mode)
    if args.hold.exists() or time.time()+30>=args.deadline:
        return
    if foreign_compute():
        print('GPU already occupied by another compute process',flush=True)
        return
    if args.mode=='bulk' and not (root/'pilot-review'/'approved.json').is_file():
        raise ValueError('Pilot quality decision is missing')
    recipe=dict(model_revision=generate.MODEL,source_revision=generate.SOURCE,torch=str(torch.__version__),
                settings=args.steps,quality_gate='directed-v1',
                code_sha256=generate.digest(Path(__file__).read_bytes()),
                plans_sha256=generate.digest((root/(args.mode+'-plans.jsonl')).read_bytes()))
    recipe_path=root/(args.mode+'-recipe.json')
    if recipe_path.is_file() and recipe_path.read_bytes()!=generate.dump(recipe):
        raise ValueError('Result recipe differs from previous generation')
    generate.atomic(recipe_path,generate.dump(recipe))
    model,subset=make_model(args.sources.resolve())
    used=sum(path.stat().st_size for path in root.rglob('*') if path.is_file())
    totals, signatures=Counter(), defaultdict(list)
    frames=0
    for i,spec in enumerate(specs):
        for steps in args.steps:
            if args.hold.exists() or time.time()+15>=args.deadline or frames>=args.hours*30*3600:
                print('Ending at thermal hold, deadline, or duration ceiling',flush=True)
                return
            if foreign_compute():
                print('Ending before next sample because another GPU compute process appeared',flush=True)
                return
            stem=path_for(root,spec,args.mode,steps)
            row=replay(root,stem,spec)
            if row is None:
                asset=root/spec['plan_asset']
                if generate.digest(asset.read_bytes())!=spec['plan_sha256']:
                    raise ValueError(f'Plan checksum mismatch at {asset}')
                with np.load(asset,allow_pickle=False) as plan:
                    data={key:plan[key] for key in plan.files}
                output=request(model,data,spec['seed'],steps)
                arrays=output_arrays(output)
                measured,flags=geometry(spec,data,*arrays,subset)
                if args.mode=='bulk' and not flags:
                    shape=signature(arrays,subset)
                    known=signatures[spec['family']]
                    if known and np.min(np.linalg.norm(np.asarray(known)-shape,axis=1))<.075:
                        flags.append('near_another_generated_candidate')
                    else:
                        known.append(shape)
                row,used,keep=emit(root,stem,spec,steps,arrays,measured,flags,args.mode,used)
                if not keep:
                    print('Ending at data budget',flush=True)
                    return
            elif args.mode=='bulk' and row['quality_status']=='accepted':
                with np.load(root/row['asset'],allow_pickle=False) as trajectory:
                    arrays=(trajectory['posed_joints'],trajectory['global_rot_mats'],trajectory['foot_contacts'])
                signatures[spec['family']].append(signature(arrays,subset))
            totals[row['quality_status']]+=1
            if row['quality_status']=='accepted':
                frames+=row['frames']
        if i%20==0:
            print(args.mode,i+1,len(specs),dict(totals),round(frames/30,3),used,flush=True)
    print(args.mode,'finished',dict(totals),round(frames/30,3),used,flush=True)


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('sources',type=Path)
    cli.add_argument('root',type=Path)
    cli.add_argument('--hold',type=Path,required=True)
    cli.add_argument('--deadline',required=True,type=int)
    cli.add_argument('--mode',choices=('pilot','bulk'),required=True)
    cli.add_argument('--steps',type=int,nargs='+',choices=(50,100),required=True)
    cli.add_argument('--hours',type=float,default=8.)
    args=cli.parse_args()
    if 'NOTIFY_SOCKET' in os.environ:
        # The parent watchdog owns notifications. The sampler never extends a lease.
        os.environ.pop('NOTIFY_SOCKET')
    with (args.root/'directed-writer.lock').open('a+') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        run(args)


if __name__=='__main__':
    main()
