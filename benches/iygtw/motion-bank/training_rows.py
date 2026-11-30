"""Write the flow trainer's table of reference filenames, one row per training clip."""
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import struct
import tempfile


def ranked(rows):
    """Interleave performers so every prefix keeps the original pilot sampling order."""
    by_subject = defaultdict(list)
    for row in sorted(rows, key=lambda r: r["reference_sha256"]):
        by_subject[row["subject"]].append(row)
    return [group[i] for i in range(max(map(len, by_subject.values()), default=0))
            for _, group in sorted(by_subject.items()) if i < len(group)]


def training_bank(rows):
    return ranked(r for r in rows if r["status"] == "accepted" and r["split"] == "train")


def index_bytes(bank):
    if not bank:
        raise ValueError("empty training bank")
    payload = bytearray()
    start = 8 + 8 * (len(bank) + 1)
    offsets = [start]
    for row in bank:
        digest = row["reference_sha256"]
        if not re.fullmatch("[0-9a-f]{64}", digest):
            raise ValueError("invalid reference digest")
        payload.extend((digest+".bin").encode("utf-8"))
        offsets.append(start + len(payload))
    return struct.pack("<4sI", b"ROW1", len(bank)) + struct.pack(f"<{len(offsets)}Q", *offsets) + payload


def publish(panel, bank):
    path = panel/"training.rows"
    data = index_bytes(bank)
    if not path.exists():
        with tempfile.NamedTemporaryFile(dir=panel) as temp:
            temp.write(data)
            temp.flush()
            try:
                os.link(temp.name, path)
            except FileExistsError:
                pass
    if path.read_bytes() != data:
        raise ValueError(f"{path} differs from the training split in the panel manifest")
    return path


if __name__ == "__main__":
    import argparse
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("panel", type=Path)
    panel = cli.parse_args().panel
    bank = training_bank(json.loads((panel/"manifest.json").read_bytes())["rows"])
    print(f"{publish(panel, bank)} ({len(bank)} training rows)")
