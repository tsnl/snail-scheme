"""Pack CMU recordings or append generated Kimodo SOMA cycles to the training split."""
from pathlib import Path
import argparse
import hashlib
import re
import struct
from urllib.request import urlopen

import numpy as np

TRAIN = {"07": (1, 2, 6, 8), "35": (1, 5, 9, 13),
         "16": (11, 12, 13, 15, 17, 19, 22, 31), "17": (1, 3, 6, 8)}
TEST = {"08": (1, 3, 6, 9)}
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

    out = bytearray(struct.pack('<4s4H', b'WCR1', sum(map(len, TRAIN.values())),
                               sum(map(len, TEST.values())), FRAMES, len(JOINTS)))
    for subject, takes in (TRAIN | TEST).items():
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
    # SOMA's neck base and top of head correspond to the CMU thorax and head endpoints.
    joints = [0, 4, 6, *range(right[0], right[0]+4), *range(left[0], left[0]+4),
              *range(right[1], right[1]+3), *range(left[1], left[1]+3)]
    points = positions[a:b+1, joints].copy()
    points[:, 2] += 0.14 * rotation[a:b+1, 6, :, 1]
    local, root, forward = canonical(points)
    distance = np.sum(np.diff(root, axis=0)*forward[:-1])
    if distance < 0.3 or np.sqrt(np.mean((local[-1]-local[0])**2)) > 0.12:
        raise ValueError(f'{source}: cycle needs forward travel and a continuous pose seam')
    return (b-a)/30, distance, resample(local, 0, b-a)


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(required=True)
    captures = modes.add_parser('cmu', help='retarget pinned Carnegie Mellon recordings')
    captures.add_argument('directory', type=Path)
    captures.add_argument('output', type=Path)
    captures.add_argument('--fetch', action='store_true', help='download only the listed captures')
    captures.set_defaults(run=cmu)
    generated = modes.add_parser('kimodo', help='add SOMA walks before the held-out recordings')
    generated.add_argument('base', type=Path)
    generated.add_argument('output', type=Path)
    generated.add_argument('motions', type=Path, nargs='+')
    generated.add_argument('--cycle', type=int, default=0, help='right-heel-strike cycle in each input')
    generated.set_defaults(run=append_kimodo)
    args = parser.parse_args()
    args.run(args)


if __name__ == '__main__':
    main()
