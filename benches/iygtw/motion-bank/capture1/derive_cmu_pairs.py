#!/usr/bin/env python3
"""Derive conservative paired-subject mappings from native AMC frame counts."""
import json, sys, zipfile
PAIRS=[(18,19,"human interaction and communication"),(20,21,"at play / formations"),(22,23,"human interaction"),(33,34,"throw and catch football")]
def frames(z,s,t):
    p=f"all_asfamc/subjects/{s}/{s}_{t:02d}.amc"; text=z.read(p).decode("ascii")
    return sum(1 for l in text.splitlines() if l and l[0].isdigit() and l.split()[0].isdigit())
def main(archive,out):
 rows=[]
 with zipfile.ZipFile(archive) as z:
  for a,b,description in PAIRS:
   takes=[]
   for t in range(1,100):
    try: fa,fb=frames(z,a,t),frames(z,b,t)
    except KeyError: continue
    takes.append({"take":t,"subject_a_frames":fa,"subject_b_frames":fb,"matching_frame_count":fa==fb,"duration_s_at_120hz":round(fa/120,6) if fa==fb else None})
   rows.append({"pair_id":f"cmu/{a}+{b}","subject_a":a,"subject_b":b,"description":description,"takes":takes,"wall_clock_overlap":"probable for matching take/frame counts; ASF/AMC bulk files do not carry a shared clock identifier","uncertainty":"same frame count establishes a conservative pairing candidate, not proof of camera-time synchronization","subject_group_split_note":"subject IDs are native performer/session groups; do not confuse with inventory subject-%-5 split bins"})
 with open(out,"w") as f:
  for r in rows:f.write(json.dumps(r,sort_keys=True)+"\n")
if __name__=='__main__':main(sys.argv[1],sys.argv[2])
