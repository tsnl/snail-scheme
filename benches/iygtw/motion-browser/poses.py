"""Convert a bounded slice of one native take to right-handed Y-up metres."""
from dataclasses import dataclass
from functools import lru_cache
import json
import rotations
from importlib import import_module
from pathlib import Path
from zipfile import ZipFile

import numpy as np

@dataclass
class Samples:
    xyz: np.ndarray
    names: object
    parents: object
    rotation: object = None
    frames: object = None
    times: object = None
    contacts: object = None
    shape: object = None
    trajectory: object = None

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

@lru_cache(maxsize=2)
def soma(bank):
    path = bank/'sprong/skeleton/soma77.json'
    s = json.loads(path.read_bytes())
    if len(s['names']) != 77 or s['up'] != '+y' or s['quaternion'] != 'wxyz':
        raise ValueError('unexpected SOMA rig')
    parents = np.asarray(s['parents'])
    rest = np.array(s['rest_joints'],dtype=np.float32)
    rest[1:] -= rest[parents[1:]]
    return s['names'],parents,rest


def markers(z, study, ix):
    sets = {
        'Moore2015': [('SACR',None),('XYPH','SACR'),('LGTRO','SACR'),('LLEK','LGTRO'),('LLM','LLEK'),('LHEE','LLM'),('LTOE','LHEE'),
                      ('RGTRO','SACR'),('RLEK','RGTRO'),('RLM','RLEK'),('RHEE','RLM'),('RTOE','RHEE'),('LSHO','XYPH'),('LLEE','LSHO'),
                      ('LLW','LLEE'),('RSHO','XYPH'),('RLEE','RSHO'),('RLW','RLEE'),('FHEAD','XYPH')],
        'Reznick2021': [('LASI',None),('RASI','LASI'),('LPSI','LASI'),('RPSI','RASI'),('LKNE','LASI'),('LANK','LKNE'),
                        ('LHEE','LANK'),('LTOE','LHEE'),('RKNE','RASI'),('RANK','RKNE'),('RHEE','RANK'),('RTOE','RHEE')]}
    available=z['names'].tolist()
    links=[(n,parent) for n,parent in sets[study] if n in available]
    selected={n for n,_ in links}
    links.extend((n,None) for n in available if n not in selected)
    names=[n for n,_ in links]
    parents=[names.index(parent) if parent in names else -1 for _,parent in links]
    p=z['positions'][ix][:,[available.index(n) for n in names]]
    return Samples(z_up(p) if str(z['axis_up'])=='Z' else p,names,parents,frames=z['native_frame'][ix])

def pose(bank, key, r, ix):
    asset = r.get('asset') or r.get('file') or ''
    base = {'kimodo':bank.parent/'kimodo/fullbody-paths-v1','impact':bank/'perturbations',
            'robo':bank/'robomocap','robo_active':bank/'robomocap','directed':bank/'directed','bio':bank/'biomechanics','style':bank/'100style',
            'hold':bank/'gameplay-capture','cmu':bank/'gameplay-capture',
            'amass':bank.parent.parent/'amass', 'amass_walk':bank.parent.parent/'amass','directed_pilot':bank/'directed', 'amass_example':bank.parent/'research-only/amass/author-examples',
            'kimodo_pilot':bank.parent/'kimodo/flow-pilot-v1','sprong':bank/'sprong'}.get(key,bank/'supplement'/dict(mpi='mpi-embm',aist='aistplusplus',deep='deepdance').get(key,key))
    if key in ('kimodo_wide','kimodo_runs','motionbricks_wide','motionbricks_rejected'):
        base = bank.parent/'project-references'/key
    elif key=='bandai':
        base = bank.parent/'research-only/bandai'
    path = (base/asset).resolve()
    if not path.is_relative_to(bank.parent.parent if key in ('amass','amass_walk') else bank.parent):
        raise ValueError('Source path outside the dataset')
    if key=='bandai':
        decoder = import_module('pack-corpus')
        names,parents,points,orient,_ = decoder.bandai_transforms(path.read_text())
        # joint_Root is the stationary recording origin. Hips becomes the root.
        return Samples(np.stack([points[n][ix] for n in names[1:]],axis=1)*.01,names[1:],
                       [p-1 for p in parents[1:]],rotations.from_matrix(np.stack([r[ix] for r in orient[1:]],axis=1)))
    if key in ('kimodo_wide','motionbricks_wide','motionbricks_rejected'):
        names = ['Hips','Neck','Crown']+[s+j for s in ('Right','Left') for j in ('Hip','Knee','Ankle','Toe')]+[
            s+j for s in ('Right','Left') for j in ('Shoulder','Elbow','Wrist')]
        with np.load(path,allow_pickle=False) as z:
            goal = np.column_stack((z['path'][ix],z['heading'][ix]))
            return Samples(z['positions'][ix],names,[-1,0,1,0,3,4,5,0,7,8,9,1,11,12,1,14,15],
                           contacts=z['contacts'][ix],trajectory=goal)
    if key in ('kimodo','kimodo_pilot','kimodo_runs','sprong','directed','directed_pilot'):
        names,parents,offsets = soma(bank)
        if key == 'sprong':
            label = import_module('sprong-label')
            pos,q = import_module('sprong-review').load_motion(base,r)
            q = q[ix]
            p = label.world_positions(pos[ix],q,np.arange(len(names)),parents,offsets)
            return Samples(p,names,parents,rotations.world(q,parents))
        with np.load(path,allow_pickle=False) as z:
            return Samples(z['posed_joints'][ix],names,parents,rotations.from_matrix(z['global_rot_mats'][ix]),
                           contacts=z['foot_contacts'][ix])
    if key in ('robo','robo_active','bio'):
        with np.load(path) as z:
            if key in ('robo','robo_active'):
                # Published global quaternions rotate rest offsets into the
                # Z-up world. Change the world basis while preserving local axes.
                q = z['quaternions_xyzw'][ix][...,[3,0,1,2]]
                basis = np.array([1,-1,0,0],dtype=np.float32)*np.sqrt(.5)
                return Samples(z_up(z['positions_m'][ix]),z['joint_names'].tolist(),z['parents'],
                               rotations.multiply(basis,q),frames=z['frame_index'][ix],times=z['t'][ix])
            if 'parents' in z: return Samples(z['positions'][ix],z['names'].tolist(),z['parents'],frames=z['native_frame'][ix])
            return markers(z,r['study'],ix)
    if key == 'style':
        decoder = import_module('style100')
        rig = decoder.channels(member(path,r['member']))
        p, orient = decoder.joint_transforms(rig,ix)
        return Samples(p,rig[0],rig[1],rotations.from_matrix(orient))
    if key in ('accad','mpi','hold'):
        decoder = import_module('supplement-bvh')
        rig, values, _ = decoder.parse(path.read_bytes() if key=='hold' else member(path,r['member']))
        p, orient = decoder.body_transforms(rig,values[ix])
        if key=='hold':
            # HOLD wraps its metre-scale actor in a stationary Z-up world node.
            world_basis = np.array([[1,0,0],[0,0,1],[0,-1,0]])
            return Samples(z_up(p[:,1:]*100),rig[0][1:],np.asarray(rig[1][1:])-1,
                           rotations.from_matrix(world_basis @ orient[:,1:]))
        return Samples(p,rig[0],rig[1],rotations.from_matrix(orient))
    if key == 'cmu':
        decoder = import_module('pack-corpus')
        archive = base/'allasfamc.zip'
        skel = decoder.skeleton(member(archive,r['skeleton_member']).decode('ascii','replace'))
        data = member(archive,r['file_member']).decode('ascii','replace')
        points, orient, names = decoder.transforms(skel,data)
        parent = {child:j for j,name in enumerate(names) for child in skel[1].get(name,())}
        return Samples(np.stack([points[n][ix] for n in names],axis=1)*.056444,names,
                       [parent.get(n,-1) for n in names],
                       rotations.from_matrix(np.stack([orient[n][ix] for n in names],axis=1)))
    if key == 'impact':
        import ezc3d
        capture = ezc3d.c3d(str(path))
        names = capture['parameters']['POINT']['LABELS']['value']
        joints = 'LFWT RFWT LKNE LHEE LTOE RKNE RHEE RTOE LSHO LWRB RSHO RWRB RFHD P1 P2 P3'.split()
        links = [-1,0,0,2,3,1,5,6,0,8,1,10,10,-1,13,14]
        extra = [n for n in names if n not in joints]
        joints.extend(extra)
        links.extend([-1]*len(extra))
        p = capture['data']['points'][:3].transpose(2,1,0)[ix][:,[names.index(j) for j in joints]]
        residual = capture['data']['meta_points']['residuals'][0].T[ix][:,[names.index(j) for j in joints]]
        p[residual < 0] = np.nan
        return Samples(z_up(p*.001),joints,links)
    smpl = import_module('supplement-mosaic')
    if key=='deep':
        decoder = import_module('supplement-deepdance')
        names, values, _ = decoder.read_markers(path)
        raw = values[ix]
        body = decoder.visual_skeleton(names,raw)
        return Samples(np.concatenate((body,z_up(raw*.001)),axis=1),
                       [*smpl.BONES,*('marker:'+n for n in names)],[*smpl.PARENTS,*([-1]*len(names))])
    else:
        shape = None
        if key=='aist':
            position, angles, _ = import_module('supplement-aist').native_motion(member(path,r['member']))
        elif key in ('amass','amass_example','amass_walk'):
            with np.load(path,allow_pickle=False) as z:
                position,angles = z['trans'],z['poses']
                if 'betas' in z and z['betas'].ndim==1 and np.isfinite(z['betas']).all():
                    shape = z['betas'].tolist()
        elif key=='mosaic':
            position, angles, _ = smpl.native_arrays(path)
        else:
            raise ValueError('Unknown motion format')
        angles = angles[ix].reshape(len(ix),-1,3)
        q = smpl.rotvec_to_quat(angles)
        pos = position[ix]
        if key in ('amass','amass_example','amass_walk','mosaic'):
            pos,q = smpl.y_up(pos,q)
        body = smpl.world_positions(pos,q,np.arange(22),smpl.PARENTS,smpl.OFFSETS)
        names, parents = smpl_channels(smpl,q.shape[1])
        # The generic preview rig provides only 22 rest sites. Distal rotations are
        # measured channels. Their positions require subject-specific model offsets.
        p = np.full((len(ix),len(names),3),np.nan,dtype='<f4')
        p[:,:22] = body
        return Samples(p,names,parents,rotations.world(q,parents),shape=shape)


def smpl_channels(smpl, count):
    names,parents = list(smpl.BONES),list(smpl.PARENTS)
    if count==24:
        return names+['LeftHand','RightHand'],parents+[20,21]
    if count==55:
        names.extend(('Jaw','LeftEye','RightEye'))
        parents.extend((15,15,15))
    if count in (52,55):
        for hand,wrist in (('Left',20),('Right',21)):
            for finger in ('Index','Middle','Pinky','Ring','Thumb'):
                base = len(names)
                names.extend(hand+finger+str(i) for i in (1,2,3))
                parents.extend((wrist,base,base+1))
    if count!=len(names):
        raise ValueError('unknown SMPL pose layout')
    return names,parents
