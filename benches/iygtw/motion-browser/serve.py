"""Serve the compiled Snail Scheme app and a read-only loopback motion API."""
import argparse
import json
import mimetypes
import os
import threading
import time
import traceback
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit, parse_qs
import catalog
import motion
import policy
import shutil

def info(key, row, name):
    source, _, license_, basis = catalog.SOURCES[key]
    source = row.get('source_dataset',source)
    basis = row.get('native_pose_stage',basis)
    tags = row.get('observed_labels') or row.get('labels') or []
    fields = [('Source', source),('Clip ID',row['clip_id']),('Movement',row.get('family','')),
              ('Sample rate',f"{row['fps']:g} Hz"),('Review status',row.get('quality_status','candidate')),
              ('Evidence', row.get('evidence_note') or row.get('evidence') or basis),('License',row.get('license') or license_)]
    fields.append(('Shared format','MOT1 · right-handed Y-up · metres · native sample rate'))
    if row.get('fit'): fields.append(('Body-model fit',row['fit']))
    if row.get('use'): fields.append(('Permitted use',row['use']))
    intervals = catalog.spans(row)
    fields.append(('Source frames',f'{intervals[0][0]}–{intervals[-1][1]-1} · {len(intervals)} valid interval'+('s' if len(intervals)!=1 else '')))
    if row.get('release_split'): fields.append(('Game release split',row['release_split']))
    for metric, label in [('support_slide_max_s','Longest support slide (s)'),('air_max_s','Longest flight (s)'),
                          ('contact_drift_peak_m','Peak contact drift (m)')]:
        val = row.get('metrics',{}).get(metric)
        if val is not None: fields.append((label,f'{val:.3f}'))
    if tags: fields.append(('Observed labels',', '.join(tags)))
    if row.get('quality_flags'): fields.append(('Review flags',', '.join(row['quality_flags'])))
    for k,v in [('force_peak_N','Peak contact force (N)'),('force_peak_frame','Peak force frame'),
                ('max_contact_drift_m','Max contact drift (m)'),('split','Source split')]:
        if k in row: fields.append((v,str(row[k])))
    event_time, event_name = -1, ''
    event = row.get('force_peak_frame')
    if event is not None:
        elapsed = 0
        for a,b in intervals:
            if a<=event<b:
                event_time, event_name = (elapsed+event-a)/row['fps'], 'Jump to peak force'
                break
            elapsed += b-a
    return dict(title=name,eventTime=event_time,eventName=event_name,fields=[dict(label=k,value=str(v)) for k,v in fields],
                duration=float(row['duration_s']),fps=row['fps'],source=source,family=catalog.title(row['family']),
                basis=basis, native=row['clip_id'])

class Atlas:
    def __init__(self, store):
        self.store = Path(store).resolve()
        self.inventory, self.paths = {}, {}
        self.signature = None
        self.refresh()

    def refresh(self):
        index = self.store/catalog.INDEX
        try:
            stat = index.stat()
            signature = stat.st_ino,stat.st_mtime_ns
        except FileNotFoundError:
            signature = None
        if signature != self.signature:
            inventory = catalog.read_index(index) if signature is not None else {}
            paths = {uid:str(motion.path_for(self.store,e)) for uid,e in inventory.items()}
        else:
            inventory, paths = self.inventory, self.paths
        # Writers rename complete files into place. Ignore their temporary files.
        published = {os.path.join(directory,name) for directory,_,files in os.walk(self.store)
                     for name in files if name.endswith('.motion')}
        ready = {uid:e for uid,e in inventory.items() if paths[uid] in published}
        options = catalog.facets(ready)
        options['inventoryCount'] = f'{sum(e.scope=="catalog" for e in inventory.values()):,}'
        self.inventory, self.paths, self.signature = inventory, paths, signature
        self.db, self.options = ready, options

    def watch(self):
        while True:
            time.sleep(90)
            try:
                self.refresh()
            except Exception:
                traceback.print_exc()

    def row(self, uid):
        entry = self.inventory[uid]
        motion.prepared_path(self.store,entry)
        return entry.source,json.loads(entry.raw),entry.title

    def file(self, uid):
        return motion.prepared_path(self.store,self.inventory[uid])

    def motion(self, uid, page):
        return motion.packet(motion.read(self.file(uid)),page)


class Server(SimpleHTTPRequestHandler):
    def respond(self, status, data, mime):
        self.send_response(status)
        self.send_header('Content-Type',mime)
        self.send_header('Content-Length',str(len(data)))
        self.send_header('Cache-Control','no-store')
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        if self.path not in ('/api/search','/api/policy'): return self.send_error(404)
        try:
            n = int(self.headers.get('Content-Length',0))
            if not 0<n<16384: raise ValueError('Invalid query size')
            args = json.loads(self.rfile.read(n))
            if self.path=='/api/policy':
                try:
                    if not isinstance(args,list) or len(args)!=4:
                        raise ValueError('Expected clip, controller, reference and start time.')
                    uid,mode,ref,at = args
                    token = self.server.policy.start(self.server.atlas.file(uid),mode,ref,at)
                    answer = dict(state='running',token=token)
                except (KeyError,ValueError,FileNotFoundError) as exc:
                    answer = dict(state='error',message=str(exc))
                return self.respond(200,json.dumps(answer).encode(),'application/json')
            if not isinstance(args,list) or len(args)!=6: raise ValueError('Expected filter fields')
            answer = catalog.search(self.server.atlas.db,args)
            self.respond(200,json.dumps(answer).encode(),'application/json')
        except (ValueError,TypeError):
            self.send_error(400)

    def do_GET(self):
        url = urlsplit(self.path)
        path = url.path
        if not path.startswith('/api/'):
            relative = path.lstrip('/') or 'index.html'
            target = (self.server.static/relative).resolve()
            if not target.is_relative_to(self.server.static.resolve()) or not target.is_file(): return self.send_error(404)
            self.respond(200,target.read_bytes(),mimetypes.guess_type(target.name)[0] or 'application/octet-stream')
            return
        try:
            atlas = self.server.atlas
            if path=='/api/facets': result = atlas.options
            elif path.startswith('/api/detail/'):
                key,row,name = atlas.row(path.split('/')[-1])
                result = dict(info(key,row,name),benchmark=key=='amass_walk',policy=self.server.policy.available)
            elif path.startswith('/api/policy/'):
                route = path.split('/')
                result,pose = self.server.policy.result(route[3])
                if route[4:]==['pose'] and pose is not None:
                    return self.respond(200,pose,'application/octet-stream')
                if route[4:]:
                    return self.send_error(404)
            elif path.startswith('/api/motion/'):
                uid = path.split('/')[-1]
                with atlas.file(uid).open('rb') as stream:
                    self.send_response(200)
                    self.send_header('Content-Type','application/octet-stream')
                    self.send_header('Content-Disposition',f'attachment; filename="{uid}.motion"')
                    self.send_header('Content-Length',str(os.fstat(stream.fileno()).st_size))
                    self.end_headers()
                    shutil.copyfileobj(stream,self.wfile)
                return
            elif path.startswith('/api/pose/'):
                blob = atlas.motion(path.split('/')[-1],int(parse_qs(url.query).get('page',['0'])[0]))
                return self.respond(200,blob,'application/octet-stream')
            else: return self.send_error(404)
            self.respond(200,json.dumps(result).encode(),'application/json')
        except KeyError:
            self.send_error(404)
        except FileNotFoundError:
            self.respond(409,b'This motion is awaiting bulk preparation.','text/plain')
        except Exception as error:
            traceback.print_exc()
            self.respond(422,str(error).encode(),'text/plain')

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dataset',type=Path,default=Path('/mnt/Data/Datasets/iygtw'))
    parser.add_argument('--recipes',help=argparse.SUPPRESS)  # Accepted by older launch scripts.
    parser.add_argument('--store',type=Path,help='Normalized clips (default: DATASET/normalized-v1)')
    parser.add_argument('--static',type=Path,required=True)
    parser.add_argument('--port',type=int,default=8796)
    parser.add_argument('--policy-program',type=Path,default=Path('build/benches/iygtw/closed-loop-walk/main.mjs'))
    parser.add_argument('--checkpoint',type=Path,help='Trained Snail motor flow (default: AMASS seed 1941, stage 4)')
    parser.add_argument('--node',default='node')
    args = parser.parse_args()
    if not (args.static/'index.html').is_file():
        parser.error('Supply the built browser directory')
    server = ThreadingHTTPServer(('127.0.0.1',args.port),Server)
    server.static = args.static.absolute()
    checkpoint = args.checkpoint or args.dataset/'research-only/amass/closed-loop-long-flow-1941/flow-4.bin'
    server.policy = policy.PolicyRuns(args.dataset,args.policy_program.resolve(),checkpoint.resolve(),args.node)
    server.atlas = Atlas(args.store or args.dataset.resolve()/'normalized-v1')
    threading.Thread(target=server.atlas.watch,daemon=True).start()
    print(f'Listening on http://127.0.0.1:{args.port}/',flush=True)
    server.serve_forever()

if __name__=='__main__':
    main()
