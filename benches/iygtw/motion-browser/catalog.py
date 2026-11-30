"""Read the local curation inventories shared by the bulk converter and Atlas."""
import csv
import hashlib
import json
import mmap
import os
import struct
from contextlib import contextmanager
from tempfile import TemporaryDirectory
from typing import NamedTuple

import amass_sources
from pathlib import Path

# A source can be searched before its motions qualify for a training release.
SOURCES = {
    'bandai': ('Bandai Namco walking','../research-only/bandai/inventory.jsonl','CC BY-NC 4.0 · research only','Native six-channel body capture'),
    'kimodo_wide': ('Kimodo trajectory runs','../project-references/kimodo_wide/inventory.jsonl','NVIDIA Open Model','Generated 17-site trajectory and conditioning path'),
    'motionbricks_wide': ('MotionBricks trajectories','../project-references/motionbricks_wide/inventory.jsonl','NVIDIA Open Model','Generated 17-site trajectory and conditioning path'),
    'motionbricks_rejected': ('MotionBricks rejected runs','../project-references/motionbricks_rejected/inventory.jsonl','NVIDIA Open Model · diagnostic only','Rejected joint basis from the original experiment'),
    'kimodo_runs': ('Kimodo early runs','../project-references/kimodo_runs/inventory.jsonl','NVIDIA Open Model','Full-body generations with pinned source receipts'),
    'amass': ('AMASS fits', '../research-only/amass/extraction.md', 'AMASS collection agreement · research only', 'Body rotations fitted to capture, shown on a generic 22-joint rig'),
    'amass_walk': ('AMASS walking references','../research-only/amass/official-walk-v1/manifest.json','AMASS collection agreement · research only','Native interval used by the screened planar walking benchmark'),
    'directed_pilot': ('Kimodo source-conditioned pilot','directed/pilot','NVIDIA Open Model · Sprong parent CC BY 4.0','Directed generation with a recorded parent and seed'),
    'amass_example': ('AMASS author examples', '../research-only/amass/author-examples', 'AMASS · research only', 'Published body parameters on a generic 22-joint rig'),
    'kimodo_pilot': ('Kimodo flow pilot', '../kimodo/flow-pilot-v1', 'NVIDIA Open Model', 'Generated SOMA77 joints and orientations'),
    'sprong': ('SprongMotion', 'sprong/inventory.jsonl', 'CC BY 4.0', 'Generated caption and pose measurements'),
    'kimodo': ('Kimodo', '../kimodo/fullbody-paths-v1/review/candidates.csv', 'NVIDIA Open Model', 'Directed generation and foot-contact measurements'),
    'directed': ('Kimodo source-conditioned', 'directed/candidate-inventory.jsonl', 'NVIDIA Open Model · Sprong parent CC BY 4.0', 'Sparse parent anchors, measured pose and inferred toe contact'),
    'robo_active': ('RoboMoCap active intervals', 'robomocap/unlabelled/inventory.jsonl', 'CC BY 4.0', 'Measured activity in unannotated optical intervals'),
    'style': ('100STYLE', '100style/inventory.jsonl', 'CC BY 4.0', 'Performer style and source frame cuts'),
    'impact': ('DeCIMo', 'perturbations/inventory.jsonl', 'CC BY 4.0', 'Optical body and pole markers with synchronized contact force'),
    'robo': ('RoboMoCap', 'robomocap/inventory.jsonl', 'CC BY 4.0', 'Optical capture and source instruction'),
    'bio': ('Biomechanics', 'biomechanics/inventory.jsonl', 'CC BY 4.0', 'Fitted joint centres from optical measurements'),
    'mosaic': ('MOSAIC', 'supplement/mosaic/inventory.jsonl', 'CDLA Permissive 2.0', 'Inertial capture on a generic preview skeleton'),
    'accad': ('ACCAD', 'supplement/accad/inventory.jsonl', 'CC BY 3.0', 'Captured BVH and source take name'),
    'mpi': ('MPI EMBM', 'supplement/mpi-embm/inventory.jsonl', 'CC BY 4.0', 'Seated performance and source label'),
    'aist': ('AIST++', 'supplement/aistplusplus/inventory.jsonl', 'CC BY 4.0', 'Multi-view reconstruction on a generic preview skeleton'),
    'deep': ('DeepDance', 'supplement/deepdance/inventory.jsonl', 'CC BY 4.0', 'Body landmarks estimated from optical marker groups'),
    'hold': ('HOLD', 'gameplay-capture/hold_inventory_all_original.jsonl', 'CC BY 4.0', 'Capture protocol and postprocessed BVH'),
    'cmu': ('CMU', 'gameplay-capture/cmu_bulk_inventory.jsonl', 'CMU use terms · no direct data resale', 'ASF/AMC capture and subject-group label'),
}
FEATURED = ['sprong/k704949_00', 'cmu/cmu/16_03', 'impact/S0_NI/PH0_1/PH0_1', 'cmu/cmu/140_04',
            'sprong/k404776_00', 'cmu/cmu/82_15', 'style/Neutral_FW', 'sprong/k010318_15']
PAGE = 8
INDEX = 'clips.rows'

def rows(path):
    with path.open() as stream:
        for line in stream:
            if line.strip():
                yield json.loads(line)

def items(bank, key, path):
    if key == 'amass':
        yield from amass_sources.motions(bank)
    elif key=='amass_walk':
        yield from amass_sources.walking_panel(bank)
    elif key=='directed_pilot':
        for receipt in sorted(path.glob('*/*.json')):
            r=json.loads(receipt.read_bytes())
            if r.get('asset') and (path.parent/r['asset']).is_file():
                yield dict(r,clip_id=r['asset'],parent_clip=r['clip_id'])
    elif key in ('amass_example','kimodo_pilot'):
        yield from amass_sources.loose_samples(path, key)
    elif key == 'kimodo' and path.is_file():
        with path.open() as stream:
            for r in csv.DictReader(stream):
                yield dict(r, clip_id=r['file'], frames=int(r['frames']), fps=30, duration_s=int(r['frames'])/30,
                           asset=r['file'], quality_status='candidate')
    elif key == 'directed' and path.is_file():
        for r in rows(path):
            flags = []
            for flag in r.get('tracking_flags', []):
                label = flag['code']
                if 'start_frame' in flag:
                    last = flag['end_frame_inclusive'] if 'end_frame_inclusive' in flag else flag['end_frame_exclusive'] - 1
                    label = f"{flag['side']} {label} (frames {flag['start_frame']}–{last})"
                flags.append(label)
            yield dict(r, quality_status='tracking ' + r['tracking_status'],
                       quality_flags=[*r.get('quality_flags', []), *flags])
    elif path.is_file():
        yield from rows(path)
    elif key == 'robo_active' and (path.parent.parent/'unlabelled-preview/inventory.jsonl').is_file():
        yield from rows(path.parent.parent/'unlabelled-preview/inventory.jsonl')
    elif key == 'robo':
        for screen in sorted((bank/'robomocap/actions').glob('*/*/*/screen.json')):
            yield from json.loads(screen.read_bytes())

def spans(r):
    if 'valid_spans' in r:
        return r['valid_spans']
    start = r.get('start_frame', r.get('frame_start', 0))
    return [[start, r.get('end_frame_exclusive', r.get('frame_end_exclusive', r.get('end_frame', start + int(r.get('frames', 0)))))]]

def title(text):
    return ' '.join(str(text).replace('_', ' ').replace('-', ' ').split()).capitalize()

def release_path(bank):
    return bank/'releases/game-v1/manifest.jsonl'

class Entry(NamedTuple):
    uid: str
    source: str
    family: str
    status: str
    title: str
    seconds: float
    rank: int
    raw: str
    terms: str
    scope: str
    whole_release: bool


def ranked(entries):
    return {e.uid:e for e in sorted(entries,key=lambda e:(e.rank,e.uid))}


def write_index(path, clips):
    # ROW1 is the training row layout: count, absolute row offsets and an end
    # offset. Ordering by ID lets a single-clip lookup read just log2(n) rows.
    with TemporaryDirectory(dir=path.parent) as staging:
        tmp = Path(staging)/INDEX
        with tmp.open('wb') as stream:
            stream.seek(8+8*(len(clips)+1))
            offsets = []
            for uid in sorted(clips):
                offsets.append(stream.tell())
                stream.write(json.dumps(clips[uid],separators=(',',':')).encode())
            offsets.append(stream.tell())
            stream.seek(0)
            stream.write(struct.pack('<4sI',b'ROW1',len(clips)))
            stream.write(struct.pack(f'<{len(offsets)}Q',*offsets))
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp,path)


@contextmanager
def open_index(path):
    with path.open('rb') as stream, mmap.mmap(stream.fileno(),0,access=mmap.ACCESS_READ) as table:
        if len(table)<16:
            raise ValueError('incomplete clip index')
        magic,n = struct.unpack_from('<4sI',table)
        start = 8+8*(n+1)
        if (magic!=b'ROW1' or start>len(table) or struct.unpack_from('<Q',table,8)[0]!=start
                or struct.unpack_from('<Q',table,start-8)[0]!=len(table)):
            raise ValueError('invalid clip index offsets')
        yield table,n


def index_entry(table, n, i):
    start,end = struct.unpack_from('<QQ',table,8+8*i)
    if not 8+8*(n+1)<=start<end<=len(table):
        raise ValueError('invalid clip row')
    return Entry(*json.loads(table[start:end]))


def read_index(path):
    with open_index(path) as (table,n):
        return ranked(index_entry(table,n,i) for i in range(n))


def lookup(path, uid):
    with open_index(path) as (table,n):
        lo,hi = 0,n
        while lo<hi:
            mid = (lo+hi)//2
            entry = index_entry(table,n,mid)
            if entry.uid==uid:
                return entry
            if entry.uid<uid:
                lo = mid+1
            else:
                hi = mid
        return None


def build(bank):
    clips = {}
    captions = bank/'sprong/captions.jsonl'
    descriptions = {r['clip_id']:r['caption'] for r in rows(captions)} if captions.is_file() else {}
    cases_path = bank/'gameplay-capture/gameplay_challenge.jsonl'
    cases = {r['clip_id']:r for r in rows(cases_path)} if cases_path.is_file() else {}
    release = release_path(bank)
    selected = {r['id']:r for r in rows(release)} if release.is_file() else {}
    for key, (_, relative, _, _) in SOURCES.items():
        for r in items(bank,key,bank/relative):
            native = r['clip_id']
            if not r.get('fps') or not spans(r) or not r.get('duration_s') or r.get('performer_slot','skeleton') != 'skeleton':
                continue
            family = title(r.get('family') or r.get('label') or 'Movement')
            name = descriptions.get(native) or r.get('caption') or r.get('instruction') or r.get('source_prompt') or r.get('label') or r.get('style') or family
            if key in ('kimodo_wide','kimodo_runs','motionbricks_wide','motionbricks_rejected','bandai'):
                name = family+' · '+native
            if key=='impact': name = native.split('/')[0]+' · shoulder perturbation · '+str(round(r['force_peak_N']))+' N'
            if key=='cmu' and native in cases:
                case=cases[native]
                name = case['description']
                r=dict(r,label=case['label'],evidence_note=case.get('audited_conclusion',case.get('observed_motion',case['description'])))
                family=title(case['label'])
            if key=='bio': name = str(r.get('study',''))+' · '+family
            if key == 'style': name = r['style'] + ' · ' + family.lower()
            if key == 'kimodo': name = r['plan'].replace('/',' · ')
            uid = hashlib.sha256((key+'/'+native).encode()).hexdigest()[:24]
            address = key+'/'+native
            rank = FEATURED.index(address) if address in FEATURED else 10 + int(uid[:7],16)
            tags = ' '.join([*r.get('observed_labels',[]), *r.get('quality_flags',[]), *r.get('labels',[]), str(r.get('study',''))])
            def add(row_id, raw, collection):
                if row_id in clips:
                    return
                terms = ' '.join((str(name),family,native,key,tags)).casefold()
                clips[row_id] = Entry(row_id,key,family,raw.get('quality_status','unreviewed'),
                                      str(name),float(raw['duration_s']),rank,
                                      json.dumps(raw,separators=(',',':')),terms,collection,raw.get('whole_take_in_release',False))
            source_key = 'deepdance' if key=='deep' else key
            choice = selected.get(source_key+'/'+(r['plan'] if key=='kimodo' else native))
            if choice and (key!='kimodo' or choice['asset'].endswith('/'+r['asset'])):
                variant=dict(r,valid_spans=choice['spans'],duration_s=choice['seconds'],release_split=choice['split'])
                if spans(r)==choice['spans']:
                    variant['whole_take_in_release'] = True
                    r = variant
                add(uid+'-release',variant,'release')
            add(uid,r,'catalog')
    return ranked(clips.values())


def search(clips, args):
    query, source, family, status, collection, page = args
    words = query.casefold().split()[:12]
    scope = collection or 'catalog'
    found = [e for e in clips.values() if e.scope == scope and (not source or e.source == source)
             and (not family or e.family == family) and (not status or e.status == status)
             and all(word in e.terms for word in words)]
    count = len(found)
    page = max(0,min(int(page), max(0,(count-1)//PAGE)))
    return dict(total=count,duration=f'{sum(e.seconds for e in found)/3600:,.2f} h listed',
                page=page,pages=(count+PAGE-1)//PAGE,rows=[
                    dict(id=e.uid,title=e.title,meta=f'{SOURCES[e.source][0]}  ·  {e.family}  ·  {e.seconds:.1f} s')
                    for e in found[page*PAGE:(page+1)*PAGE]])


def facets(clips):
    entries = clips.values()
    sources = sorted({e.source for e in entries},key=lambda s:SOURCES[s][0].casefold())
    n = sum(e.scope=='catalog' for e in entries)
    return dict(release=len(clips)-n,sources=[dict(label=SOURCES[k][0],value=k) for k in sources],
                families=sorted({e.family for e in entries}),statuses=sorted({e.status for e in entries}),
                count=f'{n:,}',sourceCount=len(sources))


def stamp(bank):
    assets = [bank/v[1] for k,v in SOURCES.items() if k!='amass'] + [release_path(bank),*amass_sources.receipts(bank)]
    assets += sorted((bank/'robomocap/actions').glob('*/*/*/screen.json'))
    assets += sorted((bank/'directed/pilot').glob('*/*.json'))
    assets.append(bank/'robomocap/unlabelled-preview/inventory.jsonl')
    return tuple((p.stat().st_size,p.stat().st_mtime_ns) if p.exists() else None for p in assets)
