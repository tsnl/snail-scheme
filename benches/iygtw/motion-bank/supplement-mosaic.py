"""Index in-house MOSAIC human tracks and screen native frame ranges."""

import argparse
from collections import Counter
import hashlib
import importlib
import json
from pathlib import Path
import re
import struct

import numpy as np
from PIL import Image, ImageDraw
from pypdf import PdfReader


render = importlib.import_module('sprong-review')
world_positions = render.labels.world_positions
SOURCE = 'MOSAIC'
BONES = ('Hips', 'LeftHip', 'RightHip', 'Spine1', 'LeftKnee', 'RightKnee', 'Spine2',
         'LeftAnkle', 'RightAnkle', 'Chest', 'LeftToes', 'RightToes', 'Neck', 'LeftCollar',
         'RightCollar', 'Head', 'LeftShoulder', 'RightShoulder', 'LeftElbow', 'RightElbow',
         'LeftWrist', 'RightWrist')
PARENTS = np.array([-1, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 9, 9, 12, 13, 14, 16, 17, 18, 19])
# Approximate offsets for visualizing the SMPL-X rotation channels on a generic stick figure.
OFFSETS = np.array([(0, 0, 0), (.09, -.07, 0), (-.09, -.07, 0), (0, .10, 0),
                    (0, -.41, 0), (0, -.41, 0), (0, .10, 0), (0, -.42, 0), (0, -.42, 0),
                    (0, .10, 0), (0, -.06, .12), (0, -.06, .12), (0, .15, 0),
                    (.07, .08, 0), (-.07, .08, 0), (0, .13, 0), (.10, .01, 0),
                    (-.10, .01, 0), (.28, 0, 0), (-.28, 0, 0), (.24, 0, 0), (-.24, 0, 0)], dtype=np.float32)
IO_LABELS = {'dance': 'dance', 'stand_up': 'recovery', 'kungfu': 'martial_arts', 'walk': 'walk',
             'upper_body_actions': 'gesture', 'in_place_motions': 'in_place', 'locomotion': 'locomotion',
             'walk_run': 'locomotion'}
OPTICAL_LABELS = {'D': 'dance', 'DA': 'daily', 'MA': 'martial_arts', 'R': 'run', 'SE': 'exercise',
                  'SP': 'idle', 'W': 'walk'}


def native_arrays(path):
    with np.load(path, allow_pickle=False) as data:
        pos, pose, fps = data['trans'], data['poses'], float(data['mocap_framerate'])
        if (pos.ndim != 2 or pos.shape[1] != 3 or pose.shape != (len(pos), 165)
                or not 30 <= fps <= 240 or data['surface_model_type'].item() != 'smplx'):
            raise ValueError(f'Invalid SMPL-X archive {path}')
        return pos, pose, fps


def rotvec_to_quat(rotvec):
    angle = np.linalg.norm(rotvec, axis=-1, keepdims=True)
    axis = rotvec * (np.sinc(angle/(2*np.pi))*.5)
    return np.concatenate((np.cos(angle*.5), axis), axis=-1).astype(np.float32)


def y_up(pos, q):
    p = np.ascontiguousarray(pos[:, [0, 2, 1]], dtype=np.float32)
    p[:, 2] *= -1
    q = q.copy()
    w, x, y, z = q[:, 0].T.copy()
    q[:, 0] = np.array([w+x, x-w, y+z, z-y]).T * np.sqrt(.5)
    return p, q


def motion_hash(pos, pose, fps):
    digest = hashlib.sha256(b'mosaic-smplx165-trans-zup-rotvec-metres-f64le-v1\0')
    digest.update(struct.pack('<Id', len(pos), fps))
    for array in (pos, pose):
        digest.update(np.ascontiguousarray(np.where(array == 0, 0, array), dtype='<f8'))
    return digest.hexdigest()


def load_prompts(root):
    prompts = {}
    for file in sorted((root/'motion_prompt').glob('*.pdf')):
        if 'Test' in file.name:
            continue
        text = '\n'.join(page.extract_text() for page in PdfReader(file).pages)
        entries = re.split(r'(?m)^\s*([A-Z]+[0-9]+):\s*', text)[1:]
        for key, prompt in zip(entries[::2], entries[1::2], strict=True):
            prompts[key] = (' '.join(prompt.split()), file.relative_to(root).as_posix())
    return prompts


def take_family(path, prompts):
    group = Path(path).stem.split('_rosbag2_', 1)[0]
    if 'inertial' in path:
        return IO_LABELS.get(group, 'mixed_motion'), group, None, None
    code = group.split('_', 1)[0]
    text, file = prompts.get(code, (None, None))
    family = OPTICAL_LABELS.get(re.sub(r'\d.*$', '', code), 'mixed_motion') if text else 'mixed_motion'
    return family, code, text, file


def windows(frames, fps):
    limit = round(15*fps)
    for start in range(0, frames, limit):
        finish = min(start+limit, frames)
        if 0 < frames-finish < 2*fps:
            yield start, frames
            return
        yield start, finish


def measure(pos, pose, fps):
    step = max(1, round(fps/30))
    trans = pos[::step]
    q = rotvec_to_quat(pose[::step, :66].reshape(-1, 22, 3))
    if len(trans) < 3:
        return {}, ['too_short'], []
    dt = step/fps
    velocity = np.linalg.norm(np.diff(trans, axis=0), axis=-1)/dt
    horizontal = np.linalg.norm(np.diff(trans[:, :2], axis=0), axis=-1)/dt
    cosine = np.abs(np.sum(q[1:]*q[:-1], axis=-1)).clip(0, 1)
    rotation = 2*np.arccos(cosine)/dt
    activity = (velocity > .10) | (np.max(rotation, axis=1) > .85)
    active = float(np.mean(activity))
    observed, flags = [], []
    if active < .35:
        flags.append('mostly_static_or_paused')
    if velocity.max() > 12 or np.quantile(np.max(rotation, axis=1), .995) > 33:
        flags.append('spike_or_tracking_discontinuity')
    if np.median(horizontal) > .35:
        observed.append('travelling')
    if np.ptp(trans[:, 2]) > .35:
        observed.append('vertical_root_excursion')
    if np.quantile(np.max(rotation[:, [16, 17, 18, 19, 20, 21]], axis=1), .90) > 2.0:
        observed.append('active_arms')
    return {'active_fraction': round(active, 4), 'root_speed_peak_m_s': round(float(velocity.max()), 4),
            'horizontal_speed_median_m_s': round(float(np.median(horizontal)), 4),
            'vertical_root_range_m': round(float(np.ptp(trans[:, 2])), 4),
            'body_max_rotation_p995_rad_s': round(float(np.quantile(np.max(rotation, axis=1), .995)), 4)}, flags, observed


def take_records(path, root, source, prompts):
    asset = path.relative_to(root).as_posix()
    family, take_label, prompt, prompt_file = take_family(asset, prompts)
    stream = 'IO-AI inertial' if 'inertial' in asset else 'Vicon optical'
    pos, pose, fps = native_arrays(path)
    for start, end in windows(len(pos), fps):
        trans, poses = pos[start:end], pose[start:end]
        finite = np.isfinite(trans).all() and np.isfinite(poses).all()
        digest = motion_hash(trans, poses, fps) if finite else None
        metrics, flags, observed = measure(trans, poses, fps) if finite else ({}, ['nonfinite_pose'], [])
        clip_family = family if family != 'mixed_motion' or 'travelling' not in observed else 'locomotion'
        row = {'dataset': SOURCE, 'clip_id': f'{path.stem}:{start}-{end}', 'asset': asset,
               'start_frame': start, 'end_frame': end, 'frames': end-start, 'fps': fps,
               'duration_s': (end-start)/fps, 'family': clip_family, 'take_label': take_label,
               'source_prompt': prompt, 'source_prompt_file': prompt_file,
               'capture': stream, 'labels': [family] if family != 'mixed_motion' else [],
               'observed_labels': observed, 'world_contacts': 'unannotated', 'pose_sha256': digest,
               'source_sha256': source['lfs']['oid'], 'metrics': metrics, 'quality_flags': flags,
               'quality_status': 'accepted' if not flags else 'review' if finite else 'rejected'}
        yield row


def deduplicate(rows):
    originals = {}
    for row in sorted(rows, key=lambda item: item['quality_status'] != 'accepted'):
        if row['pose_sha256']:
            originals.setdefault(row['pose_sha256'], row['clip_id'])
    for row in rows:
        original = originals.get(row['pose_sha256'])
        if original and original != row['clip_id']:
            row.update(quality_status='duplicate', duplicate_of=original, screen_status=row['quality_status'])
    return rows


def sample(rows):
    cases = []
    for family in ('dance', 'recovery', 'martial_arts', 'gesture', 'locomotion', 'mixed_motion'):
        choices = sorted((r for r in rows if r['family'] == family and r['quality_status'] == 'accepted'),
                         key=lambda r: (r['metrics']['active_fraction'], r['clip_id']))
        if choices:
            cases.append(choices[len(choices)//2])
    for flag, key in [('spike_or_tracking_discontinuity', 'root_speed_peak_m_s'),
                      ('mostly_static_or_paused', 'active_fraction')]:
        choices = [r for r in rows if flag in r['quality_flags']]
        if choices:
            cases.append(max(choices, key=lambda r: r['metrics'][key] * (1 if 'spike' in flag else -1)))
    return cases


def skeleton_tile(world, frame, fps, project):
    tile = Image.new('RGB', (170, 144), '#f1f6f4')
    draw = ImageDraw.Draw(tile)
    origin = world[frame, 0].copy()
    origin[1] = 0
    scale = 110/max(1.95, np.max(world[:, :, 1]) + .10)

    def screen(points):
        return ((points-origin) @ project)*scale + [85, 124]

    lines = np.linspace(-1, 1, 7)
    for offset in lines:
        for plane in (np.array([[offset, 0, -1], [offset, 0, 1]]),
                      np.array([[-1, 0, offset], [1, 0, offset]])):
            draw.line(list(map(tuple, screen(plane + origin))), fill='#d3e0dc')
    pose = screen(world[frame])
    for joint, parent in enumerate(PARENTS[1:], start=1):
        color = '#009a9a' if BONES[joint].startswith('Left') else '#d96b37' if BONES[joint].startswith('Right') else '#263743'
        draw.line((tuple(pose[parent]), tuple(pose[joint])), fill=color, width=3)
    draw.text((6, 5), f'{frame/fps:.2f}s', fill='#263743')
    return tile


def filmstrip(root, case):
    pos, pose, fps = native_arrays(root/case['asset'])
    start, end = case['start_frame'], case['end_frame']
    p, q = y_up(pos[start:end], rotvec_to_quat(pose[start:end, :66].reshape(-1, 22, 3)))
    world = world_positions(p, q, np.arange(22), PARENTS, OFFSETS)
    # Grid at the lower foot percentile of this approximate visualization skeleton.
    world[:, :, 1] -= np.percentile(world[:, [7, 8, 10, 11], 1], 5)
    strip = Image.new('RGB', (1190, 175), '#f4f7f6')
    text = f"{case['clip_id']}  {case['family']}  {case['capture']}  {case['quality_status']}"
    ImageDraw.Draw(strip).text((8, 8), text, fill='#263743')
    project = render.view(world)
    for column, frame in enumerate(np.rint(np.linspace(0, len(world)-1, 7)).astype(int)):
        strip.paste(skeleton_tile(world, frame, fps, project), (column*170, 28))
    return strip


def publish_review(root, rows):
    review = root/'review'
    review.mkdir(exist_ok=True)
    cases = sample(rows)
    board = Image.new('RGB', (1190, 175*len(cases)), '#f4f7f6')
    for index, case in enumerate(cases):
        board.paste(filmstrip(root, case), (0, index*175))
    board.save(review/'filmstrip.png')
    (review/'selection.json').write_text(json.dumps(cases, indent=2) + '\n')


def publish_inventory(root, files, rows):
    durations = Counter()
    coverage = Counter()
    for row in rows:
        durations[row['quality_status']] += row['duration_s']
        if row['quality_status'] == 'accepted':
            coverage[row['family']] += row['duration_s']
    inv = root/'inventory.jsonl.part'
    with inv.open('w') as output:
        for row in rows:
            output.write(json.dumps(row, separators=(',', ':')) + '\n')
    inv.replace(inv.with_suffix(''))
    summary = {'files': len(files), 'clips': len(rows), 'statuses': Counter(row['quality_status'] for row in rows),
               'duration_s_by_status': durations, 'accepted_duration_s': durations['accepted'],
               'accepted_duration_s_by_family': coverage}
    (root/'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(json.dumps(summary, indent=2), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    args = parser.parse_args()
    files = [file for file in json.loads((args.root/'source.json').read_text())['files']
             if file['path'].endswith('.npz')]
    prompts = load_prompts(args.root)
    rows = deduplicate([row for file in files for row in take_records(args.root/file['path'], args.root, file, prompts)])
    publish_inventory(args.root, files, rows)
    publish_review(args.root, rows)


if __name__ == '__main__':
    main()
