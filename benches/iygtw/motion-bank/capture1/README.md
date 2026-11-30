# Gameplay capture curation

This directory contains deterministic scripts only. Native assets and generated
manifests live under `/mnt/Data/Datasets/iygtw/motion-bank/gameplay-capture`.

## Reproduce

The official CMU bulk archive is `allasfamc.zip` (SHA-256
`4b0fc3a7ba3cbb2aa23948b4cefe7efa45edf864b2b5e00713659a4f2144a591`). Run:

```sh
nix-shell -p python3Packages.numpy --run \
  'python3 capture1/screen_cmu_bulk.py DATA/allasfamc.zip DATA/cmu_bulk_inventory.jsonl'
python3 capture1/inventory_hold.py DATA/hold-bvh-all-original DATA/hold_inventory_all_original.jsonl
python3 capture1/build_master_manifest.py DATA DATA/gameplay_master_manifest.json
python3 capture1/derive_cmu_pairs.py DATA/allasfamc.zip DATA/cmu_paired_subjects.jsonl
```

`pack-corpus.py` supplies the ASF/AMC parser and body kinematics. ASF/AMC has
no frame-rate field; inventories record 120 Hz as nominal from CMU's published
capture/search metadata. The CMU FAQ requires using the bulk archive rather
than crawling individual motions. CMU permits copying, modification and
redistribution, including commercial products, but prohibits direct resale of
the data. HOLD is the official RAI Institute/Boston Dynamics repository at
commit `f80b04d384d4ec8922c88deada878c88597a3cf9`, CC BY 4.0.

## Outputs and schema

`gameplay_master_manifest.json` points to `cmu_bulk_inventory.jsonl` and
`hold_inventory_all_original.jsonl`. Each row has a stable `clip_id`, native
`source_asset`/archive member, performer or subject, `subject_group_split`,
`split`, `fps`/`nominal_fps`, exact half-open `frame_start` and
`frame_end_exclusive`, source and derived duration, label/family, SHA-256,
quality and finite/plausibility flags, uniqueness group, license, and evidence
note. `subject_group_split` is a deterministic inventory bin (`subject-%-5`),
not a CMU subject identity.

`cmu_paired_subjects.jsonl` contains conservative A/B mappings for 18/19,
20/21, 22/23 and 33/34. Matching take numbers and frame counts support probable
wall-clock overlap; ASF/AMC lacks a shared clock identifier, so each row flags
that uncertainty. Subject 32 is not paired with 33 by the official index.

`gameplay_challenge.jsonl` and `challenge-stills/` are small regression cases;
82_15 is deliberately a protocol hard-negative, 140_04 is the observed
getting-up candidate, 16_03 is jumping, and 107_01 is locomotion-only despite
its obstacle-group description.
