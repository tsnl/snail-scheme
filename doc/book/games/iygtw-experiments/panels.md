# Ten and one hundred references

Does an actuator representation that works on one clip still work when one set of weights must track many? The 10-clip panel is a prefix of the 100-clip panel. At 4.5 seconds per excerpt, they contain 45 seconds and 7.5 minutes of reference motion respectively. Both contain the standing and walking clips from chapter one and finite straight walking excerpts from AMASS. The full training panel spans 15 performers. We inspected four side-view poses per excerpt across all 106 source files, at 0, 1.5, 3 and 4.5 seconds. The walks show different step lengths and swing-leg flexion, with many subjects finishing upright with their feet together. A four-frame sheet cannot establish continuous foot contact. This is a test of simple-motion coverage. Training performers are disjoint from six additional evaluation clips drawn from two KIT performers. Repeated fits of a capture would invalidate this split, so the manifest selects a single fit family.

The round budget, reset groups, horizons and PPO settings are shared with chapter one. A seeded permutation distributes the 128 reset groups across the panel before repeating it. A 100-clip run therefore sees each motion in at least one reset group, while a single-clip run revisits the same motion many times. The common budget is 768 attempted episodes in 32 rounds. An early fall yields fewer sampled actions and fewer optimizer minibatches. Record both counts when interpreting a mode’s learning speed. This compares fit at equal episode opportunities as scale increases. A separate study that matches exposure per reference would answer how well each can eventually fit.

Evaluate all panel clips at three starts and the same six held-out clips separately. Report completion counts, the earliest failure, the largest world-space error and the identity of the offending clip. Use a fixed-camera overlay to check the earliest failure and the worst positional error. Compare repeated seeds before treating a ranking as stable.

## First fixed-budget comparison

Seed 307 completed 32 rounds for each actuator and panel size. All 30 training starts on the ten-clip panel and all 300 on the hundred-clip panel ended in falls in each mode. The 18 performer-held-out starts also ended in falls for each mode at both sizes.

| Training references | Torque, earliest fall | Absolute angle, earliest fall | Residual angle, earliest fall |
| --- | ---: | ---: | ---: |
| 10 | 0.27 s | 0.53 s | 0.43 s |
| 100 | 0.27 s | 0.53 s | 0.43 s |

The similar minima conceal different trajectories. On the 100-clip panel, the largest absolute-angle error came from a 1.47 s rollout. In the fixed-camera replay the feet initially stay together as the reference strides ahead, then the torso tips as the feet slide behind. In the earliest torque failure the legs spread while the pelvis drops within 0.27 s. Seed 307 establishes that scaling the panel under this budget has not solved balance. It cannot establish a preferred actuator for a well-trained tracker.

## Three-seed result

All 36 policies finished their prescribed 32 rounds. PPO sampled 245,578 joint decisions over 27,648 training episodes. At the final checkpoints, none of 3,024 fitted-reference starts or 324 performer-held-out starts reached 90 ticks. The three starting phases within one clip are repeated measures. The held-out panel covers two people.

| Panel | Mode | Shortest of three seeds’ worst starts | Largest observed link error | Held-out completions |
| --- | --- | ---: | ---: | ---: |
| 10 | Torque | 8 ticks | 0.925 m | 0 / 54 |
| 10 | Absolute angle | 16 ticks | 1.186 m | 0 / 54 |
| 10 | Residual angle | 13 ticks | 0.939 m | 0 / 54 |
| 100 | Torque | 8 ticks | 1.259 m | 0 / 54 |
| 100 | Absolute angle | 15 ticks | 1.536 m | 0 / 54 |
| 100 | Residual angle | 13 ticks | 1.081 m | 0 / 54 |

The two numeric error and survival columns describe the training clips. The full table separates fit and held-out results and reports each seed’s extrema and actual optimizer budget. Replaying the earliest and largest failures shows both splayed-leg collapses under torque and delayed forward progress under angle targets. Absolute angles kept the worst starts upright longest at this budget. Their large spatial errors and zero completions leave the tracking question open. [Per-seed results](actuator-32.tsv)

## Does the 100-clip policy improve with eight times the training budget?

Repeat the absolute-angle run with seed 307 for 256 rounds, starting from the same initialization. Keep the same 100 fitted references, six held-out references, reward, reset sampler, action rate and network. Compare full 300-start training panels at rounds 32, 64, 128 and 256. Compare the 18 held-out starts at the final checkpoint to the original 32-round result. The primary outcomes are three-second completions, worst survival time and largest link error. Review the earliest fall and largest-error replays for each final split. The added evaluation passes use deterministic actions and supply no data to training.

The first 32 policy checkpoints, Adam states and training receipts reproduced the earlier run, as did the score rows for all 300 round-32 evaluations. The longer run sampled 84,724 decisions. Every fit capture supplied 10 or 11 reset groups of six trajectories.

| Round | Completed on 100 clips | Earliest fall | Longest trial | Worst link error |
| ---: | ---: | ---: | ---: | ---: |
| 32 | 0 / 300 | 16 ticks | 44 ticks | 1.54 m |
| 64 | 0 / 300 | 15 ticks | 52 ticks | 1.57 m |
| 128 | 0 / 300 | 17 ticks | 87 ticks | 2.57 m |
| 256 | 0 / 300 | 17 ticks | 90 ticks | 2.69 m |

The 90-tick trial fell on its final tick. On the six held-out clips, completions remained 0 / 18. The earliest held-out fall moved from 17 to 22 ticks and worst link error rose from 1.22 to 1.55 m. Compared on identical starts, 281 of the 300 fit trials and all 18 held-out trials stayed upright longer at round 256. Eleven fit trials fell earlier and eight tied.

In the largest-error fit replay, the final character stayed near the starting location while the target walked ahead, then tipped forward. On the earliest fit failure, both checkpoints tipped backward with the legs extended forward. Longer survival gives a failed run more time to accumulate spatial error. This seed learned to delay many falls but missed the three-second tracking gate on every start.
