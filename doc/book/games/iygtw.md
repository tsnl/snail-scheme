# If You’re Going That Way

Steer the walker with WASD, the arrow keys, a gamepad’s left stick or the on-screen stick. Stick direction controls travel relative to the camera, and stick magnitude controls speed up to 1.6 m/s. Release to stop. Choose a recorded gait, switch sections of Willowbank, or apply a shoulder push while turning. **Body proportions** lets you change five measurements and apply them together. **Randomize** selects a training-range body. [Open the walking study](../play/iygtw/).

The graybox uses Willowbank’s WebGPU forward renderer, GPU vertex skinning and spring-follow camera. Click the view and move the mouse to orbit, scroll to zoom, and press Esc to release the pointer. Movement follows the camera bearing. The metre-square tiles use the collision mesh’s exact elevations and triangle diagonal. The posts mark the outside of the 24 × 24 m survey.

**Base mesh** switches between Blender Studio’s realistic male and female bodies during a walk. Both use their original base geometry and eyes, a clay material and a fitted 14-bone skin. The 17 live markers place the bone frames each tick. Their lengths deform the surface through the skin weights, including after changing thigh, shin, torso, arm or breadth ratios. The head marker aims the skull, which retains its native size at the shoulders. The hands inherit forearm direction. Fingers retain the source pose. The mesh selector changes appearance independently of the simulated body. [Blender Studio CC0 asset bundle](https://www.blender.org/download/demo-files/#assets)

![The male base at standard proportions and the female base with edited limb lengths in the playable graybox](graybox-walker.webp)

To reproduce both GLBs from the official v1.4.1 zip, run the exporter from the repository root. It checks the archive digest, fits each rest skeleton and writes normalized weights for up to four influences per vertex.

```sh
blender -b --factory-startup --python-exit-code 1 --python src/blender/export_walking_bodies.py -- human-base-meshes-bundle-v1.4.1.zip
```


![The playable neural walker using the jaunty gait and edited proportions on High Meadow](neural-walker-browser.webp)

## One policy for many walks

The browser runs a **22 → 16 → 4 feed-forward neural network** at 30 Hz. Each layer uses tanh. Its 436 learned parameters occupy 1,744 bytes. The four outputs command lateral and fore–aft foot-placement corrections in metres and horizontal accelerations in m/s². They apply in the character's heading frame. The reference sets stride timing and clearance. The low-level controller locks a planted foot, regulates body height and orientation, and applies forces through the contact model. A quick terrain preview limits the speed near a large height change or the edge of the map. Evaluation measures the error against the player's original request.

The inputs are the stick velocity, horizontal velocity error, vertical velocity, torso tilt, tilt rate, foot contacts, stride phase, terrain heights in two foot lanes, pelvis-height error, reference ankle separation and five body proportions. Tilt rate uses the previous two control ticks, about 67 ms of history. A restart initializes both samples from the new body. Each inference emits one action for the current tick. Four physics substeps elapse before the network reads the body again. An action-chunking policy would predict several future actions in one forward pass. [Action Chunking with Transformers](https://arxiv.org/abs/2304.13705).

Rapier integrates the centroidal body in three dimensions at 120 Hz. The standard body weighs 54 kg. The two legs are massless. A planted foot can support the body within its reach, with friction and ankle moments limited at each sole. A shove acts above the centre of mass, changing both linear and angular momentum. In the air only gravity and collisions act. Inverse kinematics places the knees above the simulated feet and the upper body follows the captured markers. This reduced-order model measures balance, travel and foot placement. A full-body torque policy and independently aimed gaze are future capabilities.

The ground underneath the display is the collision surface. Each course takes a 24 × 24 m patch of the Willowbank survey, sampled every metre and split into triangles. Training uses Lantern Row, Orchard Rise and Lower Fields. Evaluation uses Mill Bridge, Foxglove Farm and High Meadow. The simulation covers surfaces represented in the height survey. Walls, overhangs and climbing holds require other geometry.

## Training the playable neural policy

The training pool contains 768 synthetic straight walks and 16 human CMU walks. Each update pairs 12 synthetic and 12 human walks. Each seed visits all 768 synthetic recordings once and every human recording 48 times. The trainer checks the actual clip ID for every perturbation rollout. Four other human walks and 128 synthetic references supply validation. A velocity-feedback action fit initializes the network. Three independent optimization runs then perturb all 436 parameters in six positive/negative pairs per update. The same 24 scenarios score both sides of every pair in the game's Rapier simulation. Snail tensor Adam takes 64 updates per seed. The loss combines falls, time lost, peak velocity and marker errors, and typical tracking. Half the batch objective comes from the most costly quarter of trials.

The first 16 updates use straight level-ground travel. The next 16 introduce turns, stops, different bodies and three training map patches. The third 16 add reversals and shoulder impulses of up to 32 N·s. The last 16 mix previously seen tasks. Validation ranks the three complete 64-update runs by falls, maximum instantaneous velocity error, maximum physical-marker error, time lost and the worst 10% of velocity peaks. Seed 53 won. Earlier checkpoints show the learning curve. Zeroing its weights caused all 24 separate flat-ground control trials to fall. The trained network completed all 24.

We also tested DAgger. The network visited 50,576 live states in three rounds of training-map rollouts. The feedback controller supplied the four action labels for the body, terrain and stick at each visited state. Each round fitted both network layers to all labels collected so far. Validation falls were 7 before DAgger and 13, 12 and 11 after successive rounds, out of 216. The selection rule kept the reward-trained network. [Ross, Gordon and Bagnell on dataset aggregation](https://proceedings.mlr.press/v15/ross11a.html).

The first 1,536 held-out map trials produced 227 falls for the network and 133 for feedback. For the following verification we froze selection and used two new joystick seeds, 128 new synthetic references, the four reserved CMU takes, nine body shapes and three reserved Willowbank patches. Each controller received the same 1,536 eight-second scenarios. The marker column is the worst single-tick RMS across the physical pelvis height and ankle coordinates. The velocity column is the largest horizontal command error measured at any live tick, including the fall.

| Controller | Falls / 1,536 | Worst velocity error | Worst physical-marker RMS |
| --- | ---: | ---: | ---: |
| Feedback controller | 157 | 7.95 m/s | 0.94 m |
| Playable neural network | 241 | 8.14 m/s | 1.10 m |
| Network after three DAgger rounds | 159 | 8.65 m/s | 0.99 m |

On matched scenarios the neural policy completed 61 trials where feedback fell and fell in 145 trials where feedback finished. In High Meadow trial 98, the walker took a 32 N·s push and then a reversal. At 3.93 s the stick requested (−0.32, −1.05) m/s while the neural body travelled at (4.85, 5.23) m/s. Its legs split as the body tipped over the descending terrain. It fell four ticks later. The feedback controller also fell, two ticks after the neural one. In the typical completed walk both bodies stayed upright through the reversal. The browser's keyboard, analogue gamepad, touch stick, stop, push recovery and proportion controls also run against the neural checkpoint. [Watch the paired map replays](neural-joystick.webp).

![Typical and worst joystick trials with the feedback and neural walkers, terrain height and ground velocity](neural-joystick.png)

## Tracking a complete walk before training independent commands

Can the playable actor follow one five-second straight walk frame by frame? The tracking trial gives it the recorded gait and an ordinary two-axis stick command derived from the pelvis trajectory. A half-second moving difference smooths the command, with speed capped at the game's 1.6 m/s. The actor runs its own two-second warm-up. Scoring aligns horizontal origins once and compares all 150 source frames on the recording's clock. The physical targets are the pelvis, two ankle proxies and two planted-foot flags. The 17 rendered markers provide a separate check on what a player sees. Every candidate uses the production 22 → 16 → 4 network, its own phase and tilt history, and the game's Rapier simulation. Straight tracking uses the standard body on flat ground. The independent-command trials vary body proportions and terrain.

We trained three seeds for each of two orders. Each has 32 full-reference batches covering all 768 training takes and 32 independent-command batches drawn from the CMU and Kimodo training pools. The latter introduce turns and stops on Willowbank, then pushes and reversals. **Tracking-first** uses 16, 8, 5 and 3 reference batches in successive blocks of 16 updates. **Interleaved** uses eight in each block. The two orders share initial weights, batches, commands, search directions and optimizer settings, totalling 18,432 candidate rollouts apiece per seed. A **reference-only** run completes the 32 straight batches and stops there. The recorded contacts and world-space targets enter the score. The actor receives the same gait features and joystick inputs available in play.

The reference loss adds the largest pelvis and ankle position errors in metres, 0.6 times the fraction of incorrect foot-contact decisions, an 8-point fall penalty and up to 6 points for missed duration. Batch cost averages the mean and the worst quarter. Each group selects its final checkpoint by falls, lost frames, maximum error and worst-decile error on 128 validation walks. Joystick validation breaks ties. The second set of 128 test walks comes from the separately generated confirmation cohort.

| Policy | Worst error on 128 test walks | Worst error on 128 confirmation walks | Worst physical pelvis error on first set | Falls in 1,536 map trials | Worst map velocity error |
| --- | ---: | ---: | ---: | ---: | ---: |
| Shipped joystick | 2.79 m | 2.95 m | 2.25 m | 235 | 9.55 m/s |
| Reference only, seed 23 | 1.38 m | 1.36 m | 0.33 m | 317 | 9.17 m/s |
| Interleaved, seed 23 | 1.32 m | 1.24 m | 0.39 m | 295 | 7.78 m/s |
| Tracking first, seed 89 | 1.66 m | 1.75 m | 0.62 m | 195 | 8.11 m/s |

All four completed every straight test walk. The maximum includes every rendered marker, the physical pelvis and both ankle proxies. Interleaving gave the smallest maximum on both straight sets. Tracking-first gave the fewest map falls. In High Meadow trial 218 the interleaved walker ran downhill and lost balance while tracking-first stayed upright. Trial 404 showed the opposite failure. The displayed map velocities compare the requested and measured motion on exactly the same trials. [Map replays](tracking-first-maps.png)

![Rendered body and recorded skeleton at the same instants in three held-out straight walks](tracking-first.png)

On take 544, the reference's right forefoot reaches forward while the tracking-first walker's is still behind. Their separation peaks at 1.66 m at 4.93 s. The recorded right-foot landings at 2.07 s and 3.67 s occur at 2.37 s and 3.97 s in the simulation. Every policy accumulated the same number of contact mismatches **on each take**, 51.2% of foot-frames across the first set and 49.2% across the confirmation set. The contact plot shows the game clock assigning the same support intervals to different weights. The four learned actions control foot placement and pelvic acceleration. Stance duration is set by the procedural phase clock. Giving a tracker direct timing control is the next experiment this comparison motivates. [Animated comparisons](tracking-first.webp)

![Reference and simulated stance intervals for the right and left feet in take 544](tracking-first-contacts.png)

Run `bash benches/iygtw/kimodo/reproduce-tracking-first.sh` to regenerate the inputs, train the three seeds, replay the selected models and verify the hashes. An existing straight-walk data directory can be passed as the first argument and a separate output directory as the second. The selected reference-only and tracking-first actors are in `benches/iygtw/reference-only-actor.bin` and `benches/iygtw/tracking-first-actor.bin`. The browser still uses its published weights.

### What the tracking-first checkpoint learns

The 768 synthetic training walks contain 115,200 frames at 30 Hz, or 64 minutes. The joystick batches also use one gait cycle from each of 16 CMU recordings by four people, about 21 seconds of unique human motion in total. They reuse strides from the synthetic training pool. The 128 synthetic validation walks, 128 test walks and 128 separately generated confirmation walks are held out. Seed 89 executed 3,761,011 control steps during candidate training, about 34.8 hours of simulated experience.

Each trial contributes a cost. Both phases charge 8 for a fall and 6 times the fraction of the trial lost. The full-reference trials add peak pelvis position error, peak physical ankle position error and 0.6 times the fraction of incorrect left/right contact decisions. Independent-command trials add mean horizontal velocity error, 0.6 times its peak, twice the peak marker error and twice its RMS. The latter marker error uses seven scalars, pelvis height and the two ankle positions in body-heading coordinates. The optimizer gives equal weight to the batch mean and the mean of its six most costly trials out of 24.

Snail Scheme runs the actor, the control loop and the tensor Adam update. Rust/Rapier advances the rigid body and resolves contact forces. Python and NumPy schedule batches, perturb weights, score rollouts, estimate the gradient and select checkpoints. The four outputs adjust foot placement and horizontal body acceleration. The simulation supplies no knee or hip joint torques to score for effort. Neither training objective measures expenditure or comfort.

### Knee direction and foot reach

Two segments of known length can reach the same ankle with different knee bends. Projecting the captured thigh against the requested ankle direction could select a backward bend as the target crossed the thigh. The walking renderer now takes the hinge plane from the captured hip, knee and ankle and uses its orientation to place the knee. Body-facing direction resolves the ambiguity of a straight reference leg at millimetre marker resolution.

We replayed the tracking-first checkpoint on both straight test sets with the two solvers. We checked every source marker, physical pelvis, ankle target and contact flag for equality between runs. Across 76,800 knee samples, the original solver bent backward by more than 10° in 7,404 samples, compared with zero for the corrected solver and the references. This threshold describes forward walks. In the worst frame the original solver placed the knee 61.8° backward. The correction puts it 61.8° forward, while the time-matched reference bends only 24.4°.

![Five frames of the captured, original and corrected left knee in take 4600](walking-knees.png)

The contact model measures support reach from the body's centre of mass. The displayed leg reaches from its hip with its own thigh and shin lengths. Across both sets the displayed ankle missed the physical ankle target by up to 22.1 cm while the foot was marked planted. The corrected knees also came within 2° of straight in 13,423 samples, compared with 34 in the references. Matching physical contact reach to the body proportions is a separate dynamics experiment.

Build the replay in the repository shell, then run the paired audit with Node, NumPy and Pillow available. It writes the per-set counts and the worst-frame contact sheet. The earlier training studies explicitly request `pose-v1` to reproduce their archived checksums.

```sh
./snail-scheme build --target node benches/iygtw/straight-track.scm
python3 benches/iygtw/knee-audit.py build/straight-walks build/knee-audit
```

## Commanding root speed and travel direction

The command specifies horizontal pelvis velocity. For speed `s` in metres per second and ground-plane bearing `h` measured from +Z toward +X, its world components are `(s sin h, s cos h)`. The stick sets both. Its radius above the 10% dead zone maps linearly to 0–1.6 m/s, and the camera rotates the resulting vector into world space. Near a steep step or the patch edge, the controller reduces both components by the same terrain factor. The actor receives the resulting lateral and forward components in its current body frame, divided by 1.6, along with its two velocity errors. A centred stick requests zero velocity and has no travel bearing. Independently aimed view direction remains a separate gameplay capability.

Random joystick training draws speed and bearing separately for each leg of a turn. Full-reference tracking uses the magnitude and direction of the smoothed recorded pelvis velocity. To measure the response independently of those training distributions, we held each of four speeds at eight compass bearings for four seconds on level ground, plus one stop from rest. Each trial resets the same standard body, initial facing, gait phase and friction. Four held-out CMU recordings give 132 trials per checkpoint. The achieved velocity is the mean horizontal root velocity over the final second. Its length gives achieved speed, and its angle to the command gives travel-direction error. A fallen trial has no settled score, and speeds under 0.05 m/s have no measured travel direction.

| Policy | Worst final-second speed error | Worst final-second travel-direction error | Largest instantaneous vector error, including startup | Falls |
| --- | ---: | ---: | ---: | ---: |
| Shipped joystick | 0.338 m/s | 62.4° | 1.555 m/s | 0/132 |
| Tracking-first checkpoint | 0.159 m/s | 7.1° | 1.552 m/s | 0/132 |

With gait index 0 and bearing held at 0°, requested speeds of 0.4, 0.8, 1.2 and 1.6 m/s produced 0.27, 0.67, 1.15 and 1.65 m/s for the tracking-first checkpoint. At a fixed 0.8 m/s, the four cardinal directions produced 0.67 m/s each, within 7.1° of their respective bearings. In the worst shipped replay, the walker initially heads toward the slow diagonal target, then curves sideways. The tracking-first walker's worst bearing stays closer to its requested line. The turn, push and terrain trials above test a different part of the controller's operating range.

![Requested and achieved root velocity across four speeds and eight bearings, with the worst heading replays](velocity-command.png)

After building `benches/iygtw/train-joystick.scm` for Node, run `python3 benches/iygtw/command-response.py build/velocity-command` to reproduce the measurements and worst replays. With Pillow installed, pass `--figure path.png` to render the saved trials. For a single replay, the benchmark's `command` entry takes the corpus, checkpoint, held-out gait index, speed in mm/s and bearing in degrees.

This commands 0.8 m/s toward world +X on held gait 0 and writes the root velocities and rendered joint positions at every control tick.

```sh
node build/benches/iygtw/train-joystick/main.mjs command src/apps/iygtw/walking/corpus.bin benches/iygtw/tracking-first-actor.bin 0 800 90
```

## Does a local heightmap help walking?

On the three held-out Willowbank patches, **the two foot-lane probes won all three paired training runs** on falls and worst velocity error. The experiment added 25 ground heights to the playable network. Sample centers form a 2 × 2 m square at 0.5 m spacing, centered below the pelvis and oriented to its yaw. Each sample reads the same collision triangles as the feet. The input is height above or below the center, clipped to ±0.75 m and multiplied by four. The half-metre spacing interpolates a survey sampled every metre. Robot-centric elevation maps have helped quadruped locomotion on difficult terrain. [Miki et al., Learning robust perceptive locomotion](https://leggedrobotics.github.io/rl-perceptiveloco/).

Both arms started with the published policy. The new input columns of the **47 → 16 → 4** network started at zero. The two-probe control masks those 25 channels throughout training. Its inference skips the zero products. On 48 mixed flat and uneven validation trials, both initial policies reproduced the published scores byte for byte. Each of three seed pairs then received the same 64 reference batches, 18,432 physical rollouts, perturbations, tensor Adam settings and analytic terrain speed limiter. The fitting data covered 768 Kimodo and 16 human training references and three map patches.

We chose one complete run per arm on 432 validation trials, then evaluated all runs on the same 1,536 eight-second scenarios. These used two new joystick seeds with the original 128 reserved synthetic walks, four reserved human walks, nine body shapes and three held-out maps. The table reports the largest errors seen at a live control tick. The last row masks the selected heightmap policy's grid only during evaluation.

| Controller | Falls / 1,536 | Worst velocity error | Worst physical-marker RMS |
| --- | ---: | ---: | ---: |
| Published two-probe policy | 248 | 8.07 m/s | 1.46 m |
| Refit with two probes, seed 23 | 195 | 7.81 m/s | 1.03 m |
| Refit with two probes and heightmap, seed 89 | 383 | 8.39 m/s | 1.24 m |
| Same heightmap weights with grid masked | 168 | 9.04 m/s | 1.11 m |

For seeds 23, 53 and 89, held-out falls were respectively 195, 160 and 147 with two probes, and 553, 488 and 383 with the grid. Across the two validation winners, 257 trials ended in a fall only with the grid and 69 only with two probes. High Meadow accounted for 216 grid falls and 103 two-probe falls in 512 trials. The grid adds 400 input weights to fit using three training patches. Its center sample is always zero. It leaves the effect of a different terrain encoder or a wider training distribution open.

In High Meadow trial 152, both walkers took a 32 N·s shoulder impulse. After the stick centered, the grid walker spread its legs and tipped downhill. Its speed reached 8.39 m/s at 6.97 s. Its pelvis was already beyond the sampled patch's western edge, where terrain queries clamp. It fell at 7.37 s. The two-probe walker stayed upright for all eight seconds. In the ordinary Foxglove Farm replay both completed the turn. [Watch the synchronized rollouts](terrain-joystick.webp).

![Synchronized physical poses around a typical turn and the largest observed velocity errors of each refit](terrain-joystick.png)

The input immediately before the grid walker's peak error ranged from 65 cm below to 45 cm above the center. The two probes read −3 and +3 cm. The network could see the cross-slope and still failed to brake.

![Body-aligned height samples and two foot-lane probe locations at the start, midway to the peak and just before peak error](terrain-joystick-heights.png)

The walking simulator currently resolves contact against the ground height field. Willowbank also stores solid obstacle columns separately. For vaulting, climbing or reaching, signed distance to the collision geometry and its gradient at the hands, feet and chest would describe nearby surfaces at different heights. This needs matching obstacle contacts in the simulator. DIMOS uses signed distances and gradients at body markers to condition human–object interactions. [Zhao et al., Synthesizing Diverse Human Motions in 3D Indoor Scenes](https://zkf1997.github.io/DIMOS/).

The recipe reuses the packed straight-walk data when present and can regenerate it from the original sources. It verifies the input splits, six fitted checkpoints, evaluations and selected replays. The renderer uses Python with Pillow 12.

```sh
bash benches/iygtw/kimodo/reproduce-terrain.sh
python3 benches/iygtw/render-joystick.py build/terrain-walking build/terrain-walking/comparison
```

## Training and evaluation

![The feedback walker takes a shoulder push and turns on Lantern Row](joystick-study.webp)

Run these commands from the repository root in the pinned shell. These commands reproduce the earlier gain-based policy using the same game physics.

```sh
./snail-scheme run --target node benches/iygtw/train-joystick.scm train 120 911 build/walk.bin
./snail-scheme run --target node benches/iygtw/train-joystick.scm eval build/walk.bin
./snail-scheme run --target node benches/iygtw/train-joystick.scm eval build/walk.bin 64513
./snail-scheme run --target node benches/iygtw/train-joystick.scm eval build/walk.bin 38191
./snail-scheme run --target node benches/iygtw/train-joystick.scm baseline
./snail-scheme run --target node benches/iygtw/train-joystick.scm styles build/walk.bin
make iygtw
python3 -m http.server --directory build/src/apps/iygtw/main 8000
```

The evolution strategy searches twelve shared gains. A Snail tensor graph samples 18 Gaussian mutations around the current controller. Every candidate in a generation gets the same five references. For each reference it tries a turn and push on the map and a steady walk on level ground. The level command alternates between the recorded speed and 0.90 m/s. Each group of four generations covers all 20 training captures. The best four candidates update the centre. Fitness combines mean and worst-case return, with rewards for velocity tracking, physical pelvis and foot tracking, and balance. Start phase, command direction, turn angle, pace, friction and shoulder impulse vary. The training friction range is 0.38–0.95 and training impulses reach 28 N·s. The packaged checkpoint scored highest on a common training-only selection batch among seeds 271, 431 and 911.

The original standard-body checkpoint finished 105 of 108 trials. The initial gains finished 71. The three falls with the trained policy occurred under pushes on High Meadow using take 08/03.

| Shoulder impulse | Completed | Mean velocity error | Mean marker RMS | Median recovery among trials that recovered |
| --- | ---: | ---: | ---: | ---: |
| 0 N·s | 36/36 | 0.28 m/s | 9.7 cm | — |
| 18 N·s | 34/36 | 0.34 m/s | 10.3 cm | 0.23 s (35/36) |
| 32 N·s | 35/36 | 0.36 m/s | 10.9 cm | 0.77 s (34/36) |

Each command sequence contains a turn and a stop. Each row averages three command seeds and twelve eight-second trials per seed, crossing four recordings from reserved CMU subject ID 08 with three evaluation patches. Each push uses the same starting state as its unpushed counterpart. A fall costs 1.6 m/s for each remaining tick. Marker error is per-coordinate RMS over pelvis height and both ankle positions, measured while upright. Recovery ends after six consecutive ticks within 0.30 m/s of the original request. The bridge informed development of the terrain preview. A walker can meet the recovery criterion and fall during a later turn. All 36 trials with command seed 38191 were reserved until after checkpoint selection. The walker completed 34 of them.

The `styles` command measures the physical pelvis and ankles of each training reference on flat ground. The walker stayed up for all 40 five-second trials, once at each recording’s own pace and once at a common 0.90 m/s. At the common command its pelvis averaged 0.98 m in the everyday walk and 0.81 m in the stealth walk. Ankle and pelvis RMS was 3.9 cm and 11.1 cm respectively. The stealth walk at its original 0.40 m/s remains the weakest of the four playable styles, with 21.2 cm RMS despite recovering the crouched height. Arms and hand trajectories come from retargeting, so they do not enter this learned-style metric.

## Motion corpus

### The 17 markers and real-video labels

The game projects CMU ASF/AMC or Kimodo SOMA landmarks onto a common 17-point rig. It contains a pelvis, upper trunk and head top, plus bilateral shoulders, elbows, wrists, hips, knees, ankles and forefeet. The packer reconstructs CMU bone endpoints, and maps SOMA's neck and a head-top offset into the same slots. Ground-relative height and horizontal pelvis-relative positions are stored in metres. Each take is scaled to a right thigh-plus-shin length of 0.831416 m.

Training strides from 16 CMU walks had right thigh-to-leg ratios of 47.95–50.09%. Across the 768 Kimodo walks the range was 50.63–50.69%. Shoulder-to-wrist chain length divided by leg length ranged from 57.30–61.16% for CMU and 65.22–65.31% for Kimodo. These are measurements of our packed landmarks, so endpoint definitions matter. The five independent 0.85–1.15 body multipliers in gameplay provide controlled perturbations. Human population frequencies and correlations would require further measurements.

SMPL represents a skinned 3D body with learned shape parameters, pose-dependent deformations and joint locations derived from body shape. Sapiens' public pose checkpoints provide **2D image landmarks**. The original COCO-17 head has twelve limb landmarks in common by name with our rig. Its remaining five points mark the nose, eyes and ears. Our five additional sites are the pelvis, trunk, head top and forefeet. Matching integer indices would therefore mislabel joints. The original whole-body and Sapiens2 308-point heads also label feet. [SMPL](https://smpl.is.tue.mpg.de/) · [Original Sapiens pose models](https://github.com/facebookresearch/sapiens/blob/main/docs/POSE_README.md) · [Sapiens2 landmarks](https://github.com/facebookresearch/sapiens2/blob/main/docs/POSE.md)

For real video, a proposed ingestion path would fit SMPL to confidence-weighted image landmarks over a sequence, sharing one shape per subject and allowing pose to change per frame. Calibrated views or a known scale would anchor world translation and dimensions. The 3D fit could then supply consistently defined game sites, with separate checks for limb lengths and foot motion during stance. This experiment uses the packed 3D recordings for supervision. [SMPLify fitting method](https://smplify.is.tue.mpg.de/)

### Carnegie Mellon recordings

Twenty Carnegie Mellon recordings provide the human training references. Four further takes from session 08 provide the original evaluation set. The source includes straight walking, veering, turning, stealthy and jaunty walking, and a heavy gait. Each take contributes one complete stride. Each stride has 32 phases and 17 pelvis, torso and limb markers. The entire real reference corpus occupies 78,540 bytes. Each session's ASF file supplies a calibrated bone hierarchy, joint axes and lengths. The packer applies the AMC joint rotations and normalizes hip-to-ankle length to 0.831416 m. That scale comes from the original DeepMimic rig's 0.421546 m thigh and 0.409870 m shin. It then aligns right-foot stance and selects a complete cycle with a small seam. The playable mannequin draws these measured landmarks. [CMU motion database](http://mocap.cs.cmu.edu/) · [DeepMimic character definition](https://github.com/xbpeng/DeepMimic/blob/1f915c52fcd4b95b5f5f15b759ae91bd81e9a801/data/characters/humanoid3d.txt) · [Motion credits](../play/iygtw/CREDITS.txt).

To reproduce the corpus with Python and NumPy, fetch only the 24 AMC recordings and their five ASF skeletons. The packer checks each file against the repository’s SHA-256 manifest. Training and play require only the packed data.

```sh
python3 benches/iygtw/pack-corpus.py cmu /tmp/iygtw-cmu build/corpus.bin --fetch
cmp build/corpus.bin src/apps/iygtw/walking/corpus.bin
```

Bandai Namco Research Dataset 1 contains 30 walking takes across 15 performed styles, including active, angry, happy, proud, tired and neutral walks. The pinned BVH files total 8,566,672 bytes. They provide a separate cross-dataset test under CC BY-NC 4.0. The importer respects the recorded Z-X-Y rotation order and the animated joint translations, aligns each right stance and retargets the same 17 landmarks. The second neutral take is a single closed stride. Its endpoints and opposite-foot phase establish the wrap. The packaged walking policy uses CMU and generated training data. Adobe’s additional Mixamo terms prohibit using Mixamo assets to train or test machine-learning models. [Bandai Namco Research data and attribution](https://github.com/BandaiNamcoResearchInc/Bandai-Namco-Research-Motiondataset/tree/74ead3ba1ae4696404e6086233779f60de8bf9ef) · [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/) · [Mixamo terms](https://wwwimages2.adobe.com/content/dam/cc/en/legal/servicetou/Mixamo-Addl-Terms-en_US-20210623.pdf).

After the overnight run, these commands reproduce the additional benchmark. For a separate noncommercial training experiment, `--split train` appends the captures to the training bank.

```sh
build/overnight/venv/bin/python benches/iygtw/pack-corpus.py bandai \
  build/overnight/bandai src/apps/iygtw/walking/corpus.bin build/overnight/bandai-test.bin --fetch
build/overnight/venv/bin/python benches/iygtw/calibrate.py build/overnight \
  --external build/overnight/bandai-test.bin
build/overnight/venv/bin/python benches/iygtw/report.py build/overnight
```

## Kimodo augmentation

Kimodo can generate synthetic references for the same joystick policy. It accepts text and timed ground-plane waypoints. The packer reads 30- or 77-joint SOMA NPZs, extracts a right-heel-strike cycle and maps it to the same 17 markers as the real recordings. Generated cycles go into the training split, leaving the evaluation recordings intact. NVIDIA lists synthetic data and game animation as intended uses of Kimodo-SOMA-RP-v1.2. [Model card](https://huggingface.co/nvidia/Kimodo-SOMA-RP-v1.2) · [License](https://www.nvidia.com/en-us/agreements/enterprise-software/nvidia-open-model-license/).

A disk-light experiment used two published examples. The compact slow and casual cycles measured 1.04 and 1.42 m/s. Adding these cycles to all twenty real training walks and retraining with the same seed finished 103 of 108 evaluation trials. Mean velocity error was 0.37 m/s and marker RMS was 10.0 cm. The mocap-only checkpoint measured 0.33 m/s and 10.3 cm. This comparison uses one training seed for augmentation. [Slow path walk](https://github.com/nv-tlabs/kimodo/tree/e1c219c99b4b94ba48be1fb6a1cbc64ecee4c954/kimodo/assets/demo/examples/kimodo-soma-rp/05_root_path) · [Casual walk](https://github.com/nv-tlabs/kimodo/tree/e1c219c99b4b94ba48be1fb6a1cbc64ecee4c954/kimodo/assets/demo/examples/kimodo-soma-rp/02_multi_text_prompt).

```sh
python3 benches/iygtw/pack-corpus.py kimodo src/apps/iygtw/walking/corpus.bin \
  build/mixed.bin slow/motion.npz casual/motion.npz
./snail-scheme run --target node benches/iygtw/train-joystick.scm \
  --corpus build/mixed.bin train 120 911 build/mixed-policy.bin
./snail-scheme run --target node benches/iygtw/train-joystick.scm \
  --corpus build/mixed.bin eval build/mixed-policy.bin
```

To generate a new walk on a machine with Kimodo installed, run the command below. Pass an optional `--constraints PATH` for timed waypoints. The v1.2 motion weights occupy 1.13 GB in addition to the text encoder. [Generation CLI](https://research.nvidia.com/labs/sil/projects/kimodo/docs/user_guide/cli.html) · [Model files](https://huggingface.co/nvidia/Kimodo-SOMA-RP-v1.2/tree/main).

```sh
kimodo_gen "A person walks steadily forward." --model Kimodo-SOMA-RP-v1.2 \
  --duration 6 --num_samples 1 --seed 42 --output walk
```

## Proportions and contact

![A long-thighed, short-shinned walker on High Meadow with the five body controls open](proportions.webp)

A body has thigh length, shin length, trunk length, hip and shoulder breadth, and arm length. Each ratio scales the recorded offsets along its own parent chain. The same body is kept for a whole episode. Each training draw selects whole percentages from 85% through 115% independently on each axis. The editor accepts 80% through 120%. The default keeps each recording's calibrated relative proportions.

Leg length changes reach, shoe length and natural stride time. Stride time scales with the square root of leg length. Breadth changes stance width and sole width. Trunk length changes the shoulder height where a shove lands. The centroidal mass and inertia are geometric estimates. Scaling all dimensions by the same factor gives cubic mass scaling and fifth-power inertia scaling. Thigh and shin vary separately in the reference, the knee solution and the policy input. Their combined length sets reach in the centroidal simulation.

The rendered pelvis can settle by up to 10 cm times the leg scale to meet the ground. The knee solver preserves both segment lengths. At extreme contacts the displayed ankle can still fall short of the physical contact point. The pose diagnostic measures this gap and the horizontal drift of visible ankles during consecutive planted frames. It runs four reserved recordings across three map patches, five bodies and two shoulder impulses.

```sh
./snail-scheme run --target node benches/iygtw/pose-quality.scm > build/pose-quality.tsv
```

### Overnight walking results

The RTX 5090 generated 32,768 five-second recordings, or 45.51 hours, in 15.99 GB. Of those, 27,711 contained a stride that passed the contact, travel and loop checks. We selected 2,048 synthetic training references alongside 20 CMU recordings. The episodes that trained the common gains and body-response weights used 1,837 distinct synthetic recordings, all 20 human recordings and 9,471 distinct sets of body proportions.

Each eight-second test uses a held-out reference and map patch, a turn and a stop. Three joystick seeds, nine body configurations and shoulder impulses of 0, 18 or 32 N·s are matched across policies. Both controllers simulate the chosen body. The constant-input control replaces the five measurements in the learned gain adjustment with constants. The two error columns show the largest observed values for the five-ratio policy.

| Held-out references | Worst eight-second error | Worst control tick | Five ratios finished | Constant inputs finished |
| --- | ---: | ---: | ---: | ---: |
| 4 reserved CMU takes | 2.427 m/s | 6.564 m/s | 884 / 972 | 880 / 972 |
| 12 further CMU takes | 2.315 m/s | 7.714 m/s | 2,438 / 2,916 | 2,458 / 2,916 |
| 16 Kimodo takes | 1.654 m/s | 6.094 m/s | 3,427 / 3,888 | 3,436 / 3,888 |
| 30 Bandai Namco takes | 2.084 m/s | 7.159 m/s | 6,262 / 7,290 | 6,299 / 7,290 |

The five-ratio policy reduced mean velocity error from 0.418 m/s with the original standard-body gains to 0.375 m/s. The matched constant-input control reached 0.372 m/s and finished 62 more of the 15,066 trials. Explicit proportions improved completion on the four reserved CMU takes and gave mixed results across the wider test. On the twelve additional CMU takes, the five-ratio policy finished 834 of 972 trials without a push and 783 of 972 under 32 N·s. Its weakest tested body had long legs and a short, narrow trunk, finishing 258 of 324 trials on those takes.

Terrain had a larger effect on completion. With the same 5,022 combinations of body, reference, stick and push per patch, the five-ratio policy finished 4,837 trials on Foxglove Farm, 4,457 at Mill Bridge and 3,717 on High Meadow.

Across 120 separate pose checks, a displayed ankle averaged 0.79 mm from its contact target when the simulated leg could apply force. Visible feet drifted 1.00 cm/s across consecutive planted frames. In 1.56% of planned stance samples the ankle missed by more than 2 cm. The largest eligible gap was 28.4 cm in a pushed, long-legged trial that fell on High Meadow.

### Worst-case tracking and the training loss

At each 30 Hz control tick the benchmark measures the distance between the requested and actual horizontal velocity vectors. The worst eight-second error averages those distances over one trial, charging 1.6 m/s for every remaining tick after a fall. The worst control tick is the largest physical measurement, including the tick that detected the fall. Both metrics retain the body, reference, patch, impulse and command seed for replay. The worst 5% statistic averages the largest errors with fractional weight at the cutoff.

Two different High Meadow trials set the published records. CMU 08/01 had the worst eight-second error. At 4.27 seconds the player requested (−0.50, −0.59) m/s while the body moved at (5.18, 2.69) m/s. After the fall, the historical 1.6 m/s scoring value was lower than the last measured error. CMU 36/01 reached 7.714 m/s of error on tick 149, when the body fell. Both trials included a 32 N·s shoulder push.

The published trainer scores candidate gains by 75% mean return and 25% lowest return in the sampled batch. We tested a second loss with velocity and reference-marker errors at every live tick. For velocity error `e` in m/s and marker RMS `m` in metres, the tick cost is `(e/(0.30+e) + m/(0.10+m))/2`. Each live cost is below one. The fall tick and all remaining ticks cost two. The episode loss averages its maximum tick cost and its full-horizon mean. This makes an early fall expensive even when it cuts short a difficult turn. The two scales use the existing recovery tolerance and roughly 10 cm of marker error.

Wang and colleagues optimized walking gains across uncertain inputs. EPOpt emphasized the lowest-return simulated trajectories, and DeepMimic used reference tracking and early termination for physical characters. We tested the mean and worst 10% (CVaR) of the new episode loss, plus the worst 10% of the original return. Two further criteria minimize the largest raw velocity peak or the worst 5% of peaks. A candidate is eligible when its fall count, ticks lost to falls and worst 5% of episode marker RMS errors each lie within the published controller's training value. These empirical limits use the separation of task costs and constraints described by Achiam and colleagues. [Walking under uncertain inputs](https://www.dgp.toronto.edu/~jmwang/optuie/) · [EPOpt](https://openreview.net/pdf?id=SyWvgP5el) · [CVaR](https://doi.org/10.1609/aaai.v29i1.9561) · [DeepMimic](https://xbpeng.github.io/projects/DeepMimic/DeepMimic_2018.pdf) · [Constrained Policy Optimization](https://proceedings.mlr.press/v70/achiam17a.html).

All criteria saw the same 129 four-gain settings, including the published one. A deterministic Halton sequence varied the shared gain groups by up to ±0.55 in log space. Body-response weights, physics and reference data were fixed. Each setting ran 256 matched training episodes. The published setting and up to eight eligible settings per criterion entered a common shortlist of 13. A separate 1,024 training episodes per finalist selected the weights. Evaluation used the three reserved patches, nine bodies and four reference corpora. The reversal command adds a pause, reverses the stick, then turns and brakes. The final two command seeds were reserved before selecting the direct peak-error objectives.

On the 20,088 final confirmation trials, each command family accounted for 10,044 trials. The peak column uses the largest measured error anywhere in the suite. The next column averages the highest 5% of one-peak-per-trial measurements.

| Checkpoint selection rule | Worst eight-second error | Worst tick | Worst 5% of peaks | Falls |
| --- | ---: | ---: | ---: | ---: |
| Published controller | 2.565 m/s | 8.471 m/s | 3.683 m/s | 1,623 |
| Refit with the published reward | 2.873 m/s | 9.057 m/s | 5.183 m/s | 2,227 |
| Worst 10% of bounded episode losses | 2.561 m/s | 8.579 m/s | 4.584 m/s | 1,777 |
| Constrained physical velocity peaks | 2.813 m/s | 8.216 m/s | 3.658 m/s | 1,521 |

Both physical peak criteria and the mean bounded loss selected candidate 22. The worst 10% of the original return and the worst 10% of the bounded loss both selected candidate 4. Candidate 22 prevented 318 falls and introduced 216 on matched confirmation trials. Its worst eight-second error on reversals rose from 2.565 to 2.813 m/s. On the earlier 15,066 trials it reduced the worst eight-second error from 2.427 to 2.314 m/s, while its worst single tick rose from 7.714 to 8.637 m/s. The published gains supply the historical feedback baseline. Candidate 22 is available for replay in `benches/iygtw/constrained-gains.bin`.

Replaying CMU 08/01 with candidate 22 shows why fall time matters. It fell on tick 119, 33 ticks earlier than the published walker, and its physical peak rose from 6.564 to 6.606 m/s. Because more of the trial received the fixed post-fall score, its eight-second error improved from 2.427 to 1.827 m/s.

![Ranked peak velocity errors and the physical trace of the published walker's worst eight-second trial](walking-tail.png)

Reproduce the comparison from the prepared overnight directory. The optional Bandai corpus is required for the table above. Each worst case includes a per-tick trace with commanded and measured velocity, marker error and fall status. The last command replays the published walker's worst eight-second trial using the checked-in CMU corpus alone.

```sh
./snail-scheme build --target node benches/iygtw/train-joystick.scm
python3 benches/iygtw/tail-risk.py build/overnight build/tail-study --bandai build/overnight/bandai-test.bin
cmp build/tail-study/candidates/022.bin benches/iygtw/constrained-gains.bin
# Optional figure, using Matplotlib
python3 benches/iygtw/plot-tail.py build/tail-study build/tail-study/walking-tail.png
node build/benches/iygtw/train-joystick/main.mjs --base src/apps/iygtw/walking/generalist.bin \
  proportions conditioned risk-replay src/apps/iygtw/walking/body-response.bin turn 6 8/1 5 58969 32
```

## Tracking 1,024 straight Kimodo walks

This study asks whether the walking controller can reproduce an ordinary stride before adding turns, pushes or terrain. Kimodo generated five seconds at 30 Hz per recording from one everyday walking guide, a straight root command at 1.05–1.20 m/s and an independent diffusion seed. Across the 1,024 accepted recordings, the largest sideways pelvis excursion from its starting line was 9.5 cm. Four further sources lacked a clean stride for initializing the game controller. The raw files, including those four, occupied 504 MB.

We reserved 768 complete recordings for fitting, 128 for validation, and 128 for testing. A later confirmation used 128 new recordings from a separate seed range with the weights frozen. Every run used the standard body, level ground and a fixed heading. All controllers got the same two-second moving start for each take. The starting stride phase was chosen from the initial knee and ankle pose. A single horizontal translation aligned the source pelvis at frame zero. The test compared **all 150 original frames** in world coordinates, retaining changes in cadence, body yaw and sideways pelvis motion.

The feedback baseline repeats the stride extracted from each recording. The joystick refit uses the same controller with gains selected on this curriculum. The reference controller also receives the current full-body pose and both foot-contact labels. It steers the centroidal body along the requested line and moves the swing foot toward its recorded ankle. A planted foot supplies support through the game's Rapier model. The visible upper body draws on the supplied pose. The fourth variant keeps one sole planted across frames where Kimodo labels both feet airborne. In the training runs of the refitted reference controller, the median longest such gap was eight frames among falls and three among completed walks.

Each controller family tried the same 129 deterministic gain settings. A common 64-source training sample screened the candidates, the finalists ran on all 768 training walks, and the validation split selected the gains. Ranking used falls first, then time lost to falls, maximum world-space marker error, and the worst 10% of per-walk maxima. The peak includes the physical pelvis, physical ankle proxies and all 17 rendered joints. A fall ends the rollout and any remaining frames count as lost. The typical column is the median per-walk RMS Euclidean error over the rendered joints and measured frames.

| Controller | Test falls / 128 | Test worst | Fresh falls / 128 | Fresh worst | Fresh typical |
| --- | ---: | ---: | ---: | ---: | ---: |
| Feedback joystick | 0 | 1.46 m | 0 | 1.46 m | 19.6 cm |
| Joystick refit | 0 | 1.26 m | 0 | 1.24 m | 20.3 cm |
| Full reference with recorded contacts | 13 | 3.93 m | 16 | 3.76 m | 7.6 cm |
| Full reference with continuous support | 11 | 3.21 m | 14 | 3.14 m | 9.2 cm |

In fresh take 4568 at 3.30 seconds, the joystick refit's pelvis was 12 cm ahead of the requested pelvis. Its left toe was 1.24 m behind the requested toe, and its right ankle was 75 cm ahead of its target. The legs were on opposite steps. The contact-aware variant tracked the legs more closely on the typical walk. In test take 424 it moved sideways and ahead of the source, then fell at 3.47 seconds. The comparison below draws each target and simulated skeleton with a common camera and clock. The empty panels show where a rollout has already ended. [Watch all five seconds of the three test takes](straight-walking.webp).

![Rendered frames from a typical walk, the joystick refit's worst toe error, and the contact-aware controller's worst run](straight-walking.png)

The experiment's selected joystick gains are in `benches/iygtw/straight-gains.bin`. The contact-aware controller supplies the starting point for the learned landing corrections below.

### Reproduce the straight-walk study

From the repository root on the pinned NVIDIA environment, run the recipe below. Its optional second argument names an existing Kimodo source and model cache. The recipe checks pinned dependencies, verifies the model, generates the sources, fits on the original splits, evaluates frozen settings on fresh takes, and verifies the SHA-256 manifest. The confirmation bank contains two additional unscored recordings for its training and validation headers.

```sh
bash benches/iygtw/kimodo/reproduce-straight.sh
```

Each study directory contains per-recording scores and selected frame-by-frame replays of the actual game markers and targets. To render those TSVs with Pillow 12, run the following commands. Each writes a PNG contact sheet and an animated WebP.

```sh
python3 benches/iygtw/render-straight.py build/straight-walks/final build/straight-walks/test-replays
python3 benches/iygtw/render-straight.py build/straight-walks/confirmation build/straight-walks/fresh-replays
```

### Does an easy-to-hard order help tracking?

A separate **12 → 8 → 2 tanh network** learns lateral and forward landing corrections up to 24 cm for the full-reference controller. It reads the current pose cues, contact labels, pelvis motion and a two-tick estimate of tilt rate. The joystick game has to choose its own actions from player commands and a cyclic gait. This tracker receives the original pose and contact timing every frame.

We sorted the 768 fitting sources by the longest run with neither foot labelled grounded, breaking ties by total airborne frames and then seeded ordering. Each third supplied 16 fixed batches of 16 walks. The staged arm visited the three thirds in order. The shuffled arm permuted those same 48 batches. Both finished with the same eight mixed batches. Three paired seeds shared the initial models, perturbation directions and 10,752 attempted five-second rollouts per run. Terminations changed the number of live frames. Each controller had the same five validation checkpoints. Rudin and colleagues studied a difficulty curriculum on quadruped terrain. Here the measured difficulty is ambiguity in the reference contact labels. [Learning to Walk in Minutes](https://proceedings.mlr.press/v164/rudin22a.html).

The table gives falls and the largest observed world-space marker error among 128 walks in each column. Validation selected the staged checkpoint at update 32, before its hardest third, and the shuffled checkpoint at update 56. At equal update 56 the result varied by training seed. On the previous confirmation set the staged runs fell 4, 1 and 1 times for seeds 19, 43 and 97. The corresponding shuffled runs fell 1, 1 and 2 times. The final column uses sources generated after freezing the two selected checkpoints.

| Tracker | Original test | Previous confirmation | New confirmation |
| --- | ---: | ---: | ---: |
| Continuous support, zero network output | 11 / 3.21 m | 14 / 3.14 m | 9 / 2.70 m |
| Staged network | 2 / 3.76 m | 2 / 2.69 m | 5 / 3.41 m |
| Shuffled network | 1 / 1.23 m | 1 / 0.63 m | 4 / 0.72 m |

On fresh take 8266 the staged walker tipped backwards and its head ended up 3.41 m from the target at 4.57 s. The shuffled walker kept pace. On take 8300 all three controllers collapsed near the one-second mark. Median visible-joint RMS over measured frames was 10.1 cm for the starting controller, 8.7 cm for staged training and 8.8 cm for shuffled training. The observed failures on level ground are still relevant to stride quality. [Watch the fresh tracking replays](walking-curriculum.webp).

![Rendered target and simulated body on typical, worst and early-termination straight walks](walking-curriculum.png)

The recipe below regenerates the Kimodo data if needed, trains both tracking schedules and the playable joystick network, runs DAgger and verifies the recorded hashes. Its optional arguments name the existing straight-walk directory, the new results directory and a verified Kimodo source cache. The renderer commands use Python with Pillow 12.

```sh
bash benches/iygtw/kimodo/reproduce-curriculum.sh
python3 benches/iygtw/render-straight.py build/walk-curriculum/prospective build/walk-curriculum/tracking
python3 benches/iygtw/render-joystick.py build/walk-curriculum/dagger build/walk-curriculum/joystick-replays
```

## Reproduce the generated data and walking policy

From this checkout on a Linux NVIDIA machine with Nix and `uv`, one command prepares the pinned model, fetches the exact real captures, generates the motion, trains both policy variants and runs the evaluations. The final argument selects the number of five-second source recordings. The smaller run exercises the same pipeline.

```sh
bash benches/iygtw/kimodo/reproduce.sh build/walking-pilot 64
bash benches/iygtw/kimodo/reproduce.sh build/overnight 32768
cmp build/overnight/paired-32768/manifest.json benches/iygtw/kimodo/overnight-manifest.json
```

An independent run started from the 32,768 verified source archives. It reproduced all four corpus splits, the 30 first-stage checkpoints, both feedback weight files and all 60,264 held-out trial rows across four policies byte for byte. Regenerating the final five-second clip from its original seed after a machine reboot also reproduced the archive byte for byte.

The generator uses Kimodo SOMA-RP v1.2 at model revision `0e3c89024d896064b6851201373f7834784a386b` and code revision `e1c219c99b4b94ba48be1fb6a1cbc64ecee4c954`. It samples a speed, gentle turn, stride rate and initial guide pose for each recording. Sparse poses come from walking portions of three upstream example files covering four styles, everyday, sneaking, slow and uneven. A 2D path and those poses condition a fresh 50-step diffusion sample. The empty prompt uses the model's zero text embedding. Each output contains 150 frames of 77-joint positions and rotations and six contact labels. Training retargets these references to new body shapes in the simulator. [Kimodo model card](https://huggingface.co/nvidia/Kimodo-SOMA-RP-v1.2/tree/0e3c89024d896064b6851201373f7834784a386b) · [Guides in the pinned source](https://github.com/nv-tlabs/kimodo/tree/e1c219c99b4b94ba48be1fb6a1cbc64ecee4c954/kimodo/assets/demo/examples/kimodo-soma-rp).

The integer seed and index determine a recording independently of generation order. The generator pins deterministic CUDA operations, records its recipe, writes canonical NPZ archives and records a SHA-256 digest per source. An interrupted run checks completed samples before continuing. The overnight recipe caps raw synthetic files at 80 billion bytes inside the 100 GB allowance. The verified environment used CPython 3.12.15, PyTorch 2.8.0 with CUDA 12.8, an RTX 5090 and NVIDIA driver 595.104.02. A different GPU or math stack can produce different bytes. To reproduce just one five-second sample after preparation, run the generator with the original index.

```sh
export LD_LIBRARY_PATH="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"  # NixOS
build/overnight/venv/bin/python benches/iygtw/kimodo/generate.py \
  build/overnight/sources build/one-walk --first 157 --count 1 --seed 20261128 --steps 50
cmp build/one-walk/000157.npz build/overnight/data/000157.npz
(cd build/overnight/data && sha256sum -c ../../../benches/iygtw/kimodo/canaries.sha256)
```

The curator requires a full alternating heel-strike cycle, 0.60–2.40 s duration, at least 0.30 m forward travel, a loop seam within 8.5 cm RMS and mean planted-toe speed at most 0.11 m/s. It balances accepted cycles across style and measured-speed bands. Every fifth generated source is reserved before sampling. Each stage writes the selected indices, source hashes and frame intervals to `clips.csv`, with counts, rejection reasons and corpus digests in `corpus.json`. The four stages use up to 40, 256, 1,024 and 2,048 synthetic training cycles alongside the same twenty human walks.

The first search learns a common controller across randomized bodies. The final comparison freezes those common gains and trains two responses on matched randomized episodes. One sees the five ratios and one receives constant features. Both see the same retargeted reference and receive the same forces in the same physics. Each update replays positive and negative perturbations of the four gain adjustments from identical starts. The change in return gives a slope for each adjustment. Multiplying by the five body features gives the gradients of the twenty response weights. Snail's tensor Adam updates the weights. The sampler draws equally from real and generated training references. Unit proportions apply exactly the frozen shared gains.

The trainer chooses checkpoints and response strengths on training references and map patches. It scores the frozen common policy separately and retains the highest-ranked learned response for each trained policy. The final evaluation introduces fresh joystick seeds, reserved shapes, held-out map patches, physical shoulder impulses and twelve more real walks from six additional CMU sessions. Per-trial TSVs, exact training draws, selected checkpoints and aggregate metrics stay in the experiment directory. [CMU session catalog](https://mocap.cs.cmu.edu/subjects.php).

## What a motion target specifies

A keyframe chooses a time. A body site chooses a point on the character. A palm can have a target position, a grip orientation and an interval during which it should hold an object. The elbow and shoulder can then adapt to arm length and footing. MotionBricks uses recent poses to establish momentum and gait phase. Its root module chooses timing and a path, its pose module predicts motion tokens and its decoder reconstructs movement. One or two example poses can communicate a walking style. For interactions, object-relative targets can specify the contact more tightly than the approach. Figure 14 in the paper compares a decoder with and without pose cues under root trajectory edits. The optimal choice of body sites remains an open design question. MaskedMimic demonstrates one alternative with a physical controller that accepts selected joint targets. [MotionBricks paper](https://arxiv.org/html/2604.24833v1) · [MotionBricks runtime](https://github.com/NVlabs/motionbricks#how-motionbricks-works) · [MaskedMimic](https://research.nvidia.com/labs/par/maskedmimic/).

We tested the offline Kimodo generator on the first 64 continuous generated walks, reconstructing each with a fresh diffusion seed. All six conditions share the same input walk, noise, root path, sparse pelvis heights and headings. The sparse targets are 32, 40 or 48 frames apart at 30 Hz. The position error is the mean 3D distance at those common frames over the head, both wrists and both ankles. The stride filter tests timing, travel, loop seam and planted-toe movement. [Kimodo constraint implementation](https://github.com/nv-tlabs/kimodo/blob/e1c219c99b4b94ba48be1fb6a1cbc64ecee4c954/kimodo/constraints.py).

| Body guidance in addition to the root | Mean position error | Sources with a usable stride |
| --- | ---: | ---: |
| Root alone | 24.9 cm | 62/64 |
| Five positions at the head, wrists and ankles | 23.5 cm | 59/64 |
| The same five positions four times as often | 18.2 cm | 3/64 |
| Eight positions across the hands and feet | 17.6 cm | 40/64 |
| The same eight positions plus wrist and ankle rotations | 3.7 cm | 54/64 |
| All 30 joint positions | 2.7 cm | 57/64 |

The eight-point comparison holds locations and times fixed. Each hand supplies a wrist and fingertip, and each foot supplies an ankle and toe. Adding the four orientations also reduced error at the chest, elbows and knees from 14.6 cm to 3.9 cm. The higher-frequency five-point condition increased mean planted-toe speed from 5.9 to 21.3 cm/s. Toe speed uses each output's own predicted contact intervals, so two runs can contribute different frames. These are measurements of one pretrained generator with postprocessing disabled. The joystick physics evaluation measures how the resulting controller moves and recovers. Walking can use a full reference for its style reward while the player's command contains only direction and speed.

The commands write per-clip metrics and raw motion hashes. The second comparison uses the original style guides and diffusion seeds from the overnight recipe.

```sh
build/overnight/venv/bin/python benches/iygtw/kimodo/compare-sites.py build/overnight --targets continuous
build/overnight/venv/bin/python benches/iygtw/kimodo/compare-sites.py build/overnight --targets guides
```

## Experiments with articulated joint motors

### Flow matching on joint motor targets

The experimental flow actor learns a velocity field over continuous motor commands.
Each item in a batch has context tokens, a validity mask, one noisy action token per
joint group, and a flow time. The slot order identifies the body part and time
offset. With Gaussian noise `z`, action `a` and a uniform time `t`, the field
learns to predict `a − z` at `(1 − t)z + ta`. Sampling starts with fresh noise
and integrates the field eight times. The tracking configuration has eight
blocks of width 512 with eight heads. The CPU experiment uses one width-eight
block with two heads.

The first physical experiment asks what one motor command achieves in 1/30 s.
It resets the six-motor sagittal biped at a frame of the bundled stride. Seven
tokens pair the current link positions and pitches with those desired one tick
ahead. Four independent flow samples start from the same pose. Each goes to
the hip, knee and ankle motors for four Rapier substeps. For each link, the
cost is squared sagittal position error divided by (4 cm)² plus squared
wrapped pitch error divided by (0.25 rad)². Reward is the exponential of the
negative mean link cost. An action's advantage is its reward minus the mean of
the other three rewards.

Training uses the clipped Flow Policy Optimization surrogate. It assigns one
fresh noise/time pair to each raw action and saves its squared flow error under
the rollout policy. Two gradient updates reuse that same action, noise, time,
old error and advantage. Only the motor command sent to physics is bounded.
Every fourth stride frame is reserved for paired evaluation, with the largest
link position and pitch errors printed over four fixed draws per frame. Longer
rollouts on public 100STYLE references now expose the first loss of support in
the sagittal biped. The study includes direct motor-target controls from the
same poses and a comparison with full-body controllers in the literature.
[Held-out gait experiment and literature review](iygtw-motion-research.md) ·
[Flow Matching Policy Gradients](https://arxiv.org/html/2507.21053).

```sh
./snail-scheme run --target node tests/programs/iygtw-flow.scm
./snail-scheme run --target node benches/iygtw/flow-walk.scm 32 1941 build/flow-32.bin
./snail-scheme run --target node benches/iygtw/flow-walk.scm eval build/flow-32.bin
./snail-scheme run --target node benches/iygtw/flow-walk.scm replay build/flow-32.bin 12
./snail-scheme run --target node benches/iygtw/flow-walk.scm resume 64 build/flow-32.bin build/flow-64.bin
```

At seed 1941, after 32 rounds (128 training transitions), the largest held-out
position error went from 13.02 to 12.90 cm. In the latter replay, frame 12,
draw 3, the right knee was furthest from its target. The largest pitch error
went from 44.71° to 44.72°. The left foot at frame 4, draw 1, points down at a
different angle from the reference. A restart from round 16 reproduced every
held-out score from the uninterrupted run.

Two additional Kimodo SOMA audition clips cover a low reach and an uneven gait.
The generator uses the pinned model, seven full-body anchors and the source
pelvis path. It writes canonical NPZs, seeds, source and model revisions, and
archive digests. Repeating the command on the same GPU and pinned stack checks
the generated bytes against the existing archives. From the checkout, after
preparing the sources and Python environment with the Kimodo recipe above, run
the following with the generation environment's Python.

```sh
dataset=/mnt/Data/Datasets/iygtw/kimodo/flow-pilot-v1
python benches/iygtw/kimodo/curated.py build/overnight/sources "$dataset" --additional
python benches/iygtw/kimodo/review-flow.py "$dataset"
```

The sheet and animated WebP show the original world-space motion from two
orthogonal cameras with half-metre floor marks. The hand lowers during the
reach. An object and its trajectory would be needed to label a pickup.

### Tracking AMASS through contact

The closed-loop study initializes the seven physical links at a captured gait
phase, then drives six torque-limited motors at 30 Hz. Each control tick advances
four Rapier substeps. The pelvis has no actuator. The moving reference has a
fixed clock, floor and world origin for the entire trial. A fall ends the trial.

The planner saves the current physics state, including the contact impulses.
It tests changes to a short sequence of motor targets, measures link position,
pitch, pelvis speed and pitch rate, and takes up to three damped Gauss–Newton
steps. It restores the saved state before applying the first two ticks of the
selected plan. A foot that misses contact changes the next decision. Increasing
the preview from 12 to 19 ticks adds a third motor pose to the plan.

The neural policy shares its weights between legs. The 48 inputs per leg
include both legs’ current tracking errors and velocities, the reference now
and five ticks ahead, the support estimate, phase, pelvis state and the
previous correction. A conditional flow maps three latent coordinates to hip,
knee and ankle corrections. The pilot uses a fixed nonlinear projection of
width 96, a fitted readout and three Euler steps from zero for repeatable
inference. It trains the readout on noisy interpolations between Gaussian
noise and the planned action. Snail Scheme accumulates the regularized
least-squares system and uses its tensor library for the feature–action product.

The first training stage acts with the planner. Subsequent stages sometimes
take the network’s action and ask the planner to label the state actually
reached. Each fit uses all labels collected so far. Validation selects the
checkpoint by falls, lost ticks, then worst world-space link error. In assisted
mode the network proposes an action, the planner compares it to the warm
start, then refines the better candidate. The standalone evaluation uses the
checkpoint directly.

Build the program, then run the study with Python and Pillow. All reference
files and outputs stay in the local research dataset directory. A completed
stage can be resumed with the same seed, inputs and compiled program.

```sh
./snail-scheme build --target node benches/iygtw/closed-loop-walk.scm
bank=/mnt/Data/Datasets/iygtw/research-only/amass
program=build/benches/iygtw/closed-loop-walk/main.mjs
python3 -B benches/iygtw/motion-bank/amass-closed-loop.py \
  "$bank/official-walk-v1" "$program" "$(command -v node)" "$bank/my-closed-loop-run" \
  --seed 1941 --width 96 --stages 5 --test
```

To optimize the standalone network directly against the physical outcome,
add `--return-rounds 4 12 24 48 96 192 384`. Each update compares mirrored
changes to 123 neural readout coefficients on the same five training starts.
These coefficients map pelvis, stance, ankle and joint observations to motor
corrections. The remainder of the fitted flow still participates in inference.
Each tick earns `1 / (1 + 60 × mean squared link-position error)`. A fall
ends reward accumulation, and the denominator remains the requested trial
length. The update uses 65% of the five-trial mean and 35% of the lowest
trial return. The evaluation retains the best validation checkpoint, including
the original fit. No planner labels are needed during these updates.

The GPU fine-tuner differentiates through all three integration steps from
the zero latent used in deployment. Adam updates both the hidden projection
and the readout on batches of 64 planner-labeled leg observations. The loss
is squared error on the three corrections before the actuator clamp. At its
first update the trainer checks all 64 predictions against the deployed
scalar policy after clamping. The one-step checkpoint and checkpoints at
powers of four use the same format as the original controller. A seed fixes
the sampled rows. Compare physical rollouts to select a checkpoint.

```sh
./snail-scheme build --target node benches/iygtw/train-motor-gpu.scm
run="$bank/my-closed-loop-run"
checkpoint="$run/flow-4.bin"
mkdir -p "$run/gpu"
node build/benches/iygtw/train-motor-gpu/main.mjs \
  "$checkpoint" "$run/gpu" 61201 1024 "$run"/labels-*.bin
```

The controller and fine-tuner support three observation layouts. The original
48 channels include the current body state, previous motor corrections and a
short preview. The 66-channel layout appends reference samples eight and
sixteen simulation ticks ahead. Each adds the change in six joint angles,
pelvis pitch and height, and the target speed. Finite trajectories hold the
final pose at their boundary. The 213-channel layout also includes the original
48 channels from one, four and twelve policy decisions ago. Each past sample
has a presence bit. At 30 simulation ticks and 15 policy decisions per second
the oldest sample covers 0.8 seconds. A new rollout fills the history as the
body moves.

Use `collect-temporal` to record the complete 213-channel observation for
both legs. The GPU trainer takes the prefix required by its checkpoint, so
all three layouts can train on the same labeled states. Use `lift` to append
zero-initialized input weights, preserving every motor output at the start
of the comparison. Regular `collect` continues to write 48-channel labels.
Set `cycle` to a packed WLK1 reference in the training panel.

```sh
walk=build/benches/iygtw/closed-loop-walk/main.mjs
node "$walk" --preview 16 collect-temporal "$checkpoint" 180 61004 100 "$run/windows.bin" "$cycle"
node "$walk" lift "$checkpoint" "$run/history.bin" 213
mkdir -p "$run/history-fit"
node build/benches/iygtw/train-motor-gpu/main.mjs \
  "$run/history.bin" "$run/history-fit" 61004 4096 "$run/windows.bin"
```

Both collection commands also accept Atlas's finite WPT1 trajectory. Its
root position, gait phase and joint pose come from the selected capture on
each tick. The exporter uses the same MOT1 span and planar projection as
Atlas. It reports the actual start time, available ticks, boundary and target
digest. Collection samples a start whose entire episode and lookahead fit
inside the recorded window. Choose a shorter episode for a short excerpt.

```sh
python3 -B benches/iygtw/motion-browser/export-target.py "$motion" 0 "$run/capture.wpt"
node "$walk" --preview 16 collect-temporal "$checkpoint" 90 61004 100 "$run/capture-labels.bin" "$run/capture.wpt"
```

The `improve-tail` variant of physical-return training scores the farthest
link from its target on each tick. A distance of `d` metres earns
`1 / (1 + 60 d²)`. A fall leaves zero credit for the remaining ticks.
The update maximizes the average return of the lowest two of five sampled
starts. Its horizon grows from 90 to 240 ticks. Pass `eval-tail` in
place of `eval` to report this per-start score with the usual falls, travel
and peak errors. Both commands run the same deterministic physical controller.

The additional overground panel reads Atlas's prepared MOT1 files for KIT and
Eyes Japan. It takes one compatible cycle per recording and up to three per
source performer. A stable hash assigns each performer to one split before
any physics trials. The output includes a binary training-row index, the
normalized clip IDs, rejected candidates and source pose sheets. Set
`normalized` to the Atlas library directory containing `clips.rows`.

```sh
python3 -B benches/iygtw/motion-browser/amass-overground.py "$normalized" "$run/overground-panel"
```

The study verifies the training-row index and the hash of every packed stride.
Training uses 45 ACCAD cycles. Six validation and five test cycles from
TotalCapture have disjoint performers. Each evaluation uses two gait phases
per cycle. After choosing a planning horizon on validation, the study records
the held-out paths tick by tick. The one-, three- and eight-second scores
come from prefixes of the same runs. The test directory contains all ten
traces per controller, comparison sheets, fixed-camera animations, and the
checkpoint and program hashes. The command below replays one reference from
a checkpoint, with an optional physics preview. A bare checkpoint path runs
the standalone flow. The model name `oracle` runs the planner alone.

```sh
node "$program" --preview 16 trace "assisted=$checkpoint" "$cycle" 0 240 > walk.tsv
```

The seed-1941 run used 52.3 seconds of distinct training motion. Validation
selected the fifth imitation checkpoint, a 16-tick physics preview and, in
the separate return experiment, update 48. The table counts completed test
starts out of ten. The last column is the largest world-space link-position
error over all recorded ticks, up to the fall or eight seconds.

| Controller | 1 s | 3 s | 8 s | Worst link error |
| --- | ---: | ---: | ---: | ---: |
| Flow trained on planner actions | 4 | 0 | 0 | 0.811 m |
| Flow optimized on rollout returns | 7 | 2 | 0 | 1.165 m |
| Physics planner alone | 10 | 10 | 9 | 0.817 m |
| Flow trained on planner actions, with planner | 10 | 10 | 9 | 0.723 m |
| Flow optimized on rollout returns, with planner | 10 | 10 | 9 | 0.784 m |

The standalone imitation network also struggled on its training motions.
The fourth checkpoint finished 41 of 90 three-second training starts and
zero of 12 validation starts. The fifth finished 12 of 90 and one of 12.
More planner labels alone gave inconsistent gains across performers.

The imitation checkpoint with planning fell once at 7.73 seconds. The
fixed-camera replays also show a backward torso lean and low toe clearance
in completed walks. In one sequence the right toe moved 0.77 m while staying
within 8 mm of the floor. The trace records geometry, so load on that foot
is unknown. These trials cover flat, unperturbed, reference-guided walking
in the sagittal plane.

### Reusing the physics plan

The planner can retain the trajectory it already optimized. At the next decision,
two physics ticks have elapsed. It shifts the remaining joint targets forward, holds
the last target at the far end of the preview, and compares that proposal with the
network's new proposal in Rapier. `refine1=CHECKPOINT` permits one Gauss–Newton
update and `refine2=CHECKPOINT` permits two. Both execute the first two ticks.
`assisted=CHECKPOINT` uses the original three-update search with a fresh trajectory
at each decision. All modes use the same joint limits, action rate and error metric.

`audit-actions CHECKPOINT REFERENCE START TICKS` runs the standalone network
and reports its six motor corrections beside the planner's on the same physical
states. Corrections are in radians. The pitch, pitch-rate and support columns are
the normalized network inputs. To repeat the stance-feedback experiment, pass
Node, the compiled tracking program, a subject-disjoint walking panel, a
checkpoint and a new output directory to
`benches/iygtw/motion-bank/balance-study.py`. It searches the training index,
screens six finalists on validation, and writes the qualifying checkpoint.
A candidate must retain eight-second completions and the earliest fall time,
keep maximum link error within the baseline, and improve its validation ranking.
When every candidate fails, the selection records the original checkpoint.

A larger held-out panel compared the same frozen 66-channel flow across planner
budgets. The cyclic panel has two starting phases for each of 14 walks. The
capture panel uses 16 three-second starts with measured root displacement.
Maximum error is the greatest world-space link-position error before termination.

| Runtime | Cycles completed, 8 s | Earliest end, cycles | Maximum error, cycles | Capture starts completed, 3 s | Maximum error, capture |
| --- | ---: | ---: | ---: | ---: | ---: |
| Network alone | 2/28 | 0.50 s | 1.276 m | 1/16 | 1.475 m |
| Network and full planner | 24/28 | 7.00 s | 0.912 m | 3/16 | 1.321 m |
| Network and one retained update | 18/28 | 3.87 s | 0.895 m | 5/16 | 1.232 m |
| Network and two retained updates | 25/28 | 4.90 s | 0.791 m | 4/16 | 1.364 m |

Two updates helped the repeated walks most. On the earliest regression
(TotalCapture s4, walking2), the pelvis lags behind the target and the torso
tips as the next foot reaches forward. The full planner stayed upright there
until 7.47 seconds. On the unlooped starts, one update had the most completions
and the lowest peak error of these four controllers.

### Six-motor sagittal baseline

The first experiment uses DeepMimic’s generic 15-joint skeleton. The pelvis pitches, rises and falls in the sagittal plane. Six torque-limited hip, knee and ankle motors track a 38-frame stride. It completed the three held-out courses, although its level-ground speed changed only from 0.87 to 0.92 m/s between commands of 0.8 and 1.2 m/s. Its original playback and the Willowbank cycling prototype have separate entries. [Humanoid skeleton](https://github.com/xbpeng/DeepMimic/blob/1f915c52fcd4b95b5f5f15b759ae91bd81e9a801/data/characters/humanoid3d.txt) · [Walking capture](https://github.com/xbpeng/DeepMimic/blob/1f915c52fcd4b95b5f5f15b759ae91bd81e9a801/data/motions/humanoid3d_walk.txt) · [License and credits](../play/iygtw/CREDITS.txt) · [Willowbank prototype](willowbank.md).

![The articulated baseline walking uphill](walking-study.webp)

```sh
./snail-scheme build --target browser src/apps/iygtw/baseline/main.scm
./snail-scheme run --target node benches/iygtw/train-walk.scm train 224 3271 build/sagittal.bin
./snail-scheme run --target node benches/iygtw/train-walk.scm eval build/sagittal.bin
```

## Motion atlas

The local motion atlas opens the IYGTW inventories and each completed official AMASS fit under `/mnt/Data/Datasets/amass`. **AMASS walking references** selects the 56 source intervals in the screened benchmark and identifies their training, validation or test split. **AMASS fits** includes each locally extracted body-model variant, so several entries can represent the same performance. Search a caption, joint-motion label, review flag, or clip ID. The source, movement and review filters combine. **Source inventory** includes unreviewed, rejected and duplicate takes where a source lists them. Its total is the sum of listed playback times. **Game release** shows prepared intervals selected in `motion-bank/releases/game-v1/manifest.jsonl` and identifies their split.

Pick a clip to play its native joint motion over a one-metre reference grid. Space toggles playback. The arrow keys and step buttons advance by one preview sample. Previews sample up to 30 Hz and show the corresponding original frame number. The time slider concatenates valid intervals, so source frame numbers can jump over excluded data. Fixed world holds the opening camera transform throughout the clip. Follow root keeps travelling motion in view. Frame window fits the current eight-second block. The yellow line traces the root on the reference plane. For the compact MotionBricks and Kimodo trajectories, the blue dashed line shows the separately recorded commanded path. For reconstructed or uncalibrated sources, the plane is a visual estimate. Source-specific marker groupings and approximate preview skeletons are identified under Clip details. DeCIMo trials include a shortcut to the synchronized peak contact force. Link to this clip opens the same record on another visit.

The Wasm browser app implements projection, skeletal drawing, playback and all controls in Snail Scheme. A bulk converter writes each native-clock `.motion` file under `MOTION_DATA/normalized-v1/` and publishes it with an atomic rename. The same job writes clip metadata and per-row offsets to `normalized-v1/clips.rows`. Atlas refreshes the searchable set of published files every 90 seconds. Both readers work with the normalized directory alone. The library header shows how many source clips are prepared. Atlas reads previews from those files. **Download motion** under **Clip details** returns the same bytes for training or another tool. Identical inventory and game-release intervals share an artifact. AMASS fits and benchmark cuts go under `research-only/` and carry the collection identity and research-use label. Updated inventory rows get a new file identity. Set up the reader environment once, then run the app from this worktree.

```sh
uv venv --python 3.12 build/atlas-venv
uv pip install --python build/atlas-venv/bin/python -r benches/iygtw/motion-browser/requirements.txt
make iygtw-motion-atlas ATLAS_PYTHON=build/atlas-venv/bin/python
```

Select a library entry and press **Run policy** to compare the trained seven-link
walker with that capture in Rapier. **Selected capture** reads the published
MOT1 joint samples at the clip start or capture playhead, resamples them at
30 Hz, and retains the measured forward travel of every frame. The dashed
gold body is the capture retargeted to the biped. The solid cyan body is the
simulation. The native skeleton and its source clock remain available under
**View capture**. Runs stop on a fall, at the end of the selected span, after
eight seconds, or when the hips turn more than 30° away from their initial
heading. Missing sites and gaps are reported. The walker cannot turn in 3D.
Its contact floor and phase are estimated from the toes and ankles.

The controller menu uses the same frozen weights in every mode. **Network alone**
applies the model's actions directly. **Network + planner** allows the full search.
The one- and two-update modes reuse the planned motor trajectory and bound the
number of corrections per decision.
Select **AMASS walking references** in the source list to also enable
**Repeat benchmark stride**. That mode reads the exact training-cycle digest
from the selected MOT1 record and runs the repeated WLK1 stride with its
original clock. The timeline scrubs the recorded result of the new run,
including its termination tick. The server keeps up to eight runs in memory.
The default checkpoint is `research-only/amass/closed-loop-long-flow-1941/flow-4.bin`
under the dataset directory. The server accepts `--checkpoint`, `--policy-program`
and `--node` for other installations. It still serves the library when no
checkpoint is installed.

Open [the motion atlas](http://127.0.0.1:8796/). Set `MOTION_DATA` to use another data directory or `ATLAS_PORT` for another port. With the service running, `node tests/browser/iygtw-motion-atlas.mjs` exercises the local library in Chromium and saves desktop, impact and mobile playback views under `build/motion-browser/`. From a second computer with SSH access to the training PC, forward the loopback service with `ssh -N -L 8796:127.0.0.1:8796 USER@TRAINING-PC`, then open the same address. `tests/browser/iygtw-atlas-policy.mjs` exercises both controller modes on real MOT1 selections and verifies the held-out fall.


## Shared motion files

A MOT1 file contains a four-byte ASCII signature, a little-endian unsigned 32-bit byte length, a UTF-8 JSON header of that length and fixed-width little-endian frame rows. The header records joint names, zero-based parents (a root has parent -1), named training sites, source, license, split when known, provenance, native rate and valid source intervals. Each row carries these fields in order, without alignment or padding.

| Field | Encoding |
| --- | --- |
| Native frame, continuous span, source time in seconds | i64, u32, f64 |
| World joint positions | three f32 values per joint in right-handed Y-up metres |
| World joint orientations, when present | four f32 values per joint in scalar-first quaternion order |
| Commanded trajectory, when present | three f32 values for target world X, Z (metres) and heading (radians) |
| Source contact channels, when present | one byte per contact, in source order |

A span change marks a capture gap. Controllers can sample within a span without interpolating across a dropout. Absent coordinates and unobserved rotations carry NaN. The Python reader exposes memory-mapped rows and a common 17-site training tensor with independent position and orientation validity masks. Marker proxies are identified in the header. Source joint order, finger channels, marker names, and actual source times remain available. Fitted SMPL body positions use the 22-site generic skeleton. Distal joints retain supplied orientations and have missing positions when their offsets are unavailable. Native media, force signals, meshes and original measurement files stay at their source locators. The upstream body-model package documents the corresponding SMPL-H and SMPL-X rotation channels. [Body-model joint ordering](https://github.com/vchoutas/smplx/blob/main/smplx/joint_names.py)

The preparation index starts with `ROW1`, a little-endian u32 row count and one little-endian u64 byte offset per row followed by the end offset. Each row encodes a UTF-8 JSON array of the catalog entry fields, in `catalog.Entry` order. Rows are sorted by clip ID for binary search. Identical release and inventory intervals resolve to the same MOT1 file.

A Snail program imports `(apps iygtw motion)` and passes file bytes to `decode-motion`. Look up a name with `motion-site` and read `motion-position` or `motion-orientation` at a frame and component. Missing measurements return `None`. Run the bulk converter to prepare all available takes. With `--follow` it also picks up newly extracted sources. The read-only `clip` command resolves an Atlas ID once its file is published and exits with a pending message until then. The other commands inspect a prepared file and extract a compatible forward walking cycle. Use the Atlas Python environment for the Python commands.

```sh
python benches/iygtw/motion-browser/normalize.py batch --dataset /mnt/Data/Datasets/iygtw --follow
```

In another terminal, use a prepared clip.

```sh
clip=$(python benches/iygtw/motion-browser/normalize.py clip b24cf4257f4711dd84143189)
./snail-scheme run --target node benches/iygtw/motion-browser/inspect-motion.scm "$clip" 0 LeftWrist
python benches/iygtw/motion-browser/normalize.py stride "$clip" walk.bin
```

The stride adapter checks joint availability, continuous observations, travel direction, stance drift and phase seam before writing a WLK1 reference accepted by the existing flow trainer. The adjacent JSON records the exact source interval, split and reference digest. Consult the split before adding a cycle to a training run. Earlier project runs can be imported with `python benches/iygtw/motion-browser/import-runs.py WORKTREES DATASET`. It verifies generation receipts and published Bandai hashes, stores unique native blobs per source on the SSD, and publishes inventories atomically. Pinned Bandai walking takes and rejected MotionBricks experiments retain their research and diagnostic labels. The complete sweep records counts and individual conversion failures in `normalized-v1/batch-progress.json`. It reuses published files and discovers new official fits, including body fits in AMASS extra archives, as extraction receipts appear. The original compressed downloads and their extracted working copies stay in the collection directories listed by the dataset README.
