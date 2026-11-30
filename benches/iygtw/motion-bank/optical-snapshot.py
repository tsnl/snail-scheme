"""Publish an inventory of optical sessions that have finished their source checks."""
import argparse
import json
import os
from pathlib import Path
import tempfile

def snapshot(root):
    seen = set()
    sessions = sorted((root/'actions').glob('*/*/*/screen.json'))
    with tempfile.NamedTemporaryFile(dir=root,mode='w',suffix='.part',delete=False) as output:
        for screen in sessions:
            for row in json.loads(screen.read_bytes()):
                if row['pose_sha256'] in seen:
                    row=dict(row,quality_status='duplicate',duration_s=0.)
                seen.add(row['pose_sha256'])
                output.write(json.dumps(row,separators=(',',':'))+'\n')
        output.flush()
        os.fsync(output.fileno())
    Path(output.name).replace(root/'inventory.partial.jsonl')
    print(f'{len(sessions)} completed sessions; {len(seen)} distinct solved tracks.')

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path)
    snapshot(parser.parse_args().root)
