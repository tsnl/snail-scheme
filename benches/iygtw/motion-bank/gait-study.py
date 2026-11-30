"""Compare a short public-reference training run with its frozen starting policy."""
import argparse
import hashlib
import importlib
import json
from pathlib import Path
import sys

sys.path.insert(0,str(Path(__file__).resolve().parent.parent))
study=importlib.import_module('day-flow-study')

def compare(node,program,initial,panel,dest):
    dest.mkdir(parents=True,exist_ok=True)
    cases=[r for r in json.loads((panel/'references.json').read_bytes()) if 'role' in r]
    for r in cases:
        if hashlib.sha256((panel/(r['style']+'.bin')).read_bytes()).hexdigest()!=r['reference_sha256']:
            raise ValueError('Gait input differs from its audit')
    train=[panel/(r['style']+'.bin') for r in cases if r['role']=='train']
    held=[r for r in cases if r['role']=='held']
    if len(train)<2 or len(held)<2:raise ValueError('Expected mixed training and held-out styles')
    recipe=dict(config='32-to-40-mixed-styles-v1',inputs={r['style']:r['reference_sha256'] for r in cases},
                start=hashlib.sha256(initial.read_bytes()).hexdigest(),wasm=hashlib.sha256(program.with_name('flow-walk.wasm').read_bytes()).hexdigest())
    recipe_path=dest/'recipe.json'
    if recipe_path.exists() and recipe!=json.loads(recipe_path.read_bytes()):raise ValueError('Output belongs to another study')
    recipe_path.write_text(json.dumps(recipe,indent=2)+'\n')
    final=dest/'public-round40.bin'
    if not final.exists():
        log=study.run(node,program,'resume-bank',40,initial,final,*train)
        (dest/'training.tsv').write_text(log)
    trials=[]
    for name,weights in [('before',initial),('after',final)]:
        for r in held:
            reference=panel/(r['style']+'.bin')
            count=int.from_bytes(reference.read_bytes()[4:6],'little')
            for frame in (0,count//2):
                for draw in (0,1):
                    trace=study.run(node,program,'rollout-ref',weights,reference,frame,draw,30)
                    _,metrics=study.trial(trace,30)
                    path=dest/f"{name}-{r['style']}-{frame}-{draw}.tsv"
                    path.write_text(trace)
                    trials.append(dict(model=name,style=r['style'],frame=frame,draw=draw,trace=path.name,**metrics))
    summary={}
    for label in ('before','after'):
        t=[r for r in trials if r['model']==label]
        summary[label]=dict(trials=len(t),falls=sum(r['fell'] for r in t),lost_ticks=sum(r['lost_ticks'] for r in t),
                            worst_link_m=max(r['max_link_m'] for r in t),worst_pitch_deg=max(r['max_pitch_deg'] for r in t))
    worst=max((r for r in trials if r['model']=='after'),key=lambda r:(r['fell'],r['lost_ticks'],r['max_link_m']))
    matched=[(r['model']+' '+r['style'],study.trial((dest/r['trace']).read_text(),30)[0]) for r in trials
             if all(r[k]==worst[k] for k in ('style','frame','draw'))]
    study.filmstrip(dest,matched,worst['frame'],worst['draw'])
    (dest/'trials.json').write_text(json.dumps(trials,indent=2)+'\n')
    (dest/'summary.json').write_text(json.dumps(summary,indent=2)+'\n')
    print(json.dumps(summary,indent=2),flush=True)

if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    for name in ('node','program','initial','panel','dest'):cli.add_argument(name,type=Path)
    args=cli.parse_args();compare(*(x.resolve() for x in vars(args).values()))
