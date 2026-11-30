"""Read local curation inventories. Native files are decoded only when a clip is opened."""
import csv
import hashlib
import json
import sqlite3
from pathlib import Path

# A source can be searched before its motions qualify for a training release.
SOURCES = {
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

def rows(path):
    with path.open() as stream:
        for line in stream:
            if line.strip():
                yield json.loads(line)

def items(bank, key, path):
    if key == 'kimodo' and path.is_file():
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

def build(bank):
    db = sqlite3.connect(':memory:', check_same_thread=False)
    db.execute('create table clips(id text primary key, source text, family text, status text, title text, native text, seconds real, rank integer, raw text, tags text, collection text)')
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
                db.execute('insert or ignore into clips values (?,?,?,?,?,?,?,?,?,?,?)',
                           (row_id,key,family,raw.get('quality_status','unreviewed'),str(name),native,
                            float(raw['duration_s']),rank,json.dumps(raw,separators=(',',':')),tags,collection))
            add(uid,r,'catalog')
            source_key = 'deepdance' if key=='deep' else key
            choice = selected.get(source_key+'/'+(r['plan'] if key=='kimodo' else native))
            if choice and (key!='kimodo' or choice['asset'].endswith('/'+r['asset'])):
                variant=dict(r,valid_spans=choice['spans'],duration_s=choice['seconds'],release_split=choice['split'])
                add(uid+'-release',variant,'release')
    db.execute('create index order_clips on clips(rank,id)')
    db.commit()
    return db

def search(db, args):
    query,source,family,status,collection,page = args
    terms, params = [], []
    for col, val in [('source',source), ('family',family), ('status',status), ('collection',collection or 'catalog')]:
        if val:
            terms.append(col+'=?')
            params.append(val)
    for word in query.casefold().split()[:12]:
        terms.append("instr(lower(title || ' ' || family || ' ' || native || ' ' || source || ' ' || tags), ?) > 0")
        params.append(word)
    where = ' where '+' and '.join(terms) if terms else ''
    count, seconds = db.execute('select count(*), coalesce(sum(seconds),0) from clips'+where,params).fetchone()
    page = max(0,min(int(page), max(0,(count-1)//PAGE)))
    result = db.execute('select id,source,family,title,seconds from clips'+where+' order by rank,id limit ? offset ?',params+[PAGE,page*PAGE])
    return dict(total=count, duration=f'{seconds/3600:,.2f} h listed', page=page, pages=(count+PAGE-1)//PAGE, rows=[
        dict(id=i,title=t,meta=f'{SOURCES[s][0]}  ·  {f}  ·  {d:.1f} s') for i,s,f,t,d in result])

def facets(db):
    def distinct(col):
        return [x for (x,) in db.execute('select distinct '+col+' from clips order by 1')]
    sources = sorted(distinct('source'),key=lambda s:SOURCES[s][0].lower())
    n = db.execute("select count(*) from clips where collection='catalog'").fetchone()[0]
    release = db.execute("select count(*) from clips where collection='release'").fetchone()[0]
    return dict(release=release,sources=[dict(label=SOURCES[k][0],value=k) for k in sources], families=distinct('family'),
                statuses=distinct('status'), count=f'{n:,}', sourceCount=len(sources))
