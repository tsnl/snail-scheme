"""Download and verify the native Parquet shards of the pinned release."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import subprocess
import time
from urllib.request import urlopen


REPO = "https://huggingface.co/datasets/SegerEnd/SprongMotion-100K"
REVISION = "dbcb825a6a0a80fa9b6bcd7fe14d04a0ef6bb05f"


def file_hash(path, file):
    if file.get("lfs"):
        with path.open("rb") as data:
            return hashlib.file_digest(data, "sha256").hexdigest()
    data = path.read_bytes()
    return hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()


def valid(path, file):
    expected = file['lfs']['oid'] if file.get('lfs') else file['oid']
    return (path.is_file() and path.stat().st_size == file['size']
            and file_hash(path, file) == expected)


def source_tree():
    api = REPO.replace('/datasets/', '/api/datasets/')
    with urlopen(f"{api}/tree/{REVISION}?recursive=true", timeout=30) as response:
        files = json.load(response)
    selected = [file for file in files if file['type'] == 'file' and (
        file['path'].startswith(('data/', 'skeleton/')) or file['path'] == 'README.md')]
    if sum(file['path'].endswith('.parquet') for file in selected) != 69:
        raise ValueError('Pinned revision must contain exactly 69 native Parquet files')
    return selected


def download(root, file):
    dest = root / file['path']
    dest.parent.mkdir(parents=True, exist_ok=True)
    if valid(dest, file):
        return
    part = dest.with_suffix(dest.suffix + '.part')
    for attempt in range(1, 5):
        if valid(part, file):
            part.replace(dest)
            print(f"Verified {file['path']} ({file['size']:,} bytes)", flush=True)
            return
        if part.exists() and part.stat().st_size >= file['size']:
            part.unlink()
        url = f"{REPO}/resolve/{REVISION}/{file['path']}?download=true"
        result = subprocess.run(['curl', '--fail', '--location', '--silent', '--show-error',
                                 '--connect-timeout', '20', '--speed-limit', '1024',
                                 '--speed-time', '60', '--max-time', '900', '--continue-at', '-',
                                 '--output', str(part), url], check=False)
        if result.returncode == 33:
            part.unlink(missing_ok=True)
        if result.returncode:
            time.sleep(attempt * 3)
    if valid(part, file):
        part.replace(dest)
        print(f"Verified {file['path']} ({file['size']:,} bytes)", flush=True)
        return
    raise RuntimeError(f"Download failed or checksum mismatched for {file['path']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('--jobs', type=int, choices=range(1, 5), default=3)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    manifest = args.output / 'source.json'
    files = source_tree() if not manifest.exists() else json.loads(manifest.read_text())['files']
    partial = manifest.with_suffix('.json.part')
    partial.write_text(json.dumps({'url': REPO, 'revision': REVISION, 'files': files}, indent=2) + '\n')
    partial.replace(manifest)
    with ThreadPoolExecutor(max_workers=args.jobs) as executor:
        list(executor.map(lambda file: download(args.output, file), files))


if __name__ == '__main__':
    main()
