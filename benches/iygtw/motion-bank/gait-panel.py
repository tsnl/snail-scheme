"""Extract repeatable reference cycles from measured walks for the planar physics diagnostic.

End points are successive forward extrema of the right ankle relative to the pelvis.
The source view, phase seam and foot slip are retained beside the simulator reference.
"""
import argparse
import hashlib
import importlib
import json
from pathlib import Path
import sys
from zipfile import ZipFile

import numpy as np

import style100
from pose_review import pose_sheet

sys.path.insert(0,str(Path(__file__).resolve().parent.parent))
pack = importlib.import_module('pack-walk')
STYLES = ('Neutral','BentKnees','BigSteps','Old','Proud','LeanBack')
FPS = 30

def project(points, names, offsets, a, b, forward):
    p = points[a:b+1]
    def at(j): return p[:,names.index(j)]
    def pitch(v): return np.arctan2(v@forward,-v[:,1])
    trunk = pitch(at('Hips')-at('Chest4'))
    leg, arm, drift = [], [], []
    for side in ('Right','Left'):
        hip,knee,ankle,toe,shoulder,elbow,wrist = [at(side+j) for j in ('Hip','Knee','Ankle','Toe','Shoulder','Elbow','Wrist')]
        femur, shin = pitch(knee-hip),pitch(ankle-knee)
        sole = toe-ankle
        rest = offsets[names.index(side+'Toe')]
        rest_angle = np.arctan2(rest[1],np.linalg.norm(rest[[0,2]]))
        foot_angle = np.arctan2(sole[:,1],sole@forward)-rest_angle
        leg.extend((femur-trunk,shin-femur,foot_angle-shin))
        upper,lower = pitch(elbow-shoulder),pitch(wrist-elbow)
        arm.extend((upper-trunk,lower-upper))
        # A low toe also occurs during swing. Measure the central quarter of each
        # inferred stance, using gait phase alone to select the frames.
        start=.22 if side=="Right" else .72
        lo=int(np.ceil(start*(b-a)));hi=int(np.floor((start+.24)*(b-a)))+1
        support=toe[lo:hi]
        if np.ptp(support[:,1])>.05:return
        drift.append(np.linalg.norm(support[:,[0,2]]-support[0,[0,2]],axis=1).max())
    an = at('RightAnkle'); kn=at('RightKnee'); hp=at('RightHip')
    scale = .831416/(np.linalg.norm(an-kn,axis=1).mean()+np.linalg.norm(kn-hp,axis=1).mean())
    distance = float((p[-1,0]-p[0,0])@forward*scale)
    mat = np.column_stack([*leg,trunk,at('Hips')[:,1]*scale,*arm])
    seam = np.linalg.norm(mat[0,:6]-mat[-1,:6])/np.sqrt(6)
    side = at('LeftHip')-at('RightHip')
    alignment = np.max(np.abs((side@forward)/np.linalg.norm(side[:,[0,2]],axis=1)))
    if not drift or alignment>.5 or max(drift)>.18 or seam>.28 or not .2<distance<2.5:
        return
    return mat[:-1], distance, float(seam),float(max(drift)),float(alignment)

def pick(points, names, offsets):
    best = None
    for start in range(0,len(points)-91,25):
        piece=points[start:start+90]
        advance=piece[-1,0]-piece[0,0];advance[1]=0
        length=np.linalg.norm(advance)
        if length<1:continue
        forward=advance/length
        z=(piece[:,names.index('RightAnkle')]-piece[:,0])@forward
        peaks=[i for i in range(5,len(z)-5) if z[i]==z[i-5:i+6].max()]
        for a,b in zip(peaks,peaks[1:]):
            if not 18<=b-a<=57:continue
            a+=start;b+=start
            out=project(points,names,offsets,a,b,forward)
            if out is None:continue
            rows,distance,seam,drift,alignment=out
            score=seam+2*drift+.1*alignment
            if best is None or score<best[0]:
                best=score,a,b,rows,distance,seam,drift,alignment
    return best

def publish(bank, out):
    src=bank/'100style'
    records={r['style']:r for r in map(json.loads,(src/'inventory.jsonl').read_text().splitlines()) if r['family']=='walk' and r['quality_status']=='accepted'}
    out.mkdir(parents=True,exist_ok=True)
    audit,panels=[],[]
    with ZipFile(src/'original.zip') as archive:
        for style in STYLES:
            r=records[style]
            data=archive.read(r['member'])
            rig=style100.channels(data)
            lo,hi=max(r['valid_spans'],key=lambda span:span[1]-span[0])
            if hashlib.sha256(rig[-1][lo:hi].tobytes()).hexdigest()!=r['pose_sha256']:
                raise ValueError('Source samples no longer match their inventory')
            ix=np.arange(lo,hi,2)
            p=style100.joint_positions(rig,ix)[...,[0,2,1]]
            best=pick(p,rig[0],rig[2])
            if best is None:
                audit.append(dict(style=style,status='no_compatible_cycle'));continue
            _,a,b,rows,dist,seam,slip,align=best
            duration=(b-a)/FPS
            role='held' if style in ('Proud','LeanBack') else 'train'
            blob=pack.encode(rows,duration,dist)
            (out/(style+'.bin')).write_bytes(blob)
            audit.append(dict(style=style,role=role,source='100STYLE',clip_id=r['clip_id'],asset=r['asset'],member=r['member'],
                              sha256=r['pose_sha256'],native_first=int(ix[a]),native_endpoint=int(ix[b]),fps=60,
                              seconds=duration,stride_m=dist,seam_rms_rad=seam,peak_midstance_toe_drift_m=slip,
                              max_lateral_heading_component=align,reference_sha256=hashlib.sha256(blob).hexdigest()))
            idx=np.rint(np.linspace(a,b,7)).astype(int)
            panels.append((f'{style} · {role} · native {ix[a]}–{ix[b]}',p[idx][:,:,[0,2,1]],rig[1],rig[0],ix[idx]/60))
    (out/'references.json').write_text(json.dumps(audit,indent=2)+'\n')
    if panels:pose_sheet(out/'source-cycles.png',panels)
    print([(r['style'],r.get('role'),round(r.get('peak_midstance_toe_drift_m',0),3)) for r in audit])

if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('bank',type=Path); cli.add_argument('output',type=Path)
    a=cli.parse_args(); publish(a.bank,a.output)
