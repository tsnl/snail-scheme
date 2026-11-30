"""Render source-aligned trajectory filmstrips and animated worst cases on CPU."""

import argparse
from functools import lru_cache
import importlib
import json
from pathlib import Path
import textwrap

import numpy as np
import pyarrow.parquet as pq
from PIL import Image, ImageDraw


labels = importlib.import_module('sprong-label')
COLORS = {'Left': '#009a9a', 'Right': '#d96b37'}


def files(root):
    return {row['clip_id']: row for row in map(json.loads, (root / 'inventory.jsonl').open())}


def representative(records):
    def median(rows, key):
        rows = sorted(rows, key=lambda row: (row['metrics'][key], row['clip_id']))
        return rows[len(rows)//2] if rows else None

    cases = []
    for family, metric, observed in (
        ('walk', 'speed_median_m_s', 'travelling'), ('run', 'speed_median_m_s', 'travelling'),
        ('turn', 'travel_m', 'heading_change'), ('jump', 'air_max_s', 'bounded_airborne'),
        ('trip', 'speed_median_m_s', 'travelling'), ('fall', 'head_min_m', 'upright_to_low'),
        ('recovery', 'head_end_m', 'low_to_upright'), ('crawl', 'travel_m', 'travelling'),
        ('dance', 'travel_m', ''), ('interaction', 'body_motion_p90_m_s', ''),
    ):
        row = median([item for item in records if item['family'] == family
                      and item['quality_status'] == 'accepted'
                      and (not observed or observed in item['observed_labels'])], metric)
        if row:
            cases.append((f'{family}, median {metric}', row))
    return cases


def worst(records):
    cases = []
    for flag, metric, sign in (
        ('floor_penetration', 'sole_min_m', -1), ('floor_slide', 'support_slide_max_s', 1),
        ('sustained_no_floor_support', 'air_max_s', 1), ('missing_external_support', 'hips_range_m', 1),
        ('missing_prop_contact', 'body_motion_p90_m_s', 1),
        ('jump_not_supported_by_trajectory', 'hips_range_m', -1),
        ('fall_not_supported_by_trajectory', 'head_min_m', 1),
        ('recovery_not_supported_by_trajectory', 'head_end_m', -1), ('nearly_static', 'body_motion_p90_m_s', -1),
    ):
        subset = [row for row in records if flag in row['quality_flags'] and metric in row['metrics']]
        if subset:
            row = max(subset, key=lambda item: (sign*item['metrics'][metric], item['clip_id']))
            cases.append((flag, row))
    return cases


@lru_cache(maxsize=2)
def load_group(path, group):
    parquet = pq.ParquetFile(path)
    return parquet.read_row_group(group, columns=labels.MOTION, use_threads=False).combine_chunks()


def load_motion(root, row):
    file = root / row['asset']
    parquet = pq.ParquetFile(file)
    n = row['row']
    for group in range(parquet.num_row_groups):
        rows = parquet.metadata.row_group(group).num_rows
        if n < rows:
            batch = load_group(file, group).slice(n, 1).to_batches()[0]
            return next(labels.motion_arrays(batch))
        n -= rows
    raise IndexError(f'{file}: row {row["row"]} out of range')


def view(points):
    # Align the view with the clip's net travel when possible, keeping heel and toe separable.
    delta = points[-1, 0, [0, 2]] - points[0, 0, [0, 2]]
    if np.linalg.norm(delta) < .2:
        delta = np.array([0., 1.])
    angle = float(np.arctan2(delta[0], delta[1])) + .60
    xaxis = np.array([np.cos(angle), 0, -np.sin(angle)])
    yaxis = np.array([-.22*np.sin(angle), -1., -.22*np.cos(angle)])
    return np.stack((xaxis, yaxis), axis=1)


def tile(points, parents, project, frame, size=(170, 144)):
    image = Image.new('RGB', size, '#f1f6f4')
    draw = ImageDraw.Draw(image)
    bone = points[frame]
    ground = bone[0].copy()
    ground[1] = 0.
    origin = ground @ project
    scale = (size[1] - 34) / max(1.95, np.max(points[:, :, 1]) + .10)
    translate = np.array([size[0]*.50, size[1]*.86])

    def screen(world):
        return (world @ project - origin) * scale + translate

    grid = np.round(ground/.33)*.33
    for axis in (0, 2):
        for step in range(-2, 3):
            a = grid.copy()
            a[axis] += step*.33
            b = a.copy()
            a[2-axis] -= 1.2
            b[2-axis] += 1.2
            draw.line(tuple(map(tuple, screen(np.stack((a, b))))), fill='#d3e0dc')
    path = points[:, 0].copy()
    path[:, 1] = .005
    draw.line(list(map(tuple, screen(path))), fill='#a3b5a6', width=2)
    positions = screen(bone)
    for n, (name, parent) in enumerate(zip(labels.JOINTS, parents)):
        if parent < 0:
            continue
        color = next((color for side, color in COLORS.items() if name.startswith(side)), '#263743')
        draw.line([tuple(positions[n]), tuple(positions[parent])], fill=color, width=3)
    x, y = positions[0]
    draw.ellipse((x-3, y-3, x+3, y+3), fill='#263743')
    draw.text((6, 5), f'{frame/30:.2f}s', fill='#263743')
    return image


def sample_frames(row):
    n = row['frames']
    intervals = row['metrics']['flight_intervals']
    event = None
    if row['family'] == 'jump' and intervals:
        start, end = max(intervals, key=lambda interval: interval[1] - interval[0])
        event = (start + end)//2
    if row['family'] in ('fall', 'recovery'):
        event = row['metrics']['lowest_head_frame']
    frames = np.rint(np.linspace(0, n-1, 7)).astype(int)
    if event is not None and 0 < event < n-1:
        nearest = np.argmin(np.abs(frames[1:-1]-event))
        frames[nearest+1] = event
    return frames


def sheet(root, out, cases, captions, skeleton, name):
    width, height = 1190, 187
    contact_sheet = Image.new('RGB', (width, height*len(cases)), '#fbfdfc')
    draw = ImageDraw.Draw(contact_sheet)
    for index, (reason, row) in enumerate(cases):
        root_pos, quats = load_motion(root, row)
        points = labels.world_positions(root_pos, quats, *skeleton)
        heading = f"{row['clip_id']}  |  {reason}  |  {row['quality_status']}"
        caption = ' '.join(captions[row['clip_id']].split())
        draw.text((8, index*height+4), heading, fill='#263743')
        draw.text((8, index*height+22), textwrap.shorten(caption, 175, placeholder=' ...'), fill='#263743')
        project = view(points)
        for col, t in enumerate(sample_frames(row)):
            contact_sheet.paste(tile(points, skeleton[1], project, t), (col*170, index*height + 40))
        if row['family'] in ('walk', 'trip', 'fall', 'recovery', 'jump') or name == 'worst':
            images = [tile(points, skeleton[1], project, t, (340, 256)) for t in range(0, len(points), 2)]
            images[0].save(out / f'{name}-{row["clip_id"]}.gif', save_all=True,
                           append_images=images[1:], duration=67, loop=0, optimize=True)
    contact_sheet.save(out / f'{name}.png')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    rows = files(args.root)
    cases = {'representative': representative(list(rows.values())), 'worst': worst(list(rows.values()))}
    chosen = {row['clip_id'] for items in cases.values() for _, row in items}
    with (args.root / 'captions.jsonl').open() as f:
        captions = {row['clip_id']: row['caption'] for row in map(json.loads, f) if row['clip_id'] in chosen}
    skeleton = labels.load_skeleton(args.root / 'skeleton/soma77.json')
    args.output.mkdir(parents=True, exist_ok=True)
    for name, items in cases.items():
        sheet(args.root, args.output, items, captions, skeleton, name)
    evidence = {name: [{'reason': reason, 'caption': captions[row['clip_id']], **row} for reason, row in items]
                for name, items in cases.items()}
    (args.output / 'selection.json').write_text(json.dumps(evidence, indent=2) + '\n')


if __name__ == '__main__':
    main()
