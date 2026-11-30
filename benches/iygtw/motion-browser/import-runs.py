"""Publish completed, checksum-verified project runs from previous worktrees on the data SSD."""
import argparse
import csv
import fcntl
import hashlib
import json
import os
from pathlib import Path
from tempfile import NamedTemporaryFile

import numpy as np


def data_file(path, payload):
    path.parent.mkdir(parents=True,exist_ok=True)
    with NamedTemporaryFile(dir=path.parent,delete=False) as f:
        tmp=Path(f.name)
        try:
            f.write(payload)
            f.flush()
            os.replace(tmp,path)
        finally:
            tmp.unlink(missing_ok=True)


def specs(trees):
    early = trees/'iygtw-proportions/build/overnight'
    straight = trees/'iygtw-straight/build/straight'
    wide = trees/'iygtw-trajectory/build/wide'
    yield 'bandai','dataset-1',early/'bandai','*.bvh'
    yield 'motionbricks_wide','trajectory',wide/'motionbricks','*/*.npz'
    yield 'kimodo_wide','trajectory',wide/'kimodo','*/*.npz'
    yield 'kimodo_runs','curated',trees/'iygtw-motion-prior/build/curated','*.npz'
    yield 'kimodo_runs','straight',straight/'data','raw/*.npz'
    yield 'kimodo_runs','confirmation',straight/'confirmation-data','raw/*.npz'
    yield 'kimodo_runs','curriculum',trees/'iygtw-curriculum/build/curriculum/prospective','raw/*.npz'
    yield 'kimodo_runs','overnight',early/'data','*.npz'
    yield 'motionbricks_rejected','rejected-basis',trees/'iygtw-trajectory/build/rejected-motionbricks-joint-basis','*/*.npz'


def description(key, label, path, blob, rec, selected):
    stem = path.stem
    if key=='bandai':
        clock = blob.split(b'MOTION',1)[1].strip().splitlines()[:2]
        frames,fps = int(clock[0].split(b':')[1]),1/float(clock[1].split(b':')[1])
        return dict(family=stem.split('_walk_')[-1].rsplit('_',1)[0],split='test',
                    frames=frames,fps=fps,use='research-only',quality_status='pinned source')
    if key in ('motionbricks_wide','kimodo_wide','motionbricks_rejected'):
        with np.load(path,allow_pickle=False) as z:
            row=dict(family=str(z['family'].item()),split=str(z['split'].item()),
                     seed=int(z['seed'].item()),frames=len(z['positions']),fps=30)
        if key=='motionbricks_rejected':
            row.update(quality_status='rejected joint basis',use='diagnostic only')
        return row
    plan=rec.get('plan',{})
    row=dict(family=plan.get('style',label),fps=30,seed=plan.get('seed',rec.get('seed')),
             generation=rec)
    if selected:
        row.update(split=selected['split'],screen=selected,quality_status='screened cycle available')
    # The curated set includes different clip lengths.
    with np.load(path,allow_pickle=False) as z:
        row['frames']=len(z['foot_contacts'])
    return row


def publish_group(key, runs, dataset):
    dest=dataset/('research-only/bandai' if key=='bandai' else 'project-references/'+key)
    seen=set()
    rows=[]
    missing=[]
    bandai={}
    if key=='bandai':
        pin=Path(__file__).resolve().parents[1]/'bandai.sha256'
        bandai={n:sha for sha,n in (line.split() for line in pin.read_text().splitlines() if line.strip())}
    for label,src,pattern in runs:
        if not src.is_dir():
            missing.append(label)
            continue
        recipe=src/'recipe.json'
        if recipe.is_file():
            data_file(dest/(label+'-recipe.json'),recipe.read_bytes())
        table=src/'clips.csv'
        picks={}
        if table.is_file():
            with table.open() as f:
                picks={r['sha256']:r for r in csv.DictReader(f)}
        for path in sorted(src.glob(pattern)):
            receipt=path.with_suffix('.json')
            rec=json.loads(receipt.read_bytes()) if receipt.is_file() else {}
            sha=rec.get('sha256') or bandai.get(path.name)
            if not sha:
                pin=path.with_suffix('.sha256')
                if not pin.exists():
                    continue  # A writer publishes the checksum after the native file.
                sha=pin.read_text().strip()
            if sha in seen:
                continue
            blob=path.read_bytes()
            if hashlib.sha256(blob).hexdigest()!=sha:
                raise ValueError(f'{path} differs from its receipt')
            seen.add(sha)
            row=description(key,label,path,blob,rec,picks.get(sha))
            rel=Path('raw')/sha[:2]/(sha+path.suffix)
            if not (dest/rel).is_file() or (dest/rel).stat().st_size!=len(blob):
                data_file(dest/rel,blob)
            row.update(asset=rel.as_posix(),clip_id=label+'/'+path.stem,native_file=path.relative_to(src).as_posix(),
                       source_sha256=sha,duration_s=row['frames']/row['fps'],run=label)
            rows.append(row)
    if rows:
        publish_inventory(dest,rows)
    print(key,len(rows),'published','unavailable runs',missing,flush=True)


def publish_inventory(dest,rows):
    # Keep already published runs if another workstation has a different subset.
    manifest=dest/'inventory.jsonl'
    with (dest/'writer.lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        by_id={}
        if manifest.exists():
            with manifest.open() as stream:
                by_id={r['clip_id']:r for r in map(json.loads,stream)}
        hashes={r['source_sha256'] for r in by_id.values()}
        for r in rows:
            previous=by_id.get(r['clip_id'])
            if previous and previous['source_sha256']!=r['source_sha256']:
                raise ValueError(f"source bytes changed for published take {r['clip_id']}")
            if r['source_sha256'] not in hashes:
                by_id[r['clip_id']]=r
                hashes.add(r['source_sha256'])
        data_file(manifest,''.join(json.dumps(by_id[k],sort_keys=True,separators=(',',':'))+'\n'
                                   for k in sorted(by_id)).encode())


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('worktrees',type=Path)
    cli.add_argument('dataset',type=Path)
    cli.add_argument('--source',action='append')
    a=cli.parse_args()
    groups={}
    for key,label,src,pattern in specs(a.worktrees):
        if not a.source or key in a.source:
            groups.setdefault(key,[]).append((label,src,pattern))
    for key,runs in groups.items():
        publish_group(key,runs,a.dataset)
