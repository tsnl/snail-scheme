"""Read a stratified sample of complete DeepDance ZIP members by HTTP range."""

import argparse
import binascii
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import gzip
import hashlib
import importlib
import io
import json
from pathlib import Path
import re
import struct
import subprocess
from zipfile import ZipFile
import zlib

import numpy as np
from PIL import Image, ImageDraw


mosaic = importlib.import_module('supplement-mosaic')
RECORD = 'https://zenodo.org/records/7950401'
URL = RECORD + '/files/deep-dance-full.zip?download=1'
UPSTREAM_ZIP_MD5 = '519e0df60dc9c79651f5cca1234aaecd'
ARCHIVE_BYTES = 3763974848
SUFFIX_BYTES = 131072
NAMING = re.compile(r'^deep-dance-full/Subject(\d+)_([a-f])\d+\.tsv$')
FIRST = ('deep-dance-full/Subject12_e0002.tsv', 'deep-dance-full/Subject28_b0003.tsv')


def remote_bytes(start, stop):
    chunks = []
    for _ in range(4):
        requested = f'{start}-{stop-1}'
        result = subprocess.run(['curl', '-fLsS', '--retry', '1', '--connect-timeout','20',
                                 '--max-time','180','--max-filesize',str(stop-start),
                                 '--range',requested,'--write-out','\n%{http_code}', URL],
                                check=False,stdout=subprocess.PIPE)
        data, _, code = result.stdout.rpartition(b'\n')
        if code == b'206' and len(data) <= stop-start:
            chunks.append(data)
            start += len(data)
        if start == stop:
            return b''.join(chunks)
    raise ValueError(f'Publisher did not finish range {start}-{stop-1}')


def archive_plan(suffix):
    with ZipFile(io.BytesIO(suffix)) as archive:
        all_members = archive.infolist()
    candidates = [info for info in all_members if NAMING.fullmatch(info.filename)]
    by_name = {info.filename: info for info in candidates}
    crc_counts = Counter(info.CRC for info in candidates)
    clips = [by_name[name] for name in FIRST]
    people = {NAMING.fullmatch(info.filename)[1] for info in clips}
    for letter in 'acdf':
        choices = [info for info in candidates if NAMING.fullmatch(info.filename)[2]==letter
                   and NAMING.fullmatch(info.filename)[1] not in people and crc_counts[info.CRC]==1]
        clip = min(choices,key=lambda info: (info.compress_size,info.filename))
        people.add(NAMING.fullmatch(clip.filename)[1])
        clips.append(clip)
    starts = sorted((info.header_offset, info.filename) for info in all_members)
    bounds = {name: (off, following) for (off,name), (following,_) in zip(starts,starts[1:])}
    origin = ARCHIVE_BYTES-len(suffix)
    return [{ 'member':info.filename,'start_byte':origin+bounds[info.filename][0],
             'end_byte':origin+bounds[info.filename][1],'checksum_crc32':info.CRC,
             'uncompressed_bytes':info.file_size,'compressed_bytes':info.compress_size} for info in clips]


def decode_record(data, record):
    fields = struct.unpack('<4s5H3I2H',data[:30])
    signature, method, name_len, extra_len = fields[0],fields[3],fields[-2],fields[-1]
    if signature!=b'PK\3\4' or method!=8 or data[30:30+name_len].decode()!=record['member']:
        raise ValueError(f"Bad ZIP member header for {record['member']}")
    start = 30+name_len+extra_len
    payload = zlib.decompress(data[start:start+record['compressed_bytes']],-15)
    if len(payload)!=record['uncompressed_bytes'] or binascii.crc32(payload)!=record['checksum_crc32']:
        raise ValueError(f"CRC/length mismatch in {record['member']}")
    return payload


def obtain(root, item):
    path = root/(Path(item['member']).name+'.gz')
    if path.exists():
        data = gzip.decompress(path.read_bytes())
        if len(data)==item['uncompressed_bytes'] and binascii.crc32(data)==item['checksum_crc32']:
            return path
    start,end = item['start_byte'],item['end_byte']
    cached = root/'deep-dance-full.zip.part'
    if cached.exists() and cached.stat().st_size>=end:
        with cached.open('rb') as stream:
            stream.seek(start)
            compressed = stream.read(end-start)
    else:
        compressed = remote_bytes(start,end)
    native = decode_record(compressed,item)
    temporary = path.with_suffix('.gz.part')
    temporary.write_bytes(gzip.compress(native,compresslevel=4,mtime=0))
    temporary.replace(path)
    print(f'Verified {path.name}',flush=True)
    return path


def read_markers(path):
    headers, body = {}, None
    with gzip.open(path,'rb') as stream:
        for line in stream:
            fields = line.rstrip().decode().split('\t')
            headers[fields[0]]=fields[1:]
            if fields[0]=='MARKER_NAMES':
                body=stream.read().decode('ascii')
                break
    names = [field.removeprefix('DD_') for field in headers['MARKER_NAMES']]
    fps = int(headers['FREQUENCY'][0])
    frames = int(headers['NO_OF_FRAMES'][0])
    values = np.fromstring(body,sep=' ',dtype=np.float32)
    if len(values)!=frames*len(names)*3 or fps!=240:
        raise ValueError(f'Unexpected Qualisys frame shape in {path}')
    return names, values.reshape(frames,len(names),3), fps


def visual_skeleton(names, values):
    # Marker groups provide an approximate body visualization and leave the measured data intact.
    groups = ('WaistLFront WaistLBack WaistRFront WaistRBack','WaistLFront WaistLBack',
              'WaistRFront WaistRBack','WaistLBack WaistRBack BackL BackR','LKneeOut','RKneeOut',
              'BackL BackR','LAnkleOut','RAnkleOut','Chest SpineTop BackL BackR',
              'LForefootIn LForefootOut LToeTip','RForefootIn RForefootOut RToeTip',
              'SpineTop','LShoulderTop Chest','RShoulderTop Chest','HeadFront HeadTop HeadL HeadR',
              'LShoulderTop LShoulderBack','RShoulderTop RShoulderBack','LElbowOut','RElbowOut',
              'LWristIn LWristOut','RWristIn RWristOut')
    points = np.stack([values[:,[names.index(marker) for marker in group.split()]].mean(axis=1)
                       for group in groups],axis=1)
    points = points[:,:,[0,2,1]]*.001
    points[:,:,2] *= -1
    return points


def valid_spans(world, markers, fps):
    valid = np.isfinite(world).all(axis=(1,2)) & np.isfinite(markers).all(axis=(1,2))
    for step in (1,2):
        speed = np.linalg.norm(world[step:]-world[:-step],axis=2).max(axis=1)*fps/step
        abrupt = np.flatnonzero(speed > 18)
        valid[abrupt+step]=False
    edges = np.flatnonzero(np.diff(np.r_[False,valid,False]))
    return [(int(start),int(end)) for start,end in zip(edges[::2],edges[1::2]) if end-start>=fps]


def measure(path, info):
    names, points, fps = read_markers(path)
    world = visual_skeleton(names,points)
    names_body = [name for name in names if name != 'RID']
    markers = points[:,[names.index(name) for name in names_body]]
    group = Path(info['member']).stem
    asset_sha256 = hashlib.sha256(path.read_bytes()).hexdigest()
    for start,end in valid_spans(world,markers,fps):
        positions = np.ascontiguousarray(markers[start:end],dtype='<f4')
        digest = hashlib.sha256(b'deepdance-qtm-native-markers-zup-mm-f32le-v1\0')
        digest.update(struct.pack('<III',end-start,fps,len(names_body)))
        digest.update('\0'.join(names_body).encode())
        digest.update(positions)
        yield {**info,'clip_id':f'{group}:{start}-{end}','asset':path.name,'dataset':'DeepDance',
               'source_group':group,'start_frame':start,'end_frame':end,
               'capture_start_s':start/fps,'capture_end_s':end/fps,
               'fps':fps,'frames':end-start,'duration_s':(end-start)/fps,'family':'dance',
               'quality_status':'accepted','quality_flags':[],
               'representation':'Qualisys optical markers, millimetres, Z up',
               'movement_context':'positions_only_sparse_markers','marker_count':len(names_body),
               'metrics':{'root_spatial_range_m':np.ptp(world[start:end,0],axis=0).tolist()},
               'pose_sha256':digest.hexdigest(),'asset_sha256':asset_sha256}


def filmstrip(root, rows):
    canvas = Image.new('RGB',(1190,175*len(rows)), '#f4f7f6')
    draw = ImageDraw.Draw(canvas)
    for row_index, row in enumerate(rows):
        names, raw, fps = read_markers(root/row['asset'])
        start,end = row['start_frame'],row['end_frame']
        world = visual_skeleton(names,raw[start:end])
        finite = np.isfinite(world).all(axis=(1,2))
        positions = np.flatnonzero(finite)
        if not len(positions):
            continue
        clean = world[finite]
        clean[:,:,1] -= np.percentile(clean[:,[7,8,10,11],1],5)
        project = mosaic.render.view(clean)
        y = row_index*175
        draw.text((8,y+8),f"{row['clip_id']}  |  optical markers  |  {finite.mean():.1%} finite frames",fill='#263743')
        for x,i in enumerate(np.rint(np.linspace(0,len(clean)-1,7)).astype(int)):
            image = mosaic.skeleton_tile(clean, i, fps, project)
            tile = ImageDraw.Draw(image)
            tile.rectangle((3,3,66,20),fill='#f1f6f4')
            tile.text((6,5),f'{(start+positions[i])/fps:.2f}s',fill='#263743')
            canvas.paste(image,(170*x,y+28))
    canvas.save(root/'filmstrip.png')


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path)
    parser.add_argument('--zip-directory',type=Path)
    parser.add_argument('--available',action='store_true',help='Index only fully verified local member files')
    args=parser.parse_args()
    root=args.root
    root.mkdir(exist_ok=True,parents=True)
    suffix=args.zip_directory.read_bytes() if args.zip_directory else remote_bytes(ARCHIVE_BYTES-SUFFIX_BYTES,ARCHIVE_BYTES)
    plan=archive_plan(suffix)
    if args.available:
        plan = [item for item in plan if (root/(Path(item['member']).name+'.gz')).exists()]
    with ThreadPoolExecutor(max_workers=3) as workers:
        paths=list(workers.map(lambda entry:obtain(root,entry),plan))
    rows=mosaic.deduplicate([row for path,info in zip(paths,plan,strict=True) for row in measure(path,info)])
    mosaic.publish_inventory(root,paths,rows)
    (root/'source.json').write_text(json.dumps({'url':RECORD,'download_url':URL,'upstream_zip_md5':UPSTREAM_ZIP_MD5,
        'license':'CC-BY-4.0','selection':'One take in each of six stimulus categories, six different dancers',
        'directory_sha256':hashlib.sha256(suffix).hexdigest(),'members':plan},indent=2)+'\n')
    # Longest accepted interval per dancer keeps the contact sheet compact.
    cases=[max((row for row in rows if row['asset']==path.name),key=lambda row:row['frames'])
           for path in paths if any(row['asset']==path.name for row in rows)]
    filmstrip(root,cases)


if __name__=='__main__':
    main()
