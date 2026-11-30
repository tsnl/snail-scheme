"""Materialize portable motion clips or adapt one to the existing planar walker."""
import argparse
import fcntl
import gzip
import hashlib
import importlib
import json
import os
from pathlib import Path
import shutil
import sys
import time
from tempfile import TemporaryDirectory
from zipfile import BadZipFile

import numpy as np

here = Path(__file__).resolve().parent
sys.path.extend([str(here.parent/'motion-bank'),str(here.parent)])
import catalog
import motion


def walk_reference(clip):
    if clip.meta['use']=='diagnostic only' or clip.meta['status'].startswith('rejected'):
        raise ValueError('this take was rejected in its source audit')
    gait = importlib.import_module('gait-panel')
    smpl = importlib.import_module('supplement-mosaic')
    names = ['Chest4' if name=='Chest' else name for name in motion.SITES]
    offsets = np.zeros((len(names),3))
    for side in ('Left','Right'):
        offsets[names.index(side+'Toe')] = smpl.OFFSETS[smpl.BONES.index(side+'Toes')]
    xyz, valid = clip.sites()
    required = [i for i,s in enumerate(names) if s!='Head']
    observed = valid[:,required].all(axis=1)
    # Fit independently inside observed intervals. Interpolating across a tracking
    # dropout would turn a missing foot placement into a reference target.
    times = clip.frames['time']
    cuts = np.flatnonzero((np.diff(clip.frames['span'])!=0)|(observed[1:]!=observed[:-1]))+1
    best = None
    for idx in np.split(np.arange(len(times)),cuts):
        if len(idx)<2 or not observed[idx[0]]:
            continue
        t = times[idx]
        at = t[0]+np.arange(int(np.floor((t[-1]-t[0])*30+1e-7))+1)/30
        if len(at)<92:
            continue
        hi = np.clip(np.searchsorted(t,at),1,len(t)-1)
        alpha = ((at-t[hi-1])/(t[hi]-t[hi-1]))[:,None,None]
        p = xyz[idx[hi-1]]*(1-alpha)+xyz[idx[hi]]*alpha
        found = gait.pick(p,names,offsets)
        if found is None:
            continue
        score,a,b,rows,stride,seam,slip,alignment = found
        cycle = p[a:b+1]
        lateral = cycle[:,names.index('LeftHip')]-cycle[:,names.index('RightHip')]
        if np.min(np.cross(lateral,[0,1,0])@(cycle[-1,0]-cycle[0,0]))<=0:
            continue
        foot = cycle[:,[names.index('LeftToe'),names.index('RightToe')],1]
        hip,knee,ankle = (cycle[:,names.index('Right'+j)] for j in ('Hip','Knee','Ankle'))
        leg = np.linalg.norm(knee-hip,axis=1).mean()+np.linalg.norm(ankle-knee,axis=1).mean()
        rows[:,7] -= float(np.quantile(foot.min(axis=1),.05))*.831416/leg
        if best is None or score < best[0]:
            blob = gait.pack.encode(rows,(b-a)/30,stride)
            best = score,blob,dict(begin_s=at[a],end_s=at[b],stride_m=stride,seam_rms_rad=seam,
                                   peak_midstance_toe_drift_m=slip,max_lateral_heading_component=alignment)
    if best is None:
        raise ValueError('no uninterrupted forward walk passes the existing cycle screen')
    return best[1:]


def write_json(path, data):
    path.parent.mkdir(parents=True,exist_ok=True)
    with TemporaryDirectory(dir=path.parent) as staging:
        tmp = Path(staging)/'data'
        tmp.write_text(json.dumps(data,indent=2,allow_nan=False)+'\n')
        os.replace(tmp,path)


def batch(args):
    bank = args.dataset/'motion-bank'
    store = args.store or args.dataset/'normalized-v1'
    store.mkdir(parents=True,exist_ok=True)
    # A limited source run and the full sweep can share a store. Build the
    # snapshot under the writer lock so an older inventory cannot replace it.
    with (store/'clips.lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        clips = catalog.build(bank)
        catalog.write_index(store/catalog.INDEX,clips)
    entries = [e for e in clips.values() if e.scope in args.scope and (not args.source or e.source in args.source)]
    def order(entry):
        r = json.loads(entry.raw)
        return (entry.source=='sprong',entry.source,r.get('asset',''),r.get('row',0),entry.uid)
    entries.sort(key=order)
    counts = {}
    failures = []
    progress = store/'batch-progress.json'
    # Progress belongs to the full sweep. Limited probes can run independently.
    full = not args.per_source and not args.source and set(args.scope)=={'catalog','release'}
    last = 0
    for e in entries:
        c = counts.setdefault(e.source,dict(ready=0,failed=0))
        if args.per_source and sum(c.values())>=args.per_source:
            continue
        path = motion.path_for(store,e)
        try:
            if not path.exists():
                if shutil.disk_usage(store).free < 20_000_000_000:
                    raise OSError('less than 20 GB free on normalized volume')
                motion.materialize(bank,store,e)
            c['ready']+=1
        except (ValueError,KeyError,IndexError,EOFError,FileNotFoundError,BadZipFile,gzip.BadGzipFile) as exc:
            c['failed']+=1
            failures.append(dict(id=e.uid,source=e.source,reason=str(exc)))
        if full and time.monotonic()-last>30:
            write_json(progress,dict(total=len(entries),counts=counts,failures=failures,finished=False))
            last=time.monotonic()
    report=dict(total=len(entries),counts=counts,failures=failures,finished=True)
    if full:
        write_json(progress,report)
    print(json.dumps(dict(total=len(entries),counts=counts,failed=len(failures))),flush=True)
    return bool(failures)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    sub = cli.add_subparsers(dest='command',required=True)
    b = sub.add_parser('batch',help='Normalize all available sources, resuming published files')
    b.add_argument('--dataset',type=Path,default=Path('/mnt/Data/Datasets/iygtw'))
    b.add_argument('--store',type=Path)
    b.add_argument('--scope',nargs='+',choices=['catalog','release'],default=['catalog','release'])
    b.add_argument('--source',action='append',choices=sorted(catalog.SOURCES))
    b.add_argument('--follow',action='store_true',help='Refresh when new inputs arrive and retry unavailable clips hourly')
    b.add_argument('--per-source',type=int,default=0)
    one = sub.add_parser('clip',help='Resolve an Atlas clip ID to its native-clock training file')
    one.add_argument('id')
    one.add_argument('--dataset',type=Path,default=Path('/mnt/Data/Datasets/iygtw'))
    one.add_argument('--store',type=Path)
    walk = sub.add_parser('stride',help='Extract a screened WLK1 reference from a MOT1 file')
    walk.add_argument('motion',type=Path)
    walk.add_argument('output',type=Path)
    a = cli.parse_args()
    if a.command=='clip':
        store = a.store or a.dataset/'normalized-v1'
        try:
            entry = catalog.lookup(store/catalog.INDEX,a.id)
        except FileNotFoundError:
            cli.exit(1,'Awaiting the clip index from bulk preparation.\n')
        if entry is None:
            cli.error('unknown Atlas clip ID')
        try:
            print(motion.prepared_path(store,entry))
        except FileNotFoundError as error:
            cli.exit(1,f'{error}\n')
        return 0
    if a.command=='batch':
        while True:
            signature = catalog.stamp(a.dataset/'motion-bank')
            failed = batch(a)
            if not a.follow:
                return int(failed)
            retry = time.monotonic()+3600
            while catalog.stamp(a.dataset/'motion-bank')==signature and (not failed or time.monotonic()<retry):
                time.sleep(60)
    clip = motion.read(a.motion)
    data,measurements = walk_reference(clip)
    a.output.parent.mkdir(parents=True,exist_ok=True)
    with TemporaryDirectory(dir=a.output.parent) as staging:
        tmp = Path(staging)/'cycle.bin'
        tmp.write_bytes(data)
        os.replace(tmp,a.output)
    write_json(a.output.with_suffix('.json'),dict(motion=clip.meta['id'],use=clip.meta['use'],
               split=clip.meta['source_record'].get('release_split',clip.meta['source_record'].get('split')),
               reference_sha256=hashlib.sha256(data).hexdigest(),**measurements))
    return 0


if __name__=='__main__':
    sys.exit(main())
