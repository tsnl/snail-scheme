"""Decode B3D trial boundaries with the upstream NimblePhysics reader."""
import hashlib, json
from pathlib import Path
from nimblephysics_libs._nimblephysics import biomechanics

ROOT=Path('/mnt/Data/Datasets/iygtw/motion-bank/biomechanics')
NATIVE=ROOT/'native'

def sha(p):
    with p.open('rb') as f:return hashlib.file_digest(f,'sha256').hexdigest()

def spans(subject, trial, n):
    missing=subject.getMissingGRF(trial)
    good=[x == biomechanics.MissingGRFReason.notMissingGRF for x in missing]
    out=[]; start=None
    for i, ok in enumerate(good+[False]):
        if ok and start is None:start=i
        if not ok and start is not None:
            if i-start>=2:out.append([start,i])
            start=None
    return out

def family(path,name):
    text=(str(path)+' '+name).lower()
    return 'running' if 'run' in text or 'hammer' in text else 'gait'

def main():
    rows=[]
    for path in sorted(NATIVE.rglob('*.b3d')):
        subject=biomechanics.SubjectOnDisk(str(path)); asset=path.relative_to(ROOT).as_posix()
        digest=sha(path)
        for trial in range(subject.getNumTrials()):
            n=subject.getTrialLength(trial); dt=subject.getTrialTimestep(trial); name=subject.getTrialName(trial)
            force_valid=spans(subject,trial,n)
            valid=[[0,n]]
            rows.append(dict(clip_id=f'addbiomechanics:{asset}#{trial}',source_dataset='Stanford AddBiomechanics Dataset 1.0',source_revision='archive.simtk.org/addbiomechanics/addbiomechanics.zip; ETag 613ecc9321-631d01550d044',asset=asset,trial_locator={'index':trial,'name':name,'original_name':subject.getTrialOriginalName(trial),'split_index':subject.getTrialSplitIndex(trial)},fps=1/dt,start_frame=0,end_frame_exclusive=n,valid_spans=valid,physics_valid_spans=force_valid,family=family(path,name),split_group=path.parent.name,quality_status='native-trial-index',pose_sha256=digest,native_format='NimblePhysics B3D',duration_s=n*dt,valid_duration_s=n*dt,physics_valid_duration_s=sum(b-a for a,b in force_valid)*dt))
    (ROOT/'native-trials.jsonl').write_text(''.join(json.dumps(r,separators=(',',':'))+'\n' for r in rows))
    print(len(rows),sum(r['duration_s'] for r in rows),sum(r['valid_duration_s'] for r in rows),sum(r['physics_valid_duration_s'] for r in rows))
if __name__=='__main__':main()
