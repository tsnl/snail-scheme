"""Screen and compact one calibrated AddBiomechanics pose pass per optical trial."""

import argparse
import binascii
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import resource
import struct
import subprocess
import sys
import tempfile
import time
import zlib

import numpy as np
from nimblephysics_libs._nimblephysics import biomechanics

from biomechanics import URL
from biomechanics_index import SOURCE, family, publish_inventory, write_rows
from biomechanics_pose import spans, write_pose


REVISION = "archive.simtk.org/addbiomechanics/addbiomechanics.zip; ETag 613ecc9321-631d01550d044"
STORAGE_LIMIT = 12_000_000_000
RANGE = 8 << 20
XFER_BLOCK = 1 << 20
ARMS_ONLY = {"Carter2023", "Falisse2017", "Fregly2012", "Hammer2013",
             "Han2023", "Li2021", "Moore2015", "Tiziana2019", "Uhlrich2023",
             "vanderZee2022"}
NO_ARMS_ONLY = {"Camargo2021", "Santos2017", "Tan2021", "Tan2022", "Wang2023"}


def compressed_range(first, end):
    expected = end-first+1
    command = ["curl", "--fail", "--location", "--silent", "--show-error",
               "--connect-timeout", "15", "--max-time", "65", "--range",
               f"{first}-{end}", URL]
    for delay in (0, 2, 5, 10):
        time.sleep(delay)
        with subprocess.Popen(command, stdout=subprocess.PIPE) as curl:
            payload = curl.stdout.read(expected+1)
            if len(payload) > expected:
                curl.kill()
            if curl.wait() == 0 and len(payload) == expected:
                return payload
    raise ValueError(f"Incomplete ZIP range {first}-{end}")


def stream_member(spec, destination):
    """Use bounded ranges so transport retries never double the scratch allocation."""
    offset = spec["offset"]
    header = compressed_range(offset, offset + 29)
    values = struct.unpack("<4s5H3L2H", header)
    if values[0] != b"PK\x03\x04" or values[2] & 1 or values[3] != spec["compression"]:
        raise ValueError(f"Invalid ZIP local header for {spec['path']}")
    begin = offset + 30 + values[9] + values[10]
    stop = begin + spec["compressed_bytes"]
    if spec["compression"] not in (0, 8):
        raise ValueError(f"Unsupported ZIP compression {spec['compression']}")
    decoder = zlib.decompressobj(-zlib.MAX_WBITS) if spec["compression"] == 8 else None
    crc = size = 0
    digest = hashlib.sha256()
    with destination.open("wb") as output:
        for start in range(begin, stop, RANGE):
            end = min(start + RANGE, stop) - 1
            compressed = compressed_range(start, end)
            for index in range(0, len(compressed), XFER_BLOCK):
                block = compressed[index:index + XFER_BLOCK]
                data = decoder.decompress(block) if decoder else block
                size += len(data)
                if size > spec["bytes"]:
                    raise ValueError(f"ZIP member exceeded declared size {spec['path']}")
                crc = binascii.crc32(data, crc)
                digest.update(data)
                output.write(data)
    if size != spec["bytes"] or f"{crc & 0xffffffff:08x}" != spec["crc32"]:
        raise ValueError(f"ZIP CRC or size check failed for {spec['path']}")
    return digest.hexdigest()


def skeleton(subject, stage):
    model = subject.readSkel(stage, ignoreGeometry=True)
    names, parents = [], []
    for index in range(model.getNumJoints()):
        joint = model.getJoint(index)
        parent = joint.getParentBodyNode()
        names.append(joint.getName())
        parents.append(names.index(parent.getParentJoint().getName()) if parent else -1)
    return np.array(names), np.array(parents, dtype=np.int16)


def trial_frames(subject, trial, stage, frame_count, joint_count):
    xyz = np.empty((frame_count, joint_count, 3), dtype="<f4")
    marker_rms = np.empty(frame_count, dtype="<f4")
    for begin in range(0, frame_count, 512):
        requested = min(512, frame_count-begin)
        frames = subject.readFrames(trial, begin, requested, False, True)
        if len(frames) != requested:
            raise ValueError(f"Native trial {trial} returned an incomplete frame batch at {begin}")
        for index, frame in enumerate(frames, start=begin):
            fit = frame.processingPasses[stage]
            xyz[index] = fit.jointCenters.reshape(joint_count, 3)
            marker_rms[index] = fit.markerRMS
    return xyz, marker_rms


def trial_row(root, spec, source_digest, subject, trial, models):
    frame_count = subject.getTrialLength(trial)
    dt = subject.getTrialTimestep(trial)
    stage = subject.getTrialNumProcessingPasses(trial) - 1
    if stage < 0 or frame_count < 2 or not np.isfinite(dt) or dt <= 0:
        return None
    name = subject.getTrialName(trial)
    stage_name = subject.getProcessingPassType(stage).name
    if stage not in models:
        models[stage] = skeleton(subject, stage)
    names, parents = models[stage]
    xyz, marker_rms = trial_frames(subject, trial, stage, frame_count, len(names))
    valid = np.isfinite(xyz).all(axis=(1, 2)) & np.isfinite(marker_rms) & (marker_rms <= 0.08)
    valid &= (np.linalg.norm(xyz[:, 0] - xyz[:, -1], axis=1) > 0.05)
    valid_spans = spans(valid)
    if not valid_spans:
        return None
    force = np.array([reason == biomechanics.MissingGRFReason.notMissingGRF
                      for reason in subject.getMissingGRF(trial)], dtype=bool)
    if force.size != frame_count:
        raise ValueError(f"Invalid native force mask length for {spec['path']}#{trial}")
    subset, arms, dataset, segment, _ = spec["path"].split("/")
    study = dataset.split("_Formatted_")[0]
    participant = re.sub(r"_split\d+$", "", segment, flags=re.I)
    asset = Path("poses") / study / participant / f"{segment}-{trial:04d}.npz"
    digest = write_pose(root / asset, positions=xyz, names=names, parents=parents,
                        fps=1/dt, native_frame=np.arange(frame_count, dtype="<i4"),
                        marker_rms_m=marker_rms, pose_valid=valid,
                        reported_grf_available=force, source_member=spec["path"],
                        source_sha256=source_digest, processing_pass=stage,
                        processing_stage=stage_name, axis_up="Y")
    return dict(clip_id=f"addbiomechanics:{spec['path']}#{trial}", source_dataset=SOURCE,
                source_revision=REVISION, study=study, asset=asset.as_posix(), accepted=True,
                trial_locator=dict(index=trial, name=name, original_name=subject.getTrialOriginalName(trial),
                                   split_index=subject.getTrialSplitIndex(trial)),
                fps=1/dt, start_frame=0, end_frame_exclusive=frame_count,
                valid_spans=valid_spans, physics_valid_spans=spans(force & valid),
                family=family(study, name), split_group=f"addbiomechanics:{study}:{participant.casefold()}",
                source_member=spec["path"], source_sha256=source_digest, source_zip_crc32=spec["crc32"],
                quality_status="accepted", license="CC BY 4.0", pose_sha256=digest, native_format="AddBiomechanics B3D",
                native_pose_stage=stage_name, source_duration_s=frame_count*dt,
                valid_duration_s=sum(b-a for a,b in valid_spans)*dt,
                duration_s=sum(b-a for a,b in valid_spans)*dt)


def source_path(root, spec):
    return root / "members" / (spec["path"].replace("/", "__") + ".jsonl")


def compact_member(root, spec, scratch):
    journal = source_path(root, spec)
    local = root / "native" / spec["path"]
    if local.is_file() and local.stat().st_size == spec["bytes"]:
        crc = 0
        checksum = hashlib.sha256()
        with local.open("rb") as data:
            for block in iter(lambda: data.read(XFER_BLOCK), b""):
                crc = binascii.crc32(block, crc)
                checksum.update(block)
        if f"{crc & 0xffffffff:08x}" != spec["crc32"]:
            raise ValueError(f"Bad CRC for locally retained {spec['path']}")
        b3d, digest = local, checksum.hexdigest()
    else:
        b3d = scratch / local.name
        digest = stream_member(spec, b3d)
    subject = biomechanics.SubjectOnDisk(str(b3d))
    models = {}
    rows = [trial_row(root, spec, digest, subject, trial, models)
            for trial in range(subject.getNumTrials())]
    rows = [row for row in rows if row]
    write_rows(journal, rows)
    return spec["path"], sum(row["valid_duration_s"] for row in rows)


def run_member(root, spec):
    with tempfile.TemporaryDirectory(prefix="iygtw-biomechanics-") as directory:
        command = [sys.executable, "-X", "faulthandler", __file__, str(root), "--member", spec["path"],
                   "--scratch", directory]
        return subprocess.run(command).returncode


def expected_sources(root, studies):
    files = json.loads((root / "source.json").read_text())["files"]
    for spec in sorted(files, key=lambda item: (item["bytes"], item["path"])):
        if not spec["path"].endswith(".b3d") or spec["bytes"] < 8:
            continue
        category, model, dataset, participant, name = spec["path"].split("/")
        study = dataset.split("_Formatted_")[0]
        official = ((model == "With_Arm" and study in ARMS_ONLY)
                    or (model == "No_Arm" and study in NO_ARMS_ONLY))
        if official and (not studies or study in studies):
            yield spec


def take_batch(root, candidates, limit, reserve):
    retained = sum(file.stat().st_size for file in root.rglob("*") if file.is_file())
    used = retained + reserve
    batch = []
    for spec in candidates[:limit]:
        # A B3D member packs many more streams than the compact pose. Reserve
        # twice the native size, including room for output and scratch.
        estimate = 2*spec["bytes"]
        if used + estimate > STORAGE_LIMIT:
            break
        used += estimate
        batch.append(spec)
    return batch


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--study", action="append", default=[])
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--hours", type=float, default=16)
    parser.add_argument("--local", action="store_true")
    parser.add_argument("--reserve-bytes", type=int, default=0,
                        help="storage committed to concurrently staged sources")
    parser.add_argument("--member", help=argparse.SUPPRESS)
    parser.add_argument("--scratch", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--refresh-inventory", action="store_true")
    args = parser.parse_args()
    root = args.root
    (root / "members").mkdir(exist_ok=True)
    if args.refresh_inventory:
        print(f"Inventory {publish_inventory(root)/3600:.4f} verified hours")
        return
    if args.member:
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        spec = next(spec for spec in expected_sources(root, []) if spec["path"] == args.member)
        name, seconds = compact_member(root, spec, args.scratch)
        print(f"{seconds:9.2f} s  {name}", flush=True)
        return
    candidates = [spec for spec in expected_sources(root, args.study)
                  if not source_path(root, spec).exists()
                  and (not args.local or (root / "native" / spec["path"]).is_file())]
    with ThreadPoolExecutor(args.jobs) as pool:
        while candidates and publish_inventory(root) < args.hours*3600:
            batch = take_batch(root, candidates, args.jobs, args.reserve_bytes)
            if not batch:
                raise RuntimeError("The next member would exceed the biomechanics storage allocation.")
            futures = [pool.submit(run_member, root, spec) for spec in batch]
            for spec, future in zip(batch, futures):
                returncode = future.result()
                if returncode:
                    print(f"FAILED {spec['path']}: exit {returncode}", flush=True)
            candidates = candidates[len(batch):]
            print(f"Inventory {publish_inventory(root)/3600:.4f} verified hours", flush=True)


if __name__ == "__main__":
    main()
