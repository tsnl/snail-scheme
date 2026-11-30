"""Render sampled native joint-centre clouds for human visual QA."""
from pathlib import Path
import struct, zlib
from nimblephysics_libs._nimblephysics import biomechanics

ROOT=Path('/mnt/Data/Datasets/iygtw/motion-bank/biomechanics'); OUT=ROOT/'qa'
ASSETS=sorted((ROOT/'native').rglob('*.b3d'))

def render(path, trial, frame, label):
    s=biomechanics.SubjectOnDisk(str(path)); p=s.readFrames(trial,frame,1,False,True)[0].processingPasses[-1].jointCenters
    pts=[(float(p[i]),float(p[i+1]),float(p[i+2])) for i in range(0,len(p),3)]
    x=[v[0] for v in pts]; y=[v[1] for v in pts]; lo=min(x+y); hi=max(x+y); scale=460/(hi-lo or 1)
    dots=''.join(f'<circle cx="{20+(a-lo)*scale:.1f}" cy="{500-(b-lo)*scale:.1f}" r="4"/>' for a,b,_ in pts)
    (OUT/f'{label}.svg').write_text(f'<svg xmlns="http://www.w3.org/2000/svg" width="500" height="520"><rect width="100%" height="100%" fill="white"/><g fill="#155e75">{dots}</g><text x="10" y="20">{label}: {s.getTrialName(trial)} frame {frame}</text></svg>')
    w,h=500,520; pixels=bytearray([255,255,255])*(w*h)
    for a,b,_ in pts:
        cx,cy=round(20+(a-lo)*scale),round(500-(b-lo)*scale)
        for yy in range(max(0,cy-4),min(h,cy+5)):
            for xx in range(max(0,cx-4),min(w,cx+5)):
                if (xx-cx)**2+(yy-cy)**2<=16: pixels[3*(yy*w+xx):3*(yy*w+xx)+3]=bytes((21,94,117))
    raw=b''.join(b'\0'+pixels[3*w*y:3*w*(y+1)] for y in range(h))
    def chunk(kind,data): return struct.pack('>I',len(data))+kind+data+struct.pack('>I',zlib.crc32(kind+data)&0xffffffff)
    (OUT/f'{label}.png').write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(raw))+chunk(b'IEND',b''))

def main():
    OUT.mkdir(exist_ok=True)
    for path in ASSETS:
        s=biomechanics.SubjectOnDisk(str(path)); n=s.getTrialLength(0)
        render(path,0,n//2,path.stem+'-mid')
        render(path,0,0,path.stem+'-edge')
if __name__=='__main__':main()
