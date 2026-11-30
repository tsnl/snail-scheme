#!/usr/bin/env python3
import sys
from pathlib import Path
def vals(p):
 out=[]; lines=p.read_text(errors='replace').splitlines(); i=0
 while i<len(lines):
  if lines[i] and lines[i][0].isdigit():
   i+=1
   if i<len(lines):
    a=lines[i].split(); out.append((float(a[1]),float(a[2])))
  i+=1
 return out
def main(paths,out):
 w,h=900,220*len(paths); pix=bytearray([245]*(w*h*3))
 for row,s in enumerate(paths):
  v=vals(Path(s)); xs=[x for x,y in v]; ys=[y for x,y in v]; lx,hx=min(xs),max(xs);ly,hy=min(ys),max(ys)
  for x,y in v:
   X=int(50+(x-lx)*800/max(hx-lx,1e-9));Y=int(row*220+200-(y-ly)*170/max(hy-ly,1e-9))
   if 0<=X<w and 0<=Y<h: j=(Y*w+X)*3;pix[j:j+3]=bytes((180,45,30))
 with open(out,'wb') as f:f.write(f'P6\n{w} {h}\n255\n'.encode());f.write(pix)
if __name__=='__main__':main(sys.argv[1:-1],sys.argv[-1])
