# Game motion release

The release stores native file addresses and half-open frame intervals. It can be read without duplicating the source animations. Source files live under `/mnt/Data/Datasets/iygtw`. Each manifest asset path resolves relative to that directory. A release row also identifies its native archive member or Parquet row when appropriate. The duration equals the number of included frames divided by the source FPS. Keep the actor, prompt or upstream session group together when selecting examples.

## Reproduce the published selection

```sh
bank=/mnt/Data/Datasets/iygtw/motion-bank
python3 benches/iygtw/motion-bank/verify-release.py "$bank/releases/game-v1"
python3 benches/iygtw/motion-bank/curate.py "$bank" replay-v1 --from-pool "$bank/releases/game-v1/candidate-pool.jsonl.gz"
```

The snapshot contains 97,084 clips. Its manifest SHA-256 is `cf90923c97dfd8fac8c5eefb22460edbdf1c4e3747e7b03cd8acef00d8aa4f46`. Verification reproduces all four release files, checks the existence of native assets, the accounting of frame spans and the assignment of each split group. A fresh selection from evolving local inventories can be published under a new name using `curate.py BANK NAME --hours 300`. Coverage records the source inventory digests, available and selected hours, groups with conflicting source splits, and each movement stratum. The release promotes mixed groups to the most restrictive observed split. The heuristics group related motions within known source families. An unknown performer appearing in two unrelated datasets cannot be ruled out by this grouping.

## Regenerate the inputs

| Input | Entry point |
| --- | --- |
| Sprong SOMA poses and captions | [Pinned downloads, screening and pose review](sprong.md) |
| Source-conditioned Kimodo | [Seeded plans, parent revisions, sampler settings, thermal gate and support audit](directed.md) |
| Path-conditioned Kimodo | [Generator and model fingerprint](../kimodo/overnight-references.py) · [Fixed-camera contact review](../kimodo/review-overnight.py) |
| RoboMoCap optical | [Native session acquisition](robomocap.py) · [Annotated inventory snapshot](optical-snapshot.py) · [Measured intervals in unannotated sessions](optical-windows.py) |
| 100STYLE | Run `style100-fetch.py BANK/100style`, then `style100.py BANK/100style`. The importer compares all original BVH sizes and CRCs against the publisher's directory, applies native frame cuts, and renders the review sheet. [Publisher's archive](https://zenodo.org/records/8127870) |
| CMU and HOLD | [Original archives, pairing, challenge labels and visual checks](capture1/README.md) |
| Optical and inertial supplements | [Sources, pose readers, licenses and screened intervals](supplement.md) |
| Biomechanics | [Record versions, native channels, preservation of missing data and inventory](biomechanics.md) |
| Measured shoulder perturbations | [DeCIMo range extraction, synchronized force and marker import](impact.py) |

Compact source inventories can evolve as new trials are acquired. The saved candidate pool freezes the exact normalized inputs used for this release. Generated poses also depend on the pinned inference software, model weights and device kernels. Check output hashes when reproducing them. Keep source credits with exported or distributed material. [Attribution by source](credits.md)
