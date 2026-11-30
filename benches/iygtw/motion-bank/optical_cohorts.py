"""Recover participant-disjoint cohort assignments from the publisher's session table."""
import collections
import hashlib

import pyarrow.parquet as pq


def participant_cohorts(root):
    table=pq.read_table(root/"metadata/sessions.parquet",columns=["release_path","participant","split"])
    rows=table.to_pylist()
    known=collections.defaultdict(set)
    for r in rows:
        if r["split"] in ("train","val","test"):known[r["participant"]].add(r["split"])
    if any(len(s)!=1 for s in known.values()):
        raise ValueError("source benchmark no longer partitions by performer")
    assignments={}
    for r in rows:
        actor=r["participant"]
        if not actor or actor not in known:continue
        cohort=next(iter(known[actor]))
        if r["split"]=="excluded" and cohort=="train":
            continue
        anonymous=hashlib.sha256(("robomocap/participant/"+actor).encode()).hexdigest()[:16]
        assignments[r["release_path"]]=(anonymous,cohort,r["split"])
    return assignments
