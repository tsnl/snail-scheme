"""Inventory Google's published AIST++ pose annotations and render a small movement audit."""

import argparse
from collections import Counter
import hashlib
import importlib
import io
import json
from pathlib import Path
import pickle
from zipfile import ZipFile

import numpy as np
from PIL import Image, ImageDraw


mosaic = importlib.import_module('supplement-mosaic')
GENRES = {'gBR': 'breaking', 'gPO': 'popping', 'gLO': 'locking', 'gMH': 'middle hip-hop',
          'gLH': 'LA hip-hop', 'gHO': 'house', 'gWA': 'waacking', 'gKR': 'krump',
          'gJS': 'street jazz', 'gJB': 'ballet jazz'}


class NumpyMotion(pickle.Unpickler):
    """Allow only the NumPy globals used to store numeric arrays in the publisher archive."""

    def find_class(self, module, name):
        allowed = {('numpy.core.multiarray', '_reconstruct'): np._core.multiarray._reconstruct,
                   ('numpy', 'ndarray'): np.ndarray, ('numpy', 'dtype'): np.dtype}
        if (module, name) in allowed:
            return allowed[module, name]
        raise pickle.UnpicklingError(f'Unexpected archive global {module}.{name}')


def native_motion(blob):
    data = NumpyMotion(io.BytesIO(blob)).load()
    position, angles = data['smpl_trans'], data['smpl_poses']
    scale = float(data['smpl_scaling'].item())
    if (position.ndim != 2 or position.shape[1] != 3 or angles.shape != (len(position), 72)
            or position.dtype.kind != 'f' or angles.dtype.kind != 'f' or not np.isfinite(scale) or scale <= 0):
        raise ValueError('Unexpected AIST++ pose annotation shape, dtype or scale')
    return position/scale, angles, float(data['smpl_loss'])


def digest_pose(pos, angles):
    digest = hashlib.sha256(b'aist-smpl24-rotvec-yup-f32le-60hz-v1\0')
    digest.update(len(pos).to_bytes(4, 'little'))
    for item in (pos, angles):
        digest.update(np.ascontiguousarray(np.where(item==0, 0, item), dtype='<f4'))
    return digest.hexdigest()


def annotate(member, data, ignored, split):
    clip = Path(member).stem
    genre, kind, _, actor, music, choreography = clip.split('_')
    pos, angles, error = native_motion(data)
    flags, digest, metrics = [], None, {}
    if clip in ignored:
        flags.append('publisher_reconstruction_exclusion')
    if not np.isfinite(pos).all() or not np.isfinite(angles).all():
        flags.append('nonfinite_pose')
    elif len(pos) > 2:
        metrics, quality, _ = mosaic.measure(pos[:, [0, 2, 1]], angles, 60)
        flags.extend(flag for flag in quality if flag != 'mostly_static_or_paused')
        digest = digest_pose(pos, angles)
    else:
        flags.append('too_short')
    return {'dataset':'AIST++', 'asset':'motions.zip', 'member':member, 'clip_id':clip,
            'frames':len(pos), 'fps':60, 'duration_s':len(pos)/60, 'family':'dance',
            'labels':[GENRES[genre]], 'performer_id':actor, 'dance_kind':kind,
            'music_code':music, 'choreography_code':choreography, 'source_split':split.get(clip),
            'world_contacts':'unannotated', 'capture':'multi-view reconstruction',
            'metrics': {**metrics, 'source_smpl_loss':error}, 'pose_sha256':digest,
            'quality_status':'review' if flags else 'accepted', 'quality_flags':flags}


def filmstrip(root, archive, records):
    selected = []
    for genre in GENRES.values():
        matching = sorted((r for r in records if genre in r['labels'] and r['quality_status']=='accepted'),
                          key=lambda r: (r['metrics']['source_smpl_loss'], r['clip_id']))
        if matching:
            selected.append(matching[len(matching)//2])
    excluded = [r for r in records if r['quality_status']=='review' and r['pose_sha256']]
    if excluded:
        selected.append(max(excluded, key=lambda r:r['metrics']['source_smpl_loss']))
    picture = Image.new('RGB', (1190, 175*len(selected)), '#f4f7f6')
    label = ImageDraw.Draw(picture)
    for row, case in enumerate(selected):
        pos, angles, _ = native_motion(archive.read(case['member']))
        q = mosaic.rotvec_to_quat(angles[:, :66].reshape(-1, 22, 3))
        world = mosaic.world_positions(pos, q, np.arange(22), mosaic.PARENTS, mosaic.OFFSETS)
        world[:, :, 1] -= np.percentile(world[:, [7, 8, 10, 11], 1], 5)
        project = mosaic.render.view(world)
        top = 175*row
        label.text((8, top+8), f"{case['clip_id']}  {case['labels'][0]}  {case['quality_status']}", fill='#263743')
        for col, frame in enumerate(np.rint(np.linspace(0, len(world)-1, 7)).astype(int)):
            picture.paste(mosaic.skeleton_tile(world, frame, 60, project), (170*col, top+28))
    review = root/'review'
    review.mkdir(exist_ok=True)
    picture.save(review/'filmstrip.png')
    (review/'selection.json').write_text(json.dumps(selected, indent=2) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    root = parser.parse_args().root
    ignored = set((root/'ignore_list.txt').read_text().splitlines())
    with ZipFile(root/'splits.zip') as archive:
        split = {item: name for name in ('train','val','test')
                 for item in archive.read(f'splits/pose_{name}.txt').decode().splitlines()}
    with ZipFile(root/'motions.zip') as archive:
        members = sorted(m for m in archive.namelist() if m.startswith('motions/') and m.endswith('.pkl'))
        records = mosaic.deduplicate([annotate(m, archive.read(m), ignored, split) for m in members])
        mosaic.publish_inventory(root, [1], records)
        filmstrip(root, archive, records)


if __name__ == '__main__':
    main()
