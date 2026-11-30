"""Write audited motion arrays and half-open valid intervals."""

import hashlib
from pathlib import Path
import tempfile

import numpy as np


def spans(mask, min_frames=2):
    changes = np.flatnonzero(np.diff(np.r_[False, mask, False]))
    return [[int(a), int(b)] for a, b in changes.reshape(-1, 2) if b-a >= min_frames]


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def verify_md5(path, expected):
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "md5").hexdigest() != expected:
            raise ValueError(f"Official source MD5 mismatch: {path}")
    return sha256(path)


def write_pose(destination, **fields):
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=destination.parent, suffix=".part", delete=False) as stream:
        temporary = Path(stream.name)
        try:
            np.savez_compressed(stream, **fields)
            stream.flush()
            digest = sha256(temporary)
            temporary.replace(destination)
            return digest
        finally:
            temporary.unlink(missing_ok=True)
