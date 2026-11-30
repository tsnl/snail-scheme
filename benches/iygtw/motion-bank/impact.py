"""Read bounded prefixes of two LZMA2 blocks from the public DeCIMo experiment."""
import argparse
import hashlib
import json
import lzma
from pathlib import Path, PurePosixPath
import tempfile
import time
from http.client import IncompleteRead
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
import zlib

import ezc3d
import numpy as np
import py7zr
from pose_review import pose_sheet, sample_window


URL="https://zenodo.org/api/records/10512652/files/Push-Recovery-OpenSource.7z/content"
SIZE=1_235_313_748
TAIL=1_235_229_829
BLOCKS=[("first",32,16*1024**2),("second",771_869_447,6*1024**2)]


def transfer(root,name,start,size):
    path=root/name
    if path.exists() and path.stat().st_size==size: return path
    tmp=path.with_suffix(path.suffix+".part")
    offset=tmp.stat().st_size if tmp.exists() else 0
    if offset>size:raise ValueError("staged range exceeds source reservation")
    while offset<size:
        end=min(offset+1_048_576,size)
        req=Request(URL,headers={"Range":f"bytes={start+offset}-{start+end-1}"})
        for attempt in range(5):
            try:
                with urlopen(req,timeout=90) as response:
                    expected=f"bytes {start+offset}-{start+end-1}/{SIZE}"
                    if response.status!=206 or response.headers.get("Content-Range")!=expected:
                        raise ValueError("publisher did not return the specified byte range")
                    try:
                        data=response.read(end-offset+1)
                    except IncompleteRead as exc:
                        data=exc.partial
                if not data or len(data)>end-offset:raise OSError(f"invalid transfer {name}")
                break
            except (HTTPError,URLError,OSError) as exc:
                if attempt==4 or (isinstance(exc,HTTPError) and exc.code not in (408,429,500,502,503,504)):raise
                wait=int(exc.headers.get("Retry-After") or 0) if isinstance(exc,HTTPError) else 0
                time.sleep(max(wait,2**attempt))
        with tmp.open("ab") as stream:stream.write(data)
        offset+=len(data)
    tmp.replace(path)
    return path


def members(root):
    # The publisher used two solid blocks. Both signatures, the header CRC and
    # each decoded member CRC are checked without expanding all 3.46 GB.
    import struct
    sig=transfer(root,"signature.bin",0,32).read_bytes()
    tail=transfer(root,"directory.bin",TAIL,SIZE-TAIL).read_bytes()
    offset,length,crc=struct.unpack_from("<QQI",sig,12)
    if sig[:6]!=b"7z\xbc\xaf\x27\x1c" or offset+32+length!=SIZE or zlib.crc32(tail[-length:])!=crc:
        raise ValueError("invalid 7z signature")
    with tempfile.TemporaryFile() as index:
        index.write(sig);index.seek(TAIL);index.write(tail);index.seek(0)
        with py7zr.SevenZipFile(index) as z:
            sizes=z.header.main_streams.packinfo.packsizes
            if sizes!=[771869415,463360382]:raise ValueError("unexpected layout")
            groups=[]
            for r in z.files:
                if r.is_directory:continue
                if r.compressed is not None:groups.append([])
                groups[-1].append((r.filename,r.uncompressed,r.crc32))
    for (name,start,size),group in zip(BLOCKS,groups,strict=True):
        archive=transfer(root,name+"-stream.lzma2",start,size)
        unpack=lzma.LZMADecompressor(lzma.FORMAT_RAW,filters=[dict(id=lzma.FILTER_LZMA2,dict_size=1<<24)])
        body=unpack.decompress(archive.read_bytes(),max_length=128*1024**2)
        pos=0
        for member,n,crc in group:
            data=body[pos:pos+n];pos+=n
            if len(data)<n:break
            if zlib.crc32(data)!=crc:raise ValueError("participant trial CRC mismatch")
            p=PurePosixPath(member)
            if p.is_absolute() or ".." in p.parts:raise ValueError("invalid member")
            if p.suffix.lower()==".c3d" or p.name in ("ForceSensor.csv","Time.csv","ReadMe.txt"):
                path=root.joinpath(*p.parts[1:])
                path.parent.mkdir(exist_ok=True,parents=True)
                if not path.exists() or path.read_bytes()!=data:path.write_bytes(data)


# Marker lines locate body landmarks. The last two lines show the measured pole.
CHAINS = [["LHEE","LKNE","LFWT","RFWT","RKNE","RHEE"],["LTOE","LHEE"],["RTOE","RHEE"],
          ["LFWT","LSHO","LWRB"],["RFWT","RSHO","RWRB"],["LSHO","RSHO"],["RSHO","RFHD"],
          ["P1","P2","P3"]]


def inspect(root,path):
    csvdir=path.parent/"CSV_export"
    forcepath=csvdir/"ForceSensor.csv"
    timepath=csvdir/"Time.csv"
    if not forcepath.is_file() or not timepath.is_file():return
    force=np.loadtxt(forcepath,delimiter=",");time=np.loadtxt(timepath,delimiter=",")
    c=ezc3d.c3d(str(path))
    params=c["parameters"]["POINT"]
    if params["UNITS"]["value"]!=["mm"] or params["RATE"]["value"][0]!=200:
        raise ValueError("unexpected marker schema")
    labels=params["LABELS"]["value"]
    required={k for chain in CHAINS for k in chain}
    if not required.issubset(labels):return
    p=c["data"]["points"][:3].transpose(2,1,0)/1000
    if len(force)!=len(p) or len(time)!=len(p) or not np.allclose(np.diff(time),.005,atol=1e-5):return
    idx=[labels.index(k) for k in sorted(required)]
    res=c["data"]["meta_points"]["residuals"][0,idx,:].T
    valid=np.isfinite(p[:,idx,:]).all(axis=(1,2)) & (res>=0).all(axis=1) & np.isfinite(force)
    level=np.abs(force-np.median(force[:min(50,len(force))]))
    peak=int(np.argmax(np.where(valid,level,0)))
    if level[peak]<10:return
    edges=np.flatnonzero(np.diff(np.r_[False,valid,False])).reshape(-1,2)
    span=next(((a,b) for a,b in edges if a<=peak<b),None)
    if span is None:return
    a,b=max(int(span[0]),peak-200),min(int(span[1]),peak+401)
    if peak-a<40 or b-peak<60:return
    # Frame numbers are relative to the original C3D, matching the archive's
    # synchronized force samples. Neither force-plate channels nor pole height
    # alone are treated as contact annotations.
    relative=path.relative_to(root)
    subject=relative.parts[0].split("_")[0]
    row=dict(clip_id=relative.with_suffix("").as_posix(),asset=relative.as_posix(),
             fps=200,frames=len(p),family="object_contact_recovery",split_group=subject,
             valid_spans=[[a,b]],duration_s=(b-a)/200,quality_status="accepted",
             force_file=forcepath.relative_to(root).as_posix(),force_peak_frame=peak,
             force_peak_N=float(force[peak]),observed_labels=["synchronized_shoulder_perturbation"],
             pose_sha256=hashlib.sha256(path.read_bytes()).hexdigest())
    return row,p,labels


def render(root,cases):
    picks=sorted(cases,key=lambda v:v[0]["force_peak_N"])
    samples=[]
    for r,p,labels in (picks[0],picks[len(picks)//2],picks[-1]):
        a,b=r["valid_spans"][0]; peak=r["force_peak_frame"]
        frames=sample_window(a,b,peak,200,1.2)
        sites=[];parents=[];names=[]
        for chain in CHAINS:
            for i,j in enumerate(chain):
                parents.append(len(sites)-1 if i else -1)
                sites.append(labels.index(j));names.append("Left"+j if j.startswith("L") else j)
        title=f"{r['clip_id']} | force peak at {peak/200:.3f} s, {r['force_peak_N']:.1f} N"
        samples.append((title,p[frames][:,sites],parents,names,frames/200))
    pose_sheet(root/"review.png",samples)


def run(root):
    root.mkdir(parents=True,exist_ok=True);members(root)
    cases=[]
    for f in sorted(root.glob("*/*/*.c3d")):
        case=inspect(root,f)
        if case:cases.append(case)
    if not cases:raise ValueError("no synchronized and visible contacts")
    render(root,cases)
    with (root/"inventory.jsonl.part").open("w") as out:
        for r,_,_ in cases:out.write(json.dumps(r,separators=(",",":"))+"\n")
    (root/"inventory.jsonl.part").replace(root/"inventory.jsonl")
    print(len(cases),"contacts",sum(x[0]["duration_s"] for x in cases),"qualified seconds")


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("dataset",type=Path)
    run(cli.parse_args().dataset)
