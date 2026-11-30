#!/usr/bin/env python3
"""Render sampled CMU body poses using pack-corpus.py's ASF/AMC parser."""
import importlib.util, re, sys, zipfile
from pathlib import Path
PACK=Path(__file__).parents[2]/'pack-corpus.py'; s=importlib.util.spec_from_file_location('pack',PACK); pack=importlib.util.module_from_spec(s);s.loader.exec_module(pack)
EDGES=[(0,1),(1,2),(0,3),(3,4),(4,5),(5,6),(0,7),(7,8),(8,9),(9,10),(1,11),(11,12),(12,13),(1,14),(14,15),(15,16)]
def main(archive, members, out):
 poses=[]
 with zipfile.ZipFile(archive) as z:
  for member in members:
   m=re.search(r'subjects/(\d+)/',member); sub=m.group(1); sk=pack.skeleton(z.read(f'all_asfamc/subjects/{sub}/{sub}.asf').decode('ascii','replace')); pts=pack.positions(sk,z.read(member).decode('ascii','replace')); poses.append((member,pts[len(pts)//2]))
 w,h=240*len(poses),260; pix=bytearray([248]*(w*h*3))
 for col,(name,p) in enumerate(poses):
  q=p-p[0]; lo=q.min(0); hi=q.max(0); scale=min(180/max(hi[0]-lo[0],1e-6),220/max(hi[1]-lo[1],1e-6)); xy=[(col*240+30+int((v[0]-lo[0])*scale),240-int((v[1]-lo[1])*scale)) for v in q]
  for a,b in EDGES:
   x0,y0=xy[a];x1,y1=xy[b]
   for t in range(101):
    x=int(x0+(x1-x0)*t/100);y=int(y0+(y1-y0)*t/100)
    if 0<=x<w and 0<=y<h: j=(y*w+x)*3;pix[j:j+3]=bytes((25,80,170))
 with open(out,'wb') as f:f.write(f'P6\n{w} {h}\n255\n'.encode());f.write(pix)
if __name__=='__main__':main(sys.argv[1],sys.argv[2:-1],sys.argv[-1])
