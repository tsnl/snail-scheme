"""Import checksum-pinned RoboMoCap optical solves at their native 120 Hz.

Fetch pose, annotation and split files; keep a small set of raw object tracks
for contact review. The publication's valid intervals and frame-validity mask
both constrain the time offered to the training manifest.
"""
import argparse
import concurrent.futures
import csv
import fcntl
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

import numpy as np


REPO = "BitRobot/robomocap"
REV = "20adb80c474c163fe451b5c4f994b665b3234024"
BASE = f"https://huggingface.co/datasets/{REPO}/resolve/{REV}/"
API = f"https://huggingface.co/api/datasets/{REPO}/paths-info/{REV}"
BUDGET = 57_000_000_000
HEADERS = ("metadata/session_map.csv", "metadata/primitives.json", "metadata/sessions.parquet",
           "README.md", "metadata/splits/train.txt", "metadata/splits/val.txt", "metadata/splits/test.txt")


def publish(path, data):
    tmp = path.with_suffix(path.suffix+".part")
    tmp.write_text(json.dumps(data, separators=(",", ":"), allow_nan=False)+"\n")
    tmp.replace(path)


def retry(operation):
    for i in range(7):
        try:
            return operation()
        except (HTTPError, URLError, TimeoutError, ConnectionError, OSError) as err:
            if isinstance(err, HTTPError) and err.code not in (408, 429, 500, 502, 503, 504):
                raise
            if i == 6:
                raise
            delay = int(err.headers.get("Retry-After") or 0) if isinstance(err, HTTPError) else 0
            time.sleep(max(delay, min(40, 2**i)))


def info(paths):
    query = Request(API, data=json.dumps({"paths": paths, "expand": False}).encode(),
                    headers={"Content-Type": "application/json"})
    def read():
        with urlopen(query, timeout=30) as response:
            return json.load(response)
    return [dict(path=r["path"], size=r["size"], sha256=r.get("lfs", {}).get("oid"),
                 git_sha1=r["oid"]) for r in retry(read) if r["type"] == "file"]


def digest(path, spec):
    hasher = hashlib.sha256() if spec["sha256"] else hashlib.sha1(f"blob {spec['size']}\0".encode())
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def fetch(root, spec):
    source = PurePosixPath(spec["path"])
    if source.is_absolute() or ".." in source.parts:
        raise ValueError(f"invalid source path {source}")
    dst = root/source
    expected = spec["sha256"] or spec["git_sha1"]
    if dst.is_file() and dst.stat().st_size == spec["size"] and digest(dst, spec) == expected:
        return dst
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_suffix(dst.suffix+".part")
    def download():
        with urlopen(BASE+spec["path"], timeout=60) as response, tmp.open("wb") as out:
            size = 0
            for chunk in iter(lambda: response.read(1 << 20), b""):
                size += len(chunk)
                if size > spec["size"]:
                    raise ValueError(f"overlong response for {source}")
                out.write(chunk)
        if size != spec["size"] or digest(tmp, spec) != expected:
            raise OSError(f"checksum or size mismatch at {source}")
        tmp.replace(dst)
    retry(download)
    return dst


def catalog(root, sessions):
    header = root/"file-catalog.json"
    if header.exists():
        data = json.loads(header.read_bytes())
        if data["revision"] != REV:
            raise ValueError("source revision changed")
        return data["files"]
    files = {}
    for i in range(0, len(sessions), 48):
        paths = []
        for s in sessions[i:i+48]:
            paths.extend(s+"/"+f for f in ("motions/skeleton.npz", "annotations.json"))
            if "/human_human_" in s:
                paths.append(s+"/motions/skeleton_body1.npz")
            # Preserve measured object tracks on a review panel spanning action
            # types, and on recovery recordings where the protocol perturbs a prop.
            if s.endswith(("session_001", "session_002")) or "/dynamic_recovery/" in s:
                paths.append(s+"/raw/mocap/Tracker0.csv")
        for f in info(paths):
            session = "/".join(f["path"].split("/")[:4])
            files.setdefault(session, []).append(f)
    if sum(f["size"] for fs in files.values() for f in fs) > BUDGET - 100_000_000:
        raise ValueError("source manifest exceeds the optical pool reservation")
    publish(header, dict(repo=REPO, revision=REV, files=files))
    return files


def intervals(mask):
    bounds = np.flatnonzero(np.diff(np.r_[False, mask, False]))
    return bounds.reshape(-1, 2)


def inspect(root, path, annotations, instruction, split, tracker):
    source = path.relative_to(root).as_posix()
    session = "/".join(source.split("/")[:4])
    with np.load(path, allow_pickle=False) as z:
        p, q, t = z["positions_m"], z["quaternions_xyzw"], z["t"]
        names = z["joint_names"].tolist()
        valid, rate = z["valid"].copy(), float(z["mocap_rate_hz"])
        if (len(t) < 2 or len(names) != len(set(names)) or p.shape != (len(t), len(names), 3)
                or q.shape != (*p.shape[:2], 4) or valid.shape != t.shape
                or not np.isfinite(t).all() or not (rate == 120 and np.all(np.diff(t)>0))):
            raise ValueError(f"invalid skeleton layout or timestamps at {source}")
        valid &= np.isfinite(p).all(axis=(1,2)) & np.isfinite(q).all(axis=(1,2))
        valid &= (np.abs(np.linalg.norm(q,axis=2)-1) < .02).all(axis=1)
        leg = np.linalg.norm(p[:, names.index("LeftUpLeg")]-p[:, names.index("LeftLeg")], axis=1)
        valid &= (leg > .12) & (leg < .8)
        # Split across tracking losses and implausible jumps. No interpolated
        # frames are created. Preserve the raw solve for independent review.
        bad_edge = (np.diff(t) > 1.6/rate) | (np.linalg.norm(np.diff(p,axis=0),axis=2).max(axis=1) > .35)
        valid[1:] &= ~(bad_edge & valid[:-1])
        performance = np.zeros(len(t), dtype=bool)
        for episode in annotations.get("episodes", []):
            lo, hi = episode.get("t_start"), episode.get("t_end")
            if episode.get("quality") == "valid" and lo is not None and hi is not None and hi > lo:
                performance[np.searchsorted(t, lo):np.searchsorted(t, hi)] = True
        mask = performance & valid
        spans = [(int(a), int(b)) for a,b in intervals(mask) if b-a >= int(rate/2)]
        seconds = sum(b-a for a,b in spans)/rate
        # A content hash also finds copied solves in distinct source packages.
        h = hashlib.sha256()
        h.update(p.tobytes()); h.update(q.tobytes())
        return dict(clip_id=source.removesuffix(".npz"), source=REPO, revision=REV, file=source,
                    family=instruction["family"], instruction=instruction["instruction"],
                    primitive=instruction["primitive"], split=split, valid_spans=spans, fps=rate,
                    frames=len(t), duration_s=seconds, recorded_s=len(t)/rate, pose_sha256=h.hexdigest(),
                    quality_status="accepted" if spans else "review", evidence="optical; instructed action",
                    object_track=tracker, annotation=f"{session}/annotations.json",
                    performer_slot=path.stem, coordinate_frame=str(z["frame"]))


def ingest(root, session, specs, instructions, splits):
    local = {f["path"]: fetch(root, f) for f in specs}
    annotation = local.get(session+"/annotations.json")
    annotations = json.loads(annotation.read_bytes()) if annotation else {}
    tracker = session+"/raw/mocap/Tracker0.csv"
    rows = [inspect(root, p, annotations, instructions[session.split("/")[2]], splits.get(session),
                    tracker if tracker in local else None)
            for f,p in local.items() if "/motions/skeleton" in f]
    publish(root/session/"screen.json", rows)
    return rows


def run(root, workers):
    for spec in info(list(HEADERS)):
        fetch(root, spec)
    with (root/HEADERS[0]).open() as f:
        sessions = [r["release_path"] for r in csv.DictReader(f)]
    instructions = {r["primitive"]: r for r in json.loads((root/HEADERS[1]).read_bytes())["primitives"]}
    splits = {line.strip().rstrip("/"): split for split in ("train","val","test")
              for line in (root/f"metadata/splits/{split}.txt").read_text().splitlines()}
    files = catalog(root, sessions)
    # Visit a take from each action before filling in its repetitions.
    sessions.sort(key=lambda s: (int(s.rsplit("_",1)[1]), "/dynamic_recovery/" not in s, s))
    total = sum(x["size"] for group in files.values() for x in group)
    print(f"{len(sessions)} sessions; {total:,} source bytes reserved", flush=True)
    done, seconds, errors = 0, 0., []
    def process(s):
        return ingest(root, s, files.get(s, []), instructions, splits)
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        queued = {pool.submit(process, s): s for s in sessions}
        for future in concurrent.futures.as_completed(queued):
            s = queued[future]
            try:
                rows = future.result()
                seconds += sum(r["duration_s"] for r in rows)
                done += 1
            except Exception as e:
                errors.append((s, repr(e))); print("skipped", s, repr(e), flush=True)
            if (done+len(errors)) % 50 == 0:
                print(f"sessions {done}/{len(sessions)}, errors {len(errors)}, screened {seconds/3600:.3f}h",
                      flush=True)
    publish(root/"errors.json", errors)
    seen = set()
    tmp = root/"inventory.jsonl.part"
    with tmp.open("w") as output:
        for s in sessions:
            if s in {a for a,_ in errors}:
                continue
            for row in json.loads((root/s/"screen.json").read_bytes()):
                if row["pose_sha256"] in seen:
                    row.update(quality_status="duplicate", duration_s=0.)
                seen.add(row["pose_sha256"])
                output.write(json.dumps(row,separators=(",", ":"))+"\n")
    tmp.replace(root/"inventory.jsonl")
    print(f"published optical inventory; {len(errors)} unresolved sessions",flush=True)
    if errors:
        raise SystemExit(2)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("directory", type=Path)
    cli.add_argument("--workers", type=int, default=5, choices=range(1,9))
    args = cli.parse_args()
    args.directory.mkdir(parents=True,exist_ok=True)
    with (args.directory/"writer.lock").open("a+") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
        run(args.directory,args.workers)
