# The full reference library

This chapter asks which conclusions survive larger motion and body diversity. The present walker moves in one plane. Straight walking gives meaningful inputs to all of its joints. Turning, climbing and reaching need additional physical degrees of freedom and corresponding reference measurements before a library-wide result would be interpretable.

Repeat the actuator comparison with the wider rig. Keep a frozen test set of performers, motion families and body proportions. Report fitting known motions and following previously unseen references separately. Add perturbations with fixed timing and magnitude, inspect the worst rendered clips, and report recovery alongside tracking error. A joystick-conditioned policy will also need a separate evaluation with commands independent of the reference. Library-wide performance remains an open question.

## Scaling from 100 to 1,000 captures

The first larger panel still uses the sagittal walker. Keep the original 100 training excerpts and the six held-out takes. Add 900 distinct training captures with forward-stepping windows, using one SMPL+H fit per take. The selector checks forward travel, sideways drift, alternating foot placement and height over 4.5 seconds. A reviewed stair-like excerpt rose 0.72 m between its fifth and 95th percentile lower-toe heights. For the 900 additions we require this span to stay within 0.12 m and the full range within 0.22 m, using the lower toe each frame as a proxy for the supporting floor. The Atlas projection also requires an unbroken span and a heading within 30 degrees of the initial forward plane. This selects a lower-body movement interval. A source whose title describes another activity may contain such an interval.

Train one absolute-angle policy from the same seed, for the same 256 rounds, then score the shared 100, the additional 900, and the six held-out takes separately. Use three starting frames per take. Across both training sizes the sampler starts four groups of six trajectories per round. This matches the number of episode starts. Each capture receives fewer opportunities in the larger panel, and early falls affect the number of motor decisions and optimizer updates. A comparison at matched exposure per capture would answer a different question.

The 100-clip policy’s earliest final held-out fall identified KIT capture `12b223ae86b788f02a109d75` at frame 12. Use the existing offline planner on this capture’s three starts as a feasibility check once the larger run completes. The planner supplies no actions or examples to either policy.

### When the target itself counts as a fall

In the first 1,000-capture pilot, a neutral motor command fell on its first tick in 32 of 3,000 starts. In the earliest replay the simulated torso closely matched a nearly horizontal target (−89.8°). Tracking this pose crosses the simulator’s 54.4° pitch termination. Across entire excerpts, 103 of the 1,000 targets crossed the existing fall limit on torso pitch or pelvis height at least once. None came from the original 100. We stopped this pilot after 73 saved rounds and preserved it separately.

For the replacement panel we compare every projected target tick to the simulator’s existing thresholds of 0.95 radians and 0.59 m. We also search intervening whole-second starts before discarding a take. The replacement run starts from the original seed. This test concerns the requested pose. A simulated body can still fall after a valid reset.

The final training set contains 75 minutes of 4.5-second excerpts from 1,000 distinct source takes across 11 AMASS collections. It retains 822 of the pilot’s exact windows. We visually inspected ordered poses from 34 of the 900 additions, sampling each collection and the extremes in forward travel, lateral travel and support-foot height range. The examples include starts, stops, long strides, bent-knee walking and approaches before another activity. The added windows advance 0.90–7.40 m over 4.5 seconds. These are sagittal lower-body targets. A second selection pass over the normalized catalog reproduced the complete manifest byte for byte. The original 106 projection receipts also matched byte for byte.

The stored pelvis height and the tracking target used in physics can differ. Rapier grounds the lowest point of the simulated soles each time it constructs a target pose. In the replacement panel’s neutral-action baseline, 47 of 3,000 starts fell in one tick. All 47 came from 17 seated-transition takes. In fresh physics replays all 47 first-tick grounded targets lay below 0.59 m, ranging from 0.510 to 0.566 m. In one fixed-camera example the torso was upright over flexed legs. The stored pelvis height was 0.682 m, the grounded target was 0.549 m, and the simulated pelvis was 0.572 m. The simulation has a flat floor and no chair. The final evaluation retains all these trials and reports the affected starts separately. The original 100 clips and held-out six had no first-tick baseline falls.

### Matched results at 256 rounds

Both policies trained from the same initialization for 6,144 episodes. The 100-clip model sampled 84,724 decisions with 10 or 11 reset groups per take. The 1,000-clip model sampled 91,540 decisions with one or two groups per take. The primary comparison includes falls on every start. A completion is three seconds without falling. A tracking pass also requires the per-motion worst position and torso errors to stay within the limits in [chapter one](one.md#protocol).

| Training clips | Evaluation set | Completed | Tracking passes | Earliest fall | Worst link error |
| ---: | --- | ---: | ---: | ---: | ---: |
| 100 | Original 100 | 0 / 300 | 0 | 17 ticks | 2.69 m |
| 1,000 | Original 100 | 7 / 300 | 0 | 18 ticks | 2.82 m |
| 1,000 | Additional 900 | 120 / 2,700 | 0 | 1 tick | 3.24 m |
| 1,000 | All 1,000 | 127 / 3,000 | 0 | 1 tick | 3.24 m |
| 100 | Six held-out takes | 0 / 18 | 0 | 22 ticks | 1.55 m |
| 1,000 | Six held-out takes | 1 / 18 | 0 | 18 ticks | 1.74 m |

With 1,000 training clips, 169 of the 300 shared training starts lasted longer, 121 lasted less time, and ten tied. On held-out starts the counts were 11 longer and seven shorter. The held-out performer count is two and this comparison uses one seed. All 47 one-tick baseline falls still ended on tick one. On the other 2,953 training starts, 127 survived, the earliest fall was at tick five, and the worst error was 3.24 m.

The single held-out completion was KIT/4 at frame 24 of `093e09f0b9c9e97d79a633a1`. In the fixed-camera replay the 100-clip actor tipped within 32 ticks. The 1,000-clip actor finished upright with little forward progress while the reference walked away. Its maximum link error was 1.04 m. Even the closest of the 127 completed training trials reached 25.5 cm. The baseline and final replays therefore distinguish a gain in balance from accurate walking.

On the prespecified held-out KIT walk, the independent planner fell from all three starts at ticks 66, 56 and 44. At frame 12 the two learned policies fell at ticks 22 and 23. The planner’s fixed-camera replay shows a step, lag behind the moving target, and a backward fall. This result leaves accurate tracking of that capture unproven on this rig.

The next experiment is to inspect the pelvis and soles **after** Rapier places the body, and identify starts that require a chair or other support. On one fully grounded standing-to-first-step reference, measure root advance and swing-foot landing at the first contact, then require three-second tracking before scaling again. Keep the current library frozen as the comparison set.

The [single-reference first-step experiment](one.md#can-a-network-take-the-first-step-from-rest) subsequently identified a foot friction error in this version of the sagittal rig. The panel scores above describe the original physics.
