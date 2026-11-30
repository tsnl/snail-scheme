# Biomechanics motion bank

The bank keeps calibrated biomechanical joint centres and directly measured
optical marker trajectories. Every inventory row points to one compact NPZ,
one participant split group and non-overlapping, zero-based half-open frame
spans. The sum of the valid span lengths divided by the source sampling rate
is both `duration_s` and `valid_duration_s`. `source_duration_s` includes the
portion screened out. Neither an alternate body model nor a synchronized
force or angle stream adds duration.

## AddBiomechanics calibrated skeletons

`biomechanics.py OUTPUT --catalog` records the official ZIP64 central
directory and archive identity in `source.json`. The compact loader uses
bounded HTTP ranges, verifies each member's declared CRC and size, and decodes
the B3D using the NimblePhysics `SubjectOnDisk` reader. B3Ds downloaded by the
compact loader are transient. The scheduler reserves disk space for the
native members and compact output, and accepts a separate reservation for
concurrent original-sensor transfers.

Run using Python 3.11, NumPy 1.26.4 and NimblePhysics 0.10.52.1:

```sh
python biomechanics-compact.py OUTPUT --jobs 6 --hours 16 \
    --study Camargo2021 --study Carter2023 --study Santos2017 \
    --study Han2023 --study Hammer2013 --study Falisse2017 \
    --study Tiziana2019 --study Uhlrich2023
```

The compact files preserve named, linked OpenSim joint centres in metres
in the original Y-up frame, native frame indices, timestep, the last available
native processing pass, source SHA-256 and per-frame marker-fit error.
The screen requires finite positions and a marker-fit RMS of at most 0.08 m.
Force availability is carried independently from the B3D missing-force
reason. The compact format carries availability flags only.

The selected arms policy is per study. Camargo and Santos have a lower-body
model. Carter and Han retain the with-arm fit. The exporter discards duplicate
participant/trial/segment identities and the overlapping Han excerpts when
the recording is also available as a complete take. It excludes named static
calibration trials. Santos is labeled quiet-standing balance.

## Optical marker sources

Moore preserves the native Cortex Y-up optical surface markers, a per-marker
observation mask, native camera frame numbers and clock timestamps. Some pilot
trials have a lower-body marker layout. Nominal sampling is 100 Hz. The
screen synchronizes measured belt speeds using D-Flow clock time, excludes
unloaded trials, and requires treadmill activity with at least ten of the
twelve lower-body reference markers observed. Optical gaps preserve their
native frame numbers. The archive's force measurements require additional
validation, particularly when the treadmill platform moved.

Reznick uses the original, continuous `Streaming.mat` data from Figshare.
It carries Z-up lower-body optical surface markers in metres and the native
three-axis Vicon joint-angle channels in degrees at 100 Hz. The screen uses
the supplied marker visibility channel, finite joint angles and the incline
and walk/run transition cut points when present. Stair trials preserve the
recorded approach and departure. The separate normalized-by-stride record
contains the same recording time.

Download the original archives at the links in the [license and attribution
record](biomechanics-LICENSE.md). The resumable transfer command also accepts
`moore-01`, `moore-02` and `reznick` source keys. The importers verify the published file MD5,
retain the source SHA-256, and can publish in any order. Use one curator for
each original archive.

```sh
python biomechanics-transfer.py moore-01 perturbed-walking-data-01.tar.gz
python biomechanics-transfer.py moore-02 perturbed-walking-data-02.tar.gz
python biomechanics-transfer.py reznick Streaming.mat
python biomechanics-moore.py OUTPUT perturbed-walking-data-01.tar.gz 01
python biomechanics-moore.py OUTPUT perturbed-walking-data-02.tar.gz 02
python biomechanics-reznick.py OUTPUT Streaming.mat
python biomechanics_index.py OUTPUT
python biomechanics-audit.py OUTPUT
python biomechanics-review.py OUTPUT OUTPUT/qa/compact-review.png
```

The review sheet links named optical landmarks to show their motion in
projection. These links are display aids. The saved positions retain native
sensor semantics. The audit reads each retained NPZ, checks its SHA-256,
native frame continuity, exact duration and mask agreement, then reports
counts, storage and accepted hours by original study.
