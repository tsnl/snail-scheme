"""Acquire 100STYLE's original BVHs, native frame cuts and official ZIP directory."""
import argparse
import hashlib
from pathlib import Path
import shutil
from tempfile import NamedTemporaryFile
from urllib.request import Request, urlopen


DRIVE = "https://drive.usercontent.google.com/download?export=download&confirm=t&id="
ZENODO = "https://zenodo.org/api/records/8127870/files/100STYLE.zip/content"
FILES = [
    ("original.zip", DRIVE + "1-Wr0MkBEIk0SkByJaDXt0wUEZevYFBAk",
     "dbd555efb8f0db620544b2b792db51c5afec7112cf8d4a8d439d660ea3b53e4e", {}),
    ("Frame_Cuts.csv", DRIVE + "1d0VM8k4UjA4dDmaviuZMjAf-WQNLUwnZ",
     "e3c1d2beab6486e083622cef6a5402fe9b20edc75a9963ea30675c67ec29ee82", {}),
    ("zenodo-directory.zip", ZENODO,
     "34cfb116a7683fb28bd8440e3ac0a6c7ab6a4a461f896de0e00483092cb327a3",
     {"Range": "bytes=1468302443-1468515353"}),
]


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def fetch(root, name, url, expected, headers):
    target = root / name
    if target.exists():
        if digest(target) != expected:
            raise ValueError(f"Existing file differs from the pinned source: {target}")
        return
    with NamedTemporaryFile(dir=root, delete=False) as tmp:
        part = Path(tmp.name)
    try:
        with urlopen(Request(url, headers=headers), timeout=90) as reply, part.open("wb") as out:
            if "Range" in headers and reply.headers.get("Content-Range") != "bytes 1468302443-1468515353/1468515354":
                raise ValueError("The archive server did not return the specified directory range")
            shutil.copyfileobj(reply, out, length=1024*1024)
        if digest(part) != expected:
            raise ValueError(f"Downloaded {name} differs from its pinned digest")
        part.replace(target)
    finally:
        part.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    root = parser.parse_args().directory
    root.mkdir(parents=True, exist_ok=True)
    for item in FILES:
        fetch(root, *item)
        print("Verified", item[0])
