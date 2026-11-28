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
from urllib.request import urlopen

import numpy as np

TRAIN = {"07": (1, 2, 6, 8), "35": (1, 5, 9, 13),
         "16": (11, 12, 13, 15, 17, 19, 22, 31), "17": (1, 3, 6, 8)}
TEST = {"08": (1, 3, 6, 9)}
# Six additional session calibrations reserved for transfer after model selection.
TRANSFER = {"02": (1, 2), "36": (1, 4), "81": (1, 4), "82": (10, 12),
            "91": (2, 10), "120": (8, 19)}
JOINTS = ("root", "thorax", "head", "rhipjoint", "rfemur", "rtibia", "rfoot",
          "lhipjoint", "lfemur", "ltibia", "lfoot", "rclavicle", "rhumerus",
          "rradius", "lclavicle", "lhumerus", "lradius")
FRAMES = 32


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


def positions(skel, text):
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


def cmu(args):
    args.directory.mkdir(parents=True, exist_ok=True)
    hashes = dict(line.split()[::-1] for line in Path(__file__).with_name('cmu.sha256').read_text().splitlines())

    def read(subject, name):
        path = args.directory/name
        if args.fetch and not path.exists():
            with urlopen(f'http://mocap.cs.cmu.edu/subjects/{subject}/{name}', timeout=30) as remote:
                data = remote.read()
            if hashlib.sha256(data).hexdigest() != hashes[name]:
                raise ValueError(f'CMU digest mismatch for {name}')
            path.write_bytes(data)
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != hashes[name]:
            raise ValueError(f'CMU digest mismatch for {name}')
        return data.decode('ascii')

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
    data = args.base.read_bytes()
    magic, train, test, frames, joints = struct.unpack_from('<4s4H', data)
    size = 8 + FRAMES*len(JOINTS)*6
    if (magic, frames, joints) != (b'WCR1', FRAMES, len(JOINTS)) or len(data) != 12+(train+test)*size:
        raise ValueError('expected a packed walking corpus')
    split = 12 + train*size
    ids = [struct.unpack_from('<2H', data, offset) for offset in range(12, split, size)]
    first = 1 + max((take for subject, take in ids if subject == 0), default=0)
    extra = b''.join(record(0, first+i, *kimodo_cycle(path, args.cycle)) for i, path in enumerate(args.motions))
    header = struct.pack('<4s4H', magic, train+len(args.motions), test, frames, joints)
    args.output.write_bytes(header + data[12:split] + extra + data[split:])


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
    magic, n, test, frames, joints = struct.unpack_from('<4s4H', base)
    size = 8 + FRAMES*len(JOINTS)*6
    if (magic, frames, joints) != (b'WCR1', FRAMES, len(JOINTS)) or len(base) != 12+(n+test)*size:
        raise ValueError('expected the packed CMU walking corpus')
    split = 12+n*size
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
    if not training or not heldout or n+len(training) > 65535:
        raise ValueError('insufficient acceptable recordings in a split or too many training references')
    args.output.mkdir(parents=True, exist_ok=True)
    def corpus(name, count, withheld, data):
        payload = struct.pack('<4s4H', magic, count, withheld, frames, joints) + data
        (args.output/name).write_bytes(payload)
        return hashlib.sha256(payload).hexdigest()
    train_sha = corpus('mixed.bin', n+len(training), test, base[12:split]
                       + b''.join(v for _, v in training) + base[split:])
    eval_sha = corpus('synthetic-test.bin', n, len(heldout), base[12:split] + b''.join(v for _, v in heldout))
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
