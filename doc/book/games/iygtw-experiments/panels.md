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
