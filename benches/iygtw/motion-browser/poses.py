"""Convert a bounded slice of one native take to right-handed Y-up metres."""
from functools import lru_cache
from importlib import import_module
from pathlib import Path
from zipfile import ZipFile

import numpy as np

from catalog import spans

WINDOW = 8

def z_up(points):
    out = points[..., [0, 2, 1]].copy()
    out[..., 2] *= -1
    return out

def member(path, name):
    with ZipFile(path) as z:
        return z.read(name)

def side(name):
    n = name.lower()
    if n.startswith(('left','lhip','lfem','ltib','lfoo','lh','lcl','lrad','lank','lsho','lwr','lk','ltoe')) or n.endswith(('_l','_left')):
        return -1
    if n.startswith(('right','rhip','rfem','rtib','rfoo','rh','rcl','rrad','rank','rsho','rwr','rk','rtoe')) or n.endswith(('_r','_right')):
        return 1
    return 0

@lru_cache(maxsize=1)
def soma(bank):
    label = import_module('sprong-label')
    return label.load_skeleton(bank/'sprong/skeleton/soma77.json')

def sampled_indices(r, page):
    fps = float(r['fps'])
    ranges = spans(r)
    ends = np.cumsum([b-a for a,b in ranges])
    seconds = float(ends[-1])/fps
    if page < 0 or page*WINDOW >= seconds:
        raise ValueError('Time is outside the available spans')
    rate = min(30.0,fps)
    count = max(1,int(np.ceil(min(WINDOW,seconds-page*WINDOW)*rate-1e-7)))
    offset = np.minimum(ends[-1]-1, np.floor((page*WINDOW+np.arange(count)/rate)*fps + 1e-7).astype(int))
    section = np.searchsorted(ends,offset,side='right')
    starts = np.array([a for a,_ in ranges])
    return starts[section]+offset-np.r_[0,ends[:-1]][section], rate, section

def markers(z, study, ix):
    sets = {
        'Moore2015': [('SACR',None),('XYPH','SACR'),('LGTRO','SACR'),('LLEK','LGTRO'),('LLM','LLEK'),('LHEE','LLM'),('LTOE','LHEE'),
                      ('RGTRO','SACR'),('RLEK','RGTRO'),('RLM','RLEK'),('RHEE','RLM'),('RTOE','RHEE'),('LSHO','XYPH'),('LLEE','LSHO'),
                      ('LLW','LLEE'),('RSHO','XYPH'),('RLEE','RSHO'),('RLW','RLEE'),('FHEAD','XYPH')],
        'Reznick2021': [('LASI',None),('RASI','LASI'),('LPSI','LASI'),('RPSI','RASI'),('LKNE','LASI'),('LANK','LKNE'),
                        ('LHEE','LANK'),('LTOE','LHEE'),('RKNE','RASI'),('RANK','RKNE'),('RHEE','RANK'),('RTOE','RHEE')]}
    available=z['names'].tolist()
    links=[(n,parent) for n,parent in sets[study] if n in available]
    names=[n for n,_ in links]
    parents=[names.index(parent) if parent in names else -1 for _,parent in links]
    p=z['positions'][ix][:,[available.index(n) for n in names]]
    return (z_up(p) if str(z['axis_up'])=='Z' else p),names,parents

def pose(bank, key, r, ix):
    asset = r.get('asset') or r.get('file') or ''
    base = {'kimodo':bank.parent/'kimodo/fullbody-paths-v1','impact':bank/'perturbations',
            'robo':bank/'robomocap','robo_active':bank/'robomocap','directed':bank/'directed','bio':bank/'biomechanics','style':bank/'100style',
            'hold':bank/'gameplay-capture','cmu':bank/'gameplay-capture',
            'sprong':bank/'sprong'}.get(key,bank/'supplement'/dict(mpi='mpi-embm',aist='aistplusplus',deep='deepdance').get(key,key))
    path = (base/asset).resolve()
    if not path.is_relative_to(bank.parent):
        raise ValueError('Source path outside the dataset')
    if key in ('kimodo','sprong','directed'):
        label = import_module('sprong-label')
        ids, parents, offsets = soma(bank)
        if key == 'sprong':
            pos, q = import_module('sprong-review').load_motion(base,r)
            p = label.world_positions(pos[ix],q[ix],ids,parents,offsets)
        else:
            with np.load(path) as z:
                p = z['posed_joints'][ix][:,ids]
        return p,label.JOINTS,parents
    if key in ('robo','robo_active','bio'):
        with np.load(path) as z:
            if key in ('robo','robo_active'):
                return z_up(z['positions_m'][ix]),z['joint_names'].tolist(),z['parents']
            if 'parents' in z: return z['positions'][ix],z['names'].tolist(),z['parents']
            return markers(z,r['study'],ix)
    if key == 'style':
        decoder = import_module('style100')
        rig = decoder.channels(member(path,r['member']))
        return decoder.joint_positions(rig,ix)[...,[0,2,1]],rig[0],rig[1]
    if key in ('accad','mpi','hold'):
        decoder = import_module('supplement-bvh')
        rig, values, _ = decoder.parse(path.read_bytes() if key=='hold' else member(path,r['member']))
        p = decoder.body_positions(rig,values[ix])
        if key=='hold':
            # HOLD wraps its metre-scale actor in a stationary Z-up world node.
            return z_up(p[:,1:]*100),rig[0][1:],np.asarray(rig[1][1:])-1
        return p,rig[0],rig[1]
    if key == 'cmu':
        decoder = import_module('pack-corpus')
        archive = base/'allasfamc.zip'
        skel = decoder.skeleton(member(archive,r['skeleton_member']).decode('ascii','replace'))
        data = member(archive,r['file_member']).decode('ascii','replace')
        p = decoder.positions(skel,data)[ix] * .056444
        return p,decoder.JOINTS,[-1,0,1,0,3,4,5,0,7,8,9,1,11,12,1,14,15]
    if key == 'impact':
        import ezc3d
        capture = ezc3d.c3d(str(path))
        names = capture['parameters']['POINT']['LABELS']['value']
        joints = 'LFWT RFWT LKNE LHEE LTOE RKNE RHEE RTOE LSHO LWRB RSHO RWRB RFHD P1 P2 P3'.split()
        p = capture['data']['points'][:3].transpose(2,1,0)[ix][:,[names.index(j) for j in joints]]
        return z_up(p*.001),joints,[-1,0,0,2,3,1,5,6,0,8,1,10,10,-1,13,14]
    smpl = import_module('supplement-mosaic')
    if key=='deep':
        decoder = import_module('supplement-deepdance')
        names, values, _ = decoder.read_markers(path)
        p = decoder.visual_skeleton(names,values[ix])
    else:
        if key=='aist':
            position, angles, _ = import_module('supplement-aist').native_motion(member(path,r['member']))
        elif key=='mosaic':
            position, angles, _ = smpl.native_arrays(path)
        else:
            raise ValueError('Unknown motion format')
        pos, q = position[ix],smpl.rotvec_to_quat(angles[ix,:66].reshape(-1,22,3))
        if key=='mosaic': pos,q = smpl.y_up(pos,q)
        p = smpl.world_positions(pos,q,np.arange(22),smpl.PARENTS,smpl.OFFSETS)
    return p,smpl.BONES,smpl.PARENTS

def packet(bank,key,r,page):
    ix, rate, section = sampled_indices(r,page)
    p, names, parents = pose(bank,key,r,ix)
    if not np.isfinite(p).any() or len(names)!=len(parents):
        raise ValueError('Missing or invalid joint coordinates in this window')
    # A fixed projection fits the entire window and retains the ground displacement.
    low,high = np.nanmin(p,axis=(0,1)),np.nanmax(p,axis=(0,1))
    center = (low+high)*.5
    ground = 0 if key in ('sprong','kimodo','robo','robo_active','directed','impact','bio','hold','cmu','style') else low[1]
    radius = max(1.2, .53*np.linalg.norm((high-low)[[0,2]]), .65*(high[1]-min(ground,low[1])))
    if key=='bio':
        with np.load(bank/'biomechanics'/r['asset']) as z:
            ix=z['native_frame'][ix]
    header = [len(p),len(names),rate,*center,ground,radius]
    return np.concatenate([header,parents,[side(str(n)) for n in names],ix,p.reshape(-1),section]).astype('<f4').tobytes()
