"""Screen SprongMotion SOMA77 trajectories and build a row-addressable motion inventory."""

import argparse
from collections import defaultdict
from concurrent.futures import ProcessPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import struct

import numba as nb
import numpy as np
import pyarrow.parquet as pq


SOURCE = 'SprongMotion-100K'
DYNAMIC = {
    'fall': r'fall(?:s|ing|en)?|fell|collaps\w*|(?:drop|drops) (?:down |to )(?:the )?(?:ground|floor|knees?)|ragdoll\w*',
    'recovery': r'get(?:s|ting)? (?:back |right )?up|ris(?:e|es|ing) (?:again|back|to (?:their |his |her )?feet|from (?:the |a )?(?:floor|ground|kneel))|recover\w* (?:from (?:a |the )?(?:fall|knockdown)|to standing)|stand(?:s|ing)? back up',
    'trip': r'trip(?:s|ped|ping)?|stumble\w*|los(?:e|es|ing)\s+(?:their |his |her )?balance|slip(?:s|ped|ping)?',
    'balance_recovery': r'(?:regain|recover|catch|correct|reestablish)\w* (?:their |his |her )?balance|catch\w* (?:them|him|her)sel(?:f|ves)',
    'jump': r'jump\w*|(?<!hip[- ])hop(?:s|ped|ping)?|leap\w*|bound(?:s|ed|ing)?|somersault\w*|backflip\w*|frontflip\w*',
    'landing': r'land(?:s|ed|ing)? (?:on|softly|hard|with|from)|(?:land|lands|landing) and',
    'stagger': r'stagger\w*|lurch\w*',
    'run': r'jog(?:s|ged|ging)?|sprint\w*|run(?:s|ning)?|ran|dash(?:es|ing|ed)?',
    'walk': r'walk\w*|strid\w*|march\w*|sneak\w*|tiptoe\w*|limp(?:s|ed|ing)?|stroll\w*|sidestep\w*|shuffl\w*',
    'turn': r'turn(?:s|ed|ing)?|pivot\w*|spin(?:s|ning)?|u-turn\w*',
    'crawl': r'crawl\w*|creep\w*|scuttl\w*',
    'roll': r'roll(?:s|ed|ing)? (?:forward|backward|sideways|along|over|to (?:the |their |his |her )?(?:side|left|right))',
    'transition': r'kneel\w*|crouch\w*|sit(?:s|ting)? down|lies? down|stand(?:s|ing)? up|lower\w* (?:into|onto)',
    'dodge': r'dodg\w*|evad\w*|duck(?:s|ed|ing)?|sidestepp\w*',
}
DYNAMIC = {name: re.compile(r'\b(?:' + pattern + r')\b', re.I) for name, pattern in DYNAMIC.items()}
SECONDARY = {
    'dance': r'danc\w*|hip[- ]hop|pirouette\w*',
    'interaction': r'pick\w* up|hold\w*|grab\w*|lift\w*|put\w* down|push\w*|pull\w*|carr\w*',
    'gesture': r'wav\w*|point\w*|clap\w*|salut\w*|shrug\w*|nod(?:s|ded|ding)?|reach\w*|gestur\w*',
    'exercise': r'squats?|lunges?|stretch\w*|push[- ]?up\w*|sit[- ]?up\w*',
    'combat': r'punch\w*|kick\w*|fight\w*|slash\w*|strike\w*|attack\w*',
    'idle': r'stand\w* still|stand\w* in place|lies? on (?:their |his |her )?(?:back|side|front)|idle\w*',
}
SECONDARY = {name: re.compile(r'\b(?:' + pattern + r')\b', re.I) for name, pattern in SECONDARY.items()}
FALLBACK = {
    'sport': 'sport', 'dance': 'dance', 'emote': 'gesture', 'gestures': 'gesture',
    'social': 'gesture', 'idle': 'idle', 'pose': 'idle', 'combat': 'combat',
    'ranged': 'combat', 'hit': 'combat', 'fitness': 'exercise', 'evade': 'dodge',
    'death': 'fall', 'work': 'interaction', 'interact': 'interaction', 'daily': 'daily',
    'sequence': 'sequence', 'blocks': 'sequence', 'compose': 'sequence',
    'path': 'locomotion', 'locomotion': 'locomotion', 'direction': 'locomotion',
}
OBJECT = re.compile(r'\b(?:object|box|ladder|stair\w*|chair|couch|ledge|rail\w*|wall|barrier|hurdle|door\w*|sword|rifle|hammer|weapon|ball|bat|racket|bag|tool|boulder|fence|rope|table)\b', re.I)
SUPPORT = re.compile(r'\b(?:stairs?|steps?|ladder|rope|wall|bench|chair|couch|ledge|rail\w*|desk|table|box|bar|barrier|hurdle|fence|platform|obstacle|bed|crate)\b', re.I)
CONTACT_VERB = re.compile(r'\b(?:climb\w*|lean\w* (?:against|on)|grabb?\w*|hold\w* onto|vault\w*|land\w* (?:on|atop)|step\w* (?:onto|up|down from)|sit\w* (?:on|in)|lie\w* (?:on|in)|jump\w* (?:onto|over|off)|pull\w* (?:up|over)|hang\w*|brac\w* (?:against|on)|balanc\w* (?:on|along))\b', re.I)
PROP_VERB = re.compile(r'\b(?:pick\w* up|pluck\w*|place\w*|put\w* (?:back|down)|grabb?\w*|open\w*|clos\w*|catch\w*|hit\w*|throw\w*|lift\w*|pass\w*)\b', re.I)
WORLD = re.compile(r'\b(?:swim\w*|fly(?:ing)?|float(?:s|ing|ed)?|skate(?:s|d|board\w*)?|ski(?:s|ing|ed)?|cycl(?:e|es|ing))\b', re.I)
JOINTS = ('Hips', 'Spine1', 'Spine2', 'Chest', 'Neck1', 'Neck2', 'Head', 'HeadEnd',
          'LeftShoulder', 'LeftArm', 'LeftForeArm', 'LeftHand',
          'RightShoulder', 'RightArm', 'RightForeArm', 'RightHand',
          'LeftLeg', 'LeftShin', 'LeftFoot', 'LeftToeBase', 'LeftToeEnd',
          'RightLeg', 'RightShin', 'RightFoot', 'RightToeBase', 'RightToeEnd')


# ---- Skeleton and source motion ----


def load_skeleton(path):
    skeleton = json.loads(path.read_text())
    names = skeleton['names']
    if (len(names), skeleton['fps'], skeleton['up'], skeleton['quaternion']) != (77, 30, '+y', 'wxyz'):
        raise ValueError('Unexpected SOMA77 axes, frame rate or joint convention')
    indices = [names.index(joint) for joint in JOINTS]
    parents = skeleton['parents']
    offsets = np.array(skeleton['rest_joints'], dtype=np.float32)
    offsets[1:] -= offsets[parents[1:]]
    return np.array(indices), np.array([indices.index(parents[i]) if parents[i] >= 0 else -1
                                       for i in indices]), offsets[indices]


@nb.njit(cache=True, inline='always')
def rotate(q, v):
    w, x, y, z = q
    a, b, c = v
    tx, ty, tz = 2 * (y*c - z*b), 2 * (z*a - x*c), 2 * (x*b - y*a)
    return (a + w*tx + y*tz - z*ty, b + w*ty + z*tx - x*tz, c + w*tz + x*ty - y*tx)


@nb.njit(cache=True)
def world_positions(root, local, indices, parents, offsets):
    points = np.empty((len(root), len(indices), 3), dtype=np.float32)
    rotations = np.empty((len(indices), 4), dtype=np.float32)
    for frame in range(len(root)):
        points[frame, 0] = root[frame]
        rotations[0] = local[frame, 0]
        for joint in range(1, len(indices)):
            parent = parents[joint]
            q = rotations[parent]
            a, b, c = rotate(q, offsets[joint])
            points[frame, joint, 0] = points[frame, parent, 0] + a
            points[frame, joint, 1] = points[frame, parent, 1] + b
            points[frame, joint, 2] = points[frame, parent, 2] + c
            w, x, y, z = q
            t, i, j, k = local[frame, indices[joint]]
            rotations[joint, 0] = w*t - x*i - y*j - z*k
            rotations[joint, 1] = w*i + x*t + y*k - z*j
            rotations[joint, 2] = w*j - x*k + y*t + z*i
            rotations[joint, 3] = w*k + x*j - y*i + z*t
    return points


@nb.njit(cache=True)
def canonicalize(quats, canonical):
    """Prefer positive largest quaternion component. Resolve ties by component order."""
    for frame in range(len(quats)):
        for joint in range(quats.shape[1]):
            q = quats[frame, joint]
            index = 0
            for component in range(1, 4):
                if abs(q[component]) > abs(q[index]):
                    index = component
            sign = -1. if q[index] < 0 else 1.
            for component in range(4):
                value = sign * q[component]
                canonical[frame, joint, component] = value if value != 0 else 0.


def pose_hash(root, quats, fps):
    digest = hashlib.sha256(b'soma77-local-wxyz-root-xyz-metres-y-up-f32le-v1\0')
    digest.update(struct.pack('<II', len(root), fps))
    digest.update(np.ascontiguousarray(np.where(root == 0, 0, root), dtype='<f4'))
    canonical = np.empty(quats.shape, dtype='<f4')
    canonicalize(quats, canonical)
    digest.update(canonical)
    return digest.hexdigest()


def motion_arrays(batch):
    root, quats = batch.column('root_pos'), batch.column('local_quats')
    root_edges = root.offsets.to_numpy()
    rotation_edges = quats.offsets.to_numpy()
    root_flat = root.flatten().flatten().to_numpy().reshape(-1, 3)
    rotation_flat = quats.flatten().flatten().flatten().to_numpy().reshape(-1, 77, 4)
    for i in range(len(batch)):
        yield (root_flat[root_edges[i]-root_edges[0]:root_edges[i+1]-root_edges[0]],
               rotation_flat[rotation_edges[i]-rotation_edges[0]:rotation_edges[i+1]-rotation_edges[0]])


# ---- Measurements and labels ----


def longest(mask):
    edges = np.flatnonzero(np.diff(np.r_[False, mask, False]))
    return int(max((edges[1::2] - edges[::2]), default=0))


def apparent_flight(sole_y, world):
    near_body = world[:, [0, 6, 11, 15, 17, 22], 1].min(axis=1) < .13
    air = (np.min(sole_y, axis=1) > .055) & ~near_body
    edges = np.flatnonzero(np.diff(np.r_[False, air, False]))
    # A measurable jump has both a preceding takeoff and following landing.
    bounded = [(int(start), int(end)) for start, end in zip(edges[::2], edges[1::2])
               if start > 1 and end < len(air)-1 and end-start >= 2]
    return air, bounded


def measure(root, rotations, world, fps):
    hips, head = root[:, 1], world[:, JOINTS.index('Head'), 1]
    travel = np.linalg.norm(np.diff(root[:, [0, 2]], axis=0), axis=-1)
    root_speed = travel * fps
    feet = world[:, [JOINTS.index(joint) for joint in ('LeftToeEnd', 'RightToeEnd')]]
    heels = world[:, [JOINTS.index(joint) for joint in ('LeftFoot', 'RightFoot')]]
    sole_y = np.minimum(feet[:, :, 1], heels[:, :, 1] - .06)
    air, flight = apparent_flight(sole_y, world)
    foot_speed = np.linalg.norm(np.diff(feet[:, :, [0, 2]], axis=0), axis=-1) * fps
    near_floor = (np.abs(sole_y[1:]) < .06) & (np.abs(sole_y[:-1]) < .06)
    support_speed = np.min(np.where(near_floor, foot_speed, np.inf), axis=1)
    support = np.isfinite(support_speed)
    distal_motion = np.linalg.norm(np.diff(world[:, [6, 11, 15, 20, 25]], axis=0), axis=-1) * fps
    w, x, y, z = rotations[:, 0, :].T
    heading = np.unwrap(np.arctan2(2 * (x*z + w*y), 1 - 2 * (x*x + y*y)))
    axis = np.array([np.sin(heading[0]), np.cos(heading[0])])
    delta = root[-1, [0, 2]] - root[0, [0, 2]]
    early, late = max(3, round(len(root)*.15)), max(3, round(len(root)*.20))
    return {name: round(float(value), 4) for name, value in {
        'travel_m': np.sum(travel), 'speed_median_m_s': np.median(root_speed),
        'speed_peak_m_s': np.max(root_speed), 'direction_from_start_deg': np.degrees(np.arctan2(
            axis[1]*delta[0] - axis[0]*delta[1], np.dot(axis, delta))),
        'end_heading_change_deg': np.degrees(heading[-1] - heading[0]),
        'hips_range_m': np.ptp(hips), 'hips_low_m': np.min(hips),
        'head_start_m': np.median(head[:early]), 'head_min_m': np.min(head),
        'head_end_m': np.median(head[-late:]), 'sole_min_m': np.min(sole_y),
        'air_max_s': longest(air)/fps, 'floor_penetration_max_s': longest(np.min(sole_y, axis=1) < -.12)/fps,
        'support_fraction': np.mean(support), 'support_slide_fraction': np.mean(support_speed[support] > .50) if support.any() else 0,
        'support_slide_max_s': longest(support & (support_speed > .45))/fps,
        'body_motion_p90_m_s': np.percentile(np.max(distal_motion, axis=1), 90),
    }.items()} | {'flight_intervals': flight, 'lowest_head_frame': int(np.argmin(head)),
                 'highest_hips_frame': int(np.argmax(hips))}


def caption_labels(meta):
    text = meta['caption'] or ''
    labels = [label for label, rule in DYNAMIC.items() if rule.search(text)]
    secondary = [label for label, rule in SECONDARY.items() if rule.search(text)]
    family = next(iter(labels), FALLBACK.get(meta['category'], next(iter(secondary), 'other')))
    return family, labels + secondary


def decide(meta, family, semantic, m):
    reject, review, observed = [], [], []
    caption = meta['caption'] or ''
    if meta['scene'] or (SUPPORT.search(caption) and CONTACT_VERB.search(caption)):
        review.append('missing_external_support')
    elif OBJECT.search(caption) and PROP_VERB.search(caption):
        review.append('missing_prop_contact')
    if WORLD.search(caption):
        review.append('missing_environment_or_equipment')
    if meta['flags']:
        review.extend(f'source_{flag}' for flag in meta['flags'])
    if m['floor_penetration_max_s'] >= .33 or m['sole_min_m'] < -.35:
        reject.append('floor_penetration')
    if m['speed_peak_m_s'] > 13:
        reject.append('root_speed_spike')
    if m['air_max_s'] >= 1.1 and m['head_min_m'] > .65 and 'missing_external_support' not in review:
        review.append('sustained_no_floor_support')
    if m['support_fraction'] > .30 and (m['support_slide_fraction'] > .70 or m['support_slide_max_s'] >= .40):
        review.append('floor_slide')
    if m['body_motion_p90_m_s'] < .17 and family not in ('idle', 'gesture'):
        review.append('nearly_static')
    if m['travel_m'] > .60:
        observed.append('travelling')
        if abs(m['direction_from_start_deg']) < 40:
            observed.append('travel_forward')
        elif abs(m['direction_from_start_deg']) > 140:
            observed.append('travel_backward')
        elif abs(m['direction_from_start_deg']) > 60:
            observed.append('travel_right' if m['direction_from_start_deg'] < 0 else 'travel_left')
    if min(m['head_start_m'], m['head_end_m']) > 1.05 and abs(m['end_heading_change_deg']) > 55:
        observed.append('heading_change')
    if m['flight_intervals']:
        observed.append('bounded_airborne')
    low = m['head_min_m'] < .90
    if m['head_start_m'] - m['head_min_m'] > .50 and low:
        observed.append('upright_to_low')
    if m['head_end_m'] - m['head_min_m'] > .50 and low:
        observed.append('low_to_upright')
    if 'jump' in semantic and not m['flight_intervals']:
        review.append('jump_not_supported_by_trajectory')
    if 'fall' in semantic and 'upright_to_low' not in observed and m['hips_range_m'] < .22:
        review.append('fall_not_supported_by_trajectory')
    if 'recovery' in semantic and 'trip' not in semantic and 'low_to_upright' not in observed:
        review.append('recovery_not_supported_by_trajectory')
    return ('rejected' if reject else 'review' if review else 'accepted'), reject + review, observed


def clip_record(meta, root, quats, asset, n, skeleton):
    family, semantic = caption_labels(meta)
    frames, fps = meta['frames'], meta['fps']
    record = {'dataset': SOURCE, 'clip_id': meta['id'], 'asset': asset, 'row': n,
              'frames': frames, 'fps': fps, 'duration_s': frames/fps if fps else 0,
              'family': family, 'labels': semantic, 'original_category': meta['category'],
              'split': Path(asset).name.split('-', 1)[0], 'prompt_origin': meta['source'],
              'prompt_id': meta['prompt_id'], 'generation_method': meta['method'],
              'source_scene': meta['scene'], 'object_mentioned': bool(OBJECT.search(meta['caption'] or '')),
              'pose_sha256': None, 'quality_status': 'rejected', 'quality_flags': [],
              'observed_labels': [], 'metrics': {}}
    if fps != 30 or frames != len(root) or frames != len(quats) or not 45 <= frames <= 300:
        record['quality_flags'] = ['invalid_shape_or_duration']
        return record
    if not np.isfinite(root).all() or not np.isfinite(quats).all():
        record['quality_flags'] = ['nonfinite_pose']
        return record
    norm2 = np.einsum('...i,...i->...', quats, quats)
    if np.max(np.abs(norm2 - 1)) > .02:
        record['quality_flags'] = ['invalid_quaternion_norm']
        return record
    world = world_positions(root, quats, *skeleton)
    metrics = measure(root, quats, world, fps)
    status, flags, observed = decide(meta, family, semantic, metrics)
    record.update(pose_sha256=pose_hash(root, quats, fps), quality_status=status,
                  quality_flags=flags, observed_labels=observed, metrics=metrics)
    return record


# ---- Shard processing and inventory ----


MOTION = ('root_pos', 'local_quats')
TEXT = ('caption', 'prompt', 'user_prompts', 'paraphrases', 'segments', 'action', 'bvh')


def clean_text(meta):
    alternates = list(dict.fromkeys(meta['user_prompts'] + meta['paraphrases']))
    return {'clip_id': meta['id'], **{key: meta[key] for key in TEXT},
            'alternate_captions': [text for text in alternates if text != meta['caption']]}


def shard_output(root, asset):
    return root / 'analysis' / (Path(asset).stem + '.jsonl')


def process_shard(task):
    root, asset, skeleton = task
    final = shard_output(root, asset)
    if final.exists():
        return final
    n = 0
    source = pq.ParquetFile(root / asset)
    partial = final.with_suffix('.part')
    with partial.open('w') as output:
        for batch in source.iter_batches(batch_size=128, use_threads=False):
            metadata = batch.drop_columns(MOTION).to_pylist()
            for meta, (position, rotation) in zip(metadata, motion_arrays(batch), strict=True):
                clip = clip_record(meta, position, rotation, asset, n, skeleton)
                output.write(json.dumps([clip, clean_text(meta)], separators=(',', ':')) + '\n')
                n += 1
    if n != source.metadata.num_rows:
        raise ValueError(f'{asset} did not decode all {source.metadata.num_rows:,} rows')
    partial.replace(final)
    print(f'Analyzed {asset}: {n:,} clips', flush=True)
    return final


def all_records(shards):
    for shard in shards:
        with shard.open() as file:
            for line in file:
                yield json.loads(line)


def combine(root, shards):
    originals, statuses, families = {}, defaultdict(lambda: [0, 0]), defaultdict(lambda: [0, 0])
    priority = {'accepted': 0, 'review': 1, 'rejected': 2}
    ids = set()
    for clip, _ in all_records(shards):
        clip_id = clip['clip_id']
        if clip_id in ids:
            raise ValueError(f'Repeated source id: {clip_id}')
        ids.add(clip_id)
        digest = clip['pose_sha256']
        rank = priority[clip['quality_status']]
        if digest and (digest not in originals or rank < originals[digest][0]):
            originals[digest] = (rank, clip_id)
    inventory = root / 'inventory.jsonl.part'
    captions = root / 'captions.jsonl.part'
    with inventory.open('w') as rows, captions.open('w') as texts:
        for clip, caption in all_records(shards):
            _, original = originals.get(clip['pose_sha256'], (None, None))
            if original and original != clip['clip_id']:
                clip['screen_status'] = clip['quality_status']
                clip['quality_status'] = 'duplicate'
                clip['duplicate_of'] = original
            status = clip['quality_status']
            statuses[status][0] += 1
            statuses[status][1] += clip['frames']
            if status == 'accepted':
                family = families[clip['family']]
                family[0] += 1
                family[1] += clip['frames']
            rows.write(json.dumps(clip, separators=(',', ':')) + '\n')
            texts.write(json.dumps(caption, separators=(',', ':')) + '\n')
    inventory.replace(inventory.with_suffix(''))
    captions.replace(captions.with_suffix(''))
    summary = {'shards': len(shards), 'clips': len(ids),
               'statuses': {status: {'clips': clips, 'duration_s': frames/30}
                            for status, (clips, frames) in sorted(statuses.items())},
               'accepted_duration_s': sum(frames/30 for _, frames in families.values()),
               'accepted_by_family': {family: {'clips': clips, 'duration_s': frames/30}
                                      for family, (clips, frames) in sorted(families.items())}}
    temporary = root / 'summary.json.part'
    temporary.write_text(json.dumps(summary, indent=2) + '\n')
    temporary.replace(temporary.with_suffix(''))
    print(json.dumps(summary, indent=2), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--jobs', type=int, choices=(1, 2), default=2)
    parser.add_argument('--available', action='store_true', help='Inventory only currently verified shards')
    args = parser.parse_args()
    manifest = json.loads((args.root / 'source.json').read_text())
    skeleton = load_skeleton(args.root / 'skeleton/soma77.json')
    parquet = sorted(file['path'] for file in manifest['files'] if file['path'].endswith('.parquet'))
    assets = [asset for asset in parquet if (args.root / asset).is_file()]
    if not args.available and len(assets) != len(parquet):
        raise ValueError(f'Only {len(assets)} of {len(parquet)} shards available')
    analysis = args.root / 'analysis'
    analysis.mkdir(exist_ok=True)
    version = analysis / 'version'
    digest = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    if version.exists() and version.read_text() != digest:
        for path in analysis.glob('*.jsonl'):
            path.unlink()
    version.write_text(digest)
    # Compile before forking workers and before starting long-running work.
    dummy = np.zeros((1, 3), dtype=np.float32)
    local = np.zeros((1, 77, 4), dtype=np.float32)
    world_positions(dummy, local, *skeleton)
    canonicalize(local, local.copy())
    with ProcessPoolExecutor(max_workers=args.jobs) as workers:
        shards = list(workers.map(process_shard, [(args.root, asset, skeleton) for asset in assets]))
    combine(args.root, shards)


if __name__ == '__main__':
    main()
