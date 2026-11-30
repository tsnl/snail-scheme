"""MOT1 portable motion clips. Rows are sampled in the source clock, in Y-up metres."""
from dataclasses import dataclass
import hashlib
import json
import math
import os
from pathlib import Path
import struct
from tempfile import NamedTemporaryFile

import numpy as np

import catalog
import poses

HEADER = struct.Struct('<4sI')
WINDOW = 8
SITES = ('Hips','Chest','Head', *(side+joint for side in ('Left','Right')
         for joint in ('Hip','Knee','Ankle','Toe','Shoulder','Elbow','Wrist')))
# Names denote joint centres where a rig supplies them. Surface markers keep their
# native names and remain available even when they cannot supply a joint centre.
def site_map(names):
    centre = ['Hips','Chest','Head']
    limbs = ['Hip','Knee','Ankle','Toe','Shoulder','Elbow','Wrist']
    if 'LeftArm' in names:
        centre[1] = next((s for s in ('Chest','Spine3','Spine2','Spine1') if s in names),'')
        limbs = ['UpLeg','Leg','Foot','ToeBase','Arm','ForeArm','Hand']
        if 'LeftShin' in names:
            limbs[:2] = ['Leg','Shin']
    elif 'UpperLeg_L' in names:
        chosen = ['Hips','Chest','Head']+[n+'_'+side for side in ('L','R')
                 for n in ('UpperLeg','LowerLeg','Foot','Toes','UpperArm','LowerArm','Hand')]
        return {s:names.index(n) for s,n in zip(SITES,chosen) if n in names}
    elif 'LeftToes' in names:
        limbs[3] = 'Toes'
    elif 'Chest4' in names:
        centre[1] = 'Chest4'
    if 'Crown' in names and 'Neck' in names:
        centre = ['Hips','Neck','Crown']
    chosen = centre+[side+j for side in ('Left','Right') for j in limbs]
    if 'rhipjoint' in names:  # ASF labels refer to the distal site of each bone.
        chosen = ['root','thorax','head']+[s+j for s in ('l','r') for j in
                 ('hipjoint','femur','tibia','foot','clavicle','humerus','radius')]
    elif 'ground_pelvis' in names:
        chosen = ['ground_pelvis','','']+[j+'_'+s for s in ('l','r') for j in
                 ('hip','walker_knee','ankle','mtp','acromial','elbow','radius_hand')]
    elif any(n in names for n in ('LFWT','SACR','LASI')):
        marker_names = {'Hips':'SACR','Chest':'XYPH','Head':'FHEAD'}
        for side,prefix in (('Left','L'),('Right','R')):
            for site,markers in {'Hip':['GTRO'],'Knee':['KNE','LEK'],'Ankle':['LM','ANK'],
                                 'Toe':['TOE'],'Shoulder':['SHO'],'Elbow':['LEE'],'Wrist':['WRB','LW']}.items():
                marker_names[side+site] = next((prefix+m for m in markers if prefix+m in names),'')
        chosen = [marker_names.get(site,'') for site in SITES]
    return {s:names.index(n) for s,n in zip(SITES,chosen) if n in names}


def frame_type(joints, orientations, contacts, trajectory=False):
    fields = [('frame','<i8'), ('span','<u4'), ('time','<f8'), ('xyz','<f4',(joints,3))]
    if orientations:
        fields.append(('wxyz','<f4',(joints,4)))
    if trajectory:
        fields.append(('goal','<f4',(3,)))
    if contacts:
        fields.append(('contacts','u1',(contacts,)))
    return np.dtype(fields,align=False)


@dataclass
class Motion:
    meta: dict
    frames: np.ndarray

    def sites(self, field='xyz'):
        """Fixed 17-site training tensor and mask. Missing measurements have zero weight."""
        width = {'xyz':3,'wxyz':4}[field]
        values = np.zeros((len(self.frames),len(SITES),width),dtype='<f4')
        present = np.zeros(values.shape[:2],dtype=bool)
        if field in self.frames.dtype.names:
            for j,name in enumerate(SITES):
                k = self.meta['sites'].get(name)
                if k is not None:
                    samples = self.frames[field][:,k]
                    valid = np.isfinite(samples).all(axis=1)
                    values[valid,j] = samples[valid]
                    present[:,j] = valid
        return values,present


def decode(bank, entry):
    key = entry.source
    row = json.loads(entry.raw)
    spans = np.asarray(catalog.spans(row),dtype=np.int64)
    if (spans.ndim!=2 or spans.shape[1]!=2 or not len(spans) or np.any(spans<0)
            or np.any(spans[:,1]<=spans[:,0]) or np.any(spans[1:,0]<spans[:-1,1])):
        raise ValueError('invalid source intervals')
    ix = np.concatenate([np.arange(a,b) for a,b in spans])
    data = poses.pose(bank,key,row,ix)
    names = list(map(str,data.names))
    parents = list(map(int,data.parents))
    if (data.xyz.shape != (len(ix),len(names),3) or len(names)!=len(parents)
            or any(p < -1 or p >= j for j,p in enumerate(parents))):
        raise ValueError('invalid skeleton or frame count')
    channels = 0 if data.contacts is None else data.contacts.shape[1]
    dtype = frame_type(len(names),data.rotation is not None,channels,data.trajectory is not None)
    frames = np.empty(len(ix),dtype=dtype)
    frames['frame'] = ix if data.frames is None else np.asarray(data.frames).reshape(-1)
    frames['time'] = frames['frame']/row['fps'] if data.times is None else np.asarray(data.times).reshape(-1)
    if not np.isfinite(frames['time']).all() or np.any(np.diff(frames['time'])<=0):
        raise ValueError('source times must increase')
    sections = np.repeat(np.arange(len(spans)), spans[:,1]-spans[:,0])
    gap = (np.diff(sections)!=0)|(np.diff(frames['frame'])!=1)|(np.diff(frames['time'])>1.6/row['fps'])
    frames['span'] = np.r_[0,np.cumsum(gap)]
    frames['xyz'] = np.where(np.isfinite(data.xyz).all(axis=-1,keepdims=True),data.xyz,np.nan)
    if not np.isfinite(frames['xyz']).any():
        raise ValueError('no measured sites')
    if data.rotation is not None:
        q = data.rotation
        if q.shape!=(len(ix),len(names),4):
            raise ValueError('rotation shape does not match skeleton')
        norm = np.linalg.norm(q,axis=-1,keepdims=True)
        frames['wxyz'] = np.divide(q,norm,out=np.full_like(q,np.nan),where=np.isfinite(norm)&(np.abs(norm-1)<.03))
    if data.trajectory is not None:
        if data.trajectory.shape!=(len(ix),3) or not np.isfinite(data.trajectory).all():
            raise ValueError('invalid commanded trajectory')
        frames['goal'] = data.trajectory
    if channels:
        frames['contacts'] = data.contacts
    source,_,license_,basis = catalog.SOURCES[key]
    meta = dict(id=entry.uid,scope=entry.scope,source=key,clip=row['clip_id'],title=entry.title,
                fps=row['fps'],count=len(ix),names=names,parents=parents,sites=site_map(names),
                world='right-handed Y-up metres',orientations=data.rotation is not None,
                contacts=channels,site_basis='surface marker proxies' if any(n in names for n in ('LFWT','SACR','LASI')) else 'source rig',use=row.get('use','game release' if entry.scope=='release' else 'source inventory'),
                license=row.get('license') or license_,dataset=row.get('source_dataset',source),
                evidence=row.get('native_pose_stage',basis),status=entry.status,source_spans=spans.tolist(),
                source_record=row,shape_betas=data.shape)
    if data.trajectory is not None:
        meta['trajectory'] = True
        meta['site_basis'] = '17 markers with neck and crown proxies'
    return Motion(meta,frames)


def write(path, motion):
    header = json.dumps(motion.meta,sort_keys=True,separators=(',',':'),allow_nan=False).encode()
    path = Path(path)
    path.parent.mkdir(parents=True,exist_ok=True)
    with NamedTemporaryFile(dir=path.parent,delete=False) as stream:
        tmp = Path(stream.name)
    try:
        with tmp.open('wb') as stream:
            stream.write(HEADER.pack(b'MOT1',len(header)))
            stream.write(header)
            motion.frames.tofile(stream)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp,path)
    finally:
        tmp.unlink(missing_ok=True)


def read(path):
    with open(path,'rb') as stream:
        magic,length = HEADER.unpack(stream.read(HEADER.size))
        if magic!=b'MOT1' or not 0<length<=4*1024*1024:
            raise ValueError('invalid MOT1 header')
        meta = json.loads(stream.read(length))
        names,parents = meta['names'],meta['parents']
        if (not 0<len(names)<=512 or len(parents)!=len(names) or not 0<meta['fps']<=2000
                or not isinstance(meta['count'],int) or meta['count']<1
                or any(p < -1 or p>=j for j,p in enumerate(parents))
                or not 0<=meta['contacts']<=64 or any(v<0 or v>=len(names) for v in meta['sites'].values())):
            raise ValueError('invalid MOT1 dimensions')
        dtype = frame_type(len(names),meta['orientations'],meta['contacts'],meta.get('trajectory',False))
        at = stream.tell()
        if os.fstat(stream.fileno()).st_size!=at+meta['count']*dtype.itemsize:
            raise ValueError('incorrect MOT1 payload length')
        return Motion(meta,np.memmap(stream,dtype=dtype,mode='r',offset=at,shape=(meta['count'],)))


def stored_entry(entry):
    if entry.scope=='catalog' and entry.whole_release:
        return entry._replace(uid=entry.uid+'-release',scope='release')
    return entry


def path_for(root, entry):
    # Inventories and AMASS receipts identify immutable source material. An
    # updated row or split receives a new artifact while existing readers finish.
    entry = stored_entry(entry)
    digest = hashlib.sha256(('MOT1-native-1\0'+entry.uid+'\0'+entry.raw+'\0'+entry.title).encode()).hexdigest()
    pool = ('research-only' if entry.source.startswith('amass') or entry.source=='bandai' else
            'diagnostic' if entry.source=='motionbricks_rejected' else entry.scope)
    return Path(root)/pool/entry.source/digest[:2]/(digest+'.motion')


def prepared_path(root, entry):
    path = path_for(root,entry)
    if not path.is_file():
        raise FileNotFoundError(f'{entry.uid} is awaiting bulk preparation')
    return path


def materialize(bank, root, entry):
    path = path_for(root,entry)
    if not path.is_file():
        write(path,decode(bank,stored_entry(entry)))
    return path


def packet(motion, page):
    m,f = motion.meta,motion.frames
    fps = m['fps']
    seconds = len(f)/fps
    if page<0 or page*WINDOW>=seconds:
        raise ValueError('outside motion duration')
    rate = min(30.,fps)
    count = max(1,math.ceil(min(WINDOW,seconds-page*WINDOW)*rate-1e-7))
    ix = np.minimum(len(f)-1,np.floor((page*WINDOW+np.arange(count)/rate)*fps+1e-7).astype(int))
    sample = f[ix]
    p = sample['xyz']
    low,high = np.nanmin(p,axis=(0,1)),np.nanmax(p,axis=(0,1))
    planned = 'goal' in f.dtype.names
    if planned:
        low[[0,2]] = np.minimum(low[[0,2]],sample['goal'][:,:2].min(axis=0))
        high[[0,2]] = np.maximum(high[[0,2]],sample['goal'][:,:2].max(axis=0))
    center = (low+high)*.5
    ground = low[1] if m['source'] in ('mosaic','deep','mpi','aist','accad','amass','amass_example','amass_walk') else 0
    radius = max(1.2,.53*np.linalg.norm((high-low)[[0,2]]),.65*(high[1]-min(ground,low[1])))
    header = [len(p),len(m['names']),rate,*center,ground,radius]
    fields = [header,m['parents'],[poses.side(n) for n in m['names']],sample['frame'],p.reshape(-1),sample['span']]
    if planned:
        fields.append(sample['goal'][:,:2].reshape(-1))
    return np.concatenate(fields).astype('<f4').tobytes()
