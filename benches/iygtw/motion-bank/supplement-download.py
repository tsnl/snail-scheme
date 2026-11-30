"""Acquire only in-house human joint tracks from BAAI's MOSAIC release."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import importlib
import json
from pathlib import Path
import subprocess
import time
from urllib.request import urlopen


REPO = 'https://huggingface.co/datasets/BAAI-Humanoid/MOSAIC_Dataset'
REVISION = '55aa4c537fe1b9d0f5cdeb915f87c01ba46cfded'
FOLDERS = ('human/optical_mocap', 'human/inertial_mocap/amass_data')
valid = importlib.import_module('sprong-download').valid


def get_tree(path):
    api = REPO.replace('/datasets/', '/api/datasets/')
    with urlopen(f'{api}/tree/{REVISION}{path}', timeout=30) as response:
        return json.load(response)


def upstream_files():
    files = [item for item in get_tree('') if item['path'] == 'README.md']
    for folder, count in zip(FOLDERS, (158, 59), strict=True):
        poses = [item for item in get_tree('/' + folder) if item['path'].endswith('.npz')]
        if len(poses) != count:
            raise ValueError(f'{folder} has {len(poses)} pose files, expected {count}')
        files.extend(poses)
    files.extend(item for item in get_tree('/motion_prompt') if item['path'].endswith('.pdf'))
    return sorted(files, key=lambda item: item['path'])


def download(path, file):
    path.parent.mkdir(parents=True, exist_ok=True)
    if valid(path, file):
        return
    part = path.with_suffix(path.suffix + '.part')
    url = f"{REPO}/resolve/{REVISION}/{file['path']}?download=true"
    for attempt in range(1, 5):
        if not valid(part, file):
            if part.exists() and part.stat().st_size >= file['size']:
                part.unlink()
            subprocess.run(['curl', '-fLsS', '--connect-timeout', '20', '--max-time', '120',
                            '-C', '-', '-o', str(part), url], check=False)
        if valid(part, file):
            part.replace(path)
            print(f"Verified {file['path']}", flush=True)
            return
        time.sleep(attempt * 2)
    raise RuntimeError(f"Missing or corrupt download of {file['path']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--jobs', type=int, choices=range(1, 5), default=3)
    args = parser.parse_args()
    files = upstream_files()
    args.root.mkdir(parents=True, exist_ok=True)
    manifest = args.root / 'source.json.part'
    manifest.write_text(json.dumps({'url': REPO, 'revision': REVISION, 'files': files}, indent=2) + '\n')
    manifest.replace(manifest.with_suffix(''))
    with ThreadPoolExecutor(max_workers=args.jobs) as workers:
        list(workers.map(lambda file: download(args.root / file['path'], file), files))


if __name__ == '__main__':
    main()
