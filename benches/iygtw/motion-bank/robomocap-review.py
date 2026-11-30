"""Inspect valid optical intervals and tails using fixed ground coordinates."""
import argparse
import json
from pathlib import Path

import numpy as np
from pose_review import pose_sheet, sample_window


def examples(root):
    # The primary actor's world skeleton and valid intervals already exist when
    # this runs. Center the review window on a correction or transition.
    cases = [("DR01","forward lean and catch"),("DR03","sideways catch protocol"),
             ("DR08","floor obstacle protocol"),("DR11","slippery floor protocol")]
    samples=[]
    for primitive,label in cases:
        scene=root/"actions"/"dynamic_recovery"/primitive/"session_001"
        metadata=json.loads((scene/"screen.json").read_bytes())[0]
        with np.load(root/metadata["file"],allow_pickle=False) as z:
            p=z["positions_m"]; names=z["joint_names"].tolist()
            # Pick the most rapid change in horizontal pelvis velocity over 1/6 s
            # inside a valid interval. This index is a review cue, not an impact label.
            options=[]
            for a,b in metadata["valid_spans"]:
                window=p[a:b:10,0,:2]
                if len(window)<5: continue
                shift=np.linalg.norm(np.diff(window,2,axis=0),axis=1)
                j=int(np.argmax(shift))
                options.append((float(shift[j]),a,b,a+(j+1)*10))
            _,a,b,center=max(options)
            idx=sample_window(a,b,center,120,1.5)
            samples.append((primitive+"   "+label,p[idx],z["parents"],names,z["t"][idx]))
    return samples


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("dataset",type=Path)
    root=cli.parse_args().dataset
    pose_sheet(root/"recovery-review.png",examples(root))
