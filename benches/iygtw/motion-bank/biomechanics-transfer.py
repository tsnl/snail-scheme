"""Resume checksummed downloads of the three original optical archives."""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import json
import os
from pathlib import Path
import subprocess
import time


SOURCES = {
    "reznick": ("https://ndownloader.figshare.com/files/28998048",
                2195168300, "4a32dc419f6bac1a8a9b39537430f734"),
    "moore-01": ("https://zenodo.org/records/13030/files/perturbed-walking-data-01.tar.gz",
                 1280265598, "9654e9677df6f80927c3f84baa49ff3b"),
    "moore-02": ("https://zenodo.org/records/13030/files/perturbed-walking-data-02.tar.gz",
                 1164726616, "113984cf5b8564fe6cc7fe25f4935c0a"),
}

BLOCK_BYTES = 8 << 20


def fetch(url, start, stop):
    payload = bytearray()
    for delay in (0, 2, 5, 10, 20):
        time.sleep(delay)
        first = start+len(payload)
        command = ["curl", "--fail", "--location", "--silent", "--show-error",
                   "--max-time", "120", "--range", f"{first}-{stop-1}",
                   "--write-out", "%{http_code}", url]
        result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        # Curl's write-out follows the last response bytes even on a timeout.
        # Only a partial-content reply can provide a useful prefix here.
        if result.stdout[-3:] != b"206":
            continue
        received = result.stdout[:-3]
        if not 0 < len(received) <= stop-first:
            continue
        payload.extend(received)
        if len(payload) == stop-start:
            return start, payload
    raise OSError(f"Could not verify the size of HTTP range {start}:{stop}")


def state_file(path):
    return path.with_suffix(path.suffix + ".ranges.json")


def record_state(path, state):
    journal = state_file(path)
    temporary = journal.with_suffix(".part")
    temporary.write_text(json.dumps(state, sort_keys=True))
    temporary.replace(journal)


def ranges(path, end, prefix_bytes):
    journal = state_file(path)
    if journal.is_file():
        state = json.loads(journal.read_text())
    else:
        state = {"prefix_bytes": prefix_bytes, "complete": []}
        record_state(path, state)
    pending = [(start, min(start+BLOCK_BYTES, end))
               for start in range(state["prefix_bytes"], end, BLOCK_BYTES)
               if start not in state["complete"]]
    return pending, state


def write_ranges(url, partial, expected, jobs, prefix_bytes):
    pending, state = ranges(partial, expected, prefix_bytes)
    with partial.open("r+b", buffering=0) as output, ThreadPoolExecutor(jobs) as pool:
        # Keep only one block per active worker in memory.
        for batch in range(0, len(pending), jobs):
            requests = [pool.submit(fetch, url, *bounds) for bounds in pending[batch:batch+jobs]]
            for request in as_completed(requests):
                offset, payload = request.result()
                if os.pwrite(output.fileno(), payload, offset) != len(payload):
                    raise OSError(f"Incomplete file write at offset {offset}")
                state["complete"].append(offset)
                # The corresponding bytes must reach disk before the journal.
                os.fsync(output.fileno())
                record_state(partial, state)
            amount = state["prefix_bytes"] + sum(min(BLOCK_BYTES, expected-i) for i in state["complete"])
            print(f"{amount/1e6:.1f} MB verified in transport of {expected/1e6:.1f} MB", flush=True)


def transfer(source, target, jobs):
    url, expected, expected_md5 = SOURCES[source]
    partial = target.with_suffix(target.suffix + ".part")
    if target.is_file() and target.stat().st_size != expected:
        if partial.exists():
            raise FileExistsError(f"Both active download and partial exist at {target}")
        target.rename(partial)
    if not target.is_file():
        partial.touch(exist_ok=True)
        write_ranges(url, partial, expected, jobs, partial.stat().st_size)
    ready = target if target.is_file() else partial
    with ready.open("rb") as downloaded:
        checksum = hashlib.file_digest(downloaded, "md5").hexdigest()
    if ready.stat().st_size != expected or checksum != expected_md5:
        raise ValueError(f"Source size or MD5 verification failed for {ready}")
    if ready == partial:
        partial.replace(target)
        state_file(partial).unlink(missing_ok=True)
    return checksum


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", choices=SOURCES)
    parser.add_argument("target", type=Path)
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    print(transfer(args.source, args.target, args.jobs))


if __name__ == "__main__":
    main()
