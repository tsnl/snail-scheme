"""Select, verify, and unpack a bounded native AddBiomechanics ZIP subset.

The official core archive is intentionally not mirrored locally: it is 389 GiB.
This loader reads its ZIP64 central directory by HTTP range request, records the
immutable HTTP metadata, and downloads only named entries.  Each selected file
is fetched directly from its compressed member range, checked against ZIP CRC32,
and atomically published.  Thus its peak allocation is the selected output plus
one member, never a full archive or an extracted staging copy.
"""
import argparse
import binascii
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile
import zlib


URL = "http://archive.simtk.org/addbiomechanics/addbiomechanics.zip"
ARCHIVE_BYTES = 417_665_422_113
TAIL_BYTES = 1 << 20


def get_range(start, end):
    """Use curl because SimTK's legacy HTTP service honors its range requests."""
    with tempfile.NamedTemporaryFile(prefix="range-", suffix=".part", delete=False) as output:
        temporary = Path(output.name)
    try:
        subprocess.run(["curl", "--fail", "--location", "--silent", "--show-error",
                        "--range", f"{start}-{end}", "--output", str(temporary), URL], check=True)
        data = temporary.read_bytes()
    finally:
        temporary.unlink(missing_ok=True)
    if len(data) != end - start + 1:
        raise ValueError(f"range {start}-{end} returned {len(data)} bytes")
    return data


def zip64_values(extra, compressed, uncompressed, offset):
    p = 0
    values = []
    while p < len(extra):
        tag, size = struct.unpack_from("<HH", extra, p)
        p += 4
        payload = extra[p:p + size]
        p += size
        if tag == 1:
            q = 0
            for original in (uncompressed, compressed, offset):
                if original == 0xffffffff:
                    values.append(struct.unpack_from("<Q", payload, q)[0])
                    q += 8
                else:
                    values.append(original)
            return values
    return [uncompressed, compressed, offset]


def catalog():
    start = ARCHIVE_BYTES - TAIL_BYTES
    tail = get_range(start, ARCHIVE_BYTES - 1)
    eocd = tail.rfind(b"PK\x05\x06")
    zip64 = tail.rfind(b"PK\x06\x06", 0, eocd)
    if eocd < 0 or zip64 < 0:
        raise ValueError("ZIP64 directory is not in final 1 MiB")
    _, _, _, _, _, _, _, entries, directory_bytes, directory_offset = struct.unpack_from(
        "<4sQ2H2L4Q", tail, zip64)
    if directory_offset < start or directory_offset + directory_bytes > ARCHIVE_BYTES:
        raise ValueError("central directory is outside retrieved tail")
    p = directory_offset - start
    files = []
    for _ in range(entries):
        header = struct.unpack_from("<4s6H3L5H2L", tail, p)
        if header[0] != b"PK\x01\x02":
            raise ValueError("invalid central-directory signature")
        name_len, extra_len, comment_len = header[10:13]
        name = tail[p + 46:p + 46 + name_len].decode("utf-8")
        extra = tail[p + 46 + name_len:p + 46 + name_len + extra_len]
        uncompressed, compressed, offset = zip64_values(extra, header[8], header[9], header[16])
        files.append(dict(path=name, compression=header[4], crc32=f"{header[7]:08x}",
                          compressed_bytes=compressed, bytes=uncompressed, offset=offset))
        p += 46 + name_len + extra_len + comment_len
    if p != directory_offset - start + directory_bytes:
        raise ValueError("central-directory length mismatch")
    return files


def store_json(path, value):
    temporary = path.with_suffix(path.suffix + ".part")
    temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")
    temporary.replace(path)


def save_catalog(root):
    files = catalog()
    digest = hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()
    store_json(root / "source.json", dict(url=URL, archive_bytes=ARCHIVE_BYTES,
               zip_central_directory_sha256=digest, files=files))
    return files


def local_member(spec):
    header = get_range(spec["offset"], spec["offset"] + 29)
    values = struct.unpack("<4s5H3L2H", header)
    if values[0] != b"PK\x03\x04" or values[2] & 1:
        raise ValueError(f"unsupported local member {spec['path']}")
    if values[3] != spec["compression"]:
        raise ValueError(f"compression mismatch at {spec['path']}")
    begin = spec["offset"] + 30 + values[9] + values[10]
    return get_range(begin, begin + spec["compressed_bytes"] - 1)


def unpack(root, spec):
    destination = root / "native" / spec["path"]
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.is_file() and destination.stat().st_size == spec["bytes"]:
        with destination.open("rb") as source:
            crc = 0
            for chunk in iter(lambda: source.read(1 << 20), b""):
                crc = binascii.crc32(chunk, crc)
        if f"{crc & 0xffffffff:08x}" == spec["crc32"]:
            return False
    raw = local_member(spec)
    if spec["compression"] == 0:
        data = raw
    elif spec["compression"] == 8:
        data = zlib.decompress(raw, -zlib.MAX_WBITS)
    else:
        raise ValueError(f"unsupported ZIP compression {spec['compression']}")
    if len(data) != spec["bytes"] or f"{binascii.crc32(data) & 0xffffffff:08x}" != spec["crc32"]:
        raise ValueError(f"CRC or size mismatch at {spec['path']}")
    temporary = destination.with_suffix(destination.suffix + ".part")
    temporary.write_bytes(data)
    temporary.replace(destination)
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--catalog", action="store_true")
    parser.add_argument("--match", action="append", default=[])
    parser.add_argument("--max-bytes", type=int, default=5_500_000_000)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    source = args.output / "source.json"
    files = save_catalog(args.output) if args.catalog or not source.exists() else json.loads(source.read_text())["files"]
    if args.catalog:
        for file in files:
            print(f"{file['bytes']:12d} {file['path']}")
        return
    selected = [f for f in files if any(token.lower() in f["path"].lower() for token in args.match)]
    selected = [f for f in selected if not f["path"].endswith("/") and f["bytes"]]
    total = sum(f["bytes"] for f in selected)
    if not selected or total > args.max_bytes:
        raise ValueError(f"selected {len(selected)} files totaling {total} bytes")
    for file in selected:
        print(("download" if unpack(args.output, file) else "verified"), file["path"], flush=True)
    store_json(args.output / "selection.json", dict(match=args.match, files=selected,
               native_bytes=total, loader_sha256=hashlib.file_digest(open(__file__, "rb"), "sha256").hexdigest()))


if __name__ == "__main__":
    main()
