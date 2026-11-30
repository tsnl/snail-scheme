#!/usr/bin/env python3
"""Render fixed-scale two-view CMU regression stills from native AMC members."""
import importlib.util, re, sys, zipfile
from pathlib import Path
PACK=Path(__file__).parents[2]/'pack-corpus.py'; s=importlib.util.spec_from_file_location('pack',PACK); pack=importlib.util.module_from_spec(s);s.loader.exec_module(pack)
EDGES=[(0,1),(1,2),(0,3),(3,4),(4,5),(5,6),(0,7),(7,8),(8,9),(9,10),(1,11),(11,12),(12,13),(1,14),(14,15),(15,16)]
def main(archive, member, out):
 with zipfile.ZipFile(archive) as z:
  sub=re.search(r'subjects/(\d+)/',member).group(1); sk=pack.skeleton(z.read(f'all_asfamc/subjects/{sub}/{sub}.asf').decode('ascii','replace')); pts=pack.positions(sk,z.read(member).decode('ascii','replace'))
 frames=[pts[int(i)] for i in __import__('numpy').linspace(0,len(pts)-1,6)]
 w,h=6*150,2*190; pix=bytearray([248]*(w*h*3))
 for view in range(2):
  allp=[p[:,(0,1) if view==0 else (2,1)] for p in frames]; import numpy as np; lo=np.min(np.concatenate(allp),0); hi=np.max(np.concatenate(allp),0); scale=min(120/max(hi[0]-lo[0],1e-9),160/max(hi[1]-lo[1],1e-9))
  for col,p in enumerate(allp):
   xy=[(col*150+15+int((v[0]-lo[0])*scale),view*190+175-int((v[1]-lo[1])*scale)) for v in p]
   for a,b in EDGES:
    x0,y0=xy[a];x1,y1=xy[b]
    for t in range(81):
     x=int(x0+(x1-x0)*t/80);y=int(y0+(y1-y0)*t/80)
     if 0<=x<w and 0<=y<h: j=(y*w+x)*3;pix[j:j+3]=bytes((25,80,170))
 with open(out,'wb') as f:f.write(f'P6\n{w} {h}\n255\n'.encode());f.write(pix)
if __name__=='__main__': main(sys.argv[1],sys.argv[2],sys.argv[3])
