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

The final training set contains 75 minutes of 4.5-second excerpts from 1,000 distinct source takes across 11 AMASS collections. It retains 822 of the pilot’s exact windows. We visually inspected ordered poses from 34 of the 900 additions, sampling each collection and the extremes in forward travel, lateral travel and support-foot height range. The examples include starts, stops, long strides, bent-knee walking and approaches before another activity. The added windows advance 0.90–7.40 m over 4.5 seconds. These are sagittal lower-body targets.
