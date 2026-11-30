"""Draw a fixed, world-space ground grid and two views across a short sequence."""
from PIL import Image, ImageDraw
import numpy as np


def pose_sheet(path, examples):
    """Points are in metres with vertical last. Views share a scale throughout a row."""
    columns, width, height = 7, 147, 142
    out = Image.new("RGB", (columns*width, len(examples)*(2*height+26)), "#f7f6ee")
    ink = ImageDraw.Draw(out)
    for row, (title, points, parents, names, seconds) in enumerate(examples):
        top = row*(2*height+26)
        ink.text((5,top+3), title, fill="#263a39")
        for axis in (0,1):
            x = points[:,:,axis]
            z = points[:,:,2]
            lo, hi = float(x.min()), float(x.max())
            floor, ceiling = min(0.,float(z.min())), max(1.8,float(z.max()))
            scale = min((width-12)/max(.8,hi-lo), (height-23)/(ceiling-floor))
            for col, pose in enumerate(points):
                left = col*width
                base = top+26+(axis+1)*height-4+floor*scale
                def project(j):
                    return (left+width/2+(pose[j,axis]-(lo+hi)/2)*scale,base-pose[j,2]*scale)
                for mark in np.arange(np.floor(lo*2)/2,hi+.5,.5):
                    px=left+width/2+(mark-(lo+hi)/2)*scale
                    if left <= px < left+width:
                        ink.line((px,base-2,px,base+2),fill="#819388")
                ink.line((left,base,left+width-1,base),fill="#a7afa4")
                ink.text((left+3,top+27+axis*height),f"{'XZ' if axis==0 else 'YZ'}  {seconds[col]:.2f}s",
                         fill="#536566")
                for j,parent in enumerate(parents):
                    if parent >= 0:
                        color = "#ac4e34" if names[j].lower().startswith("left") else (
                            "#147f77" if names[j].lower().startswith("right") else "#263b49")
                        ink.line((project(parent),project(j)),fill=color,width=2)
    out.save(path)


def sample_window(start, stop, center, rate, seconds=2.):
    size = min(stop-start, round(rate*seconds))
    first = min(max(start, center-size//2), stop-size)
    return np.linspace(first, first+size-1, 7).round().astype(int)
