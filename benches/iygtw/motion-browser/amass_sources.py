"""Discover motion fits only after their official extraction receipt is published."""
from functools import lru_cache
from pathlib import Path
import json
import logging
from zipfile import BadZipFile, ZipFile

import numpy as np


def receipts(bank):
    library = bank.parent.parent/'amass'
    if not library.is_dir():
        return []
    # Individual collection entries are symlinks. Extraction publishes the receipt
    # and the complete directory with one rename. Ignore rendering archives.
    return sorted(p for folder in library.iterdir()
                  for pattern in ('*/*/mosh_results/.amass-extracted.json','extra/*/.amass-extracted.json')
                  for p in (folder/'extracted').glob(pattern))


def motion_shape(path):
    # Read only the NPY header for poses, even for multi-megabyte compressed takes.
    with ZipFile(path) as archive, archive.open('poses.npy') as stream:
        version = np.lib.format.read_magic(stream)
        reader = { (1, 0): np.lib.format.read_array_header_1_0,
                   (2, 0): np.lib.format.read_array_header_2_0 }[version]
        shape, _, dtype = reader(stream)
        if len(shape) != 2 or shape[1] not in (66, 72, 156, 165) or dtype.kind != 'f':
            raise ValueError('unsupported body pose columns')
        rate = next(k for k in ('mocap_framerate.npy','mocap_frame_rate.npy') if k in archive.namelist())
        with archive.open(rate) as value:
            fps = float(np.lib.format.read_array(value, allow_pickle=False).item())
        if not 0 < fps <= 2000 or not shape[0]:
            raise ValueError('invalid native clock')
        return shape[0], fps


@lru_cache(maxsize=None)
def collection(receipt, digest):
    folder = receipt.parent
    collection_root = next(p for p in folder.parents if p.name == 'extracted').parent
    variant = folder.relative_to(collection_root/'extracted').as_posix()
    result = []
    for path in sorted(folder.rglob('*.npz')):
        if path.name in ('shape.npz','betas.npz'):
            continue
        try:
            frames,fps = motion_shape(path)
        except KeyError as error:
            if 'poses.npy' in str(error):
                continue  # Static shape parameters and auxiliary data.
            logging.warning('Unsupported NPY header in %s: %s',path,error)
            continue
        except (ValueError, StopIteration, OSError, BadZipFile) as error:
            logging.warning('Skipping unsupported motion %s: %s',path,error)
            continue
        take = path.relative_to(folder).as_posix()
        asset = path.relative_to(collection_root.parent).as_posix()
        result.append(dict(clip_id=asset, asset=asset, member=take, source_dataset='AMASS · '+collection_root.name,
                           family=collection_root.name, label=path.stem.rsplit('_',1)[0], fit=variant,
                           archive_sha256=digest, fps=fps, frames=frames, duration_s=frames/fps,
                           quality_status='unreviewed', use='research-only'))
    return result


def motions(bank):
    for receipt in receipts(bank):
        digest = json.loads(receipt.read_bytes())['archive_sha256']
        yield from collection(receipt,digest)


def loose_samples(folder, key):
    for p in sorted(folder.glob('*.npz')):
        if key=='kimodo_pilot':
            with ZipFile(p) as archive, archive.open('posed_joints.npy') as stream:
                version = np.lib.format.read_magic(stream)
                if version != (1,0):
                    raise ValueError('unsupported Kimodo NPY version')
                frames = np.lib.format.read_array_header_1_0(stream)[0][0]
            fps=30
        else:
            frames,fps=motion_shape(p)
        yield dict(clip_id=p.name,asset=p.name,frames=frames,fps=fps,duration_s=frames/fps,
                   family='Pilot' if key=='kimodo_pilot' else 'Author examples',label=p.stem,
                   use='research-only' if key=='amass_example' else 'source inventory')


def walking_panel(bank):
    manifest = bank.parent/'research-only/amass/official-walk-v1/manifest.json'
    if not manifest.exists():
        return
    for r in json.loads(manifest.read_bytes())['rows']:
        if r['status']!='accepted':
            continue
        variant = 'smplh/gender_specific/mosh_results'
        asset = f"{r['collection']}/extracted/{variant}/{r['member']}"
        if not (bank.parent.parent/'amass'/asset).is_file():
            continue
        fps = r['fps']
        # Include the native samples bracketing both 30 Hz cycle endpoints.
        lo = int(np.floor(r['start_30hz']*fps/30))
        hi = min(r['native_frames'],int(np.ceil(r['end_30hz']*fps/30))+1)
        yield dict(r,clip_id=r['member'],asset=asset,family='Walking reference',
                   label=f"{r['split']} · {r['member']}",frames=r['native_frames'],fps=fps,
                   valid_spans=[[lo,hi]],duration_s=(hi-lo)/fps,quality_status='accepted',
                   use='research-only',source_dataset='AMASS · '+r['collection'],fit=variant)
