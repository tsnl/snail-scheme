"""Run the frozen seven-link controller on a selected normalized capture."""
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
import hashlib
import importlib
import math
from pathlib import Path
import shutil
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Lock
import uuid

import numpy as np

import motion

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
study = importlib.import_module('day-flow-study')
FPS = 30
HORIZON = 240
PREVIEW = 16
LIMBS = tuple(side+joint for side in ('Right','Left') for joint in ('Hip','Knee','Ankle','Toe'))
SITES = ('Hips','Chest',*LIMBS)


def excerpt(clip, start):
    """Take one contiguous native-clock span, including the planner's lookahead."""
    m, f = clip.meta, clip.frames
    first = math.floor(start*m['fps']+1e-7)
    if first>=len(f)-1:
        raise ValueError('The playhead is at the end. Move it earlier.')
    missing = [s for s in SITES if s not in m['sites']]
    if missing:
        raise ValueError('Missing measured sites: '+', '.join(missing))
    span = f[first:first+math.ceil((HORIZON+PREVIEW+1)*m['fps']/FPS)+2]
    xyz = span['xyz'][:,[m['sites'][s] for s in SITES]].astype('f8')
    valid = (span['span']==span['span'][0]) & np.isfinite(xyz).all(axis=(1,2))
    gap = np.flatnonzero(~valid)
    end = int(gap[0]) if len(gap) else len(span)
    if end<2:
        raise ValueError('The selected frame has missing sites or reaches a source gap. Move the playhead.')
    times = span['time'][:end]
    ticks = min(HORIZON+PREVIEW,math.floor((times[-1]-times[0])*FPS+1e-7))
    if ticks<1:
        raise ValueError('Less than one 30 Hz control step remains in this measured span.')
    at = times[0]+np.arange(ticks+1)/FPS
    hi = np.clip(np.searchsorted(times,at),1,end-1)
    alpha = np.clip((at-times[hi-1])/(times[hi]-times[hi-1]),0,1)[:,None,None]
    points = xyz[hi-1]*(1-alpha)+xyz[hi]*alpha
    reason = 'source gap or missing measurement' if len(gap) else 'end of capture'
    return points,float(times[0]),reason


def planar_target(points):
    """Project onto the body's initial forward plane; keep measured root travel at each tick."""
    pelvis,chest,rh,rk,ra,rt,lh,lk,la,lt = points.transpose(1,0,2)
    side = lh-rh
    normal = np.cross(side,[0,1,0])
    lengths = np.linalg.norm(normal,axis=1)
    if lengths[0]<.035:
        raise ValueError('The hips do not define an initial facing direction.')
    forward = normal[0]/lengths[0]
    compatible = (lengths>.035) & (normal@forward >= .8660254*lengths)
    turn = np.flatnonzero(~compatible)
    n = int(turn[0]) if len(turn) else len(points)
    if n<2:
        raise ValueError('The capture leaves the initial walking plane at its first step.')
    def pitch(v):
        return np.arctan2(v[:n]@forward,-v[:n,1])
    trunk = pitch(pelvis-chest)
    angles = []
    for hip,knee,ankle,toe in ((rh,rk,ra,rt),(lh,lk,la,lt)):
        thigh,shin = pitch(knee-hip),pitch(ankle-knee)
        sole = (toe-ankle)[:n]
        foot = np.arctan2(sole[:,1],sole@forward)-math.atan2(-.06,.12)
        angles.extend([thigh-trunk,shin-thigh,foot-shin])
    leg = (np.linalg.norm((rh-rk)[:n],axis=1)+np.linalg.norm((rk-ra)[:n],axis=1)).mean()
    if not .12<leg<2:
        raise ValueError('The leg measurements are outside the range of the walker.')
    scale = .831416/leg
    x = (pelvis[:n]-pelvis[0])@forward*scale
    toe_floor = np.quantile(np.minimum(rt[:n,1],lt[:n,1]),.05)
    # The training phase begins at the right ankle's forward extremum.
    separation = (ra-la)[:n]@forward
    phase = np.arctan2(-np.gradient(separation)*FPS/(2*np.pi),separation)/(2*np.pi)
    rows = np.zeros((n,14),dtype='<f4')
    rows[:,:10] = np.column_stack([x,phase,*angles,trunk,(pelvis[:n,1]-toe_floor)*scale])
    return b'WPT1'+struct.pack('<I',n)+rows.tobytes(), n-1, bool(len(turn))


def overlay(frames):
    """Pack the target and the measured body together for Atlas's ordinary stage."""
    bodies = []
    for prefix in ('goal_',''):
        v = np.asarray([[[float(row[prefix+k]) for k in ('x','y','pitch')] for row in frame]
                        for frame in frames])
        # Ten points per body: seven link origins, two toe tips, and torso top.
        points = np.zeros((len(frames),10,3))
        points[:,:7,2],points[:,:7,1] = v[:,:,0],v[:,:,1]
        for end,j in ((7,3),(8,6)):
            points[:,end,2] = v[:,j,0]+.13*np.cos(v[:,j,2])
            points[:,end,1] = v[:,j,1]+.13*np.sin(v[:,j,2])
        points[:,9,2] = v[:,0,0]-.22*np.sin(v[:,0,2])
        points[:,9,1] = v[:,0,1]+.22*np.cos(v[:,0,2])
        bodies.append(points)
    xyz = np.concatenate(bodies,axis=1)
    low,high = xyz.min(axis=(0,1)),xyz.max(axis=(0,1))
    parents = np.asarray([-1,0,1,2,0,4,5,3,6,0])
    parents = np.r_[parents,np.where(parents<0,-1,parents+10)]
    count = len(frames)
    return np.concatenate(([count,20,FPS,*((low+high)/2),0,max(1.15,(high[2]-low[2])*.54)],
                           parents,np.repeat([-2,2],10),np.arange(1,count+1),xyz.reshape(-1),
                           np.zeros(count))).astype('<f4').tobytes()


# Each UI choice names the runner mode and the label used in the replay.
CONTROLLERS = {
    'assisted': ('assisted=', 'Network + planner'),
    'refined': ('refine1=', 'Network + one planner update'),
    'refine2': ('refine2=', 'Network + two planner updates'),
    'network': ('', 'Network alone'),
}


class PolicyRuns:
    def __init__(self, dataset, program, checkpoint, node):
        self.cycles = dataset/'research-only/amass/official-walk-v1/cycles'
        self.program, self.node = program, shutil.which(node)
        self.available = bool(self.node and program.is_file() and checkpoint.is_file())
        self.weights = checkpoint.read_bytes() if self.available else b''
        self.digest = hashlib.sha256(self.weights).hexdigest() if self.available else ''
        self.pool, self.lock, self.jobs = ThreadPoolExecutor(max_workers=1), Lock(), OrderedDict()

    def start(self, path, mode, reference, at):
        if not self.available:
            raise ValueError('The Atlas server needs the built tracker, checkpoint and Node to run a policy.')
        if mode not in CONTROLLERS or reference not in ('excerpt','cycle'):
            raise ValueError('Unknown controller or reference mode.')
        if type(at) not in (int,float) or not math.isfinite(at) or at<0:
            raise ValueError('Invalid source playhead.')
        key = (path,mode,reference,at)
        with self.lock:
            for token,(previous,job) in self.jobs.items():
                if previous==key and not (job.done() and job.exception()):
                    return token
            if any(not job.done() for _,job in self.jobs.values()):
                raise ValueError('Another rollout is running. Try again when it finishes.')
            while len(self.jobs)>=8:
                self.jobs.popitem(last=False)
            token = uuid.uuid4().hex
            self.jobs[token] = (key,self.pool.submit(self.run,*key))
            return token

    def result(self, token):
        with self.lock:
            job = self.jobs[token][1]
        if not job.done():
            return dict(state='running'),None
        try:
            return job.result()
        except ValueError as exc:
            return dict(state='error',message=str(exc)),None
        except (OSError,subprocess.SubprocessError) as exc:
            return dict(state='error',message='The physics runner failed: '+str(exc)),None

    def run(self, path, mode, reference, at):
        clip = motion.read(path)
        with TemporaryDirectory(prefix='atlas-policy-') as tmp:
            if reference=='cycle':
                row = clip.meta['source_record']
                digest = row.get('reference_sha256','')
                if clip.meta['source']!='amass_walk' or len(digest)!=64 or any(c not in '0123456789abcdef' for c in digest):
                    raise ValueError('Choose a clip from AMASS walking references to repeat a benchmark stride.')
                file = self.cycles/(digest+'.bin')
                if not file.is_file():
                    raise ValueError('The benchmark stride is missing from the research dataset.')
                blob = file.read_bytes()
                if hashlib.sha256(blob).hexdigest()!=digest:
                    raise ValueError('The benchmark stride differs from the selected MOT1 record.')
                n = struct.unpack_from('<H',blob,4)[0]
                phase = min(n-1,math.floor(at*FPS))
                args = ['trace',file,phase,HORIZON]
                source = (row['start_30hz']+phase)/FPS
                ticks,reason = HORIZON,'eight-second horizon'
            else:
                points,source,reason = excerpt(clip,at)
                blob,steps,turned = planar_target(points)
                ticks = min(HORIZON,steps)
                reason = 'eight-second horizon' if steps>=HORIZON else ('turn exceeds 30 degrees' if turned else reason)
                file = Path(tmp)/'trajectory.bin'
                file.write_bytes(blob)
                args = ['trace-path',file,ticks]
            checkpoint = Path(tmp)/'policy.bin'
            checkpoint.write_bytes(self.weights)
            prefix,controller = CONTROLLERS[mode]
            model = prefix+str(checkpoint)
            cmd = [self.node,self.program,'--preview',PREVIEW,args[0],model,*args[1:]]
            proc = subprocess.run(list(map(str,cmd)),capture_output=True,text=True,timeout=120)
            if proc.returncode:
                raise ValueError('Physics runner: '+(proc.stderr.strip().splitlines() or ['failed'])[0][:240])
            frames,score = study.trial(proc.stdout,ticks)
        end = len(frames)/FPS
        outcome = 'Fall' if score['fell'] else reason.capitalize()
        message = f'{controller} · {outcome} at {end:.2f} s · worst link error {score["max_link_m"]:.2f} m · source start {source:.2f} s'
        return dict(state='ready',message=message,duration=end,checkpoint=self.digest,sourceStart=source,
                    source=clip.meta['id'],sourceMode=reference,mode=mode,fell=score['fell'],ticks=len(frames)),overlay(frames)
