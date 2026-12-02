# One reference

## Can the network learn to stand?

The standing reference is the first 4.5 seconds of ACCAD Male1General’s *General A1 – Stand*. A separate model gets KIT performer 9’s *WalkingStraightForwards01*, starting 2.5 seconds into the capture to include forward travel. Neither capture loops. Both pass through Atlas’s normalized-motion reader and planar projection. AMASS licenses apply to the local clips and replays.

The walker has a floating pelvis and two hips, knees and ankles moving in the sagittal plane. Each model uses the same per-leg network, simulator, initial weights, observations, preview and training budget. The body proportions, flat floor and capture-derived reset velocities are fixed. The action mapping changes across the three learned trials.

| Mode | What the network chooses | What a zero output does |
| --- | --- | --- |
| Torque | A signed fraction of the maximum joint torque, held across substeps | Applies zero motor torque. Gravity, contact and joint limits still act. |
| Absolute angle | A joint angle within the hip, knee or ankle limits | A position servo drives the joint toward zero radians. |
| Residual angle | A correction of up to 0.85 radians to the next reference joint angle, clipped to the joint limits | The same servo tracks the recorded angle. |

The force-based position motor has proportional stiffness and velocity damping. Hip, knee and ankle gains are respectively 520, 440 and 220 N·m/rad and 32, 24 and 13 N·m·s/rad. The actuators are capped at 160, 125 and 90 N·m. The legacy reference motor adds trunk stabilization and velocity feedforward. It is an additional scripted baseline. All learned modes act without a search planner.

### Protocol

The shared network reads 66 inputs per leg and has a 96-unit hidden projection. Inputs include measured pose and velocity errors, both legs, the previous action, inferred support, capture phase and reference changes 8 and 16 ticks ahead. Forward speed already enters through the reference. There is no independent joystick command. It integrates its motor proposal in three internal steps to produce one action. The policy acts at 15 Hz, the body is measured at 30 Hz, and Rapier advances at 120 Hz. We draw six independent Gaussian perturbations per decision with a standard deviation of 0.12 in network units. Each 30 Hz tick earns M = 1 / (1 + 60 d²), where d is the largest world-space position error in metres among the seven link origins. Falls end an episode when pelvis height drops below 0.59 m or absolute torso pitch exceeds 0.95 radians. The position term samples link origins. A foot can rotate about its ankle with little change in that score. The standing gate therefore also checks torso pitch, and the replay exposes foot rotation and slide.

Each round starts four reset groups, each with six independent trajectories. Other rollouts from the same reset estimate the baseline for each decision. Clipped PPO performs two shuffled epochs on this fresh batch. It uses a discount of 0.98 per decision, a ratio clip of 0.2 and Adam at 0.00012. The final fixed-budget checkpoint is round 32. The same network-scale noise produces different physical exploration. At a neutral knee, a one-standard-deviation absolute action can request about 0.35 radians of flexion or 0.006 radians of extension. A residual action adds 0.12 radians before clipping, and a torque action applies about 18 N·m. Any ranking therefore describes these actuator mappings and exploration scales together.

Evaluate without action noise at initial reference frames 0, 12 and 24, for 90 ticks (3 seconds) each. Record earliest fall, largest link error, largest torso pitch error, sampled decisions and elapsed training time. A seed passes standing if all starts finish, all link errors stay within 5 cm, and torso pitch stays within 15°. Walking allows 15 cm and 25°. These thresholds were chosen before the comparison. Compare trained weights with zero actions on the same phase and inspect the worst trace in a fixed world camera. A three-second pass establishes only short-horizon tracking on this rig.

### First observation, December 1

Seed 307 reached round 32 in all three modes. None completed any of the three standing or walking starts.

| Standing actuator | Shortest zero-action run | Shortest trained run | Worst trained link error |
| --- | ---: | ---: | ---: |
| Torque | 0.33 s | 0.40 s | 0.290 m |
| Absolute angle | 0.53 s | 0.93 s | 0.680 m |
| Residual angle | 0.53 s | 0.57 s | 0.689 m |

In the earliest standing torque replay, the passive knees fold and the trained feet move forward as the torso tips back. In both angle replays, the legs stay straighter as the feet move behind the pelvis and the torso tips forward. Termination truncates each trace. The smallest peak error belonged to a policy that fell early, which is why peak error needs its survival time alongside it.

The standing comparison repeated from seeds 811 and 1709. Across all nine starts for each actuator, zero reached three seconds. Shortest runs in ticks, in seed order 307 / 811 / 1709, were 12 / 17 / 11 for torque, 28 / 20 / 20 for absolute angles and 17 / 17 / 17 for residual angles. Longer survival was repeatable for absolute angles at this budget. Tracking a complete stand is still an open result.

### Does increasing the standing budget change the result?

The fixed-budget comparison above stays at 32 rounds. A follow-up selected absolute angles after they lasted longest on all three seeds. Train seed 307 from scratch for 256 rounds with the same network, reward, 15 Hz action rate, exploration noise, reference and evaluation starts. Compare the first 32 rounds against the archived run and evaluate checkpoints at rounds 64, 128 and 256. This tests whether the short training budget limits this particular actor. It cannot establish a ranking at 256 rounds because only one actuator gets the longer run.

All 32 overlapping pairs of policy checkpoints and Adam states reproduced byte for byte. Training continued to 85,152 sampled decisions in 256 rounds. The table gives ticks until falling at each reset, with 30 ticks per second and 90 needed to finish. Its last two columns are the largest errors observed across the three trials.

| Round | Start at frame 0 | Frame 12 | Frame 24 | Worst link error | Worst torso error |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 17 | 16 | 16 | 65.9 cm | 57.4° |
| 32 | 28 | 31 | 31 | 68.0 cm | 53.6° |
| 64 | 23 | 24 | 24 | 68.5 cm | 52.1° |
| 128 | 57 | 52 | 50 | 66.2 cm | 47.1° |
| 256 | 30 | 30 | 29 | 68.5 cm | 51.4° |

At round 128 the frame-0 replay stayed close to the upright reference longer, then the feet moved backward under a forward-tilting torso. All three final replays showed this same loss of support by about one second. The extra training temporarily delayed the fall. It did not produce a full stand at any recorded checkpoint, and the final checkpoint lost most of that gain. This one-seed result leaves open how the other actuator modes learn at longer budgets.

### Is the standing pose mechanically feasible?

The projection asks for 3.2–4.4° of right knee extension and 4.2–5.0° on the left. The rig allows 2.29°. The root travels about 4 mm over the excerpt. We repeated zero-action trials with just the two reference knees clamped to the joint limits, and again with a stationary, vertical, neutral rig. At three starts, the shortest zero-residual run on the original, clamped and neutral references lasted 16, 16 and 19 ticks respectively. The neutral angles are attainable, yet the fixed joint targets still allow the body to topple. Correcting the measured extension mismatch alone did not solve standing.

Reproduce the diagnostic with `joint-limits.py` in the experiment directory. This is a separate feasibility test with untrained controls. Its reference edits do not enter the actuator comparison.

A separate Rapier control starts the rig perfectly vertical with zero velocity and zero angle targets. Holding the 120 Hz step fixed and varying only solver iterations gave falls at ticks 19, 25, 35 and 79 for 4, 8, 16 and 32 iterations. Even the longest run fell before three seconds. Dynamics at this contact depend materially on solver resolution. The learning comparison uses the default four iterations throughout. Re-run the native diagnostic with `cargo test --manifest-path crates/snail-scheme-support/Cargo.toml --features rapier report_neutral_standing_solver_sensitivity -- --ignored --nocapture`.

### Can an existing controller reach the standing target?

An offline run of the existing short-horizon planner held the unmodified capture for all 90 ticks from the first start. Its largest link error was 4.24 cm, and even its largest absolute orientation error over all seven links was 12.48°. In the fixed-camera replay the simulated feet remain close to the target feet and the torso stays upright through the last frame. The planner also remained upright from frames 12 and 24. Their worst link errors were 6.5 and 4.5 cm, so two of three standing starts met the position gate. All three stayed within 3° torso error. A little foot and pelvis drift is visible by the end of the frame-12 run.

On the walking reference the planner fell at tick 70 from the first start. The other two starts survived 90 ticks, but even the smallest of the three peak link errors was 36.5 cm. The fixed camera shows the simulated torso lagging behind the traveling target. None met the walking gate. The planner received the reference during its own evaluation and supplied no data to the learning experiment.

### What did prior actuator comparisons find?

Peng and van de Panne compared direct torques, joint-angle targets, joint-velocity targets and muscle activations. Local PD feedback learned fastest on five of seven motions. Most actuator types reached similar performance on their simple seven-link biped. In a separate experiment they trained fresh policies at 15, 30, 60 and 120 Hz. Direct torque deteriorated more at the lower rates. Our actor updates torque at 15 Hz while an angle motor reacts to error every physics step. A useful follow-up would hold the physics step and physical training time constant, then retrain each representation at higher feedback rates. [Peng and van de Panne, *Learning Locomotion Skills Using DeepRL*, Figures 6 and 8](https://xbpeng.github.io/projects/ActionSpace/ActionSpace_2017.pdf#page=6)

## Can a network take the first step from rest?

ACCAD Female1Walking B1 starts with quiet standing. In its planar projection the left foot swings first. Its sole rises 2.4 cm and returns within 8 mm of the floor at frame 51 (1.70 s). The left ankle is then 46.4 cm ahead of the initial pelvis. A sweep of source frames establishes the target timing. Simulated touchdown additionally requires a measured ground impulse.

A sliding-sole test exposed a physics error. A sole moving at 1 m/s on a high-friction floor retained its speed over 75 cm when every body had both lateral translation and out-of-plane rotations locked. A free sole braked in about 7 cm. The new tracker opts into a versioned reset that constrains the floating pelvis to the sagittal plane and lets its hinges constrain the legs. The shipped uphill walker and historical experiments retain their original reset. It uses the same ground, torque limits and PD gains. The older 1,000-clip checkpoint fell at frame 56 on the old physics and frame 50 on the corrected rig for this start. With corrected physics and zero residual the pose servos fell at frame 37, before the recorded swing.

The new tracker runs at 30 Hz. Nine inputs describe the torso, root travel and speed errors, desired joint rate, swing, and foot placement, including a bias and a swing-dependent position error. Each leg uses the same nine-unit nonlinear residual layer. Three readouts produce bounded corrections to the next reference hip, knee and ankle motor targets. The network has 108 trainable weights. The control freezes the hidden projection at zero and learns 27 readout weights. Every candidate drives its own uninterrupted physics rollout from frame zero. The objective penalizes the worst link position error each tick, torso pitch, and both sole heights and foot pitches. Each seed gets 240 generations of 18 candidate perturbations. Training and inference use Snail Scheme and the same Rapier actuator. This run uses deterministic policy search on CPU.

| Trained parameters | Seed | First sustained left contact | Ankle landing error | Maximum link error over 3 s | Maximum torso error over 3 s |
| --- | --- | ---: | ---: | ---: | ---: |
| Whole network | 307 | 1.73 s | 5.6 cm | 12.1 cm | 6.6° |
| Whole network | 308 | 1.80 s | 0.7 cm | 9.6 cm | 3.0° |
| Readout | 307 | 1.73 s | 1.4 cm | 9.1 cm | 7.2° |
| Readout | 308 | 1.77 s | 0.8 cm | 18.4 cm | 22.7° |

All four policies swung the left foot, landed, transferred load and stayed up for three seconds. The whole-network runs advanced the pelvis 1.12 m and 1.17 m against the reference’s 1.20 m. The swing was visibly high, reaching 5.7 and 4.8 cm. The stance sole accumulated about 6–7 cm of estimated sliding before landing. This integrates absolute motion of the loaded sole point and counts back-and-forth jitter. The right ankle’s total position range over the same interval was 7.7 and 2.2 cm.

The first-step check requires three consecutive airborne samples above 12 mm, three loaded samples on landing, support from the right foot during swing, and transfer to the left afterward. The tolerances are four frames for touchdown, 10 cm for ankle landing, 12 cm for pelvis travel, 8 cm for stance excursion and estimated slip, and 15 cm for the worst link through landing. The pelvis must advance at least 10 cm and the walker must still be upright at frame 60. The separate three-second gate requires uninterrupted survival with at most 15 cm worst link error and 25° worst torso error. Readout seed 308 exceeded the link tolerance.

Fresh runs reproduced both whole-network checkpoints and their per-tick poses and impulses byte for byte. Resetting the same policies at frames 3, 6, 12 and 24 gave three first-step passes in eight trials, all from seed 307, and zero three-second tracking passes. In the frame-3 fixed-camera replay seed 307 took the first step, then lagged and fell on the following stride. Seed 308 lost its balance earlier. The next comparison is training on several quiet-standing start frames in this same capture, reserving intermediate start frames for evaluation. The reference, actuator and error tolerances can stay fixed. [Reproduction and private replay filenames](../../../../benches/iygtw/single-motion/README.md#stand-to-first-step)
