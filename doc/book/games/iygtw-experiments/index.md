# Learning a physical character controller

A physical controller has learned to stand when its own actions keep the simulated body upright and close to the recorded pose. The first experiment gives it one reference and a flat floor. Later chapters ask how this behavior changes as demonstrations, architectures and commands vary. Each chapter records successful and failed runs in the same place.

## Experiments and questions

| Question | First experiment | Where to repeat it |
| --- | --- | --- |
| Can one policy reproduce a single motion? Does it learn anything beyond a zero action? | [Standing, then a straight walk](one.md) | Fresh initialization for every action representation |
| Should the policy output torques, absolute joint angles or corrections to reference angles? | [One reference](one.md) | [10 and 100 references](panels.md), then [the whole library](library.md) |
| Does a longer state history help balance and recovery? | After the single-reference gate, compare the current state with 2, 4, 8 and 16 observed frames at the same cadence | Repeat at 100 references, with both cold starts and real warm-up |
| Does action chunking help? | Predict 1, 2 or 4 future motor commands. Compare executing a whole chunk with replanning at each decision | Keep physics steps and action frequency fixed, report both inference calls and return |
| Do hindsight velocity labels help tracking or slow learning? | First compare a pose preview against explicit reference-derived velocity. Preserve measured body velocity in both arms and remove duplicated target-speed inputs from the pose-only arm. Then vary command noise, quantization and snapping | Test magnitude and direction separately, including starts, stops and reversals |
| Does architecture change sample efficiency? | Compare the current three-step flow with a parameter-matched feedforward actor on the same observations | Evaluate a history transformer after establishing that the task is learnable |

Experiments share the [rollout and optimizer programs](https://github.com/tsnl/snail-scheme/blob/91444ba86/benches/iygtw/single-motion/README.md). Each run records reference and executable hashes, random seeds, checkpoints and deterministic evaluations. The first optimizer step checks that it assigns each sampled action the probability used at collection. Rerun after changes to physics, retargeting or policy math, and every two weeks. Keep earlier results with their revision and compare against them. Record visual observations beside the numerical outcomes.

## Experiment ledger

| Entry | Scope | What the result establishes |
| --- | --- | --- |
| Previous Atlas tracker | 82 walking cycles, planner imitation | On 28 held-out walking starts the planner and assisted network each finished 25, and the network alone finished two. This comparison motivated collecting actions and rewards directly from the policy. |
| 2026-12-01 actuator study | Standing, walking, 10 and 100 simple captures | All 36 fixed-budget policies trained. None completed a three-second evaluation. An offline planner completed all three standing starts. [Per-seed scores](actuator-32.tsv) |
| 2026-12-01 longer standing run | One stand, absolute angles, seed 307 | The earliest fall moved from 0.93 s at round 32 to 1.67 s at round 128 and back to 0.97 s at round 256. [Standing checkpoints](one.md#does-increasing-the-standing-budget-change-the-result) |
| 2026-12-01 panel scaling | 100 and 1,000 captures, absolute angles, seed 307, 256 rounds | The larger run survived seven of 300 shared starts and one of 18 held-out starts. Both policies failed every tracking gate. [Matched results and reset audit](library.md#matched-results-at-256-rounds) |
| 2026-12-01 first step | One ACCAD stand-to-walk, two seeds, corrected ground friction | Both whole networks landed the left foot and passed three-second tracking from frame zero. The eight alternative starts all missed the three-second gate. [Contact and tracking measurements](one.md#can-a-network-take-the-first-step-from-rest) |

On the research workstation, all 106 reference projections reproduced byte for byte. After training finished, a fresh simulator run reproduced all 110 archived earliest-fall and largest-error traces byte for byte across both budgets. Repeating the first standing absolute-angle PPO collection and GPU update for seed 307 also reproduced both its learned weights and its Adam state byte for byte.
