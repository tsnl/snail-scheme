"""Fetch the pinned public Kimodo source and SOMA-RP weights into an explicit directory."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import tarfile
from urllib.request import urlopen

SOURCE = "e1c219c99b4b94ba48be1fb6a1cbc64ecee4c954"
MODEL = "0e3c89024d896064b6851201373f7834784a386b"
MODEL_NAME = "Kimodo-SOMA-RP-v1.2"


def fingerprint(path, algorithm):
    hasher = hashlib.sha256() if algorithm == "sha256" else hashlib.sha1()
    if algorithm == "git-sha1":
        hasher.update(f"blob {path.stat().st_size}\0".encode())
    with path.open("rb") as file:
        for part in iter(lambda: file.read(2**20), b""):
            hasher.update(part)
    return hasher.hexdigest()


def fetch(url, path, expected, algorithm="sha256"):
    if path.is_file() and fingerprint(path, algorithm) == expected:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".part")
    with urlopen(url, timeout=120) as source, temporary.open("wb") as target:
        shutil.copyfileobj(source, target, length=2**20)
    if fingerprint(temporary, algorithm) != expected:
        raise ValueError(f"digest mismatch for {path.name}")
    temporary.replace(path)


def prepare(directory):
    directory.mkdir(parents=True, exist_ok=True)
    archive = directory/"kimodo.tar.gz"
    fetch(f"https://codeload.github.com/nv-tlabs/kimodo/tar.gz/{SOURCE}", archive,
          "fa572c9f41404bb64c53e942f9d3810081f8b6de4e79afea0f428dacfd15fb24")
    with tarfile.open(archive) as tar:
        tar.extractall(directory, filter="data")
    files = json.loads(Path(__file__).with_name("model-files.json").read_text())
    for name, spec in files.items():
        url = f"https://huggingface.co/nvidia/{MODEL_NAME}/resolve/{MODEL}/{name}"
        fetch(url, directory/MODEL_NAME/name, spec["digest"], spec["hash"])
    print(f"Verified {SOURCE} and {MODEL}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    prepare(parser.parse_args().directory)
