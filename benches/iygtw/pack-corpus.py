"""Pack CMU recordings or append generated Kimodo SOMA cycles to the training split."""
from pathlib import Path
import argparse
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
import csv
import hashlib
import itertools
import json
import re
import struct
import tempfile
from urllib.request import urlopen

import numpy as np

TRAIN = {"07": (1, 2, 6, 8), "35": (1, 5, 9, 13),
         "16": (11, 12, 13, 15, 17, 19, 22, 31), "17": (1, 3, 6, 8)}
TEST = {"08": (1, 3, 6, 9)}
# Six additional session calibrations reserved for transfer after model selection.
TRANSFER = {"02": (1, 2), "36": (1, 4), "81": (1, 4), "82": (10, 12),
            "91": (2, 10), "120": (8, 19)}
BANDAI = "74ead3ba1ae4696404e6086233779f60de8bf9ef"
JOINTS = ("root", "thorax", "head", "rhipjoint", "rfemur", "rtibia", "rfoot",
          "lhipjoint", "lfemur", "ltibia", "lfoot", "rclavicle", "rhumerus",
          "rradius", "lclavicle", "lhumerus", "lradius")
FRAMES = 32
RECORD_BYTES = 8 + FRAMES*len(JOINTS)*6


def corpus_splits(data):
    if len(data) < 12:
        raise ValueError('incomplete walking corpus header')
    magic, train, test, frames, joints = struct.unpack_from('<4s4H', data)
    if ((magic, frames, joints) != (b'WCR1', FRAMES, len(JOINTS)) or not train or not test
            or len(data) != 12+(train+test)*RECORD_BYTES):
        raise ValueError('expected a packed walking corpus with both splits')
    at = 12+train*RECORD_BYTES
    return data[12:at], data[at:]


def recording_ids(records):
    return [struct.unpack_from('<2H', records, i) for i in range(0, len(records), RECORD_BYTES)]


def packed_corpus(train, test):
    counts = (len(train)//RECORD_BYTES, len(test)//RECORD_BYTES)
    if not all(0 < n <= 65535 for n in counts):
        raise ValueError('walking corpus split count out of range')
    return struct.pack('<4s4H', b'WCR1', *counts, FRAMES, len(JOINTS)) + train + test


def rotations(angles):
    """ASF axis and AMC channels use extrinsic XYZ rotations, in degrees."""
    x, y, z = np.moveaxis(np.radians(angles), -1, 0)
    sx, sy, sz = np.sin(x), np.sin(y), np.sin(z)
    cx, cy, cz = np.cos(x), np.cos(y), np.cos(z)
    return np.stack((cy*cz, sx*sy*cz-cx*sz, cx*sy*cz+sx*sz,
                     cy*sz, sx*sy*sz+cx*cz, cx*sy*sz-sx*cz,
                     -sy, sx*cy, cx*cy), axis=-1).reshape((*x.shape, 3, 3))


def skeleton(text):
    bones = {}
    for block in re.findall(r'\bbegin\s+(.*?)\s+end\b', text.split(':bonedata')[1].split(':hierarchy')[0], re.S):
        fields = dict((parts[0], parts[1:]) for line in block.splitlines() if (parts := line.split()))
        axis = fields['axis']
        if axis[3] != 'XYZ':
            raise ValueError("unsupported ASF axis order")
        bones[fields['name'][0]] = (np.array(fields['direction'], float)*float(fields['length'][0]),
                                      rotations(np.array(axis[:3], float)), fields.get('dof', []))
    children = {}
    for line in re.search(r'begin(.*?)end', text.split(':hierarchy')[1], re.S)[1].splitlines():
        if parts := line.split():
            children[parts[0]] = parts[1:]
    return bones, children


def transforms(skel, text):
    channels = {}
    for line in text.splitlines():
        fields = line.split()
        if fields and fields[0].isalpha():
            channels.setdefault(fields[0], []).append([float(v) for v in fields[1:]])
    root = np.array(channels['root'])
    points, frames = {'root': root[:, :3]}, {'root': rotations(root[:, 3:])}
    bones, children = skel
    queue = ['root']
    for parent in queue:
        for child in children.get(parent, []):
            direction, axis, dofs = bones[child]
            angles = np.zeros((len(root), 3))
            for i, dof in enumerate(dofs):
                angles[:, 'xyz'.index(dof[1])] = np.asarray(channels[child])[:, i]
            frames[child] = frames[parent] @ axis @ rotations(angles) @ axis.T
            points[child] = points[parent] + frames[child] @ direction
            queue.append(child)
    return points, frames, queue


def positions(skel, text):
    points, _, _ = transforms(skel, text)
    return np.stack([points[name] for name in JOINTS], axis=1)


def canonical(points):
    # Retarget all performers to the game's 0.831 m hip-to-ankle length.
    leg = sum(np.linalg.norm(points[:, i+1]-points[:, i], axis=1).mean() for i in (3, 4))
    points = points * (0.831416/leg)
    side = points[:, 3]-points[:, 7]
    side[:, 1] = 0
    side /= np.linalg.norm(side, axis=1)[:, None]
    forward = np.column_stack((side[:, 2], np.zeros(len(side)), -side[:, 0]))
    offsets = points-points[:, :1]
    y = points[:, :, 1]-np.quantile(points[:, [6, 10], 1], 0.02)
    local = np.stack((np.einsum('fjd,fd->fj', offsets, side), y,
                      np.einsum('fjd,fd->fj', offsets, forward)), axis=-1)
    return local, points[:, 0], forward


def stride(local, root, forward):
    # Right ankle reaches its furthest forward at the beginning of stance.
    reach = np.convolve(local[:, 5, 2], np.ones(9)/9, mode='same')
    peaks = [i for i in range(7, len(reach)-7) if reach[i] == max(reach[max(0, i-20):i+21]) and reach[i] > 0.07]
    choices = []
    for a, b in zip(peaks, peaks[1:]):
        if not 72 <= b-a <= 420:
            continue
        steps = np.diff(root[a:b+1], axis=0)
        travel = np.sum(steps * forward[a:b])
        if travel < 0.3:
            continue
        seam = np.sqrt(np.mean((local[a]-local[b])**2))
        choices.append((seam, a, b, travel))
    if not choices:
        raise ValueError("no complete forward walking cycle")
    _, a, b, travel = min(choices)
    return (b-a)/120, travel, resample(local, a, b)


def resample(local, a, b):
    at = a+np.arange(FRAMES)*(b-a)/FRAMES
    t = (at-np.floor(at))[:, None, None]
    samples = (1-t)*local[np.floor(at).astype(int)] + t*local[np.ceil(at).astype(int)]
    return np.rint(samples*1000).astype('<i2')


def record(subject, take, duration, distance, samples):
    print(f'{subject:02}_{take:02}', f'{duration:.2f} s, {distance/duration:.2f} m/s')
    return struct.pack('<4H', subject, take, round(duration*1000), round(distance*1000)) + samples.tobytes()


def checked_source(path, url, expected, fetch):
    missing = not path.exists()
    if missing and fetch:
        with urlopen(url, timeout=60) as response:
            data = response.read()
    else:
        data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError(f'motion digest mismatch for {path.name}')
    if missing:
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as part:
            part.write(data)
        Path(part.name).replace(path)
    return data.decode('ascii')


def cmu(args):
    args.directory.mkdir(parents=True, exist_ok=True)
    hashes = dict(line.split()[::-1] for line in Path(__file__).with_name('cmu.sha256').read_text().splitlines())

    def read(subject, name):
        return checked_source(args.directory/name, f'http://mocap.cs.cmu.edu/subjects/{subject}/{name}', hashes[name], args.fetch)

    withheld = TRANSFER if args.transfer else TEST
    out = bytearray(struct.pack('<4s4H', b'WCR1', sum(map(len, TRAIN.values())),
                               sum(map(len, withheld.values())), FRAMES, len(JOINTS)))
    for subject, takes in (TRAIN | withheld).items():
        skel = skeleton(read(subject, subject+'.asf'))
        for take in takes:
            name = f'{subject}_{take:02d}'
            duration, distance, samples = stride(*canonical(positions(skel, read(subject, name+'.amc'))))
            out.extend(record(int(subject), take, duration, distance, samples))
    args.output.write_bytes(out)


def bandai_transforms(source):
    """Read Dataset 1's six-channel BVH joints. Their animated XYZ translations
    already contain each bone's rest offset. Rotations are intrinsic Z-X-Y.
    """
    hierarchy, motion = source.split('MOTION', 1)
    names, parents, stack, channels = [], [], [], []
    pending = None
    for line in hierarchy.splitlines():
        words = line.strip().split()
        if not words:
            continue
        if words[0] in ('ROOT', 'JOINT'):
            pending = len(names)
            names.append(words[1])
            parents.append(stack[-1] if stack else None)
        elif words == ['End', 'Site']:
            pending = None
        elif words == ['{']:
            stack.append(pending)
        elif words == ['}']:
            stack.pop()
        elif words[0] == 'CHANNELS':
            if words[1:] != ['6','Xposition','Yposition','Zposition','Zrotation','Xrotation','Yrotation']:
                raise ValueError('unsupported Bandai motion channels')
            channels.append(stack[-1])
    if stack or channels != list(range(len(names))):
        raise ValueError('incomplete Bandai motion hierarchy')
    frames, frame_time, samples = motion.strip().split('\n', 2)
    n, dt = int(frames.split(':')[1]), float(frame_time.split(':')[1])
    raw = np.fromstring(samples, sep=' ').reshape(n, len(names), 6)
    if n < 2 or not np.isfinite(raw).all() or not 0 < dt < 1:
        raise ValueError('invalid BVH samples or frame rate')
    positions, orientation = {}, []
    for i, name in enumerate(names):
        # Compose channel matrices in the file's listed order.
        local = np.broadcast_to(np.eye(3), (n, 3, 3))
        for channel, axis in enumerate((2, 0, 1)):
            angles = np.zeros((n, 3))
            angles[:, axis] = raw[:, i, channel+3]
            local = local @ rotations(angles)
        parent = parents[i]
        if parent is None:
            positions[name], world = raw[:, i, :3], local
        else:
            positions[name] = positions[names[parent]] + np.einsum('fij,fj->fi', orientation[parent], raw[:,i,:3])
            world = orientation[parent] @ local
        orientation.append(world)
    return names,parents,positions,orientation,dt


def bandai_landmarks(source):
    _,_,positions,_,dt = bandai_transforms(source)
    n = len(positions['Hips'])
    neck = positions['Head']-positions['Neck']
    positions['Crown'] = positions['Head'] + 14*neck/np.linalg.norm(neck, axis=1)[:, None]
    markers = ['Hips','Neck','Crown', *(f'{joint}_{side}' for side in ('R','L')
               for joint in ('UpperLeg','LowerLeg','Foot','Toes')), *(f'{joint}_{side}' for side in ('R','L')
               for joint in ('UpperArm','LowerArm','Hand'))]
    points = np.stack([positions[key] for key in markers], axis=1)
    # The shared CMU stride detector operates on a 120 Hz timeline.
    at = np.minimum(np.arange(1+round((n-1)*dt*120)) / (120*dt), n-1)
    lower = np.floor(at).astype(int)
    blend = (at-lower)[:,None,None]
    return (1-blend)*points[lower] + blend*points[np.minimum(lower+1, n-1)]


def bandai_cycle(text):
    local, root, face = canonical(bandai_landmarks(text))
    # The second normal take is a single closed stride cut between strikes.
    # Wrap a full loop only when both endpoints agree and the two ankles
    # reach alternate forward extrema half a cycle apart.
    duration = (len(local)-1)/120
    peak_spacing = abs(np.argmax(local[:,5,2])-np.argmax(local[:,9,2]))/(len(local)-1)
    seam = np.sqrt(np.mean((local[0]-local[-1])**2))
    if 0.6 <= duration <= 2.4 and seam <= 0.02 and 0.30 <= peak_spacing <= 0.70:
        travel = root[-1]-root[0]
        local = np.concatenate((local[:-1], local))
        root = np.concatenate((root[:-1], root+travel))
        face = np.concatenate((face[:-1], face))
    return stride(local, root, face)


def bandai(args):
    train, test = corpus_splits(args.base.read_bytes())
    if any(subject == 65534 for subject, _ in recording_ids(train+test)):
        raise ValueError('the base already contains Bandai takes')
    manifest = Path(__file__).with_name('bandai.sha256').read_text().splitlines()
    args.directory.mkdir(parents=True, exist_ok=True)
    records = []
    for i, line in enumerate(manifest, 1):
        sha, name = line.split()
        url = (f'https://raw.githubusercontent.com/BandaiNamcoResearchInc/Bandai-Namco-Research-Motiondataset/{BANDAI}'
               f'/dataset/Bandai-Namco-Research-Motiondataset-1/data/{name}')
        text = checked_source(args.directory/name, url, sha, args.fetch)
        try:
            cycle = bandai_cycle(text)
        except ValueError as error:
            raise ValueError(f'{name}: {error}') from error
        records.append(record(65534, i, *cycle))
    extra = b''.join(records)
    args.output.write_bytes(packed_corpus(train+extra, test) if args.split == 'train' else packed_corpus(train, extra))


def kimodo_cycle(source, cycle):
    from soma_stride import load_soma, walking_cycle
    positions, rotation, contacts, (right, left) = load_soma(source)
    a, b = walking_cycle(contacts, right[2], cycle)
    local, root, forward = soma_markers(positions[a:b+1], rotation[a:b+1], right, left)
    distance = np.sum(np.diff(root, axis=0)*forward[:-1])
    if distance < 0.3 or np.sqrt(np.mean((local[-1]-local[0])**2)) > 0.12:
        raise ValueError(f'{source}: cycle needs forward travel and a continuous pose seam')
    return (b-a)/30, distance, resample(local, 0, b-a)


def soma_markers(positions, rotation, right, left):
    # SOMA's neck base and top of head correspond to the CMU thorax and head endpoints.
    joints = [0, 4, 6, *range(right[0], right[0]+4), *range(left[0], left[0]+4),
              *range(right[1], right[1]+3), *range(left[1], left[1]+3)]
    points = positions[:, joints].copy()
    points[:, 2] += 0.14 * rotation[:, 6, :, 1]
    return canonical(points)


def append_kimodo(args):
    train, test = corpus_splits(args.base.read_bytes())
    ids = recording_ids(train+test)
    first = 1 + max((take for subject, take in ids if subject == 0), default=0)
    extra = b''.join(record(0, first+i, *kimodo_cycle(path, args.cycle)) for i, path in enumerate(args.motions))
    args.output.write_bytes(packed_corpus(train+extra, test))


def rising(mask):
    return np.flatnonzero(mask[1:] & ~mask[:-1]) + 1


def measured_cycle(p, rot, contacts, sides, a, b):
    right, left = sides
    duration = (b-a)/30
    if not 0.60 <= duration <= 2.40 or len(rising(contacts[a:b+1, left[2]-1])) != 1:
        return 'heel timing', None
    local, root, forward = soma_markers(p[a:b+1], rot[a:b+1], right, left)
    distance = np.sum(np.diff(root, axis=0)*forward[:-1])
    seam = np.sqrt(np.mean((local[-1]-local[0])**2))
    if distance < 0.30 or not 0.3 <= distance/duration <= 2.0:
        return 'forward travel', None
    if seam > 0.085:
        return 'loop seam', None
    slip = []
    for hip, _, toe in sides:
        stance = contacts[a:b+1, toe]
        if not 0.15 <= stance.mean() <= 0.85:
            return 'toe support', None
        planted = np.diff(p[a:b+1, hip+3][:, [0, 2]], axis=0)[stance[:-1] & stance[1:]]
        slip.extend(30*np.linalg.norm(planted, axis=1))
    if not slip or np.mean(slip) > 0.11:
        return 'planted toe slip', None
    return None, (float(seam), float(np.mean(slip)), int(a), int(b), float(distance), resample(local, 0, b-a))


def inspect_generated(path):
    from soma_stride import load_soma
    index = int(path.stem)
    metadata = path.with_suffix('.json').read_bytes()
    meta = json.loads(metadata)
    if (meta['plan']['index'] != index or path.stat().st_size != meta['bytes']
            or hashlib.sha256(path.read_bytes()).hexdigest() != meta['sha256']):
        raise ValueError(f'inconsistent source or missing bytes at {path}')
    p, rot, contacts, sides = load_soma(path)
    strikes = rising(contacts[:, sides[0][2]-1] > 0.5)
    options, rejects = [], Counter()
    for a, b in zip(strikes, strikes[1:]):
        reject, option = measured_cycle(p, rot, contacts > 0.5, sides, a, b)
        if reject:
            rejects[reject] += 1
        else:
            options.append(option)
    if not options:
        return metadata, None, rejects or {'no stride': 1}
    seam, slip, a, b, distance, samples = min(options, key=lambda x: (x[0] + 0.2*x[1], x[2]))
    seconds = (b-a)/30
    row = dict(index=index, style=meta['plan']['style'], sha256=meta['sha256'], start=a, end=b,
               speed_m_s=round(distance/seconds, 6), seam_m=round(seam, 6), planted_toe_m_s=round(slip, 6))
    packed = struct.pack('<4H', 0, index+1, round(seconds*1000), round(distance*1000)) + samples.tobytes()
    return metadata, (row, packed), rejects


def balanced(rows, limit):
    # Round-robin over style and measured speed. Each bucket has a stable
    # hash order, independent of filesystem order and worker scheduling.
    groups = defaultdict(list)
    for row, packed in rows:
        band = sum(row['speed_m_s'] >= cut for cut in (0.65, 0.85, 1.10))
        key = hashlib.sha256(f'iygtw/select/1/{row["index"]}'.encode()).digest()
        groups[(row['style'], band)].append((key, row, packed))
    buckets = [iter(sorted(groups[key], key=lambda r: r[0])) for key in sorted(groups)]
    interleaved = (r for batch in itertools.zip_longest(*buckets) for r in batch if r is not None)
    return [(row, data) for _, row, data in itertools.islice(interleaved, limit)]


def curate(args):
    if not 0 < args.count <= 65535 or min(args.train, args.test, args.workers) <= 0:
        raise ValueError('positive sizes and at most 65,535 source files required')
    base = args.base.read_bytes()
    real_train, real_test = corpus_splits(base)
    if any(subject == 0 for subject, _ in recording_ids(real_train+real_test)):
        raise ValueError('use a real-only base before allocating generated recording IDs')
    recordings = (args.directory/f'{i:06}.npz' for i in range(args.count))
    accepted, rejected, population = [], Counter(), hashlib.sha256()
    with ProcessPoolExecutor(max_workers=args.workers) as executor:
        for metadata, candidate, reasons in executor.map(inspect_generated, recordings, chunksize=16):
            population.update(metadata)
            rejected.update(reasons)
            if candidate is not None:
                accepted.append(candidate)
    training = balanced((r for r in accepted if r[0]['index'] % 5 != 4), args.train)
    heldout = balanced((r for r in accepted if r[0]['index'] % 5 == 4), args.test)
    if not training or not heldout:
        raise ValueError('insufficient acceptable recordings in a split')
    args.output.mkdir(parents=True, exist_ok=True)
    def corpus(name, train, test):
        payload = packed_corpus(train, test)
        (args.output/name).write_bytes(payload)
        return hashlib.sha256(payload).hexdigest()
    train_sha = corpus('mixed.bin', real_train + b''.join(v for _, v in training), real_test)
    eval_sha = corpus('synthetic-test.bin', real_train, b''.join(v for _, v in heldout))
    with (args.output/'clips.csv').open('w', newline='') as out:
        writer = csv.DictWriter(out, ('split', *training[0][0]), lineterminator='\n')
        writer.writeheader()
        for label, group in [('train', training), ('test', heldout)]:
            writer.writerows(dict(split=label, **row) for row, _ in group)
    result = dict(sources=args.count, accepted=len(accepted), accepted_styles=Counter(r['style'] for r, _ in accepted),
                  rejected_cycles=rejected, train=len(training), test=len(heldout), population_sha256=population.hexdigest(),
                  cmu_sha256=hashlib.sha256(base).hexdigest(), mixed_sha256=train_sha, synthetic_test_sha256=eval_sha)
    (args.output/'corpus.json').write_text(json.dumps(result, indent=2, sort_keys=True)+'\n')
    print(json.dumps(result, sort_keys=True))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(required=True)
    captures = modes.add_parser('cmu', help='retarget pinned Carnegie Mellon recordings')
    captures.add_argument('directory', type=Path)
    captures.add_argument('output', type=Path)
    captures.add_argument('--fetch', action='store_true', help='download only the listed captures')
    captures.add_argument('--transfer', action='store_true', help='reserve twelve takes from six further sessions')
    captures.set_defaults(run=cmu)
    external = modes.add_parser('bandai', help='pack the 30 CC BY-NC 4.0 Bandai Namco Dataset 1 walking takes')
    external.add_argument('directory', type=Path)
    external.add_argument('base', type=Path)
    external.add_argument('output', type=Path)
    external.add_argument('--fetch', action='store_true')
    external.add_argument('--split', choices=('test','train'), default='test')
    external.set_defaults(run=bandai)
    generated = modes.add_parser('kimodo', help='add SOMA walks before the held-out recordings')
    generated.add_argument('base', type=Path)
    generated.add_argument('output', type=Path)
    generated.add_argument('motions', type=Path, nargs='+')
    generated.add_argument('--cycle', type=int, default=0, help='right-heel-strike cycle in each input')
    generated.set_defaults(run=append_kimodo)
    dataset = modes.add_parser('curate', help='check generated contacts, balance styles and reserve independent sources')
    dataset.add_argument('directory', type=Path)
    dataset.add_argument('base', type=Path)
    dataset.add_argument('output', type=Path)
    dataset.add_argument('--count', type=int, required=True, help='read indices from zero through count minus one')
    dataset.add_argument('--train', type=int, default=512)
    dataset.add_argument('--test', type=int, default=16)
    dataset.add_argument('--workers', type=int, default=4)
    dataset.set_defaults(run=curate)
    args = parser.parse_args()
    args.run(args)


if __name__ == '__main__':
    main()
