"""Index author-released ACCAD BVH and the intact members of the MPI EMBM archive."""

import argparse
import binascii
import hashlib
import importlib
import json
from pathlib import Path
import re
import struct
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo
import zlib

import numpy as np
from PIL import Image, ImageDraw


mosaic = importlib.import_module('supplement-mosaic')
MOTION_HEADER = re.compile(rb'(?im)^MOTION\s+Frames:\s*(\d+)\s+Frame Time:\s*([0-9.eE+-]+)\s*\r?\n')
TOKENS = re.compile(r'\{\}|[{}]|[^\s{}]+')
RULES = {'fall': r'fall|death|hitreact', 'jump': r'jump|hop|spring|leap', 'roll': r'roll',
         'crawl': r'crawl|creep', 'climb': r'climb|stairs|ladder', 'crouch': r'crouch|squat|kneel',
         'interact': r'box|pick up|put down|grab|carrying|push|pull|open|close',
         'martial_arts': r'kick|punch|block|martial|strike|spar|jab', 'turn': r'turn|pivot',
         'run': r'run|sprint|jog', 'walk': r'walk|step|swagger|skip',
         'gesture': r'gestur|conversation|point|wave|signal', 'idle': r'stand|tpose|idle|wait|calibration'}
EMOTION_WORDS = 'amusement|anger|disgust|fear|joy|neutral|pride|relief|sadness|shame|surprise'
EMOTIONS = re.compile(r'(?:^|_)(' + EMOTION_WORDS + r')(?:_|$)', re.I)
MPI_MILLISECONDS = re.compile(r'(.+?)_\d+_(\d+)_(\d+)_(\d+)_(' + EMOTION_WORDS + r')', re.I)
MPI_FRAMES = re.compile(r'(.+?)_(' + EMOTION_WORDS + r')(?:_\d+)?_(\d+)-(\d+)', re.I)


def inflate_member(stream):
    decoder = zlib.decompressobj(-15)
    chunks, total = [], 0
    while not decoder.eof:
        data = stream.read(16384)
        if not data or total > 10_000_000:
            raise EOFError('Incomplete or oversized deflated ZIP member')
        total += len(data)
        chunks.append(decoder.decompress(data))
    stream.seek(-len(decoder.unused_data), 1)
    marker = stream.read(4)
    if marker == b'PK\x07\x08':
        marker = stream.read(4)
    crc, compressed, uncompressed = struct.unpack('<III', marker+stream.read(8))
    result = b''.join(chunks)
    if crc != binascii.crc32(result) or compressed != total-len(decoder.unused_data) or len(result) != uncompressed:
        raise ValueError('ZIP data descriptor does not agree with the recovered file')
    return result


def zip_prefix(path):
    """Read complete local records from the publisher's truncated ZIP and verify their CRCs."""
    with path.open('rb') as stream:
        while header := stream.read(30):
            if len(header) != 30 or header[:4] != b'PK\3\4':
                break
            _, _, flags, method, _, _, crc, size, length, name_bytes, extra = struct.unpack('<4s5H3I2H', header)
            name = stream.read(name_bytes).decode()
            stream.seek(extra, 1)
            if flags & 8 and method == 8:
                try:
                    data = inflate_member(stream)
                except (EOFError, zlib.error, struct.error):
                    break
            elif flags == 0 and method in (0, 8):
                data = stream.read(size)
                data = zlib.decompress(data, -15) if method == 8 else data
                if crc != binascii.crc32(data) or len(data) != length:
                    raise ValueError(f'Bad ZIP local record for {name}')
            else:
                raise ValueError(f'Unsupported ZIP local flags {flags:#x} or method {method}')
            if name.lower().endswith('.bvh'):
                yield name, data


def recover_embm(root):
    path = root/'recovered-bvh.zip'
    partial = path.with_suffix('.zip.part')
    with ZipFile(partial,'w',compression=ZIP_DEFLATED) as out:
        for member, data in zip_prefix(root/'bvh.zip'):
            # Make the extracted archive reproducible without restoring original local paths to disk.
            info = ZipInfo(Path(member).name)
            out.writestr(info, data, compress_type=ZIP_DEFLATED)
    partial.replace(path)
    return path


def parse_hierarchy(data):
    tokens = iter(TOKENS.findall(data.decode('ascii')))
    names, parents, offsets, channels, ancestry = [], [], [], [], []
    pending = None
    for token in tokens:
        if token in ('ROOT', 'JOINT', 'End'):
            name = next(tokens)
            pending = len(names)
            parents.append(ancestry[-1] if ancestry else -1)
            names.append(name if token != 'End' else f'{names[parents[-1]]}_End')
            offsets.append(np.zeros(3))
            channels.append(())
        elif token == '{':
            ancestry.append(pending)
        elif token == '}':
            ancestry.pop()
        elif token == 'OFFSET':
            offsets[ancestry[-1]] = [float(next(tokens)) for _ in range(3)]
        elif token == 'CHANNELS':
            channels[ancestry[-1]] = tuple(next(tokens) for _ in range(int(next(tokens))))
    if ancestry or not names or not channels[0]:
        raise ValueError('Incomplete BVH hierarchy')
    return names, parents, np.asarray(offsets), channels


def parse(data):
    header = MOTION_HEADER.search(data)
    if not header:
        raise ValueError('Missing BVH motion header')
    n, dt = int(header[1]), float(header[2])
    skeleton = parse_hierarchy(data[:header.start()])
    values = np.fromstring(data[header.end():].decode('ascii'), sep=' ', dtype=np.float64)
    cols = sum(map(len, skeleton[3]))
    if values.size != n*cols or not 0 < dt < .2 or not np.isfinite(values).all():
        raise ValueError('Invalid BVH frame values or sample interval')
    return skeleton, values.reshape(n, cols), dt


def tags(source, member):
    name = Path(member).stem
    if source == 'mpi-embm':
        return ['gesture', *(match.casefold() for match in EMOTIONS.findall(name))]
    name = re.sub(r'([a-z])([A-Z])', r'\1 \2', name).replace('_',' ').casefold()
    return [key for key, pattern in RULES.items() if re.search(pattern, name)]


def mpi_interval(member, frames, dt):
    name = Path(member).stem
    ms = MPI_MILLISECONDS.fullmatch(name)
    ticks = MPI_FRAMES.fullmatch(name)
    if ms:
        group, start, end, count, _ = ms.groups()
        begin, finish = int(start)/1000, int(end)/1000
        if int(end)-int(start) != int(count):
            raise ValueError(f'Wrong elapsed time in {member}')
    elif ticks:
        group, _, start, end = ticks.groups()
        begin, finish = int(start)*dt, int(end)*dt
    else:
        raise ValueError(f'Missing capture interval in {member}')
    if abs((finish-begin)-frames*dt) > .001:
        raise ValueError(f'Capture and BVH durations disagree in {member}')
    return {'source_group':group,'capture_start_s':begin,'capture_end_s':finish,'movement_context':'seated_on_stool'}


def verify_intervals(rows):
    ends = {}
    for row in sorted((row for row in rows if 'source_group' in row),
                      key=lambda row: (row['source_group'],row['capture_start_s'])):
        group = row['source_group']
        if row['capture_start_s'] < ends.get(group,-1):
            raise ValueError(f"Overlapping capture {row['clip_id']}")
        ends[group] = row['capture_end_s']


def pose_digest(skeleton, values, dt):
    digest = hashlib.sha256(b'bvh-native-skeleton-channels-f64le-v1\0')
    names, parents, offsets, channels = skeleton
    digest.update(json.dumps([names, parents, offsets.tolist(), channels], separators=(',', ':')).encode())
    digest.update(struct.pack('<Id', len(values), dt))
    digest.update(np.ascontiguousarray(np.where(values==0, 0, values), dtype='<f8'))
    return digest.hexdigest()


def rotation(axis, angles):
    radians = np.deg2rad(angles)
    c, s = np.cos(radians), np.sin(radians)
    matrices = np.broadcast_to(np.eye(3), (len(angles),3,3)).copy()
    i, j = (axis+1)%3, (axis+2)%3
    matrices[:,i,i], matrices[:,j,j], matrices[:,i,j], matrices[:,j,i] = c,c,-s,s
    return matrices


def body_transforms(skeleton, pose):
    names, parents, offsets, channels = skeleton
    joints = np.empty((len(pose),len(names),3))
    global_rotation = np.empty((len(pose),len(names),3,3))
    channel_index = 0
    for joint, parent in enumerate(parents):
        transform = np.broadcast_to(np.eye(3), (len(pose),3,3))
        shift = np.tile(offsets[joint] if parent >= 0 else np.zeros(3), (len(pose),1))
        for channel in channels[joint]:
            axis = 'XYZ'.index(channel[0])
            if channel.endswith('position'):
                shift[:,axis] += pose[:,channel_index]
            else:
                transform = transform @ rotation(axis, pose[:,channel_index])
            channel_index += 1
        joints[:,joint] = shift if parent < 0 else joints[:,parent] + np.einsum('fij,fj->fi',global_rotation[:,parent],shift)
        global_rotation[:,joint] = transform if parent < 0 else global_rotation[:,parent] @ transform
    return joints*.01, global_rotation


def body_positions(skeleton, pose):
    return body_transforms(skeleton, pose)[0]


def record(source, asset, member, blob):
    labels = tags(source, member)
    row = {'dataset': 'ACCAD Open Motion Project' if source == 'accad' else 'MPI EMBM',
           'clip_id': f'{asset}/{member}', 'asset':asset, 'member':member, 'frames': 0, 'fps': None,
           'duration_s': 0, 'family': labels[0] if labels else 'mixed_motion', 'labels': labels,
           'world_contacts': 'unannotated', 'pose_sha256': None}
    try:
        skeleton, values, dt = parse(blob)
        start = 1 if source == 'mpi-embm' else 0  # The MPI export prepends a repeated calibration pose.
        source_end = len(values)
        values = values[start:]
        n = len(values)
        if source == 'mpi-embm':
            row.update(mpi_interval(member,n,dt))
        root_position = values[:, :3] * .01
        peak_speed = float(np.linalg.norm(np.diff(root_position,axis=0),axis=-1).max(initial=0)/dt)
        flags = ['root_speed_spike'] if peak_speed > 12 else ['pose_too_short'] if n*dt < .4 else []
        row.update(start_frame=start,end_frame=source_end,frames=n,fps=round(1/dt,5),frame_time_s=dt,
                   duration_s=n*dt,pose_sha256=pose_digest(skeleton,values,dt),
                   quality_status='review' if flags else 'accepted',quality_flags=flags,
                   metrics={'root_speed_peak_m_s': peak_speed, 'joints_including_end_sites': len(skeleton[0])})
    except (UnicodeDecodeError, ValueError, IndexError) as error:
        row.update(quality_status='rejected',quality_flags=['invalid_bvh'],source_error=str(error))
    return row


def select(rows):
    cases = []
    def grouping(row):
        if row['dataset']=='MPI EMBM' and len(row['labels'])>1:
            return row['labels'][1]
        return row['family']

    for group in sorted({grouping(item) for item in rows}):
        candidates = sorted((row for row in rows if grouping(row) == group and row['quality_status']=='accepted'),
                            key=lambda row: (row['duration_s'],row['clip_id']))
        if candidates:
            cases.append(candidates[len(candidates)//2])
    reviewed = [row for row in rows if row['quality_status']=='review']
    if reviewed:
        cases.append(max(reviewed,key=lambda row: row['metrics']['root_speed_peak_m_s']))
    return cases


def filmstrip(root, rows):
    chosen = select(rows)
    board = Image.new('RGB',(1190,175*len(chosen)),'#f4f7f6')
    draw = ImageDraw.Draw(board)
    for n, row in enumerate(chosen):
        with ZipFile(root/row['asset']) as archive:
            skeleton, motion, dt = parse(archive.read(row['member']))
        motion = motion[row['start_frame']:row['end_frame']]
        frames = np.rint(np.linspace(0,len(motion)-1,7)).astype(int)
        view = body_positions(skeleton,motion[frames])
        view[:,:,1] -= np.min(view[:,:,1])
        project = mosaic.render.view(view)
        name = Path(row['member']).stem
        draw.text((8,n*175+8), f"{name}  {', '.join(row['labels'])}  {row['quality_status']}",fill='#263743')
        for frame, t in enumerate(frames):
            tile = Image.new('RGB',(170,144),'#f1f6f4')
            sketch = ImageDraw.Draw(tile)
            origin = view[frame,0].copy()
            origin[1] = 0
            space = ((view[frame]-origin) @ project)*58 + [85,123]
            sketch.line([(10,123),(160,123)], fill='#d3e0dc')
            for i, parent in enumerate(skeleton[1][1:],1):
                sketch.line([tuple(space[parent]),tuple(space[i])],fill='#263743',width=2)
            sketch.text((6,5),f'{t*dt:.2f}s',fill='#263743')
            board.paste(tile,(170*frame,175*n+28))
    review = root/'review'
    review.mkdir(exist_ok=True)
    board.save(review/'filmstrip.png')
    (review/'selection.json').write_text(json.dumps(chosen,indent=2)+'\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', choices=('accad','mpi-embm'))
    parser.add_argument('root', type=Path)
    args = parser.parse_args()
    if args.source == 'accad':
        files = [args.root/f['name'] for f in json.loads((args.root/'source.json').read_text())['files']]
    else:
        files = [recover_embm(args.root)]
    rows = []
    for file in files:
        with ZipFile(file) as archive:
            for member in sorted(archive.namelist()):
                if member.lower().endswith('.bvh') and not member.startswith('__MACOSX/'):
                    rows.append(record(args.source,file.name,member,archive.read(member)))
    rows = mosaic.deduplicate(rows)
    if args.source == 'mpi-embm':
        verify_intervals(rows)
    mosaic.publish_inventory(args.root,files,rows)
    filmstrip(args.root,rows)


if __name__ == '__main__':
    main()
