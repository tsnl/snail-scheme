"""Write one JSONL asset row per verified AddBiomechanics B3D file.

`nimblephysics.biomechanics.SubjectOnDisk` is the native trajectory loader.
The asset itself is never converted: a consumer can retain physical forces,
individual scaling, and the complete OpenSim solve rather than a lossy pose
export.  This small inventory intentionally never guesses frame boundaries;
the companion native-loader step must populate them from SubjectOnDisk.
"""
import hashlib
import json
from pathlib import Path
import re


ROOT = Path("/mnt/Data/Datasets/iygtw/motion-bank/biomechanics")
NATIVE = ROOT / "native"
SOURCE = "Stanford AddBiomechanics Dataset 1.0"
REVISION = "archive.simtk.org/addbiomechanics/addbiomechanics.zip; ETag 613ecc9321-631d01550d044"


def digest(path):
    with path.open("rb") as data:
        return hashlib.file_digest(data, "sha256").hexdigest()


def trial_names(path):
    # B3D stores UTF-8 trial names alongside its binary trajectory blocks.
    names = re.findall(rb"(?:run|walk|stair|jump)[A-Za-z0-9_]*", path.read_bytes(), re.I)
    return sorted({name.decode("ascii", "ignore") for name in names if len(name) > 3})


def family(asset):
    if "Hammer2013" in asset:
        return "running"
    if "Falisse" in asset:
        return "gait"
    if "Tiziana" in asset:
        return "gait"
    return "biomechanics"


def main():
    rows = []
    for path in sorted(NATIVE.rglob("*.b3d")):
        asset = path.relative_to(ROOT).as_posix()
        rows.append(dict(clip_id="addbiomechanics:" + asset.removesuffix(".b3d"),
                         source_dataset=SOURCE, source_revision=REVISION, asset=asset,
                         trial_locator={"b3d_trial_names": trial_names(path)},
                         fps=None, start_frame=None, end_frame_exclusive=None, valid_spans=None,
                         family=family(asset), split_group=path.parent.name,
                         quality_status="native-asset-index", pose_sha256=digest(path),
                         native_format="NimblePhysics B3D"))
    target = ROOT / "native-assets.jsonl"
    target.write_text("".join(json.dumps(row, separators=(",", ":")) + "\n" for row in rows))


if __name__ == "__main__":
    main()
