"""Check the failed rollout with the exact reference joint angles sent to the same motors."""
import argparse
import importlib
import json
from pathlib import Path
import sys

sys.path.insert(0,str(Path(__file__).resolve().parent.parent))
study=importlib.import_module('day-flow-study')

def audit(node,program,panel,dest):
    trials=json.loads((dest/'trials.json').read_bytes())
    worst=max((r for r in trials if r['model']=='after'),key=lambda r:(r['fell'],r['lost_ticks'],r['max_link_m']))
    controls=[]
    for style,frame in sorted({(r['style'],r['frame']) for r in trials}):
        trace=study.run(node,program,'motor-reference',panel/(style+'.bin'),frame,30)
        name=f'joint-reference-{style}-{frame}.tsv'
        (dest/name).write_text(trace)
        _,metrics=study.trial(trace,30)
        controls.append(dict(style=style,frame=frame,trace=name,**metrics))
    ref=next(r for r in controls if all(r[k]==worst[k] for k in ('style','frame')))
    # Confirm that the diagnostic build reproduces the policy trajectory used for the comparison.
    replay=study.run(node,program,'rollout-ref',dest/'public-round40.bin',panel/(worst['style']+'.bin'),worst['frame'],worst['draw'],30)
    if replay!=(dest/worst['trace']).read_text():raise ValueError('Policy/control simulator builds disagree')
    pair=[('trained',study.trial(replay,30)[0]),('joint target',study.trial((dest/ref['trace']).read_text(),30)[0])]
    sub=dest/'support-control'
    sub.mkdir(exist_ok=True)
    study.filmstrip(sub,pair,worst['frame'],worst['draw'])
    (sub/'controls.json').write_text(json.dumps(controls,indent=2)+'\n')
    print(json.dumps(controls),flush=True)

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    for arg in ('node','program','panel','dest'):p.add_argument(arg,type=Path)
    audit(*(v.resolve() for v in vars(p.parse_args()).values()))
