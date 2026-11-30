"""Download and record the authoritative small motion archives used in the supplement."""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
from zipfile import BadZipFile, ZipFile


AIST = 'https://github.com/google/aistplusplus_dataset/releases/download/v1.0/'
ACCAD = 'https://accad.osu.edu/sites/accad.osu.edu/files/'
SOURCES = {
    'aistplusplus': ('https://google.github.io/aistplusplus_dataset/factsfigures.html', 'CC-BY-4.0', [
        ('motions.zip', AIST+'motions.zip?download=1', 'sha256:ceff08766802705888701ae27771ddf28d9c0141043b8a12fc342a0cddd2ed1e'),
        ('ignore_list.txt', AIST+'ignore_list.txt?download=1', 'sha256:be44c54baa91a1aff18306da2f3fc44abd1adfbb32317ac9f9b1362685415339'),
        ('splits.zip', AIST+'splits.zip?download=1', 'sha256:38e2d47c81d245fdc0d65b3897b83db1693eea377edc13b30270e4928f4073ad'),
    ]),
    'mpi-embm': ('https://doi.org/10.6084/m9.figshare.1220428.v1', 'CC-BY-4.0', [
        ('bvh.zip', 'https://ndownloader.figshare.com/files/1763862', 'md5:fceb078bafc1a0002fb7b0a3a81e3079'),
    ]),
    'accad': ('https://accad.osu.edu/research/motion-lab/mocap-system-and-data', 'CC-BY-3.0', [
        (name, ACCAD+name, None) for name in ('Female1_bvh.zip', 'Male1_bvh.zip', 'Male2_bvh.zip',
                                              'walkdog_BVH.ZIP', 'handspring_BVH.ZIP', 'sprint_BVH.ZIP',
                                              'swagger_BVH.ZIP')
    ]),
    'deepdance': ('https://zenodo.org/records/7950401', 'CC-BY-4.0', [
        ('deep-dance-full.zip', 'https://zenodo.org/records/7950401/files/deep-dance-full.zip?download=1',
         'md5:519e0df60dc9c79651f5cca1234aaecd'),
    ]),
}


def file_digest(path, algorithm):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, algorithm).hexdigest()


def valid_file(path, digest):
    if not path.is_file():
        return False
    if digest:
        algorithm, expected = digest.split(':')
        return file_digest(path, algorithm) == expected
    try:
        with ZipFile(path) as archive:
            return bool(archive.namelist()) and archive.testzip() is None
    except BadZipFile:
        return False


def acquire(root, name, url, digest):
    path = root/name
    part = root/(name+'.part')
    if not valid_file(path, digest):
        if not valid_file(part, digest):
            subprocess.run(['curl', '-fLsS', '--retry', '1', '--connect-timeout', '20',
                            '--max-time', '1800', '-C', '-', url, '-o', str(part)], check=True)
        if not valid_file(part, digest):
            raise ValueError(f'Publisher checksum mismatch for {name}')
        if name.lower().endswith('.zip'):
            with ZipFile(part) as archive:
                failed = archive.testzip()
                if failed:
                    raise ValueError(f'CRC mismatch for {failed} in {name}')
        part.replace(path)
    return {'name': name, 'url': url, 'bytes': path.stat().st_size,
            'sha256': file_digest(path, 'sha256'), 'publisher_digest': digest}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', choices=SOURCES)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    provenance, license_name, assets = SOURCES[args.source]
    root = args.output/args.source
    root.mkdir(parents=True, exist_ok=True)
    files = []
    for name, url, digest in assets:
        files.append(acquire(root, name, url, digest))
        print(f'Verified {name}', flush=True)
    manifest = root/'source.json.part'
    manifest.write_text(json.dumps({'url': provenance, 'license': license_name, 'files': files}, indent=2) + '\n')
    manifest.replace(manifest.with_suffix(''))


if __name__ == '__main__':
    main()
